# crDroid 12.14 (Android 16) for Lenovo ZUK Z2 Pro (`z2_row`)

Unofficial, vanilla **crDroid 12.14 (Android 16 / SDK 36)** bring-up and automated build toolkit for the **Lenovo ZUK Z2 Pro (`z2_row`, Qualcomm Snapdragon 820 / `msm8996`, Linux 4.4.302 kernel)**.

This build prioritizes **stability, SELinux Enforcing security, and ultra-conservative standby battery life** (ZUI-style standby on Snapdragon 820) while keeping the device smooth for daily use.

---

## Build Highlights

- **Android Version:** Android 16 (SDK 36) — crDroid `v12.14`
- **Security Patch Level:** **`2026-12-01`** (full December 2026 Android Security Bulletin cherry-picked from LineageOS `lineage-23.2`)
- **Build Type & Signing:** `user` build signed with private `release-keys`
- **SELinux:** **`Enforcing`** (zero runtime crashes / zero tombstones)
- **Variant:** **Vanilla** (no GApps preinstalled; native restricted **Signature Spoofing** enabled for official **microG**)
- **Kernel:** Linux `4.4.302` (ZUK `msm8996`) with Android 16 compatibility backports (including `F_SEAL_FUTURE_WRITE` for full F-Droid / Android 16 Parcel compatibility)

---

## What Works

- Boots cleanly with `SELinux Enforcing` and `release-keys`
- Display, Touchscreen, Audio, Vibration, Auto-Rotation
- **Wi-Fi** (2.4 GHz & 5 GHz 802.11ac)
- **Bluetooth** (fixed Android 16 `libhidlbase` SIOF crash across system, vendor, and Mainline APEXes)
- **Cameras** (Rear & Front — Photo & Video)
- **Fingerprint Sensor** and **52 active hardware sensors** (gyroscope, accelerometer, proximity, light, etc.)
- **A-GPS / Location** (global SUPL/XTRA `gps.conf`)
- **F-Droid & APK installation** (kernel `F_SEAL_FUTURE_WRITE` backport)
- **microG** (install official `com.google.android.gms` + `com.android.vending` as regular user apps — automatic Signature Spoofing works out of the box)

### Needs Community Testing
- **Cellular / SIM Card / Mobile Data / VoLTE:** RIL services initialize cleanly, but physical SIM calling/data has not yet been field-tested. Feedback from testers is welcome!

---

## Battery & Thermal Optimization Profile (Built-In)

Designed specifically to tame the **Snapdragon 820** and maximize standby autonomy:

1. **True Deep Doze Fixed & Enabled Out of the Box:**
   - Fixes a long-standing `msm8996-common` issue where `ro.vendor.sensors.smd=false` left `mMotionSensor=null`, causing AOSP `DeviceIdleController` to silently disable Deep Doze permanently.
   - Configured natively via framework overlay (`config_autoPowerModeUseMotionSensor=false` + `config_device_idle.xml`): enters **Light Doze in 15s** and **Deep Doze in 30s**, ignoring device movement.
2. **Background Process & Drain Control:**
   - Native Android 16 `ActivityManager` overlay limits (`CUR_MAX_CACHED_PROCESSES=12`, `CUR_MAX_EMPTY_PROCESSES=6`) plus Android 16 background battery drain monitoring and auto-restriction.
3. **Snapdragon 820 (`msm8996`) CPU & Boost Tuning:**
   - BIG cluster (`cpu2`/`cpu3`) capped at **1.79 GHz (`1785600`)** to stay below the SD820 voltage/heat cliff while keeping UI animations smooth.
   - Conservative `interactive` governor tuning (`fast_ramp_down=1`, `io_is_busy=0`, `max_freq_hysteresis=0`, `go_hispeed_load=95`, fixed BIG `target_loads`).
   - `system-background` cpuset pinned to LITTLE cores (`0-1`).
   - Disabled aggressive `TARGET_USES_INTERACTION_BOOST`, `input_boost_ms=0`, and Qualcomm Launch/Scroll boosts (`perfboostsconfig.xml`).
4. **Wi-Fi Standby Tuning:**
   - Conservative scan/PNO schedules in `WifiOverlay` RRO + `WCNSS_qcom_cfg.ini` (`isAndroidPsEn=1`, `gEnableModulatedDTIM=5`, `gMaxLIModulatedDTIM=10`, `gNthBeaconFilter=100`, `gRArateLimitInterval=600`, `gStaKeepAlivePeriod=60`).

