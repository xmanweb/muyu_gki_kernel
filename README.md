# Xiaomi Pad 7 Pro (`muyu`) GKI Kernel (`android14-6.1`)

Standalone GitHub Actions builder for a kABI-safe **`android14-6.1`** GKI kernel tailored for Xiaomi Pad 7 Pro (`muyu`, PixelOS 17), combining:

- **BakaSU** (`Baka-SU/BakaSU`, `main` branch — built-in GKI root with SUSFS pre-integrated)
- **SUSFS** (`simonpunk/susfs4ksu`, `gki-android14-6.1` branch)
- **Droidspaces-OSS** (`ravindu644/Droidspaces-OSS` — `001.GKI-below-6.12-fix_sysvipc_kabi_6_7_8.patch` + kABI-safe GKI container config fragment)
- **AnyKernel3** flashable zip + raw `Image` artifacts

## Triggering a Build (GitHub Actions)

1. Push this repository to a **public** GitHub repository (4 vCPU / 16 GB RAM, unlimited minutes).
2. Open the **Actions** tab → **Build `android14-6.1` GKI Kernel (muyu)** → **Run workflow**.
3. Choose inputs (defaults are ready to go):
   - `os_patch_level`: `2025-01` (`6.1.118-android14-11` , default),`2025-06` (`6.1.138-android14-11`),  or `2025-09` (`6.1.145-android14-11`)
   - `enable_susfs`: `false`
   - `enable_droidspaces`: `true`
   - `localversion_suffix`: `-g408e3659be33-mi`
4. Download the resulting `AnyKernel3-*.zip` (and raw `Image`) from the workflow run's **Artifacts** section.

## Flashing Safely on `muyu`

1. **Back up first:** Dump your active `boot` and `init_boot` partitions into `backups/` before flashing.
2. **Switching from KSU LKM (`init_boot`) to GKI built-in KSU (`boot`):** Restore the stock unpatched `init_boot.img` so LKM and GKI KernelSU do not conflict.
3. **Flash:** Push the `AnyKernel3-*.zip` to `/sdcard/Misc/` and flash via a kernel flasher (or repack/flash `boot.img` via fastboot).
4. **Post-boot checks:**
   - Verify `uname -a` and `dmesg | grep -i "disagrees about version of symbol"` (must be empty).
   - Install the matching **SUSFS userspace module** in KernelSU Next Manager and keep **"Hide sus mounts for all processes"** **disabled** (required by Droidspaces-OSS).
   - Run `droidspaces check` (or *Settings → Requirements → Check Requirements* in the Droidspaces app).

## kABI Note

`CONFIG_CFS_BANDWIDTH` (`--cpus`) and `CONFIG_CGROUP_PIDS` (`--pids-limit`) are intentionally omitted to preserve GKI `MODVERSIONS` CRCs for stock `vendor_dlkm` modules.
