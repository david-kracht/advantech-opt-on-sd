# Advantech Router `/opt` SD Card Migrator

A highly robust, defensive, and idempotent POSIX shell automation utility that migrates the `/opt` system directory of embedded Linux ARM-based Edge devices (specifically Advantech routers) to an external SD card.

---

## 📖 Project Overview & Purpose

Embedded Edge devices and industrial routers like Advantech models frequently suffer from **severely limited internal flash storage**. Running custom applications, databases, or extensive logging pipelines within the `/opt` directory quickly exhausts the primary flash memory, threatening system stability or leading to flash wear out.

This utility resolves the bottleneck by **safely and transparently migrating the `/opt` directory to an external SD card**.

### Key Architectural Highlights
1. **Self-Extracting Execution (RAM-backed)**: The entire installation is compiled as a `makeself` archive. When executed on the target device, it extracts directly into `/tmp` (`tmpfs` in RAM), running without exhausting the internal flash or creating file-lock collisions.
2. **Double-Mount Architecture**:
   - Level 1: `/dev/mmcblk0p1` mounts to `/mnt/sdcard` (configured to check/format to `ext4` dynamically).
   - Level 2: `/mnt/sdcard/opt_data` is bind-mounted directly to `/opt`.
3. **Idempotency**: All operations (formatting, copying, fstab configuration, services) check target states. Re-running the tool on an already-migrated router completes instantly and cleanly without duplicating entries or copying files again.
4. **Early-Boot Race Condition Prevention**: An early-boot service (`/etc/init.d/opt_sd_wait` symlinked to run at level `S10` inside `rcS.d`) implements a robust hardware detection loop. It polls for the SD block device on startup. If found, it establishes the mounts before subsequent application init scripts run. If it times out, it logs a warning and exits cleanly to prevent a boot lockup.
5. **Defensive Storage Guard Rollback**: The generated rollback script `/root/restore_opt.sh` performs a physical disk storage check. It measures the space needed by the migrated data, adds a **10 MB safety buffer**, and compares it with available root flash space. If restoring would threaten or exhaust the OS storage, the script **aborts immediately without altering mounts**, saving the router from bricking.

---

## 🛠️ File Structure

- `build.sh`: Host-side bundling utility. Fetches `makeself` from GitHub if not present locally, compiles the package, and cleans up.
- `deploy.sh`: Remote orchestration script. Automates building locally, uploading to the target router via `scp`, and executing the installation.
- `src/`:
  - `setup.sh`: The core POSIX shell installation payload executing on the target. Generates init files and `/root/restore_opt.sh`.

---

## 🚀 How It Is Used

### 1. Host-Side Local Compilation
Compile the self-extracting archive directly on your Linux host machine:
```bash
chmod +x build.sh
./build.sh
```
This produces `opt-migrator.run` in the root folder.

### 2. Manual Installation
If you prefer to copy and run the installer manually:
```bash
# 1. Transfer to target router RAM storage
scp opt-migrator.run root@<router-ip>:/tmp/

# 2. Connect to the router
ssh root@<router-ip>

# 3. Make executable and run
chmod +x /tmp/opt-migrator.run
/tmp/opt-migrator.run
```

### 3. Automated Remote Deployment
You can use `deploy.sh` to trigger the build, upload, and remote installation automatically in a single command. It supports SSH parameters:
```bash
chmod +x deploy.sh

# Deploy using standard root authentication
./deploy.sh 192.168.1.1

# Deploy specifying custom port and SSH Identity Key
./deploy.sh -u root -p 2222 -i ~/.ssh/router_key 192.168.1.1
```

---

## 🔄 Rolling Back (Uninstallation)

Should you ever need to uninstall the tool and restore `/opt` back to the internal flash storage, a defensive script is placed directly in `/root/restore_opt.sh`.

Simply log into the router and execute it:
```bash
/root/restore_opt.sh
```

### Safety Features of the Rollback:
- Checks if `/opt` is currently mounted. If not, exits safely immediately.
- Validates the required storage space against the primary flash:
  $$\text{Required Space} = \text{Migrated Data Size} + \text{10 MB Safety Buffer}$$
- If available internal flash space on `/` is **less** than the required space, it aborts the unmount to prevent system crashes due to full flash disks:
  ```text
  ==========================================================
  CRITICAL SAFETY EXCEPTION: INSUFFICIENT FLASH STORAGE SPACE
  ==========================================================
  Restoring the data back to root flash requires 15420 KB.
  Your root partition has only 4096 KB free space.
  Aborting rollback process immediately to prevent device filesystem bricking.
  ```
- If space is sufficient, it safely unmounts `/opt`, copies all data back to the physical `/opt` directory, cleans `/etc/fstab` mappings, and removes the boot initialization script.