> **Tip for Messaging Apps:** Because Deep Doze engages after 30 seconds of screen-off, set any app that needs instant background notifications to **Settings -> Apps -> [App] -> App battery usage -> Unrestricted** (or enable microG Cloud Messaging).

---

## Installation Guide (Clean Flash)

> **Warning:** Flashing a custom ROM erases your data. Back up everything important before proceeding. An unlocked bootloader is required.

### 1. Download Release Files
From the [Releases](../../releases) page, download:
- `crDroidAndroid-16.0-YYYYMMDD-z2_row-v12.14.zip`
- `recovery.img`
- `RELEASE_SHA256SUMS.txt` (verify checksums before flashing)

### 2. Flash Lineage Recovery
Boot the ZUK Z2 Pro into **Fastboot Mode** (`Volume Down + Power`) and run:
```bash
fastboot flash recovery recovery.img
fastboot reboot recovery
```

### 3. Format Data & Sideload ROM
Inside **Lineage Recovery**:
1. Go to **Factory Reset -> Format data / factory reset -> Format data**.
2. Go back to the main menu and select **Apply Update -> Apply from ADB**.
3. On your PC (USB 2.0 port recommended), run:
```bash
adb sideload crDroidAndroid-16.0-YYYYMMDD-z2_row-v12.14.zip
```
4. Wait for `Install completed with status 0` (the progress bar stopping around `47%` on PC is normal for Lineage Recovery).
5. Select **Reboot system now**.

### 4. Optional: Installing microG
This ROM is **Vanilla** and includes crDroid's built-in automatic Signature Spoofing for official microG:
1. Download the latest official `com.google.android.gms-*.apk` (non-`-hw`) and `com.android.vending-*.apk` from [microG GmsCore Releases](https://github.com/microg/GmsCore/releases).
2. Install both APKs normally (or via `adb install`).
3. Open **Settings -> System -> microG -> Self-Check** to verify permissions and Signature Spoofing.

---

## Reproducing the Build (Google Colab / Linux)

This repository contains the complete, idempotent build configuration:
- [`.repo/local_manifests/roomservice.xml`](.repo/local_manifests/roomservice.xml) — ZUK `lineage-20` trees, `lineage-22.2-caf-msm8996` HALs, and LineageOS `lineage-23.2` Dec 2026 ASB forks.
- [`patches/apply_android16_patches.sh`](patches/apply_android16_patches.sh) — Idempotent forward-port patcher (Linux 4.4 Android 16 bring-up, TrebleDroid no-BPF, SIOF-safe `libhidlbase`, `F_SEAL_FUTURE_WRITE` backport, battery/thermal profile, and genuine `2026-12-01` ASB patches).
- [`generate_keys.sh`](generate_keys.sh) — Generates your own private Android signing keys locally (**never commit `keys/`!**).
- [`build_crdroid_z2_row.ipynb`](build_crdroid_z2_row.ipynb) — End-to-end Google Colab Pro High-RAM build notebook.

### Quick Build Steps
1. Generate your own private signing keys locally:
   ```bash
   ./generate_keys.sh
   ```
2. Upload `keys/`, `.repo/local_manifests/roomservice.xml`, and `patches/apply_android16_patches.sh` to your Google Drive folder (`MyDrive/ZukZ2Pro_ROM/`).
3. Open `build_crdroid_z2_row.ipynb` in Google Colab Pro (High-RAM) and run Cells 1–5.

---

## Credits

- **[crDroid Android](https://crdroid.net/)** — ROM source (`16.0`)
- **[LineageOS](https://lineageos.org/)** — `lineage-23.2` base, December 2026 ASB patches, and `device/zuk/{z2_row,msm8996-common}` + `kernel/zuk/msm8996` trees
- **[TheMuppets](https://github.com/TheMuppets)** — Proprietary vendor blobs for `z2_row` / `msm8996-common`
- **[TrebleDroid](https://github.com/TrebleDroid)** — Legacy Linux 4.4 no-BPF / `ClatCoordinator` compatibility approach
- **Google Antigravity** — AI engineering assistance with Android 16 forward-porting, debugging, SELinux validation, and power optimization
