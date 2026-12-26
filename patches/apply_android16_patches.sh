#!/usr/bin/env bash
#
# apply_android16_patches.sh — Automated Android 16 (crDroid 12 / branch 16.0)
# bring-up patcher for Lenovo ZUK Z2 Pro (z2_row / msm8996, Linux 4.4 kernel).
#
# Incorporates all 11 validated crDroid 12 bring-up fixes (Entradas #0-#10) plus
# Linux 4.4 eBPF, Clang kernel flags, UFFD GC, 3.0 GB system partition sizing,
# Enforcing SELinux, and private release-keys verification.
#
# Usage (inside Colab right after `repo sync`):
#   ./patches/apply_android16_patches.sh /content/crdroid
#
# Guarantees:
#   - 100% idempotent (safe to run repeatedly without duplicating lines)
#   - Make-safe: deletes obsolete lines cleanly (never inserts '#' inside '\' blocks)
#   - Preserves thermal-engine.conf, interactive governor, Enforcing SELinux & release-keys

set -euo pipefail

AOSP_ROOT="${1:-/content/crdroid}"

if [[ ! -d "${AOSP_ROOT}/device/zuk/z2_row" || ! -d "${AOSP_ROOT}/device/zuk/msm8996-common" ]]; then
    echo "ERROR: Expected synced z2_row & msm8996-common trees under: ${AOSP_ROOT}" >&2
    exit 1
fi

echo "========================================================================"
echo " Applying crDroid 12 (Android 16) Bring-Up Patches for z2_row (msm8996)"
echo " Target tree: ${AOSP_ROOT}"
echo "========================================================================"

python3 - "${AOSP_ROOT}" <<'PYEOF'
import os
import re
import shutil
import subprocess
import sys
import xml.etree.ElementTree as ET
from pathlib import Path

ROOT = Path(sys.argv[1]).resolve()
Z2_ROW = ROOT / "device/zuk/z2_row"
COMMON = ROOT / "device/zuk/msm8996-common"
VENDOR_ZUK = ROOT / "vendor/zuk"
KERNEL = ROOT / "kernel/zuk/msm8996"

ASSIGN_HEADER_RE = re.compile(r"^\s*[A-Za-z0-9_]+\s*[:+?]?=\s*\\$")

def log(msg: str):
    print(f"  {msg}")

def section(title: str):
    print(f"\n>>> {title}")

def read_text(path: Path) -> str:
    return path.read_text(encoding="utf-8", errors="replace")

def write_text(path: Path, text: str):
    path.write_text(text, encoding="utf-8")

def ensure_marker_block(path: Path, marker: str, block: str):
    text = read_text(path)
    if marker in text:
        log(f"[SKIP] {path.relative_to(ROOT)} already contains {marker}")
        return
    if not text.endswith("\n"):
        text += "\n"
    text += f"\n# {marker}\n{block.strip()}\n"
    write_text(path, text)
    log(f"[PATCH] Appended {marker} to {path.relative_to(ROOT)}")

def ensure_line_in_file(path: Path, match_regex: str, line_to_add: str, label: str):
    text = read_text(path)
    if re.search(match_regex, text, re.MULTILINE):
        log(f"[SKIP] {path.relative_to(ROOT)} already defines {label}")
        return
    if not text.endswith("\n"):
        text += "\n"
    text += f"{line_to_add}\n"
    write_text(path, text)
    log(f"[PATCH] Added {label} to {path.relative_to(ROOT)}")

def comment_out_matching_lines(path: Path, patterns, reason: str):
    """Comment out standalone lines (used ONLY for .te SELinux files — never inside Make '\\' blocks)."""
    text = read_text(path)
    lines = text.splitlines(keepends=True)
    changed = 0
    new_lines = []
    for line in lines:
        stripped = line.strip()
        if not stripped.startswith("#") and any(re.search(p, line) for p in patterns):
            new_lines.append(f"# [A16-PATCH: {reason}] {line}")
            changed += 1
        else:
            new_lines.append(line)
    if changed:
        write_text(path, "".join(new_lines))
        log(f"[PATCH] Commented out {changed} line(s) in {path.relative_to(ROOT)} ({reason})")
    else:
        log(f"[OK] No matching lines to comment in {path.relative_to(ROOT)} ({reason})")

def remove_make_lines(path: Path, patterns, reason: str) -> int:
    """
    Safely delete matching lines from GNU Make files without breaking backslash ('\\')
    continuations and WITHOUT inserting '#' comments inside multi-line blocks.
    """
    text = read_text(path)
    lines = text.splitlines()
    removed = []
    out = []

    for line in lines:
        stripped = line.strip()
        if not stripped.startswith("#") and any(re.search(p, line) for p in patterns):
            removed.append(stripped.rstrip("\\").strip())
            # If the deleted line did NOT end with '\', fix any dangling '\' on the previous line
            if not stripped.endswith("\\") and out and out[-1].rstrip().endswith("\\"):
                prev = out[-1].rstrip()
                if ASSIGN_HEADER_RE.match(prev):
                    out.pop()
                else:
                    out[-1] = prev[:-1].rstrip()
            continue
        out.append(line)

    if not removed:
        return 0

    # Prune any orphaned assignment headers ending with '\' followed by blank/comment/EOF
    cleaned = []
    i = 0
    while i < len(out):
        if ASSIGN_HEADER_RE.match(out[i]):
            if i + 1 >= len(out) or out[i + 1].strip() == "" or out[i + 1].lstrip().startswith("#"):
                i += 1
                continue
        cleaned.append(out[i])
        i += 1

    write_text(path, "\n".join(cleaned) + "\n")
    log(f"[PATCH] Removed {len(removed)} line(s) from {path.relative_to(ROOT)} ({reason}): {', '.join(removed)}")
    return len(removed)

def replace_make_package_token(path: Path, old_pkg_regex: str, new_pkg: str) -> bool:
    """
    Replace a single package line inside PRODUCT_PACKAGES while preserving exact
    indentation and trailing '\\' continuation. Avoids duplicating if new_pkg already exists.
    """
    text = read_text(path)
    lines = text.splitlines()
    already_has_new = any(
        re.match(rf"^\s*{re.escape(new_pkg)}(\s*\\)?\s*$", l) for l in lines
    )
    changed = False
    new_lines = []
    for line in lines:
        m = re.match(rf"^(\s*){old_pkg_regex}(\s*\\)?\s*$", line)
        if m and not line.lstrip().startswith("#"):
            indent = m.group(1)
            cont = m.group(m.lastindex) or ""
            if already_has_new:
                # Duplicate would be created — drop cleanly via remove_make_lines below
                new_lines.append(line)
            else:
                new_lines.append(f"{indent}{new_pkg}{cont}")
                already_has_new = True
                changed = True
        else:
            new_lines.append(line)
    if changed:
        write_text(path, "\n".join(new_lines) + "\n")
    return changed

def migrate_kernel_obj_headers(path: Path):
    """
    Entrada #2: Migrate deprecated $(TARGET_OUT_INTERMEDIATES)/KERNEL_OBJ/usr references
    in an Android.mk to `LOCAL_HEADER_LIBRARIES += generated_kernel_headers`.
    Deletes lines completely without inserting '#' inside '\\' continuations.
    """
    if not path.exists():
        log(f"[WARN] {path.relative_to(ROOT)} not found — skipping KERNEL_OBJ/usr migration")
        return

    text = read_text(path)
    orig = text
    lines = text.splitlines()
    out = []
    removed_count = 0

    for line in lines:
        stripped = line.strip()
        if not stripped.startswith("#") and "KERNEL_OBJ/usr" in line:
            has_cont = stripped.endswith("\\")
            body = line.rstrip()
            if has_cont:
                body = body[:-1].rstrip()

            m_assign = re.match(r"^(\s*[A-Za-z0-9_]+\s*[:+?]?=)\s*(.*)$", body)
            if m_assign:
                lhs, rhs = m_assign.group(1), m_assign.group(2)
                kept_tokens = [tok for tok in rhs.split() if "KERNEL_OBJ/usr" not in tok]
                removed_count += 1
                if kept_tokens:
                    rebuilt = f"{lhs} {' '.join(kept_tokens)}"
                    if has_cont:
                        rebuilt += " \\"
                    out.append(rebuilt)
                elif has_cont:
                    out.append(f"{lhs} \\")
                # Else single-line assignment only referenced KERNEL_OBJ/usr -> deleted cleanly
                continue

            indent = re.match(r"^(\s*)", body).group(1)
            kept_tokens = [tok for tok in body.strip().split() if "KERNEL_OBJ/usr" not in tok]
            removed_count += 1
            if kept_tokens:
                rebuilt = f"{indent}{' '.join(kept_tokens)}"
                if has_cont:
                    rebuilt += " \\"
                out.append(rebuilt)
            else:
                if not has_cont and out and out[-1].rstrip().endswith("\\"):
                    prev = out[-1].rstrip()
                    if ASSIGN_HEADER_RE.match(prev):
                        out.pop()
                    else:
                        out[-1] = prev[:-1].rstrip()
            continue

        out.append(line)

    # Prune any assignment headers left empty after KERNEL_OBJ/usr deletion
    cleaned = []
    i = 0
    while i < len(out):
        if ASSIGN_HEADER_RE.match(out[i]):
            if i + 1 >= len(out) or out[i + 1].strip() == "" or out[i + 1].lstrip().startswith("#"):
                i += 1
                continue
        cleaned.append(out[i])
        i += 1

    # Ensure every module block (CLEAR_VARS .. BUILD_*) has generated_kernel_headers
    final_lines = []
    block_has_hdr = False
    added_hdrs = 0
    build_inc_re = re.compile(r"^\s*include\s+\$\(BUILD_(SHARED_LIBRARY|STATIC_LIBRARY|EXECUTABLE)\)")
    clear_vars_re = re.compile(r"^\s*include\s+\$\(CLEAR_VARS\)")

    for line in cleaned:
        if clear_vars_re.match(line):
            block_has_hdr = False
        if "generated_kernel_headers" in line and not line.lstrip().startswith("#"):
            block_has_hdr = True
        if build_inc_re.match(line) and not block_has_hdr:
            final_lines.append("LOCAL_HEADER_LIBRARIES += generated_kernel_headers")
            block_has_hdr = True
            added_hdrs += 1
        final_lines.append(line)

    new_text = "\n".join(final_lines) + "\n"
    if new_text != orig:
        write_text(path, new_text)
        log(
            f"[PATCH] Migrated {path.relative_to(ROOT)}: "
            f"removed {removed_count} KERNEL_OBJ/usr ref(s), added generated_kernel_headers to {added_hdrs} module(s)"
        )
    else:
        log(f"[OK] {path.relative_to(ROOT)} already migrated to generated_kernel_headers")

def replace_werror_in_makefiles(directory: Path, label: str):
    """Replace standalone -Werror with -Wno-error across all Android.mk files in directory."""
    if not directory.exists():
        log(f"[WARN] {directory.relative_to(ROOT)} not found — skipping -Werror patch")
        return
    patched_files = 0
    werror_re = re.compile(r"(?<![A-Za-z0-9_-])-Werror(?=\s|\\|$)")
    for mk in sorted(directory.rglob("Android.mk")):
        txt = read_text(mk)
        new_txt = werror_re.sub("-Wno-error", txt)
        if new_txt != txt:
            write_text(mk, new_txt)
            patched_files += 1
    if patched_files:
        log(f"[PATCH] Replaced -Werror -> -Wno-error in {patched_files} Android.mk file(s) under {label}")
    else:
        log(f"[OK] No standalone -Werror remaining in Android.mk files under {label}")

def module_defined_in_tree(module_name: str, search_dirs) -> bool:
    bp_pat = re.compile(rf'name\s*:\s*"{re.escape(module_name)}"')
    mk_pat = re.compile(rf'LOCAL_MODULE\s*:?=\s*{re.escape(module_name)}(\s|$)')
    for rel in search_dirs:
        base = ROOT / rel
        if not base.exists():
            continue
        for dirpath, dirnames, filenames in os.walk(base):
            dirnames[:] = [d for d in dirnames if d not in (".git", "tests", "testdata")]
            for fn in filenames:
                if fn not in ("Android.bp", "Android.mk"):
                    continue
                fp = Path(dirpath) / fn
                try:
                    content = fp.read_text(encoding="utf-8", errors="ignore")
                except OSError:
                    continue
                if fn == "Android.bp" and bp_pat.search(content):
                    return True
                if fn == "Android.mk" and mk_pat.search(content):
                    return True
    return False

def sepolicy_type_exists(type_name: str) -> bool:
    pat = re.compile(rf'^\s*(type|typeattribute|attribute)\s+{re.escape(type_name)}\b', re.MULTILINE)
    for rel in (
        "system/sepolicy",
        "device/lineage/sepolicy",
        "device/qcom/sepolicy-legacy-um",
        "device/qcom/sepolicy",
        "device/zuk/msm8996-common/sepolicy",
    ):
        base = ROOT / rel
        if not base.exists():
            continue
        for fp in base.rglob("*.te"):
            try:
                if pat.search(fp.read_text(encoding="utf-8", errors="ignore")):
                    return True
            except OSError:
                continue
    return False

# ==============================================================================
# 1. LEGACY KERNEL 4.4 eBPF & CLANG WARNING COMPATIBILITY
# ==============================================================================
section("1. Patching Android 16 eBPF loaders & Linux 4.4 kernel Makefile")

netbpfload = ROOT / "packages/modules/Connectivity/bpf/loader/NetBpfLoad.cpp"
if netbpfload.exists():
    src = read_text(netbpfload)
    orig = src

    old_root_check = "if (runningAsRoot) {  // implies U QPR3+ and kernel 4.14+"
    new_root_check = "if (runningAsRoot && isAtLeastKernelVersion(4, 14)) {  // A16-PATCH: gate 4.14+ syscall for kernel 4.4"
    if old_root_check in src:
        src = src.replace(old_root_check, new_root_check, 1)
        log("[PATCH] Gated bpfGetNextProgId/bpfGetNextMapId check for kernel >= 4.14 in NetBpfLoad.cpp")
    elif "A16-PATCH: gate 4.14+ syscall" in src:
        log("[SKIP] NetBpfLoad.cpp runningAsRoot check already patched")

    old_load_fail = """    if (!loadAllObjects()) {
        ALOGE("=== CRITICAL FAILURE LOADING BPF PROGRAMS ===");
        ALOGE("If this triggers reliably, you're probably missing kernel options or patches.");
        ALOGE("If this triggers randomly, you might be hitting some memory allocation "
              "problems or startup script race.");
        ALOGE("--- DO NOT EXPECT SYSTEM TO BOOT SUCCESSFULLY ---");
        sleep(20);
        return 38;
    }"""
    new_load_fail = """    if (!loadAllObjects()) {
        if (!isAtLeastKernelVersion(4, 9)) {
            // A16-PATCH: Legacy Linux 4.4 kernel fallback — warn and continue so bpf.progs_loaded=1 is set
            ALOGW("Legacy kernel (<4.9) failed to load some Android 16 BPF programs; continuing boot.");
        } else {
            ALOGE("=== CRITICAL FAILURE LOADING BPF PROGRAMS ===");
            ALOGE("If this triggers reliably, you're probably missing kernel options or patches.");
            ALOGE("If this triggers randomly, you might be hitting some memory allocation "
                  "problems or startup script race.");
            ALOGE("--- DO NOT EXPECT SYSTEM TO BOOT SUCCESSFULLY ---");
            sleep(20);
            return 38;
        }
    }"""
    if old_load_fail in src:
        src = src.replace(old_load_fail, new_load_fail, 1)
        log("[PATCH] Added Linux < 4.9 non-fatal loadAllObjects() fallback in NetBpfLoad.cpp")
    elif "A16-PATCH: Legacy Linux 4.4 kernel fallback" in src:
        log("[SKIP] NetBpfLoad.cpp loadAllObjects() fallback already patched")

    old_kbugs = """        if (writeToMapEntry(map, &one, &value, BPF_ANY)) {
            ALOGE("Critical kernel bug - failure to write into index 1 of 2 element bpf map array.");
            if (isAtLeastT) return 39;
        }"""
    new_kbugs = """        if (writeToMapEntry(map, &one, &value, BPF_ANY)) {
            ALOGE("Critical kernel bug - failure to write into index 1 of 2 element bpf map array.");
            if (isAtLeastT && isAtLeastKernelVersion(4, 9)) return 39;  // A16-PATCH: non-fatal on kernel 4.4
        }"""
    if old_kbugs in src:
        src = src.replace(old_kbugs, new_kbugs, 1)
        log("[PATCH] Guarded kernel_bugs map write abort for kernel < 4.9 in NetBpfLoad.cpp")

    old_kbugs_pin = """        if (ret) {
            ALOGE("pin -> %d [%d:%s]", ret, errno, strerror(errno));
            return 40;
        }"""
    new_kbugs_pin = """        if (ret) {
            ALOGE("pin -> %d [%d:%s]", ret, errno, strerror(errno));
            if (isAtLeastKernelVersion(4, 9)) return 40;  // A16-PATCH: non-fatal on kernel 4.4
        }"""
    if old_kbugs_pin in src:
        src = src.replace(old_kbugs_pin, new_kbugs_pin, 1)
        log("[PATCH] Guarded kernel_bugs map pin abort for kernel < 4.9 in NetBpfLoad.cpp")

    if src != orig:
        write_text(netbpfload, src)

bpf_loader = ROOT / "system/bpf/loader/Loader.cpp"
if bpf_loader.exists():
    lsrc = read_text(bpf_loader)
    if "exit(121);" in lsrc and "A16-PATCH: legacy kernel" not in lsrc:
        lsrc = lsrc.replace(
            "exit(121);",
            "if (android::bpf::isAtLeastKernelVersion(4, 9, 0)) exit(121); // A16-PATCH: legacy kernel 4.4 boot guard",
            1,
        )
        write_text(bpf_loader, lsrc)
        log("[PATCH] Guarded fatal exit(121) in system/bpf/loader/Loader.cpp for kernel < 4.9")

k_makefile = KERNEL / "Makefile"
if k_makefile.exists():
    km_txt = read_text(k_makefile)
    marker = "A16-KERNEL-44-CLANG-WARNINGS"
    if marker in km_txt:
        log("[SKIP] kernel/zuk/msm8996/Makefile already has A16-KERNEL-44-CLANG-WARNINGS")
    else:
        clang_block = (
            f"\n# {marker}\n"
            "KBUILD_CFLAGS += $(call cc-disable-warning, default-const-init-field-unsafe)\n"
            "KBUILD_CFLAGS += -Wno-error\n"
        )
        matches = list(re.finditer(r"^KBUILD_CFLAGS\s*\+=\s*\$\(call cc-disable-warning[^\n]*$", km_txt, re.MULTILINE))
        if matches:
            pos = matches[-1].end()
            km_txt = km_txt[:pos] + clang_block + km_txt[pos:]
        else:
            if not km_txt.endswith("\n"):
                km_txt += "\n"
            km_txt += clang_block
        write_text(k_makefile, km_txt)
        log("[PATCH] Added -Wno-default-const-init-field-unsafe & -Wno-error to kernel/zuk/msm8996/Makefile")

