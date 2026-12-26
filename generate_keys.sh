#!/usr/bin/env bash
#
# generate_keys.sh — Generate private Android release-keys for crDroid (z2_row)
#
# Produces unencrypted (passwordless) PKCS#8 (.pk8) and X.509 (.x509.pem) key pairs for:
#   platform, shared, media, networkstack, releasekey, sdk_sandbox, bluetooth,
#   nfc, testkey, cyngn-app
# plus vendor/lineage-priv/keys/keys.mk for automatic pickup by crDroid 12 (16.0).
#
# Usage:
#   ./generate_keys.sh [--force] [--aosp-root /path/to/crdroid]
#
# Environment overrides:
#   KEYS_DIR     Output directory (default: ./keys)
#   KEY_SUBJECT  X.509 certificate subject string
#   KEY_BITS     RSA key size in bits for standalone openssl fallback (default: 2048)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
KEYS_DIR="${KEYS_DIR:-${SCRIPT_DIR}/keys}"
AOSP_ROOT="${AOSP_ROOT:-}"
FORCE=0
KEY_BITS="${KEY_BITS:-2048}"

# Customize this subject before generating production keys if desired
KEY_SUBJECT="${KEY_SUBJECT:-/C=US/ST=California/L=Mountain View/O=ZUK-Z2-Pro/OU=crDroid/CN=crDroid/emailAddress=android@example.com}"

# Complete Android 16 / crDroid 12 passwordless release key set
KEYS=(
    platform
    shared
    media
    networkstack
    releasekey
    sdk_sandbox
    bluetooth
    nfc
    testkey
    cyngn-app
)

while [[ $# -gt 0 ]]; do
    case "$1" in
        --force|-f)
            FORCE=1
            shift
            ;;
        --aosp-root)
            AOSP_ROOT="$2"
            shift 2
            ;;
        --keys-dir)
            KEYS_DIR="$2"
            shift 2
            ;;
        --help|-h)
            sed -n '2,18p' "$0"
            exit 0
            ;;
        *)
            echo "Unknown option: $1" >&2
            exit 1
            ;;
    esac
done

if ! command -v openssl >/dev/null 2>&1; then
    echo "ERROR: openssl is required but not installed." >&2
    exit 1
fi

# Locate AOSP's development/tools/make_key if available
MAKE_KEY_BIN=""
if [[ -n "${AOSP_ROOT}" && -x "${AOSP_ROOT}/development/tools/make_key" ]]; then
    MAKE_KEY_BIN="${AOSP_ROOT}/development/tools/make_key"
elif [[ -x "${SCRIPT_DIR}/development/tools/make_key" ]]; then
    MAKE_KEY_BIN="${SCRIPT_DIR}/development/tools/make_key"
fi

# Faithful standalone implementation of AOSP development/tools/make_key
# (used when generating keys locally before cloning the full AOSP tree)
make_key_standalone() {
    local key_base="$1"
    local subject="$2"
    local tmp_key="${key_base}.rsa.pem"

    # Generate RSA private key, self-signed X.509 cert (10,000 days, SHA-256),
    # and unencrypted PKCS#8 DER key (.pk8) suitable for unattended Colab builds.
    openssl genrsa -f4 "${KEY_BITS}" > "${tmp_key}" 2>/dev/null
    openssl req -new -x509 -sha256 \
        -key "${tmp_key}" \
        -out "${key_base}.x509.pem" \
        -days 10000 \
        -subj "${subject}"
    openssl pkcs8 -in "${tmp_key}" -topk8 -outform DER -out "${key_base}.pk8" -nocrypt
    rm -f "${tmp_key}"
}

if [[ -d "${KEYS_DIR}" && "${FORCE}" -ne 1 ]]; then
    if ls "${KEYS_DIR}"/*.pk8 >/dev/null 2>&1; then
        echo "ERROR: Signing keys already exist in ${KEYS_DIR}." >&2
        echo "       Pass --force to overwrite them (WARNING: overwriting keys breaks OTA/dirty-flash upgrades!)." >&2
        exit 1
    fi
fi

mkdir -p "${KEYS_DIR}"
chmod 700 "${KEYS_DIR}"

echo "================================================================"
echo " Generating crDroid Private Release Keys (z2_row)"
echo "================================================================"
echo "Output directory : ${KEYS_DIR}"
echo "Subject          : ${KEY_SUBJECT}"
if [[ -n "${MAKE_KEY_BIN}" ]]; then
    echo "Generator        : AOSP make_key (${MAKE_KEY_BIN})"
else
    echo "Generator        : Standalone OpenSSL make_key-compatible fallback (${KEY_BITS}-bit RSA)"
fi
echo ""

for key in "${KEYS[@]}"; do
    key_path="${KEYS_DIR}/${key}"
    rm -f "${key_path}.pk8" "${key_path}.x509.pem"
    echo "[*] Generating ${key}..."
    if [[ -n "${MAKE_KEY_BIN}" ]]; then
        # Standard AOSP make_key prompts for a password; press Enter twice for an
        # unencrypted key so unattended Google Colab builds do not hang on input.
        printf '\n\n' | "${MAKE_KEY_BIN}" "${key_path}" "${KEY_SUBJECT}" >/dev/null
    else
        make_key_standalone "${key_path}" "${KEY_SUBJECT}"
    fi
    chmod 600 "${key_path}.pk8"
    chmod 644 "${key_path}.x509.pem"
done

# Generate keys.mk automatically included by crDroid 12 (16.0) via:
#   vendor/lineage/config/common.mk -> -include vendor/lineage-priv/keys/keys.mk
cat > "${KEYS_DIR}/keys.mk" <<'EOF'
# Private release-keys configuration for crDroid (z2_row)
# Copied to vendor/lineage-priv/keys/ during compilation.
PRODUCT_DEFAULT_DEV_CERTIFICATE := vendor/lineage-priv/keys/releasekey
PRODUCT_OTA_PUBLIC_KEYS := vendor/lineage-priv/keys/releasekey.x509.pem
PRODUCT_MAINLINE_BLUETOOTH_SEPOLICY_DEV_CERTIFICATES := vendor/lineage-priv/keys
EOF

# Bazel/Soong filegroup for compatibility with newer build rules
cat > "${KEYS_DIR}/BUILD.bazel" <<'EOF'
filegroup(
    name = "android_certificate_directory",
    srcs = glob([
        "*.pk8",
        "*.pem",
    ]),
    visibility = ["//visibility:public"],
)
EOF

echo ""
echo "================================================================"
echo " Done! Generated keys in: ${KEYS_DIR}"
echo "================================================================"
ls -la "${KEYS_DIR}"
echo ""
echo "IMPORTANT SECURITY REMINDERS:"
echo "  1. NEVER commit ${KEYS_DIR}/ to GitHub (already excluded in .gitignore)."
echo "  2. Back up ${KEYS_DIR}/ securely (e.g., upload to Google Drive at"
echo "     MyDrive/ZukZ2Pro_ROM/keys/ for the Colab build notebook)."
echo "  3. Keep the SAME keys for future builds so dirty-flashing updates works."
