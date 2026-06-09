#!/bin/sh
# ==============================================================================
# opt-sd-migrator.sh — Advantech Router /opt SD Card Migration Utility
# ==============================================================================
#
# SYNOPSIS
#   opt-sd-migrator.sh <command>
#
# COMMANDS
#   install     Migrate /opt from internal MTD flash to SD card.
#               Stops all router app modules, copies /opt content to the SD card,
#               installs an early-boot script (rc.09) that replaces the MTD mount
#               with an SD bind mount on every subsequent boot, and activates the
#               SD mount immediately without requiring a reboot.
#               Installs this script to /root/opt-sd-migrator.sh for local use.
#
#   uninstall   Restore /opt to internal MTD flash (full rollback).
#               Stops all modules, validates available flash space (migrated data
#               size + 10 MB safety buffer), copies data back to MTD flash,
#               removes the boot script and rc.09 symlink, and remounts the
#               original MTD /opt partition.
#
#   status      Show current /opt mount state, SD card presence, and boot script.
#
#   help        Show this help text.
#
# REQUIREMENTS
#   Target device : Advantech ARM router (BusyBox embedded Linux)
#   Boot system   : /etc/rc.d/init.d/ + /etc/rc.d/rc.start/ (Advantech rc.d)
#   Factory /opt  : MTD flash (jffs2), mounted by rc.sysinit via /proc/mtd UserFS
#   SD card       : /dev/mmcblk0p1 — pre-formatted ext3/ext4 recommended
#   No /etc/fstab : mounts managed entirely by rc.sysinit and rc.start scripts
#   Tools needed  : grep, awk, dd, cp, mount, umount (all standard BusyBox)
#
# DEPLOYMENT FROM HOST
#   scp opt-sd-migrator.sh root@<router-ip>:/tmp/
#   ssh root@<router-ip> "sh /tmp/opt-sd-migrator.sh install"
#
# ROLLBACK FROM ROUTER (after install)
#   /root/opt-sd-migrator.sh uninstall
#
# EMERGENCY ROLLBACK (boot-level, no data copy)
#   Removes the rc.09 symlink and reboots. rc.sysinit remounts MTD /opt
#   automatically on the next boot. SD data is preserved.
#   rm /etc/rc.d/rc.start/rc.09.opt_sd_mount && reboot
#
# NOTES
#   - 'install' on an already-migrated router exits immediately (idempotent).
#   - 'uninstall' on a factory-state router exits immediately (idempotent).
#   - The 10 MB flash safety buffer prevents bricking from insufficient MTD space.
#   - On SD timeout at boot, the system falls back to MTD /opt automatically.
#   - A copy of this script is always available at /root/opt-sd-migrator.sh.
# ==============================================================================

set -eu

# ==============================================================================
# CONFIGURATION
# ==============================================================================
SD_BLOCK_DEVICE="/dev/mmcblk0p1"       # Target SD card block device partition
SD_MOUNT_POINT="/mnt/sdcard"           # Persistent SD card mount point
SD_OPT_FOLDER="opt_data"              # Folder on SD containing migrated /opt
TARGET_DIR="/opt"                      # Directory being replaced
INIT_SCRIPT_NAME="opt_sd_mount"       # Boot script filename
INIT_D_DIR="/etc/rc.d/init.d"         # Advantech init script directory
RC_START_DIR="/etc/rc.d/rc.start"     # Advantech numbered boot symlink directory
RC_LINK_NAME="rc.09.opt_sd_mount"     # rc.09 runs before all router apps (rc.10+)
MODULE_INIT="/etc/rc.d/init.d/module" # Router app manager: start/stop all /opt modules
WAIT_TIMEOUT=30                        # Seconds to poll for SD device or submount teardown
SELF_INSTALL_PATH="/root/opt-sd-migrator.sh"  # Where this script is installed on the router

SD_OPT_PATH="$SD_MOUNT_POINT/$SD_OPT_FOLDER"
# ==============================================================================

# Check if a path is an active mount point
is_mounted() {
    grep -q "[[:space:]]$1[[:space:]]" /proc/mounts 2>/dev/null
}