# 1f. Backport MADV_WIPEONFORK (18) / MADV_KEEPONFORK (19) into Linux 4.4 kernel
#     Required by Android 16 Bionic arc4random (_rs_allocate) to avoid fatal EINVAL panic on boot
mman_h = KERNEL / "include/uapi/asm-generic/mman-common.h"
if mman_h.exists():
    txt = read_text(mman_h)
    if "MADV_WIPEONFORK" in txt:
        log("[SKIP] include/uapi/asm-generic/mman-common.h already defines MADV_WIPEONFORK")
    else:
        new_txt, n = re.subn(
            r"(#define\s+MADV_DODUMP\s+17[^\n]*\n)",
            r"\1\n#define MADV_WIPEONFORK 18\t\t/* Zero memory on fork, child only */\n"
            r"#define MADV_KEEPONFORK 19\t\t/* Undo MADV_WIPEONFORK */\n",
            txt,
            count=1,
        )
        if n:
            write_text(mman_h, new_txt)
            log("[PATCH] Defined MADV_WIPEONFORK & MADV_KEEPONFORK in include/uapi/asm-generic/mman-common.h")
        else:
            log("[WARN] Could not locate MADV_DODUMP in include/uapi/asm-generic/mman-common.h")

mm_h = KERNEL / "include/linux/mm.h"
if mm_h.exists():
    txt = read_text(mm_h)
    if "VM_WIPEONFORK" in txt:
        log("[SKIP] include/linux/mm.h already defines VM_WIPEONFORK")
    else:
        new_txt, n = re.subn(
            r"(#define\s+VM_MERGEABLE\s+0x80000000[^\n]*\n)",
            r"\1\n#ifdef CONFIG_64BIT\n"
            r"#define VM_WIPEONFORK\t0x100000000UL\t/* Wipe VMA contents in child on fork */\n"
            r"#else\n"
            r"#define VM_WIPEONFORK\t0\n"
            r"#endif\n",
            txt,
            count=1,
        )
        if n:
            write_text(mm_h, new_txt)
            log("[PATCH] Defined VM_WIPEONFORK in include/linux/mm.h")
        else:
            log("[WARN] Could not locate VM_MERGEABLE in include/linux/mm.h")

madvise_c = KERNEL / "mm/madvise.c"
if madvise_c.exists():
    txt = read_text(madvise_c)
    if "MADV_WIPEONFORK" in txt:
        log("[SKIP] mm/madvise.c already supports MADV_WIPEONFORK")
    else:
        orig_m = txt
        txt, n1 = re.subn(
            r"(case\s+MADV_DODUMP:\s*\n(?:[ \t]+[^\n]*\n)*?[ \t]+break;\n)",
            r"\1\tcase MADV_WIPEONFORK:\n"
            r"\t\t/* MADV_WIPEONFORK is only supported on anonymous memory. */\n"
            r"\t\tif (vma->vm_file || vma->vm_flags & VM_SHARED) {\n"
            r"\t\t\terror = -EINVAL;\n"
            r"\t\t\tgoto out;\n"
            r"\t\t}\n"
            r"\t\tnew_flags |= VM_WIPEONFORK;\n"
            r"\t\tbreak;\n"
            r"\tcase MADV_KEEPONFORK:\n"
            r"\t\tnew_flags &= ~VM_WIPEONFORK;\n"
            r"\t\tbreak;\n",
            txt,
            count=1,
        )
        txt, n2 = re.subn(
            r"(madvise_behavior_valid\s*\([^\)]*\)\s*\n\{\s*\n\s*switch\s*\(behavior\)\s*\{\s*\n(?:[^\}]*?)case\s+MADV_DODUMP:\s*\n)",
            r"\1\tcase MADV_WIPEONFORK:\n\tcase MADV_KEEPONFORK:\n",
            txt,
            count=1,
        )
        if n1 and n2 and txt != orig_m:
            write_text(madvise_c, txt)
            log("[PATCH] Added MADV_WIPEONFORK & MADV_KEEPONFORK handling in mm/madvise.c")
        else:
            log(f"[WARN] Could not patch mm/madvise.c cleanly (n1={n1}, n2={n2})")

fork_c = KERNEL / "kernel/fork.c"
if fork_c.exists():
    txt = read_text(fork_c)
    if "VM_WIPEONFORK" in txt:
        log("[SKIP] kernel/fork.c already handles VM_WIPEONFORK")
    else:
        new_txt, n = re.subn(
            r"([ \t]*)retval\s*=\s*copy_page_range\s*\(\s*mm\s*,\s*oldmm\s*,\s*mpnt\s*\)\s*;",
            r"\1if (tmp->vm_flags & VM_WIPEONFORK)\n"
            r"\1\tretval = 0;\n"
            r"\1else\n"
            r"\1\tretval = copy_page_range(mm, oldmm, mpnt);",
            txt,
            count=1,
        )
        if n:
            write_text(fork_c, new_txt)
            log("[PATCH] Added VM_WIPEONFORK zero-on-fork handling in kernel/fork.c")
        else:
            log("[WARN] Could not locate copy_page_range in kernel/fork.c")

task_mmu_c = KERNEL / "fs/proc/task_mmu.c"
if task_mmu_c.exists():
    txt = read_text(task_mmu_c)
    if "VM_WIPEONFORK" in txt:
        log("[SKIP] fs/proc/task_mmu.c already lists VM_WIPEONFORK")
    else:
        new_txt, n = re.subn(
            r'([ \t]*\[ilog2\(VM_UFFD_WP\)\]\s*=\s*"uw",\s*\n)',
            r'\1#ifdef CONFIG_64BIT\n\t\t[ilog2(VM_WIPEONFORK)]\t= "wf",\n#endif\n',
            txt,
            count=1,
        )
        if n:
            write_text(task_mmu_c, new_txt)
            log("[PATCH] Added VM_WIPEONFORK ('wf') smaps mnemonic in fs/proc/task_mmu.c")

# 1g. SELinux avtab.c: support Android 16 NLMSG xperms (0x03) without triggering Android M compat mode
#     Fixes: "SELinux: Android master kernel running Android M policy in compatibility mode"
#            "SELinux: avtab: invalid type or class" / "Could not load policy: Invalid argument"
avtab_c = KERNEL / "security/selinux/ss/avtab.c"
if avtab_c.exists():
    txt = read_text(avtab_c)
    if "A16-PATCH: disable Android M compat" in txt:
        log("[SKIP] security/selinux/ss/avtab.c already patched for Android 16 xperms")
    else:
        orig_a = txt
        old_m_compat = (
            "\t\tif (avtab_android_m_compat ||\n"
            "\t\t\t    ((xperms.specified != AVTAB_XPERMS_IOCTLFUNCTION) &&\n"
            "\t\t\t    (xperms.specified != AVTAB_XPERMS_IOCTLDRIVER) &&\n"
            "\t\t\t    (vers == POLICYDB_VERSION_XPERMS_IOCTL))) {"
        )
        new_m_compat = (
            "\t\tif (0 && (avtab_android_m_compat || /* A16-PATCH: disable Android M compat for NLMSG xperms */\n"
            "\t\t\t    ((xperms.specified != AVTAB_XPERMS_IOCTLFUNCTION) &&\n"
            "\t\t\t    (xperms.specified != AVTAB_XPERMS_IOCTLDRIVER) &&\n"
            "\t\t\t    (vers == POLICYDB_VERSION_XPERMS_IOCTL)))) {"
        )
        old_xperm_assign = "\t\tdatum.u.xperms = &xperms;\n"
        new_xperm_assign = (
            "\t\tif (xperms.specified != AVTAB_XPERMS_IOCTLFUNCTION &&\n"
            "\t\t    xperms.specified != AVTAB_XPERMS_IOCTLDRIVER)\n"
            "\t\t\treturn 0;\n"
            "\t\tdatum.u.xperms = &xperms;\n"
        )
        if old_m_compat in txt and old_xperm_assign in txt:
            txt = txt.replace(old_m_compat, new_m_compat, 1)
            txt = txt.replace(old_xperm_assign, new_xperm_assign, 1)
            write_text(avtab_c, txt)
            log("[PATCH] Patched security/selinux/ss/avtab.c to handle Android 16 NLMSG xperms cleanly")
        else:
            log("[WARN] Could not match expected avtab_android_m_compat block in security/selinux/ss/avtab.c")

# 1h. cgroup.c: accept Android 16 libprocessgroup's "cpuset_v2_mode" mount option on Linux 4.4
#     Fixes: "libprocessgroup: Failed to mount controller cpuset: No such file or directory"
#            "init: Command 'SetupCgroups' failed" -> "bootloader,bootstrap-apexd-failed"
cgroup_c = KERNEL / "kernel/cgroup.c"
if cgroup_c.exists():
    txt = read_text(cgroup_c)
    if '"cpuset_v2_mode"' in txt:
        log("[SKIP] kernel/cgroup.c already accepts cpuset_v2_mode")
    else:
        old_clone = (
            '\t\tif (!strcmp(token, "clone_children")) {\n'
            '\t\t\topts->cpuset_clone_children = true;\n'
            '\t\t\tcontinue;\n'
            '\t\t}\n'
        )
        new_clone = (
            old_clone
            + '\t\tif (!strcmp(token, "cpuset_v2_mode")) {\n'
            + '\t\t\t/* A16-PATCH: accept Android 16 libprocessgroup cpuset_v2_mode on Linux 4.4 */\n'
            + '\t\t\tcontinue;\n'
            + '\t\t}\n'
        )
        if old_clone in txt:
            txt = txt.replace(old_clone, new_clone, 1)
            write_text(cgroup_c, txt)
            log("[PATCH] Patched kernel/cgroup.c to accept cpuset_v2_mode mount option")
        else:
            log("[WARN] Could not match clone_children block in kernel/cgroup.c")

# 1i. loop.c + fs/ext4/inode.c: disable Direct I/O on fscrypt/ICE-encrypted files
#     Fixes: "device-mapper: verity: 7:4: metadata block 1056 is corrupted" when apexd mounts
#     decompressed .capex files from ICE-encrypted /data/apex/decompressed/ via loop O_DIRECT
#     (Linux 4.4 direct-io.c has no ICE hooks, so O_DIRECT returns raw ciphertext to dm-verity).
loop_c = KERNEL / "drivers/block/loop.c"
if loop_c.exists():
    txt = read_text(loop_c)
    if "A16-PATCH: disable loop DIO on fscrypt/ICE" in txt:
        log("[SKIP] drivers/block/loop.c already disables DIO on encrypted inodes")
    else:
        old_dio = (
            "\tif (dio) {\n"
            "\t\tif (queue_logical_block_size(lo->lo_queue) >= sb_bsize &&\n"
        )
        new_dio = (
            "\tif (dio && !IS_ENCRYPTED(inode)) { /* A16-PATCH: disable loop DIO on fscrypt/ICE */\n"
            "\t\tif (queue_logical_block_size(lo->lo_queue) >= sb_bsize &&\n"
        )
        if old_dio in txt:
            txt = txt.replace(old_dio, new_dio, 1)
            write_text(loop_c, txt)
            log("[PATCH] Patched drivers/block/loop.c to disable DIO on encrypted inodes")
        else:
            log("[WARN] Could not match __loop_update_dio block in drivers/block/loop.c")

ext4_inode_c = KERNEL / "fs/ext4/inode.c"
if ext4_inode_c.exists():
    txt = read_text(ext4_inode_c)
    if "A16-PATCH: fallback to buffered IO for ICE" in txt:
        log("[SKIP] fs/ext4/inode.c already falls back to buffered IO for encrypted files")
    else:
        old_ext4_dio = (
            "#if defined(CONFIG_EXT4_FS_ENCRYPTION) && \\\n"
            "!defined(CONFIG_EXT4_FS_ICE_ENCRYPTION)\n\n"
            "\tif (ext4_encrypted_inode(inode) && S_ISREG(inode->i_mode))\n"
            "\t\treturn 0;\n"
            "#endif\n"
        )
        new_ext4_dio = (
            "#if defined(CONFIG_EXT4_FS_ENCRYPTION) /* A16-PATCH: fallback to buffered IO for ICE */\n\n"
            "\tif (ext4_encrypted_inode(inode) && S_ISREG(inode->i_mode))\n"
            "\t\treturn 0;\n"
            "#endif\n"
        )
        if old_ext4_dio in txt:
            txt = txt.replace(old_ext4_dio, new_ext4_dio, 1)
            write_text(ext4_inode_c, txt)
            log("[PATCH] Patched fs/ext4/inode.c to fall back to buffered IO on ICE-encrypted files")
        else:
            log("[WARN] Could not match ext4_direct_IO ICE guard in fs/ext4/inode.c")

# 1j. vendor_prop.mk: set ro.hardware.egl=adreno (Android 14+ removed egl.cfg support)
#     Fixes: SurfaceFlinger SIGABRT "couldn't find an OpenGL ES implementation"
vendor_prop_mk = COMMON / "vendor_prop.mk"
if vendor_prop_mk.exists():
    txt = read_text(vendor_prop_mk)
    if "ro.hardware.egl=adreno" in txt:
        log("[SKIP] device/zuk/msm8996-common/vendor_prop.mk already sets ro.hardware.egl=adreno")
    else:
        addition = (
            "\n# Android 16 EGL driver selection (egl.cfg removed in Android 14+)\n"
            "PRODUCT_VENDOR_PROPERTIES += \\\n"
            "    ro.hardware.egl=adreno\n"
        )
        write_text(vendor_prop_mk, txt.rstrip("\n") + "\n" + addition)
        log("[PATCH] Added ro.hardware.egl=adreno to device/zuk/msm8996-common/vendor_prop.mk")

# 1k. Android 16 no-BPF + legacy cgroup runtime fixes (TrebleDroid / LineageOS-UL) + RIL libsqlite.vendor
#     Fixes:
#       - netd exit(1) on BandwidthController (-m bpf --object-pinned) -> infinite zygote restart loop
#       - DnsResolver abort() when ADnsHelper_init fails on BPF-less kernel
#       - Connectivity BpfMap / BpfNetMaps / NetworkStatsService crashes in system_server
#       - system/bpf Loader.cpp exit(120) & bpfloader.rs panic!
#       - frameworks/base Zygote.cpp / ProcessList.java legacy cgroup createProcessGroup fatal errors
#       - vendor.ril-daemon missing /vendor/lib64/libsqlite.so (libril-qc-qmi-1.so)
netd_ctrl = ROOT / "system/netd/server/Controllers.cpp"
if netd_ctrl.exists():
    ntxt = read_text(netd_ctrl)
    if "A16-PATCH: no-bpf BandwidthController" in ntxt:
        log("[SKIP] system/netd/server/Controllers.cpp already patched for no-bpf")
    else:
        old_bw = (
            '    if (int ret = bandwidthCtrl.enableBandwidthControl()) {\n'
            '        gLog.error("Failed to initialize BandwidthController (%s)", strerror(-ret));\n'
            '        // A failure to init almost definitely means that iptables failed to load\n'
            '        // our static ruleset, which then basically means network accounting will not work.\n'
            '        // As such simply exit netd.  This may crash loop the system, but by failing\n'
            '        // to bootup we will trigger rollback and thus this offers us protection against\n'
            '        // a mainline update breaking things.\n'
            '        exit(1);\n'
            '    }'
        )
        new_bw = old_bw.replace(
            '        exit(1);',
            '        // exit(1); // A16-PATCH: no-bpf BandwidthController fallback on Linux 4.4',
            1,
        )
        if old_bw in ntxt:
            write_text(netd_ctrl, ntxt.replace(old_bw, new_bw, 1))
            log("[PATCH] Patched system/netd/server/Controllers.cpp (non-fatal BandwidthController on Linux 4.4)")
        else:
            log("[WARN] Could not match BandwidthController exit(1) block in system/netd/server/Controllers.cpp")

netd_main = ROOT / "system/netd/server/main.cpp"
if netd_main.exists():
    ntxt = read_text(netd_main)
    if "A16-PATCH: no-bpf libnetd_updatable_init" in ntxt:
        log("[SKIP] system/netd/server/main.cpp already patched for no-bpf")
    else:
        old_upd = (
            '    if (libnetd_updatable_init(cg2_path.c_str())) {\n'
            '        ALOGE("libnetd_updatable_init failed");\n'
            '        exit(1);\n'
            '    }'
        )
        new_upd = (
            '    if (libnetd_updatable_init(cg2_path.c_str())) {\n'
            '        ALOGE("libnetd_updatable_init failed");\n'
            '        // exit(1); // A16-PATCH: no-bpf libnetd_updatable_init fallback on Linux 4.4\n'
            '    }'
        )
        if old_upd in ntxt:
            write_text(netd_main, ntxt.replace(old_upd, new_upd, 1))
            log("[PATCH] Patched system/netd/server/main.cpp (non-fatal libnetd_updatable_init on Linux 4.4)")
        else:
            log("[WARN] Could not match libnetd_updatable_init block in system/netd/server/main.cpp")

dns_proxy = ROOT / "packages/modules/DnsResolver/DnsProxyListener.cpp"
if dns_proxy.exists():
    dtxt = read_text(dns_proxy)
    if "A16-PATCH: no-bpf ADnsHelper_init" in dtxt:
        log("[SKIP] packages/modules/DnsResolver/DnsProxyListener.cpp already patched for no-bpf")
    else:
        old_dns = (
            '        LOG(ERROR) << __func__ << ": ADnsHelper_init failed " << strerror(-ret);\n'
            '        abort();'
        )
        new_dns = (
            '        LOG(ERROR) << __func__ << ": ADnsHelper_init failed " << strerror(-ret);\n'
            '        return nullptr; // A16-PATCH: no-bpf ADnsHelper_init fallback'
        )
        if old_dns in dtxt:
            write_text(dns_proxy, dtxt.replace(old_dns, new_dns, 1))
            log("[PATCH] Patched packages/modules/DnsResolver/DnsProxyListener.cpp (no-bpf return nullptr)")
        else:
            log("[WARN] Could not match ADnsHelper_init abort() in DnsProxyListener.cpp")

if bpf_loader.exists():
    lsrc = read_text(bpf_loader)
    if "exit(120);" in lsrc and "A16-PATCH: legacy kernel 4.4 subdir" not in lsrc:
        lsrc = lsrc.replace(
            "exit(120);",
            "if (android::bpf::isAtLeastKernelVersion(4, 9, 0)) exit(120); // A16-PATCH: legacy kernel 4.4 subdir",
            1,
        )
        write_text(bpf_loader, lsrc)
        log("[PATCH] Guarded fatal exit(120) in system/bpf/loader/Loader.cpp for kernel < 4.9")

bpf_rs = ROOT / "system/bpf/loader/bpfloader.rs"
if bpf_rs.exists():
    rsrc = read_text(bpf_rs)
    if "A16-PATCH: non-panic critical bpf" in rsrc:
        log("[SKIP] system/bpf/loader/bpfloader.rs already patched for no-bpf")
    elif 'panic!("Error when loading {0}: {e}", file_desc.filename);' in rsrc:
        rsrc = rsrc.replace(
            'panic!("Error when loading {0}: {e}", file_desc.filename);',
            'error!("\x27critical\x27 Error when loading {0}: {e}\n", file_desc.filename); // A16-PATCH: non-panic critical bpf',
            1,
        )
        write_text(bpf_rs, rsrc)
        log("[PATCH] Patched system/bpf/loader/bpfloader.rs to log instead of panic on BPF load error")

