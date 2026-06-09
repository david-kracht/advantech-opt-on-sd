# Advantech Router `/opt` SD Card Migrator

A robust, defensive, and idempotent POSIX shell utility that migrates the `/opt` system directory of embedded Linux ARM-based Advantech routers from internal MTD flash to an external SD card.

---

## Project Overview & Purpose

Advantec industrial routers suffer from severely limited internal flash storage. Running custom applications, Docker containers, databases, or logging pipelines within `/opt` quickly exhausts the primary MTD flash, threatening system stability and accelerating flash wear-out.

This utility resolves the bottleneck by **safely and transparently migrating the `/opt` directory to an external SD card** — without requiring a reboot, without disrupting the boot chain, and with full rollback capability.

---

## Key Architectural Highlights

### 1. Single POSIX sh Script — No Build Step
`opt-sd-migrator.sh` is a plain shell script deployed via `scp`. It runs entirely from `/tmp` (tmpfs/RAM) on the router. No makeself archive, no BusyBox compatibility shims, no external dependencies beyond standard BusyBox applets (`grep`, `awk`, `sed`, `df`, `cp`, `mount`, `umount`, `blkid`). No `expr`, `du`, `tr`, or `cpio` required.

### 2. Double-Mount Architecture
```
/dev/mmcblk0p1        ->  /mnt/sdcard          (SD filesystem, always accessible)
/mnt/sdcard/opt_data  ->  /opt                 (bind mount, replaces MTD)
```
- **Level 1**: SD card mounts persistently at `/mnt/sdcard` with wear-optimized ext4 options: `noatime` (no access-time writes), `data=ordered` (metadata-only journal), `commit=30` (30s flush vs. default 5s), `errors=remount-ro`. Falls back to generic options for ext3.
- **Level 2**: `opt_data/` subfolder bind-mounted to `/opt`. `/mnt/sdcard` remains independently accessible — applications can use other SD paths (e.g. `/mnt/sdcard/docker_data`) alongside the migrated `/opt`.

### 3. Idempotency & Partial-Install Guard
- Detects existing migration by checking `/proc/mounts` for `mmcblk0p1` mounted at `/opt`. Linux reports the underlying block device (not the bind source path) as the mount source for bind mounts — path-string matching would always fail; block device matching is the only reliable method.
- **Partial-install guard**: if the boot script exists but the system has not yet rebooted after install, `install` exits cleanly without duplicating any work.

### 4. Early-Boot Integration (Advantech rc.d)
`rc.sysinit` unconditionally mounts MTD `/opt` (jffs2) at every boot before executing `rc.start/*` in numeric order. The installer places:
- `/etc/rc.d/init.d/opt_sd_mount` — init script
- `/etc/rc.d/rc.start/rc.09.opt_sd_mount` — numbered symlink (slot `rc.09`, before all app modules at `rc.10`+)

Boot sequence with the script installed:
1. `rc.sysinit` mounts MTD `/opt` (jffs2) and creates `/var/www/$MODULE` symlinks
2. `rc.09.opt_sd_mount` runs — polls for `/dev/mmcblk0p1` (up to 30s), mounts SD at `/mnt/sdcard`
3. `umount /opt` — removes the MTD mount placed by `rc.sysinit`
4. `mount --bind /mnt/sdcard/opt_data /opt` — SD replaces MTD
5. Refreshes `/var/www/$MODULE` symlinks from live SD `/opt` (MTD symlinks from step 1 are now stale)
6. `rc.10`+ modules start on the new SD-backed `/opt`

**Fallback on any failure**: boot script exits with code 0, MTD `/opt` remains active. On bind mount failure the MTD device is explicitly re-mounted from `awk /UserFS/ /proc/mtd`.

### 5. Safe Module Management
Before data migration:
- `module stop` gracefully stops all router app modules (Docker, GPS, wadmp_client, etc.)
- Polls `/proc/mounts` for remaining submounts under `/opt/` (overlayfs layers, app SD mounts)
- On timeout (30s): emits a warning listing persistent mounts and continues — `copy_xdev` handles any remaining submounts safely. Modules reporting `failed` on stop when already stopped (e.g. GPS) are not treated as errors.
- After live activation: `module start` restarts all modules. Output is captured to a temp file so background daemons (`dockerd`, `containerd`) do not inherit SSH session FDs and block the connection.