# Filesystem-boundary-aware copy: stays within the source filesystem.
# Uses find -xdev + tar to skip any submounted directories (e.g. /opt/geopraevent/sd,
# /opt/docker_root). Falls back to cp -af if tar does not support -T.
copy_xdev() {
    _src="$1"
    _dst="$2"
    _list="/tmp/xdev_list_$$"
    ( cd "$_src" && find . -xdev > "$_list" 2>/dev/null ) || true
    if [ -s "$_list" ] && \
       ( cd "$_src" && tar cf - -T "$_list" 2>/dev/null ) | \
       ( cd "$_dst" && tar xpf - 2>/dev/null ); then
        rm -f "$_list"
    else
        rm -f "$_list"
        echo "  (tar -T unavailable — falling back to cp -af)"
        cp -af "$_src"/.  "$_dst/"
    fi
}

# ==============================================================================
# STATUS
# ==============================================================================
cmd_status() {
    echo "======================================================================"
    echo "  /opt SD Migration Status"
    echo "======================================================================"

    if grep -q "^${SD_BLOCK_DEVICE}[[:space:]]${TARGET_DIR}[[:space:]]" /proc/mounts 2>/dev/null; then
        MTD_DEV=$(grep "[[:space:]]${TARGET_DIR}[[:space:]]" /proc/mounts | awk '{print $1}' | head -n1)
        echo "  /opt state:   MIGRATED — SD card active ($MTD_DEV)"
        echo "  bind source:  $SD_OPT_PATH"
    elif grep -q "[[:space:]]${TARGET_DIR}[[:space:]]" /proc/mounts 2>/dev/null; then
        MTD_DEV=$(grep "[[:space:]]${TARGET_DIR}[[:space:]]" /proc/mounts | awk '{print $1}' | head -n1)
        echo "  /opt state:   FACTORY — MTD flash active ($MTD_DEV)"
    else
        echo "  /opt state:   NOT MOUNTED"
    fi

    if [ -b "$SD_BLOCK_DEVICE" ]; then
        echo "  SD device:    $SD_BLOCK_DEVICE (present)"
    else
        echo "  SD device:    $SD_BLOCK_DEVICE (not found)"
    fi

    if is_mounted "$SD_MOUNT_POINT"; then
        echo "  SD mount:     $SD_MOUNT_POINT (mounted)"
    else
        echo "  SD mount:     $SD_MOUNT_POINT (not mounted)"
    fi

    if [ -f "$INIT_D_DIR/$INIT_SCRIPT_NAME" ]; then
        echo "  Boot script:  $INIT_D_DIR/$INIT_SCRIPT_NAME (installed)"
    else
        echo "  Boot script:  not installed"
    fi

    if [ -L "$RC_START_DIR/$RC_LINK_NAME" ]; then
        echo "  Boot symlink: $RC_START_DIR/$RC_LINK_NAME (active)"
    else
        echo "  Boot symlink: not present"
    fi

    echo "======================================================================"
}

# ==============================================================================
# HELP
# ==============================================================================
cmd_help() {
    sed -n '/^# SYNOPSIS/,/^# ===/{ /^# ===/d; s/^# \{0,1\}//; p }' "$0"
}