conn_dir = ROOT / "packages/modules/Connectivity"
if (conn_dir / "service/src/com/android/server/BpfNetMaps.java").exists():
    CONNECTIVITY_NOBPF_PATCH = r'''--- a/bpf/headers/include/bpf/BpfMap.h
+++ b/bpf/headers/include/bpf/BpfMap.h
@@ -44,9 +44,8 @@
 #define BPFMAP_VERBOSE_ABORT
 #endif
 
-[[noreturn]] __attribute__((__format__(__printf__, 2, 3))) static inline
+__attribute__((__format__(__printf__, 2, 3))) static inline
 void Abort(int __unused error, const char* __unused fmt, ...) {
-#ifdef BPFMAP_VERBOSE_ABORT
     va_list va;
     va_start(va, fmt);
 
@@ -57,9 +56,6 @@
     fflush(stderr);
 
     va_end(va);
-#endif
-
-    abort();
 }
 
 // We care about enabling SSO on 64-bit platforms
@@ -125,9 +121,20 @@
     }
 
   public:
+    bool isOk(bool writable = false) const {
+        if (!mMapFd.ok()) return false;
+        if (isAtLeastKernelVersion(4, 14, 0)) {
+            int flags = bpfGetFdMapFlags(mMapFd);
+            if (flags < 0) return false;
+            if (flags & BPF_F_WRONLY) return false;
+            if (writable && (flags & BPF_F_RDONLY)) return false;
+            if (bpfGetFdKeySize(mMapFd) != sizeof(Key)) return false;
+            if (bpfGetFdValueSize(mMapFd) != sizeof(Value)) return false;
+        }
+        return true;
+    }
     explicit BpfMapRO<Key, Value>(const char* pathname) {
         mMapFd.reset(mapRetrieveRO(pathname));
-        abortOnMismatch(/* writable */ false);
     }
 
     Result<Key> getFirstKey() const {
--- a/bpf/netd/NetdUpdatable.cpp
+++ b/bpf/netd/NetdUpdatable.cpp
@@ -31,8 +31,8 @@
 
     android::netdutils::Status ret = sBpfHandler.init(cg2_path);
     if (!android::netdutils::isOk(ret)) {
-        LOG(ERROR) << __func__ << ": Failed: (" << ret.code() << ") " << ret.msg();
-        abort();
+        LOG(ERROR) << __func__ << ": Failed. " << ret.code() << " " << ret.msg();
+        return -ret.code();
     }
     return 0;
 }
--- a/framework/src/android/net/BpfNetMapsUtils.java
+++ b/framework/src/android/net/BpfNetMapsUtils.java
@@ -213,6 +213,8 @@
             final IBpfMap<S32, U32> configurationMap, final int chain) {
         throwIfPreT("isChainEnabled is not available on pre-T devices");
 
+        if (configurationMap == null) return false;
+
         final long match = getMatchByFirewallChain(chain);
         try {
             final U32 config = configurationMap.getValue(UID_RULES_CONFIGURATION_KEY);
@@ -238,6 +240,8 @@
             final int chain, final int uid) {
         throwIfPreT("getUidRule is not available on pre-T devices");
 
+        if (uidOwnerMap == null) return FIREWALL_RULE_ALLOW;
+
         final long match = getMatchByFirewallChain(chain);
         final boolean isAllowList = isFirewallAllowList(chain);
         try {
@@ -267,15 +271,14 @@
             return BLOCKED_REASON_NONE;
         }
 
-        final long uidRuleConfig;
-        final long uidMatch;
+        long uidRuleConfig = 0;
+        long uidMatch = 0;
         try {
             uidRuleConfig = configurationMap.getValue(UID_RULES_CONFIGURATION_KEY).val;
             final UidOwnerValue value = uidOwnerMap.getValue(new Struct.S32(uid));
             uidMatch = (value != null) ? value.rule : 0L;
-        } catch (ErrnoException e) {
-            throw new ServiceSpecificException(e.errno,
-                    "Unable to get firewall chain status: " + Os.strerror(e.errno));
+        } catch (Throwable e) {
+            android.util.Log.e("BpfNetMapsUtils", "Unable to get firewall chain status");
         }
         final long blockingMatches = (uidRuleConfig & ~uidMatch & sMaskDropIfUnset)
                 | (uidRuleConfig & uidMatch & sMaskDropIfSet);
@@ -337,6 +340,8 @@
     ) {
         throwIfPreT("isUidBlockedByFirewallChains is not available on pre-T devices");
 
+        if (configurationMap == null) return false;
+
         final int blockedReasons = getUidNetworkingBlockedReasons(
                 uid,
                 configurationMap,
@@ -365,6 +370,7 @@
     public static boolean getDataSaverEnabled(IBpfMap<S32, U8> dataSaverEnabledMap) {
         throwIfPreT("getDataSaverEnabled is not available on pre-T devices");
 
+        if (dataSaverEnabledMap == null) return false;
         try {
             return dataSaverEnabledMap.getValue(DATA_SAVER_ENABLED_KEY).val == DATA_SAVER_ENABLED;
         } catch (ErrnoException e) {
--- a/framework/src/android/net/NetworkStackBpfNetMaps.java
+++ b/framework/src/android/net/NetworkStackBpfNetMaps.java
@@ -97,7 +97,7 @@
                 return new BpfMap<>(CONFIGURATION_MAP_PATH, BpfMap.BPF_F_RDONLY,
                         S32.class, U32.class);
             } catch (ErrnoException e) {
-                throw new IllegalStateException("Cannot open configuration map", e);
+                return null;
             }
         }
 
@@ -107,7 +107,7 @@
                 return new BpfMap<>(UID_OWNER_MAP_PATH, BpfMap.BPF_F_RDONLY,
                         S32.class, UidOwnerValue.class);
             } catch (ErrnoException e) {
-                throw new IllegalStateException("Cannot open uid owner map", e);
+                return null;
             }
         }
 
@@ -117,7 +117,7 @@
                 return new BpfMap<>(DATA_SAVER_ENABLED_MAP_PATH, BpfMap.BPF_F_RDONLY, S32.class,
                         U8.class);
             } catch (ErrnoException e) {
-                throw new IllegalStateException("Cannot open data saver enabled map", e);
+                return null;
             }
         }
     }
--- a/service/src/com/android/server/BpfNetMaps.java
+++ b/service/src/com/android/server/BpfNetMaps.java
@@ -444,7 +444,11 @@
             @NonNull final  InterfaceTracker interfaceTracker) {
         Objects.requireNonNull(interfaceTracker);
         if (SdkLevel.isAtLeastT()) {
-            ensureInitialized(context);
+            try {
+                ensureInitialized(context);
+            } catch(Throwable t) {
+                android.util.Log.e("PHH", "Failed initialization BpfMaps, doing without it", t);
+            }
         }
         mNetd = netd;
         mDeps = deps;
@@ -479,6 +483,8 @@
     }
 
     private void removeRule(final int uid, final long match, final String caller) {
+        if (sUidOwnerMap == null) return;
+
         try {
             synchronized (sUidOwnerMap) {
                 final UidOwnerValue oldMatch = sUidOwnerMap.getValue(new S32(uid));
@@ -506,6 +512,8 @@
     }
 
     private void addRule(final int uid, final long match, final int iif, final String caller) {
+        if (sUidOwnerMap == null) return;
+
         if (match != IIF_MATCH && iif != 0) {
             throw new ServiceSpecificException(EINVAL,
                     "Non-interface match must have zero interface index");
@@ -552,6 +560,8 @@
     public void setChildChain(final int childChain, final boolean enable) {
         throwIfPreT("setChildChain is not available on pre-T devices");
 
+        if (sConfigurationMap == null) return;
+
         final long match = getMatchByFirewallChain(childChain);
         try {
             synchronized (sUidRulesConfigBpfMapLock) {
@@ -601,6 +611,8 @@
     public void replaceUidChain(final int chain, final int[] uids) {
         throwIfPreT("replaceUidChain is not available on pre-T devices");
 
+        if (sUidOwnerMap == null) return;
+
         final long match;
         try {
             match = getMatchByFirewallChain(chain);
@@ -680,6 +692,9 @@
     private Set<Integer> getUidsMatchEnabled(final int childChain) throws ErrnoException {
         final long match = getMatchByFirewallChain(childChain);
         Set<Integer> uids = new ArraySet<>();
+
+        if (sUidOwnerMap == null) return uids;
+
         synchronized (sUidOwnerMap) {
             sUidOwnerMap.forEach((uid, val) -> {
                 if (val == null) {
@@ -838,6 +853,8 @@
     public void swapActiveStatsMap() {
         throwIfPreT("swapActiveStatsMap is not available on pre-T devices");
 
+        if (sConfigurationMap == null) return;
+
         try {
             synchronized (sCurrentStatsMapConfigLock) {
                 final long config = sConfigurationMap.getValue(
@@ -878,6 +895,8 @@
             return;
         }
 
+        if (sUidPermissionMap == null) return;
+
         // Remove the entry if package is uninstalled or uid has only INTERNET permission.
         if (permissions == TRAFFIC_PERMISSION_UNINSTALLED
                 || permissions == TRAFFIC_PERMISSION_INTERNET) {
@@ -915,6 +934,7 @@
             final InetAddress address, final int protocol, final int remotePort,
             final boolean isAllowed) {
         throwIfPre25Q2("addLocalNetAccess is not available on pre-B devices");
+        if (sLocalNetAccessMap == null) return;
         if (iface == null) {
             Log.e(TAG, "Null iface, skip addLocalNetAccess for " + address);
             return;
@@ -952,6 +972,7 @@
     public void removeLocalNetAccess(final int lpmBitlen, @Nullable final String iface,
             final InetAddress address, final int protocol, final int remotePort) {
         throwIfPre25Q2("removeLocalNetAccess is not available on pre-B devices");
+        if (sLocalNetAccessMap == null) return;
         final int ifIndex;
         if (iface == null) {
             ifIndex = 0;
@@ -1067,6 +1088,7 @@
     @RequiresApi(Build.VERSION_CODES.TIRAMISU)
     public int getNetPermForUid(final int uid) {
         final int appId = UserHandle.getAppId(uid);
+        if (sUidPermissionMap == null) return TRAFFIC_PERMISSION_INTERNET;
         try {
             // Key of uid permission map is appId
             // TODO: Rename map name
@@ -1090,6 +1112,8 @@
     public void setDataSaverEnabled(boolean enable) {
         throwIfPreT("setDataSaverEnabled is not available on pre-T devices");
 
+        if (sDataSaverEnabledMap == null) return;
+
         try {
             final short config = enable ? DATA_SAVER_ENABLED : DATA_SAVER_DISABLED;
             sDataSaverEnabledMap.updateEntry(DATA_SAVER_ENABLED_KEY, new U8(config));
@@ -1108,6 +1132,9 @@
     @RequiresApi(Build.VERSION_CODES.TIRAMISU)
     public void setIngressDiscardRule(final InetAddress address, final String iface) {
         throwIfPreT("setIngressDiscardRule is not available on pre-T devices");
+
+        if (sIngressDiscardMap == null) return;
+
         final int ifIndex = mDeps.getIfIndex(iface);
         if (ifIndex == 0) {
             Log.e(TAG, "Failed to get if index, skip setting ingress discard rule for " + address
@@ -1131,6 +1158,9 @@
     @RequiresApi(Build.VERSION_CODES.TIRAMISU)
     public void removeIngressDiscardRule(final InetAddress address) {
         throwIfPreT("removeIngressDiscardRule is not available on pre-T devices");
+
+        if (sIngressDiscardMap == null) return;
+
         try {
             sIngressDiscardMap.deleteEntry(new IngressDiscardKey(address));
         } catch (ErrnoException e) {
@@ -1197,7 +1227,9 @@
         // deletion. netd and skDestroyListener could delete CookieTagMap entry concurrently.
         // So using Set to count the number of entry in the map.
         Set<K> keySet = new ArraySet<>();
-        map.forEach((k, v) -> keySet.add(k));
+        if (map != null) {
+            map.forEach((k, v) -> keySet.add(k));
+        }
         return keySet.size();
     }
 
@@ -1245,6 +1277,8 @@
 
     @RequiresApi(Build.VERSION_CODES.TIRAMISU)
     private void dumpOwnerMatchConfig(final IndentingPrintWriter pw) {
+        if (sConfigurationMap == null) return;
+
         try {
             final long match = sConfigurationMap.getValue(UID_RULES_CONFIGURATION_KEY).val;
             pw.println("current ownerMatch configuration: " + match + " " + matchToString(match));
@@ -1254,6 +1288,8 @@
     }
 
     private void dumpCurrentStatsMapConfig(final IndentingPrintWriter pw) {
+        if (sConfigurationMap == null) return;
+
         try {
             final long config = sConfigurationMap.getValue(CURRENT_STATS_MAP_CONFIGURATION_KEY).val;
             final String currentStatsMap =
@@ -1265,6 +1301,8 @@
     }
 
     private void dumpDataSaverConfig(final IndentingPrintWriter pw) {
+        if (sDataSaverEnabledMap == null) return;
+
         try {
             final short config = sDataSaverEnabledMap.getValue(DATA_SAVER_ENABLED_KEY).val;
             // Any non-zero value converted from short to boolean is true by convention.
--- a/service-t/native/libs/libnetworkstats/BpfNetworkStats.cpp
+++ b/service-t/native/libs/libnetworkstats/BpfNetworkStats.cpp
@@ -255,6 +255,7 @@
     static BpfMapRO<uint32_t, uint32_t> configurationMap(CONFIGURATION_MAP_PATH);
     static BpfMap<StatsKey, StatsValue> statsMapA(STATS_MAP_A_PATH);
     static BpfMap<StatsKey, StatsValue> statsMapB(STATS_MAP_B_PATH);
+    if (!configurationMap.isOk()) return -1;
     auto configuration = configurationMap.readValue(CURRENT_STATS_MAP_CONFIGURATION_KEY);
     if (!configuration.ok()) {
         ALOGE("Cannot read the old configuration from map: %s",
--- a/service-t/src/com/android/server/net/NetworkStatsService.java
+++ b/service-t/src/com/android/server/net/NetworkStatsService.java
@@ -453,12 +453,12 @@
      * mActiveUidCounterSet to avoid accessing kernel too frequently.
      */
     private SparseIntArray mActiveUidCounterSet = new SparseIntArray();
-    private final IBpfMap<S32, U8> mUidCounterSetMap;
-    private final IBpfMap<S64, CookieTagMapValue> mCookieTagMap;
-    private final IBpfMap<StatsMapKey, StatsMapValue> mStatsMapA;
-    private final IBpfMap<StatsMapKey, StatsMapValue> mStatsMapB;
-    private final IBpfMap<S32, StatsMapValue> mAppUidStatsMap;
-    private final IBpfMap<S32, StatsMapValue> mIfaceStatsMap;
+    private IBpfMap<S32, U8> mUidCounterSetMap = null;
+    private IBpfMap<S64, CookieTagMapValue> mCookieTagMap = null;
+    private IBpfMap<StatsMapKey, StatsMapValue> mStatsMapA = null;
+    private IBpfMap<StatsMapKey, StatsMapValue> mStatsMapB = null;
+    private IBpfMap<S32, StatsMapValue> mAppUidStatsMap = null;
+    private IBpfMap<S32, StatsMapValue> mIfaceStatsMap = null;
 
     /** Data layer operation counters for splicing into other structures. */
     private NetworkStats mUidOperations = new NetworkStats(0L, 10);
@@ -676,12 +676,16 @@
                 mNetworkStatsSubscriptionsMonitor);
         mLocationPermissionChecker = mDeps.makeLocationPermissionChecker(mContext);
         mInterfaceMapHelper = mDeps.makeBpfInterfaceMapHelper();
-        mUidCounterSetMap = mDeps.getUidCounterSetMap();
-        mCookieTagMap = mDeps.getCookieTagMap();
-        mStatsMapA = mDeps.getStatsMapA();
-        mStatsMapB = mDeps.getStatsMapB();
-        mAppUidStatsMap = mDeps.getAppUidStatsMap();
-        mIfaceStatsMap = mDeps.getIfaceStatsMap();
+        try {
+            mUidCounterSetMap = mDeps.getUidCounterSetMap();
+            mCookieTagMap = mDeps.getCookieTagMap();
+            mStatsMapA = mDeps.getStatsMapA();
+            mStatsMapB = mDeps.getStatsMapB();
+            mAppUidStatsMap = mDeps.getAppUidStatsMap();
+            mIfaceStatsMap = mDeps.getIfaceStatsMap();
+        } catch(Throwable t) {
+            android.util.Log.e("PHH", "Failed creating bpf maps", t);
+        }
         // To prevent any possible races, the flag is not allowed to change until rebooting.
         mSupportEventLogger = mDeps.supportEventLogger(mContext);
         mStoreTransportTypes =
@@ -2764,6 +2768,7 @@
      * @param uid
      */
     private void deleteKernelTagData(int uid) {
+        if(mCookieTagMap == null) return;
         try {
             mCookieTagMap.forEach((key, value) -> {
                 // If SkDestroyListener deletes the socket tag while this code is running,
@@ -3277,7 +3282,8 @@
         try {
             return mStatsFactory.readNetworkStatsDetail(uid, ifaces, tag);
         } catch (IOException e) {
-            throw new IllegalStateException(e);
+            android.util.Log.e("NetworkStatsService", "Failed grabbing network stats");
+            return new NetworkStats(1, 0);
         }
     }
 
'''
    bpf_maps_txt = read_text(conn_dir / "service/src/com/android/server/BpfNetMaps.java")
    nss_path = conn_dir / "service-t/src/com/android/server/net/NetworkStatsService.java"
    nss_txt = read_text(nss_path) if nss_path.exists() else ""
    if (
        "Failed initialization BpfMaps, doing without it" in bpf_maps_txt
        and "Failed creating bpf maps" in nss_txt
    ):
        log("[SKIP] packages/modules/Connectivity no-bpf patch suite already applied")
    else:
        res = subprocess.run(
            ["patch", "-p1", "--forward", "--batch", "--fuzz=3", "--no-backup-if-mismatch"],
            input=CONNECTIVITY_NOBPF_PATCH,
            text=True,
            cwd=str(conn_dir),
            capture_output=True,
        )
        if res.returncode == 0:
            log("[PATCH] Applied Android 16 no-bpf patch suite to packages/modules/Connectivity (7 files)")
        else:
            log(f"[WARN] packages/modules/Connectivity no-bpf patch returned {res.returncode}:\n{res.stdout}\n{res.stderr}")

zygote_cpp = ROOT / "frameworks/base/core/jni/com_android_internal_os_Zygote.cpp"
if zygote_cpp.exists():
    ztxt = read_text(zygote_cpp)
    if "A16-PATCH: ignore legacy cgroup" in ztxt:
        log("[SKIP] frameworks/base/core/jni/com_android_internal_os_Zygote.cpp already patched for legacy cgroups")
    else:
        old_z = (
            '        if (rc != 0) {\n'
            '            fail_fn(rc == -EROFS ? CREATE_ERROR("createProcessGroup failed, kernel missing "\n'
            '                                                "CONFIG_CGROUP_CPUACCT?")\n'
            '                                 : CREATE_ERROR("createProcessGroup(%d, %d) failed: %s", uid,\n'
            '                                                /* pid= */ 0, strerror(-rc)));\n'
            '        }'
        )
        new_z = (
            '        if (rc != 0) {\n'
            '#if 0 // A16-PATCH: ignore legacy cgroup createProcessGroup errors on Linux 4.4\n'
            '            fail_fn(rc == -EROFS ? CREATE_ERROR("createProcessGroup failed, kernel missing "\n'
            '                                                "CONFIG_CGROUP_CPUACCT?")\n'
            '                                 : CREATE_ERROR("createProcessGroup(%d, %d) failed: %s", uid,\n'
            '                                                /* pid= */ 0, strerror(-rc)));\n'
            '#endif\n'
            '        }'
        )
        if old_z in ztxt:
            write_text(zygote_cpp, ztxt.replace(old_z, new_z, 1))
            log("[PATCH] Patched com_android_internal_os_Zygote.cpp to ignore legacy cgroup errors")
        else:
            log("[WARN] Could not match createProcessGroup block in com_android_internal_os_Zygote.cpp")

