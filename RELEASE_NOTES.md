# crDroid 12.14 (Android 16) — Lenovo ZUK Z2 Pro (`z2_row`) — `2026-12-22`

Unofficial vanilla **crDroid 12.14 (Android 16 / SDK 36)** release for **Lenovo ZUK Z2 Pro (`z2_row`)**, built as `user/release-keys` with **SELinux Enforcing**, genuine **December 2026 Security Patch (`2026-12-01`)**, and an ultra-conservative standby battery & thermal profile tuned for Snapdragon 820.

---

## Build Information

| Field | Value |
|---|---|
| **Device** | Lenovo ZUK Z2 Pro (`z2_row` / `msm8996`) |
| **Android / ROM** | Android 16 (SDK 36) / crDroid `v12.14-20261222` |
| **Security Patch Level** | **`2026-12-01`** (full December 2026 ASB from LineageOS `lineage-23.2`) |
| **Kernel** | Linux `4.4.302-LineageOS` (with `F_SEAL_FUTURE_WRITE` backport) |
| **Build Type / Signing** | `user` / `release-keys` |
| **SELinux** | **Enforcing** |
| **GApps** | Vanilla (not included; native automatic microG Signature Spoofing supported) |

---

## Key Changes & Fixes

- **December 2026 Android Security Bulletin (`2026-12-01`):** Includes all LineageOS `lineage-23.2` Dec 2026 ASB security patches (`frameworks/av`, `frameworks/native`, `frameworks/base`, `CrashRecovery`, `system/apex`, `system/gsid`).
- **Hardware & Stability Bring-Up (0 crashes / 0 tombstones):**
  - Fixed Android 16 `libhidlbase` Static Initialization Order Fiasco (SIOF) across system, vendor, and Mainline APEXes (Bluetooth, Media, Sensors).
  - Fixed Wi-Fi 2.4 GHz & 5 GHz (802.11ac), Bluetooth, Cameras (Rear & Front), Fingerprint, 52 Sensors, and global A-GPS.
  - Backported `F_SEAL_FUTURE_WRITE` to Linux 4.4 so F-Droid and Android 16 Parcel-based installers work without `Bitmap` exceptions.
- **Ultra-Conservative Battery & Snapdragon 820 Thermal Profile:**
  - **Fixed Deep Doze bug on `msm8996`:** Native `config_autoPowerModeUseMotionSensor=false` + `config_device_idle.xml` enables real Deep Doze in **30s** (Light Doze in 15s), ignoring device movement.
  - **Background limits:** Native `CUR_MAX_CACHED_PROCESSES=12` (`CUR_MAX_EMPTY_PROCESSES=6`) and background drain auto-restriction.
  - **Snapdragon 820 tuning:** BIG cluster capped at **1.79 GHz**, conservative `interactive` governor (`fast_ramp_down=1`, `io_is_busy=0`, `max_freq_hysteresis=0`), `system-background` pinned to LITTLE cores (`0-1`), Interaction/Input/Launch/Scroll boosts disabled.
  - **Wi-Fi standby:** Conservative `WifiOverlay` scan intervals + `WCNSS_qcom_cfg.ini` (`isAndroidPsEn=1`, `DTIM=5/10`, `beacon=100`, `RA=600s`, `keepalive=60s`).

---

## Release Assets & SHA-256 Checksums

Attach the following 4 files from `rom/` to this GitHub Release:

| File | Purpose | SHA-256 |
|---|---|---|
| `crDroidAndroid-16.0-20261222-z2_row-v12.14.zip` | Main flashable ROM (`adb sideload`) | `9a29920090712c12b0f9c990fa4aaee24a50a0daea0217dea4667142af3bbe3a` |
| `recovery.img` | Matching Lineage Recovery (`fastboot flash recovery`) | `11721dc2c61e5670a4b62db28960a133be3ecc1bac5935054f7a1051f7667b5b` |
| `boot.img` | Standalone kernel/boot image (`2026-12-01`) | `b0655533f0325225109d4438b4ab66c4572fc88a00687e7677953a1127ae2abb` |
| `RELEASE_SHA256SUMS.txt` | Checksum verification file | *(included below)* |

*(Note: `system.img` is omitted from GitHub Releases because its raw/sparse size is 2.2 GB, exceeding GitHub's 2.0 GB per-asset limit; the flashable `.zip` installs `boot`, `system`, and `vendor` completely.)*

---

## Quick Install

```bash
# 1. From Fastboot mode:
fastboot flash recovery recovery.img
fastboot reboot recovery

# 2. In Lineage Recovery:
#    Factory Reset -> Format data / factory reset -> Format data
#    Apply Update -> Apply from ADB

# 3. From PC:
adb sideload crDroidAndroid-16.0-20261222-z2_row-v12.14.zip

# 4. Select "Reboot system now"
```

---

## Known Notes for Testers

- **SIM / Mobile Data / VoLTE:** RIL starts cleanly, but physical SIM testing has not yet been completed — please report your results in Issues!
- **Delayed Background Notifications:** Due to aggressive 30-second Deep Doze, set messaging apps to **Unrestricted** battery usage (or use microG Cloud Messaging) if you want instant notifications.