# ==============================================================================
# INSTALL
# ==============================================================================
cmd_install() {
    echo "=============================================================================="
    echo "Starting /opt SD Card Migration"
    echo "=============================================================================="

    # 1. Idempotency
    # /proc/mounts shows the underlying block device as mount source for bind mounts,
    # not the bind source path. Check for SD_BLOCK_DEVICE mounted at TARGET_DIR.
    if grep -q "^${SD_BLOCK_DEVICE}[[:space:]]${TARGET_DIR}[[:space:]]" /proc/mounts 2>/dev/null; then
        echo "NOTICE: $TARGET_DIR already served from SD ($SD_BLOCK_DEVICE)."
        echo "Migration already applied. Nothing to do."
        exit 0
    fi
    if [ -f "$INIT_D_DIR/$INIT_SCRIPT_NAME" ]; then
        echo "NOTICE: Boot script already installed at $INIT_D_DIR/$INIT_SCRIPT_NAME."
        echo "Migration complete, pending reboot activation. Nothing to do."
        exit 0
    fi

    # 2. Block device validation and optional format
    if [ ! -b "$SD_BLOCK_DEVICE" ]; then
        echo "ERROR: SD block device '$SD_BLOCK_DEVICE' not found." >&2
        exit 1
    fi

    has_fs=0
    if type blkid >/dev/null 2>&1; then
        if blkid "$SD_BLOCK_DEVICE" >/dev/null 2>&1; then
            has_fs=1
        fi
    else
        tmp_chk="/tmp/chk_sd_$$"
        mkdir -p "$tmp_chk"
        if mount -o ro "$SD_BLOCK_DEVICE" "$tmp_chk" >/dev/null 2>&1; then
            has_fs=1
            umount "$tmp_chk" 2>/dev/null
        fi
        rmdir "$tmp_chk" 2>/dev/null
    fi

    if [ "$has_fs" -eq 0 ]; then
        echo "No filesystem on $SD_BLOCK_DEVICE. Formatting..."
        if type mkfs.ext4 >/dev/null 2>&1; then
            mkfs.ext4 "$SD_BLOCK_DEVICE" || { echo "ERROR: mkfs.ext4 failed." >&2; exit 1; }
        elif type mke2fs >/dev/null 2>&1; then
            mke2fs -t ext4 "$SD_BLOCK_DEVICE" 2>/dev/null || \
            mke2fs "$SD_BLOCK_DEVICE" || { echo "ERROR: mke2fs failed." >&2; exit 1; }
        else
            echo "ERROR: No format tool found (mkfs.ext4/mke2fs)." >&2
            echo "Pre-format $SD_BLOCK_DEVICE manually (ext3/ext4) and re-run." >&2
            exit 1
        fi
        echo "SD card formatted."
    else
        echo "Filesystem detected on $SD_BLOCK_DEVICE. Skipping format."
    fi

    # 3. Stop router app modules to release /opt submounts
    echo "Stopping router app modules..."
    if [ -x "$MODULE_INIT" ]; then
        "$MODULE_INIT" stop || true
        count=0
        while grep -q " ${TARGET_DIR}/" /proc/mounts 2>/dev/null; do
            count=$((count + 1))
            if [ "$count" -ge "$WAIT_TIMEOUT" ]; then
                echo "WARNING: Submounts still active after ${WAIT_TIMEOUT}s — proceeding with boundary-aware copy."
                grep " ${TARGET_DIR}/" /proc/mounts 2>/dev/null | awk '{print "  persists: " $2}' || true
                break
            fi
            sleep 1
        done
        echo "Module stop complete."
    else
        echo "NOTICE: $MODULE_INIT not found. Skipping module stop."
    fi

    # 4. Mount SD card
    # Unmount SD from residual mount points — but only those OUTSIDE $TARGET_DIR/.
    # Mounts under $TARGET_DIR/ (e.g. /opt/geopraevent/sd) are managed by the
    # system or modules and must not be disturbed; copy_xdev will skip them.
    while grep -q "^${SD_BLOCK_DEVICE} " /proc/mounts 2>/dev/null; do
        cur=$(grep "^${SD_BLOCK_DEVICE} " /proc/mounts | awk '{print $2}' | head -n1)
        if [ "$cur" = "$SD_MOUNT_POINT" ]; then
            break
        fi
        # Skip mounts that live under TARGET_DIR — leave them to the system
        case "$cur" in
            "$TARGET_DIR"|"$TARGET_DIR"/*)
                break ;;
        esac
        echo "Unmounting orphaned SD mount $cur..."
        umount "$cur" 2>/dev/null || { echo "ERROR: Cannot unmount $cur." >&2; exit 1; }
    done

    mkdir -p "$SD_MOUNT_POINT"
    if ! is_mounted "$SD_MOUNT_POINT"; then
        echo "Mounting $SD_BLOCK_DEVICE to $SD_MOUNT_POINT..."
        if ! mount -t ext4 -o noatime,data=ordered,commit=30,errors=remount-ro \
                "$SD_BLOCK_DEVICE" "$SD_MOUNT_POINT" 2>/dev/null; then
            mount -o noatime,errors=remount-ro "$SD_BLOCK_DEVICE" "$SD_MOUNT_POINT" || {
                echo "ERROR: Cannot mount SD card." >&2
                exit 1
            }
        fi
    fi
    mkdir -p "$SD_OPT_PATH"

    # 5. Data migration
    echo "Copying $TARGET_DIR -> $SD_OPT_PATH (filesystem-boundary-aware)..."
    copy_xdev "$TARGET_DIR" "$SD_OPT_PATH"
    echo "Data copy complete."

    # 6. Install early-boot script (Advantech rc.d)
    INIT_SCRIPT="$INIT_D_DIR/$INIT_SCRIPT_NAME"
    echo "Installing boot script: $INIT_SCRIPT"

    cat > "$INIT_SCRIPT" << EOF
#!/bin/sh
# ==============================================================================
# Early-Boot SD Card Mount Script (Advantech rc.d, slot rc.09)
# Generated by opt-sd-migrator.sh install -- do not edit manually.
# Remove $RC_START_DIR/$RC_LINK_NAME and reboot to revert to MTD /opt.
# ==============================================================================
SD_BLOCK_DEVICE="$SD_BLOCK_DEVICE"
SD_MOUNT_POINT="$SD_MOUNT_POINT"
SD_OPT_PATH="$SD_OPT_PATH"
TARGET_DIR="$TARGET_DIR"
WAIT_TIMEOUT=$WAIT_TIMEOUT

case "\$1" in
    start)
        echo "opt_sd_mount: Waiting for \$SD_BLOCK_DEVICE..."
        count=0
        while [ "\$count" -lt "\$WAIT_TIMEOUT" ]; do
            [ -b "\$SD_BLOCK_DEVICE" ] && break
            sleep 1
            count=\$(( \$count + 1 ))
        done

        if [ ! -b "\$SD_BLOCK_DEVICE" ]; then
            echo "opt_sd_mount: WARNING: SD not found after \${WAIT_TIMEOUT}s. Using MTD /opt."
            type logger >/dev/null 2>&1 && logger -t opt_sd_mount "SD timeout, MTD /opt fallback"
            exit 0
        fi

        mkdir -p "\$SD_MOUNT_POINT"
        if ! grep -q "[[:space:]]\$SD_MOUNT_POINT[[:space:]]" /proc/mounts 2>/dev/null; then
            echo "opt_sd_mount: Mounting \$SD_BLOCK_DEVICE..."
            if ! mount -t ext4 -o noatime,data=ordered,commit=30,errors=remount-ro \
                    "\$SD_BLOCK_DEVICE" "\$SD_MOUNT_POINT" 2>/dev/null; then
                mount -o noatime,errors=remount-ro "\$SD_BLOCK_DEVICE" "\$SD_MOUNT_POINT" || {
                    echo "opt_sd_mount: ERROR: Cannot mount SD. Using MTD /opt."
                    exit 0
                }
            fi
        fi

        if [ ! -d "\$SD_OPT_PATH" ]; then
            echo "opt_sd_mount: ERROR: \$SD_OPT_PATH missing. Using MTD /opt."
            exit 0
        fi

        echo "opt_sd_mount: Replacing MTD /opt with SD bind mount..."
        umount "\$TARGET_DIR" 2>/dev/null || true
        if ! mount --bind "\$SD_OPT_PATH" "\$TARGET_DIR"; then
            echo "opt_sd_mount: ERROR: bind mount failed. Restoring MTD /opt..."
            MTDDEV=\$(awk -F: '/UserFS/{gsub("mtd","/dev/mtdblock",\$1);print \$1}' /proc/mtd 2>/dev/null)
            [ -n "\$MTDDEV" ] && mount -t jffs2 "\$MTDDEV" "\$TARGET_DIR" 2>/dev/null || true
            exit 0
        fi

        for MODULE in \$(ls "\$TARGET_DIR" 2>/dev/null); do
            ln -sf "\$TARGET_DIR/\$MODULE/www" "/var/www/\$MODULE" 2>/dev/null || true
        done

        echo "opt_sd_mount: SD /opt active."
        ;;
    stop)
        ;;
    *)
        echo "Usage: \$0 {start|stop}"
        exit 1
        ;;
esac
EOF

    chmod 755 "$INIT_SCRIPT"
    ln -sf "$INIT_SCRIPT" "$RC_START_DIR/$RC_LINK_NAME"
    echo "Boot symlink created: $RC_START_DIR/$RC_LINK_NAME"

    # 7. Live activation (no reboot required)
    echo "Activating SD /opt mount live..."
    if is_mounted "$TARGET_DIR"; then
        if ! umount "$TARGET_DIR" 2>/dev/null; then
            # Lazy unmount: detaches mount from path immediately.
            # Processes with open FDs under /opt (e.g. modules that failed to stop)
            # retain their existing references; new accesses resolve to the SD bind mount.
            echo "Standard umount busy — using lazy detach (umount -l)..."
            umount -l "$TARGET_DIR" || { echo "ERROR: Cannot detach MTD $TARGET_DIR." >&2; exit 1; }
        fi
    fi
    mount --bind "$SD_OPT_PATH" "$TARGET_DIR" || {
        echo "ERROR: Live bind mount failed." >&2
        exit 1
    }
    echo "Live: $SD_OPT_PATH -> $TARGET_DIR"

    # Restart router app modules on SD-backed /opt
    # Output is captured to a temp file first: background daemons started by module start
    # (dockerd, containerd, etc.) must not inherit the SSH session stdout/stderr FDs,
    # otherwise the SSH connection hangs waiting for those daemons to exit.
    echo "Restarting router app modules..."
    if [ -x "$MODULE_INIT" ]; then
        _log="/tmp/module_start_$$.log"
        "$MODULE_INIT" start >"$_log" 2>&1 || true
        cat "$_log"
        rm -f "$_log"
    fi

    # 8. Install this script on the router for local uninstall access
    cp "$0" "$SELF_INSTALL_PATH"
    chmod +x "$SELF_INSTALL_PATH"

    echo "=============================================================================="
    echo "MIGRATION COMPLETE"
    echo "  /opt is now served from SD:   $SD_OPT_PATH"
    echo "  SD card accessible at:        $SD_MOUNT_POINT"
    echo "  Rollback:                     $SELF_INSTALL_PATH uninstall"
    echo "  Emergency (symlink + reboot): rm $RC_START_DIR/$RC_LINK_NAME && reboot"
    echo "=============================================================================="
}

# ==============================================================================
# UNINSTALL
# ==============================================================================
cmd_uninstall() {
    echo "=============================================================================="
    echo "Starting /opt Rollback: SD Card -> MTD Flash"
    echo "=============================================================================="

    # 1. Idempotency: verify SD is mounted at TARGET_DIR
    if ! grep -q "^${SD_BLOCK_DEVICE}[[:space:]]${TARGET_DIR}[[:space:]]" /proc/mounts 2>/dev/null; then
        echo "NOTICE: $TARGET_DIR is not served from SD. Already in factory state."
        rm -f "$INIT_D_DIR/$INIT_SCRIPT_NAME" "$RC_START_DIR/$RC_LINK_NAME" 2>/dev/null || true
        exit 0
    fi

    # 2. Stop router app modules to release submounts
    echo "Stopping router app modules..."
    if [ -x "$MODULE_INIT" ]; then
        "$MODULE_INIT" stop || true
        count=0
        while grep -q " ${TARGET_DIR}/" /proc/mounts 2>/dev/null; do
            count=$((count + 1))
            if [ "$count" -ge "$WAIT_TIMEOUT" ]; then
                echo "WARNING: Submounts still active after ${WAIT_TIMEOUT}s — proceeding with boundary-aware copy."
                grep " ${TARGET_DIR}/" /proc/mounts 2>/dev/null | awk '{print "  persists: " $2}' || true
                break
            fi
            sleep 1
        done
    fi

    # 3. Flash space safety check
    echo "Checking available flash space..."
    if [ ! -d "$SD_OPT_PATH" ]; then
        echo "ERROR: $SD_OPT_PATH not found on SD card." >&2
        exit 1
    fi

    # Use df on the SD mount point as upper-bound for required flash space.
    # (du is not available on all BusyBox builds; df used space is a safe overestimate)
    required_kb=$(df -k "$SD_MOUNT_POINT" | awk 'NR==2{print $3}')
    buffer_kb=10240
    needed_kb=$((required_kb + buffer_kb))

    # Extract available KB on / — awk only, no tr
    avail_kb=$(df -k / | awk 'NR==2{print $4}')
    # Sanitize: strip any non-numeric chars (e.g. trailing whitespace variants)
    avail_kb=$(echo "$avail_kb" | awk '{gsub(/[^0-9]/,""); print}')

    if [ -z "$avail_kb" ] || [ "$avail_kb" -eq 0 ] 2>/dev/null; then
        echo "ERROR: Cannot determine flash free space." >&2
        exit 1
    fi

    echo "  Required:  $needed_kb KB  (data: $required_kb KB + 10 MB buffer)"
    echo "  Available: $avail_kb KB on /"

    if [ "$avail_kb" -lt "$needed_kb" ]; then
        echo "======================================================" >&2
        echo "CRITICAL: INSUFFICIENT FLASH SPACE — ABORTING" >&2
        echo "======================================================" >&2
        echo "Need $needed_kb KB, only $avail_kb KB free on flash." >&2
        echo "Free up space on MTD flash before retrying uninstall." >&2
        if [ -x "$MODULE_INIT" ]; then "$MODULE_INIT" start || true; fi
        exit 1
    fi

    # 4. Unmount SD bind mount from /opt
    echo "Unmounting SD bind from $TARGET_DIR..."
    umount "$TARGET_DIR" || {
        echo "ERROR: Cannot unmount $TARGET_DIR." >&2
        if [ -x "$MODULE_INIT" ]; then "$MODULE_INIT" start || true; fi
        exit 1
    }

    # 5. Copy data back to MTD flash
    echo "Restoring data to MTD flash (filesystem-boundary-aware)..."
    copy_xdev "$SD_OPT_PATH" "$TARGET_DIR" || {
        echo "ERROR: Data restore failed." >&2
        mount --bind "$SD_OPT_PATH" "$TARGET_DIR" 2>/dev/null || true
        if [ -x "$MODULE_INIT" ]; then "$MODULE_INIT" start || true; fi
        exit 1
    }

    # 6. Unmount SD card
    umount "$SD_MOUNT_POINT" 2>/dev/null || true

    # 7. Remove boot script and rc.start symlink
    rm -f "$INIT_D_DIR/$INIT_SCRIPT_NAME" "$RC_START_DIR/$RC_LINK_NAME"
    echo "Boot script and symlink removed."

    # 8. Remount MTD /opt using UserFS entry from /proc/mtd
    echo "Remounting MTD /opt..."
    MTDDEV=$(awk -F: '/UserFS/{gsub("mtd","/dev/mtdblock",$1);print $1}' /proc/mtd 2>/dev/null)
    if [ -z "$MTDDEV" ]; then
        echo "ERROR: Cannot find MTD UserFS device in /proc/mtd." >&2
        echo "Reboot to restore factory /opt mount automatically." >&2
        if [ -x "$MODULE_INIT" ]; then "$MODULE_INIT" start || true; fi
        exit 1
    fi
    mount -t jffs2 "$MTDDEV" "$TARGET_DIR" || {
        echo "ERROR: Cannot remount MTD $MTDDEV on $TARGET_DIR." >&2
        if [ -x "$MODULE_INIT" ]; then "$MODULE_INIT" start || true; fi
        exit 1
    }
    echo "MTD /opt restored from $MTDDEV."

    # 9. Restart modules on restored MTD /opt
    if [ -x "$MODULE_INIT" ]; then
        _log="/tmp/module_start_$$.log"
        "$MODULE_INIT" start >"$_log" 2>&1 || true
        cat "$_log"
        rm -f "$_log"
    fi

    echo "=============================================================================="
    echo "ROLLBACK COMPLETE. /opt is restored to internal MTD flash."
    echo "=============================================================================="
}

# ==============================================================================
# DISPATCH
# ==============================================================================
COMMAND="${1:-help}"
case "$COMMAND" in
    install)            cmd_install   ;;
    uninstall|restore)  cmd_uninstall ;;
    status)             cmd_status    ;;
    help|--help|-h)     cmd_help      ;;
    *)
        echo "ERROR: Unknown command '$COMMAND'." >&2
        echo "Run '$(basename "$0") help' for usage." >&2
        exit 1
        ;;
esac