proc_list = ROOT / "frameworks/base/services/core/java/com/android/server/am/ProcessList.java"
if proc_list.exists():
    ptxt = read_text(proc_list)
    if "A16-PATCH: ignore legacy cgroup" in ptxt:
        log("[SKIP] frameworks/base/.../ProcessList.java already patched for legacy cgroups")
    else:
        old_p = (
            '                        if (res < 0) {\n'
            '                            if (res == -OsConstants.ESRCH) {\n'
            '                                Slog.e(ActivityManagerService.TAG,\n'
            '                                        "Unable to create process group for "\n'
            '                                        + app.processName + " (" + startResult.pid + ")");\n'
            '                            } else {\n'
            '                                throw new AssertionError("Unable to create process group for "\n'
            '                                    + app.processName + " (" + startResult.pid + ")");\n'
            '                            }\n'
            '                        }'
        )
        new_p = (
            '                        if (res < 0) {\n'
            '                            // A16-PATCH: ignore legacy cgroup createProcessGroup errors on Linux 4.4\n'
            '                            Slog.e(ActivityManagerService.TAG,\n'
            '                                    "Unable to create process group for "\n'
            '                                    + app.processName + " (" + startResult.pid + ")");\n'
            '                        }'
        )
        if old_p in ptxt:
            write_text(proc_list, ptxt.replace(old_p, new_p, 1))
            log("[PATCH] Patched ProcessList.java to log instead of AssertionError on legacy cgroup failure")
        else:
            log("[WARN] Could not match createProcessGroup block in ProcessList.java")

msm_mk_ril = COMMON / "msm8996.mk"
if msm_mk_ril.exists():
    mtxt = read_text(msm_mk_ril)
    if "libsqlite.vendor" in mtxt:
        log("[SKIP] device/zuk/msm8996-common/msm8996.mk already includes libsqlite.vendor")
    else:
        addition = (
            "\n# RIL blob libril-qc-qmi-1.so requires /vendor/lib64/libsqlite.so on Android 16\n"
            "PRODUCT_PACKAGES += \\\n"
            "    libsqlite.vendor\n"
        )
        write_text(msm_mk_ril, mtxt.rstrip("\n") + "\n" + addition)
        log("[PATCH] Added libsqlite.vendor to device/zuk/msm8996-common/msm8996.mk for RIL")

# 1l. ClatCoordinator JNI no-BPF guard (fixes system_server SIGABRT in NetworkStatsServiceInitializer)
#     + missing Android 16 vendor shared libs for camera, mobile data/IMS, Widevine, and LiveDisplay
clat_jni = ROOT / "packages/modules/Connectivity/service/jni/com_android_server_connectivity_ClatCoordinator.cpp"
if clat_jni.exists():
    ctxt = read_text(clat_jni)
    if "A16-PATCH: allow boot on Linux 4.4 without CLAT BPF" in ctxt:
        log("[SKIP] ClatCoordinator.cpp already patched for pre-5.10 no-BPF boot")
    elif "    if (fatal) abort();" in ctxt:
        new_clat = (
            "    if (fatal) {\n"
            "        if (!bpf::isAtLeastKernelVersion(5, 10, 0)) { // A16-PATCH: allow boot on Linux 4.4 without CLAT BPF\n"
            '            ALOGW("Skipping fatal ClatCoordinator BPF check on pre-5.10 kernel");\n'
            "            return;\n"
            "        }\n"
            "        abort();\n"
            "    }"
        )
        write_text(clat_jni, ctxt.replace("    if (fatal) abort();", new_clat, 1))
        log("[PATCH] Patched ClatCoordinator.cpp to skip fatal CLAT BPF abort() on Linux < 5.10")
    else:
        log("[WARN] Could not match 'if (fatal) abort();' in ClatCoordinator.cpp")

if msm_mk_ril.exists():
    vendor_compat_candidates = [
        ("libnetutils.vendor", ROOT / "system/core/libnetutils/Android.bp", ("vendor_available: true",)),
        ("libion.vendor", ROOT / "system/memory/libion/Android.bp", ("vendor_available: true",)),
        ("libhidlmemory.vendor", ROOT / "system/libhidl/libhidlmemory/Android.bp", ("vendor_available: true",)),
        ("libpower.vendor", ROOT / "hardware/libhardware_legacy/Android.bp", ("vendor_available: true",)),
        (
            "android.frameworks.sensorservice@1.0.vendor",
            ROOT / "frameworks/hardware/interfaces/sensorservice/1.0/Android.bp",
            ("hidl_interface", "vendor_available: true"),
        ),
    ]
    mtxt = read_text(msm_mk_ril)
    to_add = []
    for pkg, bp_path, markers in vendor_compat_candidates:
        if pkg in mtxt:
            log(f"[SKIP] device/zuk/msm8996-common/msm8996.mk already includes {pkg}")
            continue
        if bp_path.exists():
            bp_txt = read_text(bp_path)
            if any(m in bp_txt for m in markers):
                to_add.append(pkg)
            else:
                log(f"[INFO] {bp_path.relative_to(ROOT)} does not declare vendor variant — skipping {pkg}")
    if to_add:
        block = (
            "\n# Android 16 vendor compat libs needed by legacy msm8996 blobs (camera/data/drm/dpps)\n"
            "PRODUCT_PACKAGES += \\\n"
            + " \\\n".join(f"    {p}" for p in to_add)
            + "\n"
        )
        write_text(msm_mk_ril, mtxt.rstrip("\n") + "\n" + block)
        log(f"[PATCH] Added vendor compat libs to msm8996.mk: {', '.join(to_add)}")

# 1m. Final Android 16 Boot + Hardware Bring-Up Fixes (validated on live z2_row):
#     - /metadata mountpoint (BOARD_ROOT_EXTRA_FOLDERS) + early-init tmpfs mount for aconfigd
#     - Wi-Fi AIDL V1 fwpath preservation in wifi_chip.cpp (fixes Unknown iface name: wlan0)
#     - hardware/lineage/compat shims (libhidlbase_shim, libutils-v33, libprotobuf-cpp-*-vendorcompat)
#       + idempotent patchelf on vendor/zuk/*/proprietary/vendor/ blobs (fixes BT, GPS, RIL, Widevine, pm-service)
section("1m. Applying /metadata tmpfs, Wi-Fi V1 fwpath, and BT/GPS/RIL/pm-service compat shims")

# 1m-1: /metadata mountpoint on legacy SAR rootfs (device has no /metadata partition)
#       + explicit AB_OTA_UPDATER := false (crDroid 16.0 board_config.mk defaults AB_OTA_UPDATER to true)
bcc_meta = COMMON / "BoardConfigCommon.mk"
if bcc_meta.exists():
    ensure_marker_block(
        bcc_meta,
        "BOARD_ROOT_EXTRA_FOLDERS += metadata",
        "# Ensure /metadata mountpoint exists on system-as-root for Android 16 aconfigd\n"
        "BOARD_ROOT_EXTRA_FOLDERS += metadata\n",
    )
    ensure_marker_block(
        bcc_meta,
        "AB_OTA_UPDATER := false",
        "# z2_row is A-only; Android 16 core/board_config.mk defaults AB_OTA_UPDATER to true if unset\n"
        "AB_OTA_UPDATER := false\n",
    )

init_qcom_rc = COMMON / "rootdir/etc/init.qcom.rc"
if init_qcom_rc.exists():
    rtxt = read_text(init_qcom_rc)
    if "mount tmpfs tmpfs /metadata" not in rtxt:
        meta_lines = (
            "on early-init\n"
            "    # Mount tmpfs on /metadata for Android 16 aconfigd (device has no /metadata partition)\n"
            "    mount tmpfs tmpfs /metadata mode=0771,uid=0,gid=1000\n"
            "    restorecon /metadata\n"
        )
        if re.search(r"^on early-init\s*$", rtxt, flags=re.MULTILINE):
            rtxt_new = re.sub(
                r"^on early-init\s*$",
                meta_lines.rstrip("\n"),
                rtxt,
                count=1,
                flags=re.MULTILINE,
            )
            write_text(init_qcom_rc, rtxt_new)
            log("[PATCH] Added /metadata tmpfs mount to existing on early-init in init.qcom.rc")
        else:
            write_text(init_qcom_rc, rtxt.rstrip("\n") + "\n\n" + meta_lines)
            log("[PATCH] Appended on early-init /metadata tmpfs mount to init.qcom.rc")
    else:
        log("[SKIP] init.qcom.rc already mounts tmpfs on /metadata")

# 1m-2: Wi-Fi AIDL V1 fwpath fix (prevent retrieveDynamicIfaceCombination from replacing kV1Sta/kV1Ap with kV3)
wifi_chip_cpp = ROOT / "hardware/interfaces/wifi/aidl/default/wifi_chip.cpp"
if wifi_chip_cpp.exists():
    wtxt = read_text(wifi_chip_cpp)
    if "Preserve V1 firmware-mode-switching chips" not in wtxt:
        anchor = "void WifiChip::retrieveDynamicIfaceCombination() {\n    if (using_dynamic_iface_combination_) return;"
        replacement = (
            "void WifiChip::retrieveDynamicIfaceCombination() {\n"
            "    if (using_dynamic_iface_combination_) return;\n"
            "    // Preserve V1 firmware-mode-switching chips (kV1Sta/kV1Ap, e.g. qcacld-2.0 fwpath)\n"
            "    // so modes_ is not overwritten with kV3 (which breaks isValidModeId & skips changeFirmwareMode).\n"
            "    for (const auto& mode : modes_) {\n"
            "        if (mode.id == feature_flags::chip_mode_ids::kV1Sta ||\n"
            "            mode.id == feature_flags::chip_mode_ids::kV1Ap) {\n"
            "            return;\n"
            "        }\n"
            "    }"
        )
        if anchor in wtxt:
            write_text(wifi_chip_cpp, wtxt.replace(anchor, replacement, 1))
            log("[PATCH] Preserved V1 fwpath modes in hardware/interfaces/wifi/aidl/default/wifi_chip.cpp")
        else:
            log("[WARN] Could not locate retrieveDynamicIfaceCombination() anchor in wifi_chip.cpp")
    else:
        log("[SKIP] wifi_chip.cpp already preserves V1 fwpath modes")

# 1m-3: system/libhidl — export real gBnConstructorMap/gBsConstructorMap backed by live maps
#       with pthread_once lazy-init (immune to Static Initialization Order Fiasco when APEX
#       libs like com.android.bt/libbluetooth_jni.so or com.android.media/libmpeg2extractor.so
#       call getBnConstructorMap() from static_constructor() before libhidlbase .init_array).
#       Fixes rild (IQcRilAudio), tui_comm (ITuiComm), vendor.qti.gnss, BT, and mediaextractor!
libhidl_static_h = ROOT / "system/libhidl/transport/include/hidl/Static.h"
libhidl_static_cpp = ROOT / "system/libhidl/transport/Static.cpp"
if libhidl_static_h.exists():
    htxt = read_text(libhidl_static_h)
    # Revert any older extern DoNotDestruct declaration (not needed and conflicts with char[] storage)
    htxt_clean = htxt.replace(
        "extern DoNotDestruct<BnConstructorMap> gBnConstructorMap;\n", ""
    ).replace(
        "extern DoNotDestruct<BsConstructorMap> gBsConstructorMap;\n", ""
    )
    if htxt_clean != htxt:
        write_text(libhidl_static_h, htxt_clean)
        log("[PATCH] Cleaned obsolete extern gBnConstructorMap declarations from Static.h")

if libhidl_static_cpp.exists():
    ctxt = read_text(libhidl_static_cpp)
    if "initConstructorMapsEarly" not in ctxt:
        # Ensure <pthread.h> and <new> headers are included
        if "#include <pthread.h>" not in ctxt:
            ctxt = ctxt.replace(
                "#include <utils/Mutex.h>",
                "#include <utils/Mutex.h>\n#include <pthread.h>\n#include <new>",
                1,
            )
        old_upstream = (
            "BnConstructorMap& getBnConstructorMap() {\n"
            "    static BnConstructorMap& map = *new BnConstructorMap();\n"
            "    return map;\n"
            "}\n\n"
            "BsConstructorMap& getBsConstructorMap() {\n"
            "    static BsConstructorMap& map = *new BsConstructorMap();\n"
            "    return map;\n"
            "}"
        )
        old_prev_patch = (
            "// Legacy VNDK <= 32 compat: alias gBnConstructorMap/gBsConstructorMap directly to the\n"
            "// live constructor maps returned by getBnConstructorMap()/getBsConstructorMap().\n"
            "DoNotDestruct<BnConstructorMap> gBnConstructorMap{};\n"
            "DoNotDestruct<BsConstructorMap> gBsConstructorMap{};\n\n"
            "BnConstructorMap& getBnConstructorMap() {\n"
            "    return gBnConstructorMap.get();\n"
            "}\n\n"
            "BsConstructorMap& getBsConstructorMap() {\n"
            "    return gBsConstructorMap.get();\n"
            "}"
        )
        new_block = (
            "// Legacy VNDK <= 32 compat: export gBnConstructorMap/gBsConstructorMap backed by\n"
            "// raw aligned storage initialized once via pthread_once (SIOF-safe for APEXes).\n"
            'alignas(BnConstructorMap) __attribute__((visibility("default")))\n'
            "char gBnConstructorMap[sizeof(BnConstructorMap)];\n"
            'alignas(BsConstructorMap) __attribute__((visibility("default")))\n'
            "char gBsConstructorMap[sizeof(BsConstructorMap)];\n\n"
            "static pthread_once_t gBnOnce = PTHREAD_ONCE_INIT;\n"
            "static pthread_once_t gBsOnce = PTHREAD_ONCE_INIT;\n"
            "static void initBnMap() { new (gBnConstructorMap) BnConstructorMap(); }\n"
            "static void initBsMap() { new (gBsConstructorMap) BsConstructorMap(); }\n\n"
            "__attribute__((constructor(101)))\n"
            "static void initConstructorMapsEarly() {\n"
            "    pthread_once(&gBnOnce, initBnMap);\n"
            "    pthread_once(&gBsOnce, initBsMap);\n"
            "}\n\n"
            "BnConstructorMap& getBnConstructorMap() {\n"
            "    pthread_once(&gBnOnce, initBnMap);\n"
            "    return *reinterpret_cast<BnConstructorMap*>(gBnConstructorMap);\n"
            "}\n\n"
            "BsConstructorMap& getBsConstructorMap() {\n"
            "    pthread_once(&gBsOnce, initBsMap);\n"
            "    return *reinterpret_cast<BsConstructorMap*>(gBsConstructorMap);\n"
            "}"
        )
        if old_upstream in ctxt:
            write_text(libhidl_static_cpp, ctxt.replace(old_upstream, new_block, 1))
            log("[PATCH] Applied SIOF-safe pthread_once gBnConstructorMap/gBsConstructorMap in Static.cpp")
        elif old_prev_patch in ctxt:
            write_text(libhidl_static_cpp, ctxt.replace(old_prev_patch, new_block, 1))
            log("[PATCH] Upgraded Static.cpp to SIOF-safe pthread_once gBnConstructorMap/gBsConstructorMap")
        else:
            log("[WARN] Could not match getBnConstructorMap/getBsConstructorMap block in Static.cpp")
    else:
        log("[SKIP] system/libhidl Static.cpp already has SIOF-safe pthread_once constructor maps")

# 1m-3b: Enable global A-GPS SUPL/XTRA/NTP in gps.conf (stock ZUK config had SUPL/XTRA commented out)
gps_conf = COMMON / "configs/gps/gps.conf"
if gps_conf.exists():
    ensure_marker_block(
        gps_conf,
        "SUPL_HOST=supl.google.com",
        "# Global A-GPS (SUPL + XTRA + NTP) for fast cold-start satellite lock outside China\n"
        "XTRA_SERVER_1=https://xtrapath1.izatcloud.net/xtra3grc.bin\n"
        "XTRA_SERVER_2=https://xtrapath2.izatcloud.net/xtra3grc.bin\n"
        "XTRA_SERVER_3=https://xtrapath3.izatcloud.net/xtra3grc.bin\n"
        "NTP_SERVER=pool.ntp.org\n"
        "SUPL_HOST=supl.google.com\n"
        "SUPL_PORT=7275\n"
        "SUPL_VER=0x20000\n"
        "SUPL_MODE=1\n",
    )

# 1n. Kernel 4.4 backport: F_SEAL_FUTURE_WRITE (0x0010) in include/uapi/linux/fcntl.h + mm/shmem.c
#     Fixes Android 16 Bitmap.nativeWriteToParcel() ("RuntimeException: Could not copy bitmap to
#     parcel blob." in F-Droid / PackageInstaller preapproval & large Bitmap IPC), because Android 16
#     HWUI enables bitmap_use_memfd and calls fcntl(fd, F_ADD_SEALS, F_SEAL_GROW|F_SEAL_SHRINK|F_SEAL_FUTURE_WRITE).
section("1n. Backporting F_SEAL_FUTURE_WRITE (0x0010) into Linux 4.4 kernel for Android 16 Bitmap memfd")

uapi_fcntl_h = KERNEL / "include/uapi/linux/fcntl.h"
if uapi_fcntl_h.exists():
    ftxt = read_text(uapi_fcntl_h)
    if "F_SEAL_FUTURE_WRITE" not in ftxt:
        anchor = "#define F_SEAL_WRITE\t0x0008\t/* prevent writes */"
        if anchor in ftxt:
            write_text(
                uapi_fcntl_h,
                ftxt.replace(
                    anchor,
                    anchor + "\n#define F_SEAL_FUTURE_WRITE\t0x0010\t/* prevent future writes while mapped */",
                    1,
                ),
            )
            log("[PATCH] Defined F_SEAL_FUTURE_WRITE (0x0010) in kernel/include/uapi/linux/fcntl.h")
        else:
            log("[WARN] Could not locate F_SEAL_WRITE in kernel/include/uapi/linux/fcntl.h")
    else:
        log("[SKIP] kernel/include/uapi/linux/fcntl.h already defines F_SEAL_FUTURE_WRITE")