### 6. Filesystem-Boundary-Aware Copy (`copy_xdev`)
All data copies (install and uninstall) use `find -xdev | tar`:
- `find -xdev` stops traversal at every mount-point boundary — `/opt/docker_root`, `/opt/subpath/sd`, and any other submounted directory are **never traversed, never copied**
- Only the empty mount-point directories (as they exist on the source filesystem) are preserved in the destination
- Falls back to `cp -af` if `tar -T` is unavailable

This eliminates circular copy risk and guarantees application-owned persistent mounts under `/opt` are unaffected by any copy.

### 7. Lazy Unmount for Busy `/opt`
If `umount /opt` fails with EBUSY (processes holding open FDs — e.g. a module that failed to stop cleanly), `umount -l` (`MNT_DETACH`) is used:
- Immediately removes the MTD mount from the VFS path namespace
- Existing open FDs retain their MTD references until closed
- New path lookups on `/opt` resolve through the subsequent SD bind mount
- `module start` re-establishes clean FD state for all applications

### 8. Defensive Flash Space Guard (Uninstall)
Before restoring data from SD to MTD flash:

```
Required = SD filesystem used space (df) + 10 MB buffer  <=  MTD flash free (df /)
```

Uses `df` only — no `du`, no `tr`. If space is insufficient the rollback **aborts without touching any mounts** and restarts all modules to keep the system operational.

### 9. Application-Owned Submount Preservation
The SD device cleanup loop (before mounting SD at `/mnt/sdcard`) explicitly skips any SD mounts whose path falls under `$TARGET_DIR/`:

```sh
case "$cur" in
    "$TARGET_DIR"|"$TARGET_DIR"/*) break ;;
esac
```

Mounts like `/opt/subpath/sd` or `/opt/docker_root` are application-owned and must not be dismounted by the migration tool. They are preserved across install and uninstall; `copy_xdev` ensures their content is never included in the copy.

---

## 🛠️ File Structure

---

## File Structure

```
opt-sd-migrator.sh   -- Single self-contained POSIX sh script (install / uninstall / status / help)
deploy.sh            -- Host-side helper: scp + ssh to run opt-sd-migrator.sh on a remote router
```

---

## Device Compatibility & Target System Requirements

Designed and tested for **Advantech ARM-based routers** running BusyBox embedded Linux:

| Requirement | Detail |
|---|---|
| **Boot system** | Advantech custom `rc.d` -- `rc.sysinit` + `/etc/rc.d/rc.start/rc.NN` numbered symlinks |
| **Module manager** | `/etc/rc.d/init.d/module` -- iterates `ls /opt`, calls `/opt/$MODULE/etc/init {start\|stop}` |
| **Factory `/opt` mount** | MTD flash (jffs2), device resolved from `/proc/mtd` `UserFS` entry by `rc.sysinit` at boot |
| **SD card** | `/dev/mmcblk0p1` -- pre-formatted ext3/ext4 recommended; ext4 auto-format available |
| **No `/etc/fstab`** | All mounts managed by `rc.sysinit` and `rc.start` scripts exclusively |
| **`/var` is tmpfs** | `/var/www/$MODULE` symlinks recreated on every boot from `/opt` content by `rc.sysinit` |
| **BusyBox tools** | No `expr`, `du`, `tr`, or `cpio` required -- uses only universally available applets |

> **Note on firmware updates**: If an Advantech firmware update installs new modules to the MTD `/opt` partition after migration, those modules will not be visible on the SD card. Run `opt-sd-migrator.sh uninstall`, apply the update, then re-run `install` to re-migrate.

---

## How It Is Used

### Automated Remote Deployment (from host)
```bash
# Install (migrate /opt to SD)
./deploy.sh 192.168.1.1

# Uninstall (restore /opt to MTD flash)
./deploy.sh 192.168.1.1 uninstall

# Show current /opt mount state
./deploy.sh 192.168.1.1 status

# With custom SSH options
./deploy.sh -u root -p 2222 -i ~/.ssh/router_key 192.168.1.1
```

### Manual Deployment
```bash
scp opt-sd-migrator.sh root@<router-ip>:/tmp/
ssh root@<router-ip> "sh /tmp/opt-sd-migrator.sh install"
```