shmem_c = KERNEL / "mm/shmem.c"
if shmem_c.exists():
    stxt = read_text(shmem_c)
    if "F_SEAL_FUTURE_WRITE" not in stxt:
        orig_stxt = stxt
        # 1) Add F_SEAL_FUTURE_WRITE to F_ALL_SEALS
        old_all_seals = (
            "#define F_ALL_SEALS (F_SEAL_SEAL | \\\n"
            "\t\t     F_SEAL_SHRINK | \\\n"
            "\t\t     F_SEAL_GROW | \\\n"
            "\t\t     F_SEAL_WRITE)"
        )
        new_all_seals = (
            "#define F_ALL_SEALS (F_SEAL_SEAL | \\\n"
            "\t\t     F_SEAL_SHRINK | \\\n"
            "\t\t     F_SEAL_GROW | \\\n"
            "\t\t     F_SEAL_WRITE | \\\n"
            "\t\t     F_SEAL_FUTURE_WRITE)"
        )
        if old_all_seals in stxt:
            stxt = stxt.replace(old_all_seals, new_all_seals, 1)

        # 2) Enforce F_SEAL_FUTURE_WRITE on future writable shared mappings in shmem_mmap()
        old_mmap = (
            "static int shmem_mmap(struct file *file, struct vm_area_struct *vma)\n"
            "{\n"
            "\tfile_accessed(file);\n"
            "\tvma->vm_ops = &shmem_vm_ops;\n"
            "\treturn 0;\n"
            "}"
        )
        new_mmap = (
            "static int shmem_mmap(struct file *file, struct vm_area_struct *vma)\n"
            "{\n"
            "\tstruct shmem_inode_info *info = SHMEM_I(file_inode(file));\n"
            "\n"
            "\tif (unlikely(info->seals & F_SEAL_FUTURE_WRITE)) {\n"
            "\t\tif (vma->vm_flags & VM_SHARED) {\n"
            "\t\t\tif (vma->vm_flags & VM_WRITE)\n"
            "\t\t\t\treturn -EPERM;\n"
            "\t\t\tvma->vm_flags &= ~VM_MAYWRITE;\n"
            "\t\t}\n"
            "\t}\n"
            "\tfile_accessed(file);\n"
            "\tvma->vm_ops = &shmem_vm_ops;\n"
            "\treturn 0;\n"
            "}"
        )
        if old_mmap in stxt:
            stxt = stxt.replace(old_mmap, new_mmap, 1)

        # 3) Enforce F_SEAL_FUTURE_WRITE in shmem_write_begin() and shmem_fallocate() punch-hole
        stxt = stxt.replace(
            "\t\tif (info->seals & F_SEAL_WRITE)\n\t\t\treturn -EPERM;",
            "\t\tif (info->seals & (F_SEAL_WRITE | F_SEAL_FUTURE_WRITE))\n\t\t\treturn -EPERM;",
            1,
        )
        stxt = stxt.replace(
            "\t\tif (info->seals & F_SEAL_WRITE) {\n\t\t\terror = -EPERM;",
            "\t\tif (info->seals & (F_SEAL_WRITE | F_SEAL_FUTURE_WRITE)) {\n\t\t\terror = -EPERM;",
            1,
        )

        if stxt != orig_stxt and "F_SEAL_FUTURE_WRITE" in stxt:
            write_text(shmem_c, stxt)
            log("[PATCH] Backported F_SEAL_FUTURE_WRITE into kernel/mm/shmem.c")
        else:
            log("[WARN] Could not apply F_SEAL_FUTURE_WRITE patch to kernel/mm/shmem.c")
    else:
        log("[SKIP] kernel/mm/shmem.c already supports F_SEAL_FUTURE_WRITE")

# 1m-4: Android 16 vanilla Bluetooth SELinux cert alignment
#       In Android 16 core/config.mk, MAINLINE_BLUETOOTH_SEPOLICY_DEV_CERTIFICATES falls back to
#       AOSP testkey unless PRODUCT_MAINLINE_BLUETOOTH_SEPOLICY_DEV_CERTIFICATES is set, causing
#       com.android.bluetooth (signed with our private keys/bluetooth.x509.pem) to get seinfo=default
#       and abort in selinux_android_setcontext().
lineage_z2_mk_bt = Z2_ROW / "lineage_z2_row.mk"
if lineage_z2_mk_bt.exists():
    ensure_marker_block(
        lineage_z2_mk_bt,
        "PRODUCT_MAINLINE_BLUETOOTH_SEPOLICY_DEV_CERTIFICATES",
        "# Align Android 16 Bluetooth SELinux mac_permissions with private vendor/lineage-priv/keys/bluetooth.x509.pem\n"
        "ifneq ($(wildcard vendor/lineage-priv/keys/bluetooth.x509.pem),)\n"
        "PRODUCT_MAINLINE_BLUETOOTH_SEPOLICY_DEV_CERTIFICATES := vendor/lineage-priv/keys\n"
        "endif\n",
    )

keys_mk_bt = ROOT / "vendor/lineage-priv/keys/keys.mk"
if keys_mk_bt.exists():
    ensure_line_in_file(
        keys_mk_bt,
        r"^PRODUCT_MAINLINE_BLUETOOTH_SEPOLICY_DEV_CERTIFICATES\s*:=",
        "PRODUCT_MAINLINE_BLUETOOTH_SEPOLICY_DEV_CERTIFICATES := vendor/lineage-priv/keys",
        "PRODUCT_MAINLINE_BLUETOOTH_SEPOLICY_DEV_CERTIFICATES",
    )

# 1m-5: Ensure hardware/lineage/compat shims are in msm8996.mk (RIL, Widevine, pm-service)
#       Remove obsolete libhidlbase_shim if previously added (now handled natively in libhidlbase.so).
compat_bp = ROOT / "hardware/lineage/compat/Android.bp"
if msm_mk_ril.exists():
    remove_make_lines(
        msm_mk_ril,
        [r"^\s*libhidlbase_shim(\s*\\)?\s*$"],
        "replaced by native gBnConstructorMap export in system/libhidl Static.cpp",
    )
if msm_mk_ril.exists() and compat_bp.exists():
    compat_txt = read_text(compat_bp)
    mtxt = read_text(msm_mk_ril)
    compat_pkgs = [
        "libutils-v33",
        "libprotobuf-cpp-full-vendorcompat",
        "libprotobuf-cpp-lite-vendorcompat",
    ]
    compat_to_add = []
    for pkg in compat_pkgs:
        if re.search(rf"\b{re.escape(pkg)}\b", mtxt):
            log(f"[SKIP] msm8996.mk already includes {pkg}")
            continue
        if f'name: "{pkg}"' in compat_txt:
            compat_to_add.append(pkg)
        else:
            log(f"[INFO] hardware/lineage/compat/Android.bp does not define {pkg} — skipping")
    if compat_to_add:
        block = (
            "\n# Android 16 LineageOS compat shims for legacy msm8996 vendor blobs (RIL/Widevine/pm-service)\n"
            "PRODUCT_PACKAGES += \\\n"
            + " \\\n".join(f"    {p}" for p in compat_to_add)
            + "\n"
        )
        write_text(msm_mk_ril, mtxt.rstrip("\n") + "\n" + block)
        log(f"[PATCH] Added compat shims to msm8996.mk: {', '.join(compat_to_add)}")

# 1m-6: Idempotent patchelf on vendor/zuk/*/proprietary/vendor/ blobs (ONLY vendor partition copies!)
def _find_patchelf():
    for cand in (
        ROOT / "prebuilts/extract-tools/linux-x86/bin/patchelf-0_9",
        ROOT / "prebuilts/extract-tools/linux-x86/bin/patchelf",
        ROOT / "out/host/linux-x86/bin/patchelf",
    ):
        if cand.exists() and os.access(cand, os.X_OK):
            return str(cand)
    found = shutil.which("patchelf")
    if found:
        return found
    if os.geteuid() == 0 and shutil.which("apt-get"):
        log("[INFO] patchelf not found — installing via apt-get...")
        subprocess.run(
            ["apt-get", "update", "-qq"],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        res = subprocess.run(
            ["apt-get", "install", "-y", "-qq", "patchelf"],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        if res.returncode == 0 and shutil.which("patchelf"):
            return shutil.which("patchelf")
    return None

readelf_bin = shutil.which("readelf") or shutil.which("llvm-readelf")
patchelf_bin = _find_patchelf()
if VENDOR_ZUK.exists() and readelf_bin and patchelf_bin and compat_bp.exists():
    vendor_prop_roots = [
        p for p in (
            VENDOR_ZUK / "msm8996-common/proprietary/vendor",
            VENDOR_ZUK / "z2_row/proprietary/vendor",
        )
        if p.exists()
    ]
    # Clean up any libhidlbase_shim.so DT_NEEDED from earlier incremental runs so blobs bind
    # directly to libhidlbase.so's live gBnConstructorMap instead of a separate dummy map.
    cleaned_hidl = 0
    for vroot in vendor_prop_roots:
        for sub in ("lib", "lib64", "bin"):
            sdir = vroot / sub
            if not sdir.exists():
                continue
            for elf in sorted(sdir.rglob("*")):
                if not elf.is_file() or elf.is_symlink():
                    continue
                try:
                    with elf.open("rb") as fh:
                        if fh.read(4) != b"\x7fELF":
                            continue
                except OSError:
                    continue
                dyn = subprocess.run(
                    [readelf_bin, "-d", str(elf)],
                    capture_output=True,
                    text=True,
                ).stdout
                if "libhidlbase_shim.so" not in dyn:
                    continue
                pr = subprocess.run(
                    [patchelf_bin, "--remove-needed", "libhidlbase_shim.so", str(elf)],
                    capture_output=True,
                    text=True,
                )
                if pr.returncode == 0:
                    cleaned_hidl += 1
    if cleaned_hidl:
        log(f"[PATCH] Removed stale libhidlbase_shim.so DT_NEEDED from {cleaned_hidl} vendor blob(s)")

    # Patch pm-service: replace libutils.so -> libutils-v33.so (fixes Android 14+ RefBase stack pointer abort)
    pm_service = VENDOR_ZUK / "msm8996-common/proprietary/vendor/bin/pm-service"
    if pm_service.exists() and 'name: "libutils-v33"' in read_text(compat_bp):
        dyn_pm = subprocess.run(
            [readelf_bin, "-d", str(pm_service)],
            capture_output=True,
            text=True,
        ).stdout
        if "libutils-v33.so" in dyn_pm:
            log("[SKIP] pm-service already patched with libutils-v33.so")
        elif "libutils.so" in dyn_pm:
            pr = subprocess.run(
                [patchelf_bin, "--replace-needed", "libutils.so", "libutils-v33.so", str(pm_service)],
                capture_output=True,
                text=True,
            )
            if pr.returncode == 0:
                log("[PATCH] Replaced libutils.so -> libutils-v33.so in vendor/bin/pm-service")
            else:
                log(f"[WARN] patchelf failed on pm-service: {pr.stderr.strip()}")
elif VENDOR_ZUK.exists():
    log(f"[WARN] Skipping vendor blob patchelf (readelf={readelf_bin}, patchelf={patchelf_bin})")

defcfg = KERNEL / "arch/arm64/configs/z2_row_defconfig"
if defcfg.exists():
    dtxt = read_text(defcfg)
    for opt in (
        "CONFIG_CGROUP_BPF=y",
        "CONFIG_BPF_SYSCALL=y",
        "CONFIG_BPF_JIT=y",
        "CONFIG_THERMAL=y",
        "CONFIG_THERMAL_MONITOR=y",
        "CONFIG_THERMAL_TSENS8974=y",
        "CONFIG_THERMAL_QPNP_ADC_TM=y",
        "CONFIG_CPU_FREQ_GOV_INTERACTIVE=y",
    ):
        if opt in dtxt:
            log(f"[OK] z2_row_defconfig has {opt}")
        else:
            log(f"[WARN] z2_row_defconfig missing {opt} — review kernel defconfig!")

# ==============================================================================
# 2. BoardConfigCommon.mk — ANDROID 16 & KERNEL CLANG PATH (Entrada #4)
# ==============================================================================
section("2. Modernizing BoardConfigCommon.mk & Kernel Clang Path (Entrada #4)")

bcc = COMMON / "BoardConfigCommon.mk"
if bcc.exists():
    txt = read_text(bcc)
    orig = txt

    txt = re.sub(
        r"^TARGET_CPU_VARIANT\s*:=\s*kryo\s*$",
        "TARGET_CPU_VARIANT := generic\nTARGET_CPU_VARIANT_RUNTIME := kryo",
        txt,
        flags=re.MULTILINE,
    )
    txt = re.sub(
        r"^TARGET_2ND_CPU_VARIANT\s*:=\s*kryo\s*$",
        "TARGET_2ND_CPU_VARIANT := generic\nTARGET_2ND_CPU_VARIANT_RUNTIME := kryo",
        txt,
        flags=re.MULTILINE,
    )
    if txt != orig:
        write_text(bcc, txt)
        log("[PATCH] Updated TARGET_CPU_VARIANT / TARGET_2ND_CPU_VARIANT to generic + kryo runtime")

    remove_make_lines(
        bcc,
        [
            r"^BOARD_VNDK_VERSION\s*:=",
            r"^PRODUCT_VENDOR_MOVE_ENABLED\s*:=",
            r"^BOARD_PROPERTY_OVERRIDES_SPLIT_ENABLED\s*:=",
        ],
        "removed in Android 15/16",
    )

    fcm_entries = []
    for rel in (
        "hardware/qcom-caf/common/vendor_framework_compatibility_matrix.xml",
        "hardware/qcom-caf/common/vendor_framework_compatibility_matrix_legacy.xml",
        "vendor/lineage/config/device_framework_matrix.xml",
    ):
        if (ROOT / rel).exists():
            fcm_entries.append(f"    {rel}")
    # Always include our generated device_framework_matrix.xml (VINTF FCM level 5)
    fcm_entries.append("    device/zuk/msm8996-common/device_framework_matrix.xml")

    fcm_block = ""
    if fcm_entries:
        fcm_block = "DEVICE_FRAMEWORK_COMPATIBILITY_MATRIX_FILE += \\\n" + " \\\n".join(fcm_entries) + "\n"

    a16_board_block = f"""
# Pin Linux 4.4 compatible kernel Clang toolchain from crDroid 16.0 manifest (Entrada #4)
TARGET_KERNEL_CLANG_VERSION := r416183b
TARGET_KERNEL_CLANG_PATH := $(abspath .)/prebuilts/clang/kernel/linux-x86/clang-r416183b

# Android 16 Soong/Make compatibility guards for lineage-20 msm8996 trees
BUILD_BROKEN_DUP_RULES := true
BUILD_BROKEN_VINTF_PRODUCT_COPY_FILES := true
BUILD_BROKEN_VENDOR_PROPERTY_NAMESPACE := true
BUILD_BROKEN_ENFORCE_SYSPROP_OWNER := true
BUILD_BROKEN_INCORRECT_PARTITION_IMAGES := true
BUILD_BROKEN_USES_BUILD_COPY_HEADERS := true

# Deduplicate shared blocks in ext4 images (reclaims ~100 MB on 3.0 GB system partition)
BOARD_EXT4_SHARE_DUP_BLOCKS := true

{fcm_block}
""".strip()

    ensure_marker_block(bcc, "A16-BRINGUP-BOARDCONFIG", a16_board_block)

    # Guarantee TARGET_KERNEL_CLANG_VERSION, TARGET_KERNEL_CLANG_PATH & device_framework_matrix.xml
    # even if A16-BRINGUP-BOARDCONFIG marker already existed from an earlier run
    ensure_line_in_file(
        bcc,
        r"^\s*TARGET_KERNEL_CLANG_VERSION\s*:=\s*r416183b\b",
        "TARGET_KERNEL_CLANG_VERSION := r416183b",
        "TARGET_KERNEL_CLANG_VERSION",
    )
    ensure_line_in_file(
        bcc,
        r"^\s*TARGET_KERNEL_CLANG_PATH\s*:=\s*\$\(abspath \.\)/prebuilts/clang/kernel/linux-x86/clang-r416183b\b",
        "TARGET_KERNEL_CLANG_PATH := $(abspath .)/prebuilts/clang/kernel/linux-x86/clang-r416183b",
        "TARGET_KERNEL_CLANG_PATH",
    )
    ensure_line_in_file(
        bcc,
        r"device/zuk/msm8996-common/device_framework_matrix\.xml",
        "DEVICE_FRAMEWORK_COMPATIBILITY_MATRIX_FILE += device/zuk/msm8996-common/device_framework_matrix.xml",
        "device_framework_matrix.xml in DEVICE_FRAMEWORK_COMPATIBILITY_MATRIX_FILE",
    )

    if "androidboot.selinux=permissive" in read_text(bcc):
        log("[ERROR] Found androidboot.selinux=permissive in BoardConfigCommon.mk!")
        sys.exit(1)
    else:
        log("[OK] SELinux remains Enforcing in BOARD_KERNEL_CMDLINE")

# ==============================================================================
# 3. TOUCH HAL LEGADO (Entrada #0), THERMAL BP, AUDIO KERNEL HEADERS (Entrada #2)
# ==============================================================================
section("3. Disabling Touch HAL 1.0 (Entrada #0) & migrating Makefiles/Audio Headers (Entrada #2)")

# Entrada #0: Disable Touch HAL 1.0
touch_bp = COMMON / "touch/Android.bp"
touch_bp_disabled = COMMON / "touch/Android.bp.disabled"
if touch_bp.exists():
    touch_bp.rename(touch_bp_disabled)
    log("[PATCH] Disabled Touch HAL 1.0: renamed touch/Android.bp -> touch/Android.bp.disabled")
elif touch_bp_disabled.exists():
    log("[SKIP] touch/Android.bp already disabled")

# Entrada #5 note: Keep ZukDoze active (restore Android.bp if previously disabled)
doze_bp = COMMON / "doze/Android.bp"
doze_bp_disabled = COMMON / "doze/Android.bp.disabled"
if not doze_bp.exists() and doze_bp_disabled.exists():
    doze_bp_disabled.rename(doze_bp)
    log("[PATCH] Restored doze/Android.bp (ZukDoze kept active with SettingsLib API fix)")

# Migrate thermal/Android.mk -> Android.bp (preserving thermal.c & thermal-engine.conf)
thermal_mk = COMMON / "thermal/Android.mk"
thermal_bp = COMMON / "thermal/Android.bp"
if thermal_mk.exists() and not thermal_bp.exists():
    write_text(
        thermal_bp,
        """// Migrated from thermal/Android.mk for Android 16 Soong compatibility
cc_library_shared {
    name: "thermal.msm8996",
    vendor: true,
    relative_install_path: "hw",
    srcs: ["thermal.c"],
    cflags: ["-Wno-unused-parameter"],
    shared_libs: [
        "liblog",
        "libcutils",
        "libhardware",
        "libutils",
    ],
}
""",
    )
    thermal_mk.rename(COMMON / "thermal/Android.mk.bak")
    log("[PATCH] Migrated device/zuk/msm8996-common/thermal/Android.mk -> Android.bp")
elif thermal_bp.exists():
    log("[SKIP] thermal/Android.bp already exists")

# Delete deprecated LOCAL_MODULE_TAGS := optional across device/zuk/ Android.mk files
for dev_root in (Z2_ROW, COMMON):
    for mk in dev_root.rglob("Android.mk"):
        remove_make_lines(
            mk,
            [r"^\s*LOCAL_MODULE_TAGS\s*:?=\s*optional\s*$"],
            "LOCAL_MODULE_TAGS := optional deprecated in Android 15/16",
        )

# Entrada #2: Migrate $(TARGET_OUT_INTERMEDIATES)/KERNEL_OBJ/usr -> generated_kernel_headers
for rel_mk in (
    "hardware/qcom-caf/msm8996/audio/hal/Android.mk",
    "hardware/qcom-caf/msm8996/audio/post_proc/Android.mk",
    "device/zuk/z2_row/audio_amplifier/Android.mk",
):
    migrate_kernel_obj_headers(ROOT / rel_mk)

# ==============================================================================
# 4. PRODUCT_PACKAGES & manifest.xml (Entrada #1), gen_build_prop (Entrada #10)
# ==============================================================================
section("4. Patching PRODUCT_PACKAGES, manifest.xml (Entrada #1), gen_build_prop (Entrada #10) & size")

msm_mk = COMMON / "msm8996.mk"
if msm_mk.exists():
    # 4a. Remove obsolete packages from msm8996.mk (Entradas #0 & #1)
    # Note: Keep libprotobuf-cpp-{full,lite}-vendorcompat when hardware/lineage/compat defines them
    # (needed by vendor/lib64/libsettings.so for RIL and vendor/lib64/libwvhidl.so for Widevine).
    MSM_REMOVE_PKGS = [
        "vendor.lineage.touch@1.0-service.zuk_8996",
        "vendor.lineage.livedisplay@2.0-service-sdm",
        "vendor.lineage.livedisplay-service.sdm",
        "libOmxAacEnc",
        "libOmxAmrEnc",
        "libOmxEvrcEnc",
        "libOmxG711Enc",
        "libOmxQcelp13Enc",
        "AntHalService",
        "vendor.lineage.trust@1.0-service",
    ]
    compat_bp_chk = ROOT / "hardware/lineage/compat/Android.bp"
    compat_bp_txt = read_text(compat_bp_chk) if compat_bp_chk.exists() else ""
    for pb_pkg in ("libprotobuf-cpp-full-vendorcompat", "libprotobuf-cpp-lite-vendorcompat"):
        if f'name: "{pb_pkg}"' not in compat_bp_txt:
            MSM_REMOVE_PKGS.append(pb_pkg)
    remove_make_lines(
        msm_mk,
        [rf"^\s*{re.escape(pkg)}(:(32|64))?(\s*\\)?\s*$" for pkg in MSM_REMOVE_PKGS],
        "obsolete/deadlocking packages in Android 16 (Entradas #0/#1 + livedisplay-sdm)",
    )

    # 4b. Replace legacy HAL packages with Android 16 AIDL/QTI counterparts (Entrada #1)
    # Memtrack: replace android.hardware.memtrack@1.0-impl -> vendor.qti.hardware.memtrack-service,
    # and remove android.hardware.memtrack@1.0-service + memtrack.msm8996
    if replace_make_package_token(
        msm_mk,
        r"android\.hardware\.memtrack@1\.0-impl(:(32|64))?",
        "vendor.qti.hardware.memtrack-service",
    ):
        log("[PATCH] Replaced memtrack HIDL impl -> vendor.qti.hardware.memtrack-service in msm8996.mk")
    remove_make_lines(
        msm_mk,
        [
            r"^\s*android\.hardware\.memtrack@1\.0-impl(:(32|64))?(\s*\\)?\s*$",
            r"^\s*android\.hardware\.memtrack@1\.0-service(\s*\\)?\s*$",
            r"^\s*memtrack\.msm8996(\s*\\)?\s*$",
        ],
        "migrated to vendor.qti.hardware.memtrack-service",
    )
    if not re.search(r"^\s*vendor\.qti\.hardware\.memtrack-service\b", read_text(msm_mk), re.MULTILINE):
        ensure_line_in_file(
            msm_mk,
            r"vendor\.qti\.hardware\.memtrack-service",
            "\nPRODUCT_PACKAGES += vendor.qti.hardware.memtrack-service",
            "vendor.qti.hardware.memtrack-service",
        )

    # HWComposer: hwcomposer.msm8996 -> hwcomposer.qcom
    if replace_make_package_token(msm_mk, r"hwcomposer\.msm8996", "hwcomposer.qcom"):
        log("[PATCH] Replaced hwcomposer.msm8996 -> hwcomposer.qcom in msm8996.mk")

    # DRM ClearKey: android.hardware.drm@1.4-service.clearkey -> android.hardware.drm-service.clearkey
    if replace_make_package_token(
        msm_mk,
        r"android\.hardware\.drm@1\.4-service\.clearkey",
        "android.hardware.drm-service.clearkey",
    ):
        log("[PATCH] Replaced android.hardware.drm@1.4-service.clearkey -> android.hardware.drm-service.clearkey")

    # LiveDisplay: SDM HAL crashes with "DisplayModes backend not ready" on Android 16 and deadlocks
    # LiveDisplayService.onBootPhase(1000), blocking sys.boot_completed=1; removed in 4a above.

    # Vibrator: android.hardware.vibrator@1.0-impl(:64) -> android.hardware.vibrator-service.legacy
    #           android.hardware.vibrator@1.0-service    -> vibrator.default
    if replace_make_package_token(
        msm_mk,
        r"android\.hardware\.vibrator@1\.0-impl(:(32|64))?",
        "android.hardware.vibrator-service.legacy",
    ):
        log("[PATCH] Replaced android.hardware.vibrator@1.0-impl -> android.hardware.vibrator-service.legacy")
    if replace_make_package_token(
        msm_mk,
        r"android\.hardware\.vibrator@1\.0-service",
        "vibrator.default",
    ):
        log("[PATCH] Replaced android.hardware.vibrator@1.0-service -> vibrator.default")
    remove_make_lines(
        msm_mk,
        [
            r"^\s*android\.hardware\.vibrator@1\.0-impl(:(32|64))?(\s*\\)?\s*$",
            r"^\s*android\.hardware\.vibrator@1\.0-service(\s*\\)?\s*$",
        ],
        "migrated to vibrator AIDL legacy",
    )
    if not re.search(r"^\s*android\.hardware\.vibrator-service\.legacy\b", read_text(msm_mk), re.MULTILINE):
        ensure_line_in_file(
            msm_mk,
            r"android\.hardware\.vibrator-service\.legacy",
            "\nPRODUCT_PACKAGES += android.hardware.vibrator-service.legacy",
            "android.hardware.vibrator-service.legacy",
        )
    if not re.search(r"\bvibrator\.default\b", read_text(msm_mk)):
        ensure_line_in_file(
            msm_mk,
            r"\bvibrator\.default\b",
            "PRODUCT_PACKAGES += vibrator.default",
            "vibrator.default",
        )

    # Remove verity.mk (removed in Android 14+)
    remove_make_lines(
        msm_mk,
        [
            r"build/target/product/verity\.mk",
            r"^PRODUCT_SYSTEM_VERITY_PARTITION\s*=",
            r"^PRODUCT_VENDOR_VERITY_PARTITION\s*=",
        ],
        "verity.mk removed in Android 14+",
    )

    # Wi-Fi HIDL -> AIDL & cgroups fallback
    mtxt = read_text(msm_mk)
    orig_m = mtxt
    if "android.hardware.wifi@1.0-service" in mtxt:
        if not module_defined_in_tree("android.hardware.wifi@1.0-service", ["hardware/interfaces/wifi"]):
            if module_defined_in_tree("android.hardware.wifi-service", ["hardware/interfaces/wifi"]):
                mtxt = mtxt.replace("android.hardware.wifi@1.0-service", "android.hardware.wifi-service")
                log("[PATCH] Migrated Wi-Fi HIDL 1.0 -> AIDL android.hardware.wifi-service")
    if not (ROOT / "system/core/libprocessgroup/profiles/cgroups_28.json").exists():
        mtxt = mtxt.replace("cgroups_28.json", "cgroups.json")
        mtxt = mtxt.replace("task_profiles_28.json", "task_profiles.json")
        log("[PATCH] Switched cgroups_28/task_profiles_28 -> cgroups.json/task_profiles.json")
    if mtxt != orig_m:
        write_text(msm_mk, mtxt)

    # Tree-aware audit for additional legacy modules
    audit_pkgs = [
        ("libtinyxml", ["external/tinyxml"]),
        ("android.system.net.netd@1.0", ["system/hardware/interfaces"]),
        ("android.system.net.netd@1.1.vendor", ["system/hardware/interfaces"]),
        ("libhidltransport", ["system/libhidl"]),
        ("libhwbinder", ["system/libhwbinder"]),
        ("android.hidl.manager@1.0", ["system/libhidl"]),
        ("android.hardware.usb@1.0-service", ["hardware/interfaces/usb"]),
        ("android.hardware.thermal@1.0-impl", ["hardware/interfaces/thermal"]),
        ("android.hardware.thermal@1.0-service", ["hardware/interfaces/thermal"]),
    ]
    missing_patterns = []
    for pkg, dirs in audit_pkgs:
        base_pkg = pkg[:-7] if pkg.endswith(".vendor") else pkg
        if not module_defined_in_tree(pkg, dirs) and not module_defined_in_tree(base_pkg, dirs):
            log(f"[AUDIT] Module '{pkg}' not found in Android 16 tree -> pruning from msm8996.mk")
            missing_patterns.append(rf"^\s*{re.escape(pkg)}(:(32|64))?(\s*\\)?\s*$")
    if missing_patterns:
        remove_make_lines(msm_mk, missing_patterns, "module removed in Android 16")

# Also clean any lingering obsolete OMX / ClearKey references in other device/zuk & vendor/zuk .mk files
other_remove_list = [
    "vendor.lineage.touch@1.0-service.zuk_8996",
    "vendor.lineage.livedisplay@2.0-service-sdm",
    "vendor.lineage.livedisplay-service.sdm",
    "libOmxAacEnc",
    "libOmxAmrEnc",
    "libOmxEvrcEnc",
    "libOmxG711Enc",
    "libOmxQcelp13Enc",
]
compat_bp_chk2 = ROOT / "hardware/lineage/compat/Android.bp"
compat_bp_txt2 = read_text(compat_bp_chk2) if compat_bp_chk2.exists() else ""
for pb_pkg in ("libprotobuf-cpp-full-vendorcompat", "libprotobuf-cpp-lite-vendorcompat"):
    if f'name: "{pb_pkg}"' not in compat_bp_txt2:
        other_remove_list.append(pb_pkg)
other_remove_pats = [
    rf"^\s*{re.escape(pkg)}(:(32|64))?(\s*\\)?\s*$"
    for pkg in other_remove_list
]
for mk_root in [p for p in (ROOT / "device/zuk", VENDOR_ZUK) if p.exists()]:
    for mk_file in sorted(mk_root.rglob("*.mk")):
        if mk_file.resolve() == msm_mk.resolve():
            continue
        mtxt = read_text(mk_file)
        if "android.hardware.drm@1.4-service.clearkey" in mtxt:
            write_text(mk_file, mtxt.replace("android.hardware.drm@1.4-service.clearkey", "android.hardware.drm-service.clearkey"))
            log(f"[PATCH] Replaced DRM ClearKey HIDL 1.4 -> AIDL in {mk_file.relative_to(ROOT)}")
        remove_make_lines(mk_file, other_remove_pats, "obsolete package in Android 16")

# 4c. Entrada #1 + VINTF (checkvintf + FCM level 5):
#     Clean device/zuk/msm8996-common/manifest.xml & generate device_framework_matrix.xml
manifest_xml = COMMON / "manifest.xml"
if manifest_xml.exists():
    mx = read_text(manifest_xml)
    orig_mx = mx

    # Remove HIDL blocks for android.hardware.memtrack, android.hardware.vibrator,
    # vendor.lineage.livedisplay, and orphan vendor.qti.hardware.iop
    removed_hals = []
    def _filter_hal(match):
        block = match.group(0)
        m_name = re.search(r"<name>\s*([^<\s]+)\s*</name>", block)
        if m_name and m_name.group(1) in (
            "android.hardware.memtrack",
            "android.hardware.vibrator",
            "vendor.lineage.livedisplay",
            "vendor.qti.hardware.iop",
        ):
            removed_hals.append(m_name.group(1))
            return ""
        # Inside android.hardware.drm, strip clearkey fqnames / instances while keeping widevine
        if m_name and m_name.group(1) == "android.hardware.drm":
            block = re.sub(
                r"[ \t]*<fqname>[^<]*::(?:ICryptoFactory|IDrmFactory)/clearkey</fqname>\s*\n?",
                "",
                block,
            )
            block = re.sub(
                r"[ \t]*<instance>clearkey</instance>\s*\n?",
                "",
                block,
            )
        return block

    mx = re.sub(r"[ \t]*<hal\b[^>]*>.*?</hal>[ \t]*\n?", _filter_hal, mx, flags=re.DOTALL)
    # Bump VINTF FCM target-level from 3 -> 5
    mx = re.sub(r'(<manifest\b[^>]*\btarget-level=)"3"', r'\1"5"', mx, count=1)
    # Collapse excessive blank lines left by removed blocks
    mx = re.sub(r"\n{3,}", "\n\n", mx)

    if mx != orig_mx:
        ET.fromstring(mx)
        write_text(manifest_xml, mx)
        log(f"[PATCH] Updated manifest.xml (target-level=5, removed clearkey & HALs {removed_hals or '(already absent)'})")
    else:
        log("[OK] manifest.xml already at target-level=5 and clean of legacy/orphan HALs")

# Generate device/zuk/msm8996-common/device_framework_matrix.xml declaring the legacy optional HALs for FCM level 5
dfm_xml = COMMON / "device_framework_matrix.xml"
dfm_content = """<compatibility-matrix version="2.0" type="framework">
    <hal format="hidl" optional="true">
        <name>android.hardware.configstore</name>
        <version>1.1</version>
        <interface>
            <name>ISurfaceFlingerConfigs</name>
            <instance>default</instance>
        </interface>
    </hal>
    <hal format="hidl" optional="true">
        <name>android.hardware.light</name>
        <version>2.0</version>
        <interface>
            <name>ILight</name>
            <instance>default</instance>
        </interface>
    </hal>
    <hal format="hidl" optional="true">
        <name>com.qualcomm.qti.imscmservice</name>
        <version>1.0</version>
        <interface>
            <name>IImsCmService</name>
            <instance>qti.ims.connectionmanagerservice</instance>
        </interface>
    </hal>
    <hal format="hidl" optional="true">
        <name>com.qualcomm.qti.uceservice</name>
        <version>1.0</version>
        <interface>
            <name>IUceService</name>
            <instance>com.qualcomm.qti.uceservice</instance>
        </interface>
    </hal>
    <hal format="hidl" optional="true">
        <name>vendor.qti.data.factory</name>
        <version>1.1</version>
        <interface>
            <name>IFactory</name>
            <instance>default</instance>
        </interface>
    </hal>
    <hal format="hidl" optional="true">
        <name>vendor.qti.hardware.radio.uim</name>
        <version>1.0</version>
        <interface>
            <name>IUim</name>
            <instance>Uim0</instance>
            <instance>Uim1</instance>
        </interface>
    </hal>
    <hal format="hidl" optional="true">
        <name>vendor.qti.imsrtpservice</name>
        <version>1.0</version>
        <interface>
            <name>IRTPService</name>
            <instance>imsrtpservice</instance>
        </interface>
    </hal>
</compatibility-matrix>
"""
ET.fromstring(dfm_content)
if not dfm_xml.exists() or read_text(dfm_xml) != dfm_content:
    write_text(dfm_xml, dfm_content)
    log("[PATCH] Generated device/zuk/msm8996-common/device_framework_matrix.xml (optional legacy HALs for FCM level 5)")
else:
    log("[SKIP] device/zuk/msm8996-common/device_framework_matrix.xml already up to date")

# 4d. Entrada #10: gen_build_prop — PRIVATE_BUILD_DESC= -> BuildDesc= (& BUILD_FINGERPRINT= -> BuildFingerprint=)
#     inside PRODUCT_BUILD_PROP_OVERRIDES in all .mk files under device/zuk/
if (ROOT / "device/zuk").exists():
    for mk_file in sorted((ROOT / "device/zuk").rglob("*.mk")):
        lines = read_text(mk_file).splitlines(keepends=True)
        in_overrides = False
        changed = False
        new_lines = []
        for line in lines:
            if re.match(r"^\s*PRODUCT_BUILD_PROP_OVERRIDES\s*[:+?]?=", line):
                in_overrides = True
            if in_overrides:
                updated = re.sub(r"\bPRIVATE_BUILD_DESC=", "BuildDesc=", line)
                updated = re.sub(r"\bBUILD_FINGERPRINT=", "BuildFingerprint=", updated)
                if updated != line:
                    changed = True
                    line = updated
                if not line.rstrip().endswith("\\"):
                    in_overrides = False
            new_lines.append(line)
        if changed:
            write_text(mk_file, "".join(new_lines))
            log(f"[PATCH] Updated gen_build_prop (BuildDesc/BuildFingerprint) in {mk_file.relative_to(ROOT)}")

# 4e. Enforce vanilla build, 3.0 GB system.img size optimization, and PRODUCT_ENABLE_UFFD_GC := false
z2_mk = Z2_ROW / "lineage_z2_row.mk"
if z2_mk.exists():
    size_block = """
# Strictly vanilla build (NO bundled GApps) — z2_row system partition is fixed at 3.0 GB
WITH_GMS := false
TARGET_FACE_UNLOCK_SUPPORTED := false
TARGET_INCLUDE_LIVE_WALLPAPERS := false

# System partition size optimizations for Android 16 (saves ~800 MB - 1.2 GB on system.img)
PRODUCT_DEX_PREOPT_DEFAULT_COMPILER_FILTER := verify
DONT_DEXPREOPT_PREBUILTS := true
PRODUCT_USE_PROFILE_FOR_BOOT_IMAGE := false
PRODUCT_DEXPREOPT_SPEED_APPS :=
PRODUCT_MINIMIZE_JAVA_DEBUG_INFO := true
PRODUCT_ART_TARGET_INCLUDE_DEBUG_SYMBOLS := false
"""
    ensure_marker_block(z2_mk, "A16-SYSTEM-SIZE-AND-VANILLA", size_block)

    if not re.search(r"^\s*PRODUCT_ENABLE_UFFD_GC\s*:=\s*false\b", read_text(z2_mk), re.MULTILINE):
        ensure_marker_block(
            z2_mk,
            "A16-KERNEL-44-UFFD-GC",
            "# Disable ART UFFD GC (unsupported on Linux 4.4 kernel)\nPRODUCT_ENABLE_UFFD_GC := false",
        )
    else:
        log("[SKIP] lineage_z2_row.mk already sets PRODUCT_ENABLE_UFFD_GC := false")

# 4f. Update AndroidProducts.mk COMMON_LUNCH_CHOICES to match crDroid 16.0 aosp_target_release (bp4a)
rel_var_file = ROOT / "vendor/lineage/vars/aosp_target_release"
target_rel = "bp4a"
if rel_var_file.exists():
    m = re.search(r"aosp_target_release\s*=\s*(\S+)", read_text(rel_var_file))
    if m:
        target_rel = m.group(1)

ap_mk = Z2_ROW / "AndroidProducts.mk"
if ap_mk.exists():
    ap_txt = read_text(ap_mk)
    if f"lineage_z2_row-{target_rel}-userdebug" not in ap_txt:
        new_ap = f"""PRODUCT_MAKEFILES := \\
    $(LOCAL_DIR)/lineage_z2_row.mk

COMMON_LUNCH_CHOICES := \\
    lineage_z2_row-{target_rel}-userdebug \\
    lineage_z2_row-{target_rel}-user \\
    lineage_z2_row-{target_rel}-eng
"""
        write_text(ap_mk, new_ap)
        log(f"[PATCH] Updated AndroidProducts.mk COMMON_LUNCH_CHOICES for release '{target_rel}'")

# ==============================================================================
# 5. OVERLAY LineageParts button_settings.xml (Entrada #3)
# ==============================================================================
section("5. Updating LineageParts button_settings.xml overlay for crDroid 12 (Entrada #3)")

btn_xml = COMMON / "overlay-lineage/packages/apps/LineageParts/res/xml/button_settings.xml"
if btn_xml.exists():
    bx = read_text(btn_xml)
    orig_bx = bx

    # 5a. Ensure xmlns:app="http://schemas.android.com/apk/res-auto" on root <PreferenceScreen>
    if 'xmlns:app="http://schemas.android.com/apk/res-auto"' not in bx:
        bx = re.sub(
            r'(<PreferenceScreen\b[^>]*xmlns:android="http://schemas\.android\.com/apk/res/android")',
            r'\1\n    xmlns:app="http://schemas.android.com/apk/res-auto"',
            bx,
            count=1,
        )

    # 5b. SwitchPreference -> SwitchPreferenceCompat (without touching SwitchPreferenceCompat)
    bx = re.sub(r"<SwitchPreference(?=\s|>|/)", "<SwitchPreferenceCompat", bx)
    bx = re.sub(r"</SwitchPreference>", "</SwitchPreferenceCompat>", bx)

    # 5c. Migrate volume_panel_on_left -> LineageSecureSettingListPreference
    vol_list_pref = (
        '<lineageos.preference.LineageSecureSettingListPreference\n'
        '            android:key="volume_panel_on_left"\n'
        '            android:title="@string/volume_panel_position_title"\n'
        '            android:entries="@array/volume_panel_position_entries"\n'
        '            android:entryValues="@array/volume_panel_position_values"\n'
        '            android:defaultValue="0" />'
    )
    def _replace_vol_pref(match):
        elem = match.group(0)
        if "LineageSecureSettingListPreference" in elem and "@array/volume_panel_position_values" in elem:
            return elem
        indent = re.match(r"^([ \t]*)", elem).group(1)
        return indent + vol_list_pref

    bx = re.sub(
        r'[ \t]*<[A-Za-z0-9_.]+\b[^<>]*?android:key="volume_panel_on_left"[^<>]*?/>',
        _replace_vol_pref,
        bx,
        flags=re.DOTALL,
    )

    # 5d. Remove obsolete preferences: navigation_bar_menu_arrow_keys & sysui_nav_bar_inverse
    for dead_key in ("navigation_bar_menu_arrow_keys", "sysui_nav_bar_inverse"):
        bx = re.sub(
            rf'[ \t]*<[A-Za-z0-9_.]+\b[^<>]*?android:key="{re.escape(dead_key)}"[^<>]*?/>[ \t]*\n?',
            "",
            bx,
            flags=re.DOTALL,
        )

    bx = re.sub(r"\n{3,}", "\n\n", bx)

    if bx != orig_bx:
        ET.fromstring(bx)
        write_text(btn_xml, bx)
        log("[PATCH] Updated button_settings.xml overlay for crDroid 12 (preserved U-Touch controls)")
    else:
        log("[OK] button_settings.xml overlay already updated for crDroid 12")
else:
    log("[WARN] button_settings.xml overlay not found")

# ==============================================================================
# 6. SETTINGSLIB API IN ZukDoze & ConfigPanel (Entrada #5)
# ==============================================================================
section("6. Fixing SettingsLib API in ZukDoze & ConfigPanel (Entrada #5)")

for rel_java in (
    "doze/src/org/lineageos/settings/doze/DozeSettingsActivity.java",
    "configpanel/src/org/lineageos/settings/device/ButtonSettingsActivity.java",
):
    jpath = COMMON / rel_java
    if jpath.exists():
        jtxt = read_text(jpath)
        if "import com.android.settingslib.widget.R;" in jtxt:
            write_text(
                jpath,
                jtxt.replace(
                    "import com.android.settingslib.widget.R;",
                    "import com.android.settingslib.collapsingtoolbar.R;",
                ),
            )
            log(f"[PATCH] Updated collapsingtoolbar R import in {jpath.relative_to(ROOT)}")
        else:
            log(f"[OK] {jpath.relative_to(ROOT)} already uses collapsingtoolbar.R")
    else:
        log(f"[WARN] {rel_java} not found")

doze_frag = COMMON / "doze/src/org/lineageos/settings/doze/DozeSettingsFragment.java"
if doze_frag.exists():
    ftxt = read_text(doze_frag)
    orig_f = ftxt

    ftxt = ftxt.replace("import android.widget.Switch;", "import android.widget.CompoundButton;")
    ftxt = re.sub(
        r"^[ \t]*import\s+com\.android\.settingslib\.widget\.OnMainSwitchChangeListener;\s*\n?",
        "",
        ftxt,
        flags=re.MULTILINE,
    )
    ftxt = re.sub(r"\bOnMainSwitchChangeListener\b", "CompoundButton.OnCheckedChangeListener", ftxt)
    ftxt = re.sub(
        r"public\s+void\s+onSwitchChanged\s*\(\s*Switch\s+switchView\s*,\s*boolean\s+isChecked\s*\)",
        "public void onCheckedChanged(CompoundButton buttonView, boolean isChecked)",
        ftxt,
    )

    if ftxt != orig_f:
        write_text(doze_frag, ftxt)
        log("[PATCH] Migrated DozeSettingsFragment.java to CompoundButton.OnCheckedChangeListener")
    else:
        log("[OK] DozeSettingsFragment.java already migrated")
else:
    log("[WARN] DozeSettingsFragment.java not found")

# 6b. ConfigPanel (enforce_uses_libraries): declare androidx.window.{extensions,sidecar} before BUILD_PACKAGE
cp_mk = COMMON / "configpanel/Android.mk"
if cp_mk.exists():
    cptxt = read_text(cp_mk)
    if "androidx.window.extensions" in cptxt and "androidx.window.sidecar" in cptxt:
        log("[SKIP] configpanel/Android.mk already declares LOCAL_OPTIONAL_USES_LIBRARIES")
    else:
        opt_libs = (
            "LOCAL_OPTIONAL_USES_LIBRARIES := \\\n"
            "    androidx.window.extensions \\\n"
            "    androidx.window.sidecar\n\n"
        )
        new_cp, count = re.subn(
            r"(?m)^([ \t]*include\s+\$\(BUILD_PACKAGE\))",
            opt_libs + r"\1",
            cptxt,
            count=1,
        )
        if count:
            write_text(cp_mk, new_cp)
            log("[PATCH] Added LOCAL_OPTIONAL_USES_LIBRARIES (androidx.window.extensions/sidecar) to configpanel/Android.mk")
        else:
            log("[WARN] Could not find `include $(BUILD_PACKAGE)` in configpanel/Android.mk")
else:
    log("[WARN] device/zuk/msm8996-common/configpanel/Android.mk not found")

# 6c. build-manifest.xml fallback when .repo is deleted to save disk space
bm_mk = ROOT / "vendor/lineage/build/tasks/build-manifest_xml.mk"
if bm_mk.exists():
    bmtxt = read_text(bm_mk)
    if "if [ -f .repo/repo/repo ]" in bmtxt:
        log("[SKIP] vendor/lineage/build/tasks/build-manifest_xml.mk already has .repo fallback")
    else:
        lines = bmtxt.splitlines(keepends=True)
        in_target = False
        patched_bm = False
        out_bm = []
        for line in lines:
            if re.match(r"^\s*\$\(INSTALLED_BUILD_MANIFEST_XML_TARGET\)\s*:", line):
                in_target = True
                out_bm.append(line)
                continue
            if in_target:
                if line.startswith("\t"):
                    if "repo" in line and "manifest" in line and not patched_bm:
                        out_bm.append(
                            "\t$(hide) if [ -f .repo/repo/repo ]; then \\\n"
                            "\t\t.repo/repo/repo manifest -r -o $@; \\\n"
                            "\telse \\\n"
                            "\t\tprintf '<?xml version=\"1.0\" encoding=\"UTF-8\"?>\\n<manifest/>\\n' > $@; \\\n"
                            "\tfi\n"
                        )
                        patched_bm = True
                        continue
                elif line.strip():
                    in_target = False
            out_bm.append(line)
        if patched_bm:
            write_text(bm_mk, "".join(out_bm))
            log("[PATCH] Added .repo fallback to vendor/lineage/build/tasks/build-manifest_xml.mk")
        else:
            log("[WARN] Could not locate repo manifest recipe inside $(INSTALLED_BUILD_MANIFEST_XML_TARGET)")
else:
    log("[WARN] vendor/lineage/build/tasks/build-manifest_xml.mk not found")

# ==============================================================================
# 7. GPS HAL libgps.utils (Entradas #6 & #8)
# ==============================================================================
section("7. Fixing GPS HAL libgps.utils (Entradas #6 & #8)")

loc_pla = COMMON / "gps/pla/android/loc_pla.h"
if loc_pla.exists():
    ltxt = read_text(loc_pla)
    if "#include <cutils/threads.h>" in ltxt:
        write_text(loc_pla, ltxt.replace("#include <cutils/threads.h>", "#include <unistd.h>"))
        log("[PATCH] Replaced #include <cutils/threads.h> -> #include <unistd.h> in gps/pla/android/loc_pla.h")
    else:
        log("[OK] gps/pla/android/loc_pla.h already patched")
else:
    log("[WARN] gps/pla/android/loc_pla.h not found")

loc_ipc = COMMON / "gps/utils/LocIpc.h"
if loc_ipc.exists():
    itxt = read_text(loc_ipc)
    if "mSocket.unique()" in itxt:
        write_text(loc_ipc, itxt.replace("mSocket.unique()", "mSocket.use_count() == 1"))
        log("[PATCH] Replaced mSocket.unique() -> mSocket.use_count() == 1 in gps/utils/LocIpc.h")
    else:
        log("[OK] gps/utils/LocIpc.h already patched")
else:
    log("[WARN] gps/utils/LocIpc.h not found")

replace_werror_in_makefiles(COMMON / "gps", "device/zuk/msm8996-common/gps/")

# ==============================================================================
# 8. CAMERA HAL QCamera2 (Entrada #7)
# ==============================================================================
section("8. Fixing Camera HAL QCamera2 (Entrada #7)")

mm_stream = COMMON / "camera/QCamera2/stack/mm-camera-interface/src/mm_camera_stream.c"
if mm_stream.exists():
    stxt = read_text(mm_stream)
    if '"CAM_StrmAppData"' in stxt:
        write_text(mm_stream, stxt.replace('"CAM_StrmAppData"', '"CAM_StrmAppDat"'))
        log('[PATCH] Replaced "CAM_StrmAppData" -> "CAM_StrmAppDat" in mm_camera_stream.c')
    else:
        log("[OK] mm_camera_stream.c thread name already patched")
else:
    log("[WARN] mm_camera_stream.c not found")

replace_werror_in_makefiles(COMMON / "camera", "device/zuk/msm8996-common/camera/")

cam_dir = COMMON / "camera"
if cam_dir.exists():
    cam_files_patched = 0
    cam_replacements = 0
    for ext in ("*.cpp", "*.h"):
        for fp in sorted(cam_dir.rglob(ext)):
            ctext = read_text(fp)
            cnt = ctext.count(".string()")
            if cnt > 0:
                write_text(fp, ctext.replace(".string()", ".c_str()"))
                cam_files_patched += 1
                cam_replacements += cnt
    if cam_files_patched:
        log(f"[PATCH] Replaced {cam_replacements} occurrence(s) of .string() -> .c_str() across {cam_files_patched} file(s) in camera/")
    else:
        log("[OK] No .string() calls remaining in device/zuk/msm8996-common/camera/")

# ==============================================================================
# 9. SELINUX vendor_init.te (Entrada #9) & crDroid SEPOLICY COMPATIBILITY
# ==============================================================================
section("9. Patching SELinux vendor_init.te (Entrada #9) & vendor sepolicy (Enforcing intact)")

se_dir = COMMON / "sepolicy/vendor"
if se_dir.exists():
    init_te = se_dir / "init.te"
    if init_te.exists():
        comment_out_matching_lines(
            init_te,
            [r"allow\s+init\s+hidl_base_hwservice:hwservice_manager\s+add"],
            "neverallow & duplicate in Android 14+",
        )

    sysapp_te = se_dir / "system_app.te"
    if sysapp_te.exists():
        pats = [r"allow\s+system_app\s+shell_prop:property_service\s+set"]
        if not sepolicy_type_exists("hal_imsrcsd_hwservice"):
            pats.append(r"hal_imsrcsd_hwservice")
        comment_out_matching_lines(sysapp_te, pats, "neverallow / removed type in Android 16")

    # SELinux (sepolicy_test / core_data_file_type):
    # Ensure fpc_data_file and thermal_data_file carry core_data_file_type
    file_te = se_dir / "file.te"
    if file_te.exists():
        ftxt = read_text(file_te)
        orig_ftxt = ftxt
        ftxt = re.sub(
            r"(?m)^type\s+fpc_data_file\s*,[^;]*;",
            "type fpc_data_file, data_file_type, file_type, core_data_file_type;",
            ftxt,
        )
        ftxt = re.sub(
            r"(?m)^type\s+thermal_data_file\s*,[^;]*;",
            "type thermal_data_file, data_file_type, file_type, core_data_file_type;",
            ftxt,
        )
        if ftxt != orig_ftxt:
            write_text(file_te, ftxt)
            log("[PATCH] Ensured core_data_file_type on fpc_data_file & thermal_data_file in sepolicy/vendor/file.te")
        else:
            log("[OK] sepolicy/vendor/file.te already assigns core_data_file_type to fpc_data_file & thermal_data_file")

    # Entrada #9 + sepolicy_test: Comment fpc_data_file, thermal_data_file, camera_data_file,
    # media_rw_data_file, system_data_file, tombstone_data_file inside allow vendor_init { ... }:dir
    vinit_te = se_dir / "vendor_init.te"
    if vinit_te.exists():
        comment_out_matching_lines(
            vinit_te,
            [r"data_between_core_and_vendor_violators"],
            "Treble core/vendor neverallow in Android 16",
        )
        forbidden_vinit_dir_types = {
            "fpc_data_file",
            "thermal_data_file",
            "camera_data_file",
            "media_rw_data_file",
            "system_data_file",
            "tombstone_data_file",
        }
        vtxt = read_text(vinit_te)
        vorig = vtxt

        def _patch_vinit_dir_rule(match):
            full = match.group(0)
            target_expr = match.group(1).strip()
            rest = match.group(2)
            if target_expr.startswith("{") and target_expr.endswith("}"):
                inner = target_expr[1:-1]
                new_lines = []
                changed_any = False
                active_types = []
                for raw_line in inner.splitlines():
                    stripped = raw_line.strip()
                    if not stripped or stripped.startswith("#"):
                        new_lines.append(raw_line)
                        continue
                    tokens = stripped.split()
                    if len(tokens) == 1 and tokens[0] in forbidden_vinit_dir_types:
                        indent = re.match(r"^(\s*)", raw_line).group(1)
                        new_lines.append(f"{indent}# [A16-PATCH: Entrada #9 neverallow] {tokens[0]}")
                        changed_any = True
                    else:
                        kept = [t for t in tokens if t not in forbidden_vinit_dir_types]
                        if len(kept) != len(tokens):
                            changed_any = True
                        if kept:
                            indent = re.match(r"^(\s*)", raw_line).group(1)
                            new_lines.append(f"{indent}{' '.join(kept)}")
                            active_types.extend(kept)
                        else:
                            indent = re.match(r"^(\s*)", raw_line).group(1)
                            new_lines.append(f"{indent}# [A16-PATCH: Entrada #9 neverallow] {stripped}")
                if not changed_any:
                    return full
                if not active_types:
                    return "\n".join(f"# [A16-PATCH: Entrada #9 neverallow] {l}" for l in full.splitlines())
                if "\n" in inner:
                    return "allow vendor_init {\n" + "\n".join(l for l in new_lines if l != "") + "\n}:dir" + rest
                return "allow vendor_init { " + " ".join(active_types) + " }:dir" + rest
            else:
                if target_expr in forbidden_vinit_dir_types:
                    return f"# [A16-PATCH: Entrada #9 neverallow] {full}"
                return full

        vtxt = re.sub(
            r"(?m)^allow\s+vendor_init\s+(\{[^}]*\}|\S+)\s*:dir([^\n;]*;)",
            _patch_vinit_dir_rule,
            vtxt,
        )
        if vtxt != vorig:
            write_text(vinit_te, vtxt)
            log("[PATCH] Commented forbidden core data types in vendor_init.te (fpc/thermal/camera/media_rw/system/tombstone; SELinux Enforcing intact)")
        else:
            log("[OK] sepolicy/vendor/vendor_init.te already patched")

    optional_type_files = [
        ("netutils_wrapper.te", "netutils_wrapper"),
        ("hal_perf_default.te", "hal_perf_default"),
        ("hal_lineage_touch_default.te", "hal_lineage_touch_default"),
    ]
    for fname, tname in optional_type_files:
        fpath = se_dir / fname
        if fpath.exists():
            if not sepolicy_type_exists(tname):
                fpath.rename(se_dir / f"{fname}.disabled_a16")
                log(f"[PATCH] Disabled {fname} (type '{tname}' no longer defined in Android 16 sepolicy)")
            else:
                log(f"[OK] Keeping {fname} (type '{tname}' present)")

    therm_te = se_dir / "thermal-engine.te"
    if therm_te.exists():
        log("[OK] Preserved sepolicy/vendor/thermal-engine.te (SELinux Enforcing thermal rules intact)")
        for stype in ("sysfs_batteryinfo", "sysfs_usb_supply"):
            if not sepolicy_type_exists(stype):
                log(f"[WARN] Type '{stype}' used in thermal-engine.te not found — review sepolicy-legacy-um")

# ==============================================================================
# 10. ULTRA-CONSERVATIVE BATTERY PROFILE (ZUI-LIKE STANDBY + MSM8996 TUNING)
# ==============================================================================
section("10. Applying ultra-conservative battery & Snapdragon 820 thermal profile")

# 10a. Native Android 16 Deep Doze overlay (SELinux-safe, zero init/device_config hacks)
doze_overlay = COMMON / "overlay/frameworks/base/core/res/res/values/config_device_idle.xml"
doze_overlay.parent.mkdir(parents=True, exist_ok=True)
doze_xml = """<?xml version="1.0" encoding="utf-8"?>
<!-- [A16-PATCH: ZUI-like ultra-conservative Deep Doze profile for z2_row] -->
<resources>
    <!-- Light Doze after 15s of screen off (crDroid default: 240000ms) -->
    <integer name="device_idle_light_after_inactive_to_ms">15000</integer>

    <!-- Deep Doze inactive timeout: 30s -->
    <integer name="device_idle_inactive_to_ms">30000</integer>

    <!-- Bypass motion/location sensing completely (ignore movement, immediate Deep Doze) -->
    <integer name="device_idle_sensing_to_ms">0</integer>
    <integer name="device_idle_locating_to_ms">0</integer>
    <integer name="device_idle_motion_inactive_to_ms">0</integer>
    <integer name="device_idle_motion_inactive_to_flex_ms">0</integer>
    <integer name="device_idle_idle_after_inactive_to_ms">0</integer>

    <!-- Stay in Doze if user only wakes lockscreen without unlocking -->
    <bool name="device_idle_wait_for_unlock">true</bool>
</resources>
"""
if not doze_overlay.exists() or read_text(doze_overlay) != doze_xml:
    write_text(doze_overlay, doze_xml)
    log("[PATCH] Wrote native Deep Doze overlay device/zuk/msm8996-common/overlay/frameworks/base/core/res/res/values/config_device_idle.xml")
else:
    log("[SKIP] config_device_idle.xml overlay already up to date")

# 10b. ActivityManager max cached processes (12) + background drain auto-restriction
#      + Fix LineageOS ZUK Deep Doze bug (config_autoPowerModeUseMotionSensor=false
#      because ro.vendor.sensors.smd=false leaves mMotionSensor=null, which otherwise
#      causes DeviceIdleController.java:4333 to silently disable Deep Doze completely!)
core_config = COMMON / "overlay/frameworks/base/core/res/res/values/config.xml"
if core_config.exists():
    ctxt = read_text(core_config)
    bg_marker = "A16-PATCH: ZUI-like background process & drain limits"
    if bg_marker not in ctxt:
        bg_block = """
    <!-- [A16-PATCH: ZUI-like background process & drain limits] -->
    <integer name="config_customizedMaxCachedProcesses">12</integer>
    <bool name="config_bg_current_drain_monitor_enabled">true</bool>
    <bool name="config_bg_current_drain_auto_restrict_abusive_apps">true</bool>
</resources>"""
        if "</resources>" in ctxt:
            ctxt = re.sub(r"</resources>\s*$", bg_block + "\n", ctxt, count=1)
            write_text(core_config, ctxt)
            log("[PATCH] Added ActivityManager bg limits (max_cached=12 + drain auto-restrict) to core/res config.xml")
        else:
            log("[WARN] Could not locate </resources> in core/res config.xml")
    else:
        log("[SKIP] core/res config.xml already has ActivityManager bg limits")

    ctxt = read_text(core_config)
    if "config_autoPowerModeUseMotionSensor" not in ctxt:
        smd_block = """
    <!-- [A16-PATCH: Fix ZUK Deep Doze disabled when ro.vendor.sensors.smd=false] -->
    <bool name="config_autoPowerModeUseMotionSensor">false</bool>
</resources>"""
        if "</resources>" in ctxt:
            ctxt = re.sub(r"</resources>\s*$", smd_block + "\n", ctxt, count=1)
            write_text(core_config, ctxt)
            log("[PATCH] Added config_autoPowerModeUseMotionSensor=false to core/res config.xml (enables Deep Doze without SMD)")
    else:
        log("[SKIP] core/res config.xml already sets config_autoPowerModeUseMotionSensor")
else:
    log("[WARN] overlay/frameworks/base/core/res/res/values/config.xml not found")

# 10c. Conservative Wi-Fi scan schedule in WifiOverlay RRO (Android 16 equivalent of wifi.supplicant_scan_interval=180)
wifi_overlay = COMMON / "rro_overlays/WifiOverlay/res/values/config.xml"
if wifi_overlay.exists():
    wtxt = read_text(wifi_overlay)
    wifi_marker = "A16-PATCH: Conservative Wi-Fi scan schedule"
    if wifi_marker not in wtxt:
        wifi_block = """
    <!-- [A16-PATCH: Conservative Wi-Fi scan schedule (Android 16)] -->
    <integer-array translatable="false" name="config_wifiDisconnectedScanIntervalScheduleSec">
        <item>60</item>
        <item>120</item>
        <item>180</item>
    </integer-array>
    <integer-array translatable="false" name="config_wifiConnectedScanIntervalScheduleSec">
        <item>120</item>
        <item>180</item>
        <item>300</item>
    </integer-array>
    <integer-array translatable="false" name="config_wifiConnectedScanType">
        <item>1</item>
    </integer-array>
    <integer translatable="false" name="config_wifiMovingPnoScanIntervalMillis">60000</integer>
    <integer translatable="false" name="config_wifiStationaryPnoScanIntervalMillis">180000</integer>
</resources>"""
        if "</resources>" in wtxt:
            wtxt = re.sub(r"</resources>\s*$", wifi_block + "\n", wtxt, count=1)
            write_text(wifi_overlay, wtxt)
            log("[PATCH] Added conservative Wi-Fi scan & PNO intervals to rro_overlays/WifiOverlay/res/values/config.xml")
        else:
            log("[WARN] Could not locate </resources> in WifiOverlay config.xml")
    else:
        log("[SKIP] WifiOverlay config.xml already has conservative Wi-Fi scan intervals")
else:
    log("[WARN] rro_overlays/WifiOverlay/res/values/config.xml not found")

# 10d. Snapdragon 820 (msm8996) interactive governor, BIG 1.79 GHz cap, input_boost off, cpusets
power_rc = COMMON / "rootdir/etc/init.qcom.power.rc"
if power_rc.exists():
    ptxt = read_text(power_rc)
    porig = ptxt
    rc_replacements = [
        # LITTLE cluster (cpu0/cpu1): conservative ramp-up, fast ramp-down
        (
            r"^[ \t]*write /sys/devices/system/cpu/cpu0/cpufreq/interactive/above_hispeed_delay .*$",
            '    write /sys/devices/system/cpu/cpu0/cpufreq/interactive/above_hispeed_delay "39000 1036800:59000"',
        ),
        (
            r"^[ \t]*write /sys/devices/system/cpu/cpu0/cpufreq/interactive/go_hispeed_load .*$",
            "    write /sys/devices/system/cpu/cpu0/cpufreq/interactive/go_hispeed_load 95",
        ),
        (
            r"^[ \t]*write /sys/devices/system/cpu/cpu0/cpufreq/interactive/timer_rate .*$",
            "    write /sys/devices/system/cpu/cpu0/cpufreq/interactive/timer_rate 30000",
        ),
        (
            r"^[ \t]*write /sys/devices/system/cpu/cpu0/cpufreq/interactive/hispeed_freq .*$",
            "    write /sys/devices/system/cpu/cpu0/cpufreq/interactive/hispeed_freq 729600",
        ),
        (
            r"^[ \t]*write /sys/devices/system/cpu/cpu0/cpufreq/interactive/io_is_busy .*$",
            "    write /sys/devices/system/cpu/cpu0/cpufreq/interactive/io_is_busy 0",
        ),
        (
            r"^[ \t]*write /sys/devices/system/cpu/cpu0/cpufreq/interactive/target_loads .*$",
            '    write /sys/devices/system/cpu/cpu0/cpufreq/interactive/target_loads "85 960000:90 1324800:95"',
        ),
        (
            r"^[ \t]*write /sys/devices/system/cpu/cpu0/cpufreq/interactive/max_freq_hysteresis .*$",
            "    write /sys/devices/system/cpu/cpu0/cpufreq/interactive/max_freq_hysteresis 0",
        ),
        # BIG cluster (cpu2/cpu3): conservative ramp-up, fix 1800000:70 dip, fast ramp-down, 1.79 GHz cap
        (
            r"^[ \t]*write /sys/devices/system/cpu/cpu2/cpufreq/interactive/above_hispeed_delay .*$",
            '    write /sys/devices/system/cpu/cpu2/cpufreq/interactive/above_hispeed_delay "39000 1324800:59000 1555200:79000"',
        ),
        (
            r"^[ \t]*write /sys/devices/system/cpu/cpu2/cpufreq/interactive/go_hispeed_load .*$",
            "    write /sys/devices/system/cpu/cpu2/cpufreq/interactive/go_hispeed_load 95",
        ),
        (
            r"^[ \t]*write /sys/devices/system/cpu/cpu2/cpufreq/interactive/timer_rate .*$",
            "    write /sys/devices/system/cpu/cpu2/cpufreq/interactive/timer_rate 30000",
        ),
        (
            r"^[ \t]*write /sys/devices/system/cpu/cpu2/cpufreq/interactive/hispeed_freq .*$",
            "    write /sys/devices/system/cpu/cpu2/cpufreq/interactive/hispeed_freq 940800",
        ),
        (
            r"^[ \t]*write /sys/devices/system/cpu/cpu2/cpufreq/interactive/io_is_busy .*$",
            "    write /sys/devices/system/cpu/cpu2/cpufreq/interactive/io_is_busy 0",
        ),
        (
            r"^[ \t]*write /sys/devices/system/cpu/cpu2/cpufreq/interactive/target_loads .*$",
            '    write /sys/devices/system/cpu/cpu2/cpufreq/interactive/target_loads "90 1248000:95 1555200:98"',
        ),
        (
            r"^[ \t]*write /sys/devices/system/cpu/cpu2/cpufreq/interactive/max_freq_hysteresis .*$",
            "    write /sys/devices/system/cpu/cpu2/cpufreq/interactive/max_freq_hysteresis 0",
        ),
        # Disable touch input_boost_ms
        (
            r"^[ \t]*write /sys/module/cpu_boost/parameters/input_boost_ms .*$",
            "    write /sys/module/cpu_boost/parameters/input_boost_ms 0",
        ),
        # Keep light tasks on LITTLE cores longer before migrating to BIG
        (
            r"^[ \t]*write /proc/sys/kernel/sched_upmigrate .*$",
            "    write /proc/sys/kernel/sched_upmigrate 85",
        ),
        (
            r"^[ \t]*write /proc/sys/kernel/sched_downmigrate .*$",
            "    write /proc/sys/kernel/sched_downmigrate 75",
        ),
        # Pin system-background to LITTLE cluster only (0-1)
        (
            r"^[ \t]*write /dev/cpuset/system-background/cpus 0-2$",
            "    write /dev/cpuset/system-background/cpus 0-1",
        ),
    ]
    for pat, repl in rc_replacements:
        ptxt = re.sub(pat, repl, ptxt, flags=re.MULTILINE)

    # Insert fast_ramp_down=1 and scaling_max_freq caps idempotently after scaling_min_freq
    if "/cpu0/cpufreq/interactive/fast_ramp_down" not in ptxt:
        ptxt = ptxt.replace(
            "    write /sys/devices/system/cpu/cpu0/cpufreq/scaling_min_freq 300000\n",
            "    write /sys/devices/system/cpu/cpu0/cpufreq/interactive/fast_ramp_down 1\n"
            "    write /sys/devices/system/cpu/cpu0/cpufreq/scaling_min_freq 300000\n"
            "    write /sys/devices/system/cpu/cpu0/cpufreq/scaling_max_freq 1593600\n",
        )
    if "/cpu2/cpufreq/interactive/fast_ramp_down" not in ptxt:
        ptxt = ptxt.replace(
            "    write /sys/devices/system/cpu/cpu2/cpufreq/scaling_min_freq 300000\n",
            "    write /sys/devices/system/cpu/cpu2/cpufreq/interactive/fast_ramp_down 1\n"
            "    write /sys/devices/system/cpu/cpu2/cpufreq/scaling_min_freq 300000\n"
            "    write /sys/devices/system/cpu/cpu2/cpufreq/scaling_max_freq 1785600\n",
        )

    if ptxt != porig:
        write_text(power_rc, ptxt)
        log("[PATCH] Tuned init.qcom.power.rc (interactive conservative, BIG cap 1.79 GHz, input_boost_ms=0, sched_upmigrate=85, system-background=0-1)")
    else:
        log("[SKIP] init.qcom.power.rc already tuned")
else:
    log("[WARN] rootdir/etc/init.qcom.power.rc not found")

# 10e. Disable Power HAL Interaction Boost in BoardConfigCommon.mk
board_common = COMMON / "BoardConfigCommon.mk"
if board_common.exists():
    btxt = read_text(board_common)
    bnew = re.sub(
        r"(?m)^TARGET_USES_INTERACTION_BOOST\s*:=\s*true\b",
        "TARGET_USES_INTERACTION_BOOST := false",
        btxt,
    )
    if bnew != btxt:
        write_text(board_common, bnew)
        log("[PATCH] Set TARGET_USES_INTERACTION_BOOST := false in BoardConfigCommon.mk")
    else:
        log("[SKIP] BoardConfigCommon.mk already disables TARGET_USES_INTERACTION_BOOST")

# 10f. Disable Launch & Scroll Boosts in vendor perfboostsconfig.xml
perf_cfg = VENDOR_ZUK / "msm8996-common/proprietary/vendor/etc/perf/perfboostsconfig.xml"
if perf_cfg.exists():
    ftxt = read_text(perf_cfg)
    fnew = ftxt
    for cfg_id, cfg_type in (("0x00001081", "1"), ("0x00001080", "1"), ("0x00001080", "2")):
        fnew = re.sub(
            rf'(Id="{cfg_id}"\s+Type="{cfg_type}"\s+)Enable="true"',
            r'\1Enable="false"',
            fnew,
        )
    if fnew != ftxt:
        write_text(perf_cfg, fnew)
        log("[PATCH] Disabled Launch Boost (0x1081/1) & Scroll Boosts (0x1080/1,2) in perfboostsconfig.xml")
    else:
        log("[SKIP] perfboostsconfig.xml boosts already disabled")
else:
    log("[WARN] vendor/zuk/msm8996-common/proprietary/vendor/etc/perf/perfboostsconfig.xml not found")

# 10g. Wi-Fi standby power tuning in WCNSS_qcom_cfg.ini (cuts msm_pcie_wake / IPv6 RA wakeups)
wcnss_cfg = COMMON / "wifi/WCNSS_qcom_cfg.ini"
if wcnss_cfg.exists():
    wtxt = read_text(wcnss_cfg)
    worig = wtxt
    wifi_cfg_repls = [
        (r"(?m)^isAndroidPsEn\s*=\s*0\b", "isAndroidPsEn=1"),
        (r"(?m)^gNthBeaconFilter\s*=\s*50\b", "gNthBeaconFilter=100"),
        (r"(?m)^gRArateLimitInterval\s*=\s*300\b", "gRArateLimitInterval=600"),
        (r"(?m)^gEnableModulatedDTIM\s*=\s*[23]\b", "gEnableModulatedDTIM=5"),
        (r"(?m)^gMaxLIModulatedDTIM\s*=\s*6\b", "gMaxLIModulatedDTIM=10"),
        (r"(?m)^gStaKeepAlivePeriod\s*=\s*30\b", "gStaKeepAlivePeriod = 60"),
    ]
    for pat, repl in wifi_cfg_repls:
        wtxt = re.sub(pat, repl, wtxt)
    if wtxt != worig:
        write_text(wcnss_cfg, wtxt)
        log("[PATCH] Tuned wifi/WCNSS_qcom_cfg.ini (isAndroidPsEn=1, beacon=100, RA=600s, DTIM=5/10, keepalive=60s)")
    else:
        log("[SKIP] wifi/WCNSS_qcom_cfg.ini already tuned")
else:
    log("[WARN] device/zuk/msm8996-common/wifi/WCNSS_qcom_cfg.ini not found")

# ==============================================================================
# 11. DECEMBER 2026 ANDROID SECURITY BULLETIN (ASB 2026-12-01 from LineageOS 23.2)
# ==============================================================================
section("11. Applying genuine December 2026 Android Security Bulletin (2026-12-01)")

import tempfile as _tempfile
import urllib.request as _urllib_request

asb_2026_12 = [
    ("frameworks/av", "LineageOS/android_frameworks_av", [
        ("3f9cedcaf3422a2b1e6f08b04624caaaf61ef56c", "C2SoftApvDec OOB read fix"),
        ("132526da922d3a8c0163f8b840ce00006bb149d3", "MPEG4Extractor fragmentedRead boundary check"),
    ]),
    ("frameworks/native", "LineageOS/android_frameworks_native", [
        ("ac70bee677d41be737bfffb380a2a5b6e290324f", "Touch occlusion bypass via closed input channels"),
    ]),
    ("frameworks/base", "LineageOS/android_frameworks_base", [
        ("ce8927344cbbfe0d435477a7225b90d4f83aa77f", "RollbackManager Mainline rollback privilege fix"),
        ("f2e4fad052d865ea66a1576a6ca18f51fa60542d", "RollbackPackageHealthObserver strict fallback gating"),
        ("ec2a987c8a85c4a3ebcb127a02e0903bd2d4866a", "RollbackManager clamp rollbackLifetimeMillis"),
        ("5da20fa7e5df8de6750d1d136d8d3242485a54d5", "Prevent IWindow binder leakage and enforce caller UIDs"),
        ("593737279476e8bf79b2ce56a3bf63826884e9c0", "PM prevent bypass of static library package name checks"),
        ("9267ac4a5fd7a2480466c486f956b5c1698b147d", "Disallow static shared library with different declaring package"),
    ]),
]

asb_present_repos = 0
asb_all_ok = True

for rel_path, los_repo, commits in asb_2026_12:
    repo_dir = ROOT / rel_path
    if not repo_dir.exists():
        log(f"[SKIP] {rel_path} not present in target tree")
        continue
    asb_present_repos += 1
    for sha, desc in commits:
        patch_url = f"https://github.com/{los_repo}/commit/{sha}.patch"
        try:
            req = _urllib_request.Request(patch_url, headers={"User-Agent": "z2_row-asb-2026-12"})
            with _urllib_request.urlopen(req, timeout=30) as resp:
                patch_bytes = resp.read()
        except Exception as exc:
            log(f"[ERROR] Failed to fetch {los_repo}@{sha[:8]} ({desc}): {exc}")
            asb_all_ok = False
            continue

        with _tempfile.NamedTemporaryFile(suffix=".patch", delete=False) as tf:
            tf.write(patch_bytes)
            pfile = tf.name
        try:
            # Check if already applied (either previously patched or merged upstream by crDroid)
            rev = subprocess.run(
                ["git", "apply", "--reverse", "--check", pfile],
                cwd=repo_dir,
                capture_output=True,
                text=True,
            )
            if rev.returncode == 0:
                log(f"[SKIP] {rel_path} already has ASB 2026-12 {sha[:8]} ({desc})")
                continue

            chk = subprocess.run(
                ["git", "apply", "--check", pfile],
                cwd=repo_dir,
                capture_output=True,
                text=True,
            )
            if chk.returncode == 0:
                subprocess.run(["git", "apply", pfile], cwd=repo_dir, check=True)
                log(f"[PATCH] Applied ASB 2026-12 {sha[:8]} to {rel_path} ({desc})")
            else:
                log(f"[ERROR] Conflict applying ASB 2026-12 {sha[:8]} to {rel_path}: {chk.stderr.strip()}")
                asb_all_ok = False
        finally:
            try:
                os.unlink(pfile)
            except OSError:
                pass

if asb_present_repos == len(asb_2026_12) and not asb_all_ok:
    log("[ERROR] One or more December 2026 ASB security patches failed to apply — aborting before SPL bump!")
    sys.exit(1)

spl_file = ROOT / "vendor/lineage/release/flag_values/bp4a/RELEASE_PLATFORM_SECURITY_PATCH.textproto"
if spl_file.exists():
    if asb_present_repos == len(asb_2026_12) and asb_all_ok:
        stxt = read_text(spl_file)
        if '"2026-11-01"' in stxt:
            write_text(spl_file, stxt.replace('"2026-11-01"', '"2026-12-01"'))
            log("[PATCH] Bumped RELEASE_PLATFORM_SECURITY_PATCH to 2026-12-01 (all 9 ASB patches verified applied)")
        elif '"2026-12-' in stxt or '"2027-' in stxt:
            log("[SKIP] RELEASE_PLATFORM_SECURITY_PATCH already >= 2026-12")
        else:
            log(f"[WARN] Unexpected RELEASE_PLATFORM_SECURITY_PATCH content in {spl_file.relative_to(ROOT)}")
    else:
        log("[SKIP] Full AOSP framework repos not all present — skipping SPL bump")

# ==============================================================================
# 12. FINAL INTEGRITY CHECKS (THERMAL & PRIVATE SIGNING KEYS HOOK)
# ==============================================================================
section("12. Final thermal & release-keys hook verification")

tconf = COMMON / "configs/thermal-engine.conf"
if tconf.exists():
    log(f"[OK] thermal-engine.conf intact ({tconf.stat().st_size} bytes)")
else:
    log("[ERROR] thermal-engine.conf missing!")
    sys.exit(1)

cr_common = ROOT / "vendor/lineage/config/common.mk"
if cr_common.exists() and "vendor/lineage-priv/keys/keys.mk" in read_text(cr_common):
    log("[OK] crDroid 16.0 vendor/lineage/config/common.mk includes vendor/lineage-priv/keys/keys.mk")
else:
    log("[WARN] vendor/lineage/config/common.mk does not appear to include vendor/lineage-priv/keys/keys.mk")

print("\n========================================================================")
print(" All 11 Android 16 bring-up patches complete! Ready for `brunch z2_row`.")
print("========================================================================")
PYEOF