### Directly on the Router (after install)
The script installs itself to `/root/opt-sd-migrator.sh`:
```bash
/root/opt-sd-migrator.sh install
/root/opt-sd-migrator.sh uninstall
/root/opt-sd-migrator.sh status
/root/opt-sd-migrator.sh help
```

---

## Rolling Back (Uninstallation)

### Full Rollback (with data copy back to flash)
```bash
/root/opt-sd-migrator.sh uninstall
# or from host:
./deploy.sh <router-ip> uninstall
```

Sequence:
1. Verifies SD is mounted at `/opt` (idempotent -- exits cleanly if already in factory state, removes partial-install artifacts)
2. `module stop` -- stops all router app modules, polls for submount teardown
3. Flash space check -- SD `df` used + 10 MB buffer vs. flash `df /` free; aborts without touching mounts if insufficient
4. `umount /opt` -- removes SD bind mount
5. `copy_xdev` -- copies `opt_data/` back to MTD `/opt` (boundary-aware, never crosses submount boundaries)
6. `umount /mnt/sdcard` -- unmounts SD card
7. Removes `/etc/rc.d/init.d/opt_sd_mount` and `/etc/rc.d/rc.start/rc.09.opt_sd_mount`
8. Remounts MTD `/opt` using `awk /UserFS/ /proc/mtd` to locate the correct block device
9. `module start` -- restarts all modules on the restored MTD `/opt`

### Emergency Rollback (symlink removal + reboot -- no data copy)
If the router is unreachable or the rollback script fails:
```bash
rm /etc/rc.d/rc.start/rc.09.opt_sd_mount
reboot
```
`rc.sysinit` unconditionally mounts MTD `/opt` at every boot before running `rc.start/*`. Without the `rc.09` symlink the SD bind mount never executes and the system boots on MTD `/opt` automatically. **SD data is preserved** -- only the SD activation is disabled.

---

## �️ Device Compatibility & Target System Requirements

This utility is designed and tested for **Advantech ARM-based routers** running a BusyBox embedded Linux environment with the following characteristics:

| Requirement | Detail |
|---|---|
| **Boot system** | Advantech custom `rc.d` — `rc.sysinit` + `/etc/rc.d/rc.start/rc.NN` numbered symlinks |
| **Module manager** | `/etc/rc.d/init.d/module` — iterates `ls /opt`, calls `/opt/$MODULE/etc/init {start\|stop}` |
| **Factory `/opt` mount** | MTD flash via jffs2; device resolved from `/proc/mtd` `UserFS` entry at boot |
| **SD card interface** | `/dev/mmcblk0p1` (MMC block device, single partition) |
| **No `/etc/fstab`** | Mounts are managed entirely through `rc.sysinit` and `rc.start` scripts |
| **`/var` is tmpfs** | `/var/www/$MODULE` symlinks are recreated fresh on every boot from `/opt` content |

> **Note on firmware updates**: If a Advantech firmware update installs new modules to the MTD `/opt` partition after migration, those modules will not be visible on the SD card. Run `restore_opt.sh` to revert to MTD, then re-run the installer after the update to re-migrate.

---

## �🚀 How It Is Used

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
- Verifies that `/opt` is currently bind-mounted from the SD card (SD bind signature check in `/proc/mounts`). If not, removes any partial-install artifacts and exits safely.
- Stops all router app modules (`/etc/rc.d/init.d/module stop`) and polls for submount teardown before unmounting.
- Validates the required storage space against the primary flash:
  $$\text{Required Space} = \text{Migrated Data Size} + \text{10 MB Safety Buffer}$$
- If available internal flash space on `/` is **less** than the required space, it aborts and restarts modules to keep the system operational:
  ```text
  ==========================================================
  CRITICAL SAFETY EXCEPTION: INSUFFICIENT FLASH STORAGE SPACE
  ==========================================================
  Requires 15420 KB on flash. Only 4096 KB available.
  Aborting to prevent bricking the device.
  ```
- If space is sufficient, it unmounts `/opt` from SD, copies all data back to the physical `/opt` on MTD flash, remounts MTD `/opt` using the `UserFS` device from `/proc/mtd`, removes the boot script (`/etc/rc.d/init.d/opt_sd_mount`) and its `rc.09` symlink, and restarts all router app modules.
