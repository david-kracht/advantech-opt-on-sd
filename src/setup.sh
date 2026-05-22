#!/bin/sh
# ==============================================================================
# Setup Script: Idempotent /opt to SD Card Migration for BusyBox Embedded Linux
# ==============================================================================
# This script is designed to run safely from a tmpfs (RAM) makeself payload.
# It uses strict error handling (set -eu) and POSIX-compliant syntax.
# ==============================================================================

set -eu

# ==========================================
# CONFIGURATION CONSTANTS
# ==========================================
SD_BLOCK_DEVICE="/dev/mmcblk0p1"  # Target SD card hardware block device partition
SD_MOUNT_POINT="/mnt/sdcard"      # Mount point for the primary SD card filesystem
SD_OPT_FOLDER="opt_data"          # Folder on SD card containing the migrated /opt content
TARGET_DIR="/opt"                  # Original system directory being replaced
INIT_SCRIPT_NAME="S10opt_sd_mount" # Early-boot symlink filename in rcS.d
WAIT_TIMEOUT=10                    # Seconds to wait for SD block device during early-boot
# ==========================================

echo "=============================================================================="
echo "Starting /opt SD Card Migration Utility"
echo "=============================================================================="

# Helper function to check if a directory is an active mountpoint
is_mounted() {
    # 0 = mounted, 1 = not mounted
    if command -v mountpoint >/dev/null 2>&1; then
        mountpoint -q "$1"
        return $?
    fi
    # Fallback to checking active mount tables in /proc/mounts and /etc/mtab
    if grep -q "[[:space:]]$1[[:space:]]" /proc/mounts 2>/dev/null; then
        return 0
    fi
    if grep -q "[[:space:]]$1[[:space:]]" /etc/mtab 2>/dev/null; then
        return 0
    fi
    return 1
}

# ------------------------------------------------------------------------------
# 1. Idempotency Check
# ------------------------------------------------------------------------------
if is_mounted "$TARGET_DIR"; then
    echo "NOTICE: $TARGET_DIR is already configured as an active mountpoint."
    echo "System migration has already been applied. Exiting cleanly (Idempotent)."
    exit 0
fi

# ------------------------------------------------------------------------------
# 2. Block Device Validation & Filesystem Formatting
# ------------------------------------------------------------------------------
if [ ! -b "$SD_BLOCK_DEVICE" ]; then
    echo "ERROR: SD block device '$SD_BLOCK_DEVICE' does not exist or is not a block device." >&2
    echo "Please insert the SD card and try again." >&2
    exit 1
fi

has_fs=0
if command -v blkid >/dev/null 2>&1; then
    if blkid "$SD_BLOCK_DEVICE" >/dev/null 2>&1; then
        has_fs=1
    fi
else
    # Fallback: Attempt a temporary read-only mount to check filesystem validity
    tmp_chk_mnt="/tmp/chk_sd_$$"
    mkdir -p "$tmp_chk_mnt"
    if mount -o ro "$SD_BLOCK_DEVICE" "$tmp_chk_mnt" >/dev/null 2>&1; then
        has_fs=1
        umount "$tmp_chk_mnt" 2>/dev/null
    fi
    rmdir "$tmp_chk_mnt" 2>/dev/null
fi

if [ "$has_fs" -eq 0 ]; then
    echo "No valid filesystem detected on $SD_BLOCK_DEVICE. Formatting to ext4..."
    if ! command -v mkfs.ext4 >/dev/null 2>&1; then
        echo "ERROR: 'mkfs.ext4' not found on the system. Cannot format SD card." >&2
        exit 1
    fi
    if ! mkfs.ext4 "$SD_BLOCK_DEVICE"; then
        echo "ERROR: Failed to format $SD_BLOCK_DEVICE to ext4." >&2
        exit 1
    fi
    echo "Successfully formatted SD card to ext4."
else
    echo "Existing filesystem detected on $SD_BLOCK_DEVICE. Skipping formatting."
fi

# ------------------------------------------------------------------------------
# 3. Mount SD Card and Verify Directory Structure
# ------------------------------------------------------------------------------
# Ensure the primary SD card mount point directory exists
if [ ! -d "$SD_MOUNT_POINT" ]; then
    mkdir -p "$SD_MOUNT_POINT"
fi

# Mount the SD card if not already mounted
if ! is_mounted "$SD_MOUNT_POINT"; then
    echo "Mounting SD partition $SD_BLOCK_DEVICE to $SD_MOUNT_POINT..."
    if ! mount "$SD_BLOCK_DEVICE" "$SD_MOUNT_POINT"; then
        # Try explicitly defining ext4 filesystem type
        if ! mount -t ext4 "$SD_BLOCK_DEVICE" "$SD_MOUNT_POINT"; then
            echo "ERROR: Failed to mount $SD_BLOCK_DEVICE to $SD_MOUNT_POINT." >&2
            exit 1
        fi
    fi
fi

# Ensure our target folder on the SD card exists
SD_OPT_PATH="$SD_MOUNT_POINT/$SD_OPT_FOLDER"
if [ ! -d "$SD_OPT_PATH" ]; then
    mkdir -p "$SD_OPT_PATH"
fi

# ------------------------------------------------------------------------------
# 4. Data Migration
# ------------------------------------------------------------------------------
echo "Migrating system files from $TARGET_DIR to SD storage ($SD_OPT_PATH)..."
# Use 'cp -a' to securely preserve structure, permissions, ownership, and symlinks.
# The trailing '/.' ensures hidden files are copied, and standard recursive copy behavior.
if ! cp -a "$TARGET_DIR"/. "$SD_OPT_PATH/"; then
    echo "ERROR: Failed to migrate data to SD storage." >&2
    exit 1
fi
echo "Data migration completed successfully."

# ------------------------------------------------------------------------------
# 5. Idempotent /etc/fstab Configuration
# ------------------------------------------------------------------------------
echo "Configuring /etc/fstab entries..."
cp /etc/fstab /etc/fstab.bak

sd_fstab_entry="$SD_BLOCK_DEVICE $SD_MOUNT_POINT ext4 defaults,nofail 0 2"
bind_fstab_entry="$SD_OPT_PATH $TARGET_DIR none bind,nofail 0 0"

# Inject SD card filesystem mount if not already present
if ! grep -q "[[:space:]]${SD_MOUNT_POINT}[[:space:]]" /etc/fstab 2>/dev/null; then
    echo "Appending SD card partition mount to /etc/fstab"
    echo "$sd_fstab_entry" >> /etc/fstab
else
    echo "Fstab entry for $SD_MOUNT_POINT already exists. Skipping."
fi

# Inject bind mount if not already present
if ! grep -q "[[:space:]]${TARGET_DIR}[[:space:]]" /etc/fstab 2>/dev/null; then
    echo "Appending bind mount to /etc/fstab"
    echo "$bind_fstab_entry" >> /etc/fstab
else
    echo "Fstab entry for $TARGET_DIR already exists. Skipping."
fi

# ------------------------------------------------------------------------------
# 6. Early-Boot Race Condition Resolution (SysVinit setup)
# ------------------------------------------------------------------------------
INIT_SCRIPT="/etc/init.d/opt_sd_wait"
echo "Generating early-boot synchronization service at $INIT_SCRIPT..."

cat << EOF > "$INIT_SCRIPT"
#!/bin/sh
# ==============================================================================
# Early-Boot SD Card Wait Script (SysVinit)
# ==============================================================================
# Wait up to a timeout limit for SD block devices to initialize before mounting
# dependent applications.
# ==============================================================================

case "\$1" in
    start)
        echo "Checking for SD block device $SD_BLOCK_DEVICE..."
        count=0
        while [ "\$count" -lt $WAIT_TIMEOUT ]; do
            if [ -b "$SD_BLOCK_DEVICE" ]; then
                echo "SD block device found!"
                break
            fi
            sleep 1
            count=\$((\$count + 1))
        done

        if [ ! -b "$SD_BLOCK_DEVICE" ]; then
            echo "WARNING: SD block device $SD_BLOCK_DEVICE not found after $WAIT_TIMEOUT seconds."
            if command -v logger >/dev/null 2>&1; then
                logger -t "opt_sd_wait" "WARNING: SD block device $SD_BLOCK_DEVICE timed out on boot."
            fi
            exit 0
        fi

        echo "SD partition detected. Mounting SD card..."
        mount "$SD_MOUNT_POINT"
        echo "Applying bind-mount to $TARGET_DIR..."
        mount "$TARGET_DIR"
        ;;
    stop)
        # No-op on shutdown
        ;;
    *)
        echo "Usage: \$0 {start|stop}"
        exit 1
        ;;
esac
EOF

chmod 755 "$INIT_SCRIPT"

# Link to early-boot S10 location (running before standard apps)
mkdir -p /etc/rcS.d
ln -sf "$INIT_SCRIPT" "/etc/rcS.d/$INIT_SCRIPT_NAME"
echo "SysVinit symlink created at /etc/rcS.d/$INIT_SCRIPT_NAME."

# ------------------------------------------------------------------------------
# 7. Live Application (Immediate mount without reboot)
# ------------------------------------------------------------------------------
if ! is_mounted "$TARGET_DIR"; then
    echo "Applying live bind-mount immediately..."
    if ! mount "$TARGET_DIR"; then
        # Fallback to explicit mount if fstab has not reloaded
        if ! mount --bind "$SD_OPT_PATH" "$TARGET_DIR"; then
            echo "ERROR: Failed to apply live bind mount to $TARGET_DIR." >&2
            exit 1
        fi
    fi
    echo "Live mount applied successfully."
fi

# ------------------------------------------------------------------------------
# 8. Rollback Script Generation
# ------------------------------------------------------------------------------
RESTORE_SCRIPT="/root/restore_opt.sh"
echo "Generating defensive rollback restore script at $RESTORE_SCRIPT..."

cat << EOF > "$RESTORE_SCRIPT"
#!/bin/sh
# ==============================================================================
# Defensive Rollback Script: Restore /opt to Internal Flash Storage
# ==============================================================================
# Checks flash size restrictions using a 10MB safety margin before unmounting
# to prevent breaking the operating system filesystem.
# ==============================================================================

set -eu

# Injected parameters from migration setup
SD_BLOCK_DEVICE="$SD_BLOCK_DEVICE"
SD_MOUNT_POINT="$SD_MOUNT_POINT"
SD_OPT_FOLDER="$SD_OPT_FOLDER"
TARGET_DIR="$TARGET_DIR"
INIT_SCRIPT_NAME="$INIT_SCRIPT_NAME"

is_mounted() {
    if command -v mountpoint >/dev/null 2>&1; then
        mountpoint -q "\$1"
        return \$?
    fi
    if grep -q "[[:space:]]\$1[[:space:]]" /proc/mounts 2>/dev/null; then
        return 0
    fi
    if grep -q "[[:space:]]\$1[[:space:]]" /etc/mtab 2>/dev/null; then
        return 0
    fi
    return 1
}

# 1. Clean Exit Check
if ! is_mounted "\$TARGET_DIR"; then
    echo "\$TARGET_DIR is not mounted. The system is already in a restored state."
    exit 0
fi

# 2. Critical Flash Storage Safety Calculations
echo "Performing storage verification safety check..."
sd_data_path="\$SD_MOUNT_POINT/\$SD_OPT_FOLDER"

if [ ! -d "\$sd_data_path" ]; then
    echo "ERROR: Migrated data folder '\$sd_data_path' cannot be found." >&2
    exit 1
fi

# du -sk returns size in KB
required_size_kb=\$(du -sk "\$sd_data_path" | awk '{print \$1}')
safety_buffer_kb=10240  # 10 Megabytes Safety Margin
total_required_kb=\$((required_size_kb + safety_buffer_kb))

# Parse free block spaces for the root filesystem
avail_kb=\$(df -k / | awk '\$NF == "/" {print \$(NF-2)}')
if [ -z "\$avail_kb" ]; then
    avail_kb=\$(df -k / | awk 'END {print \$4}')
fi

# Clean up any non-numeric output characters
avail_kb=\$(echo "\$avail_kb" | tr -cd '0-9')

if [ -z "\$avail_kb" ] || [ "\$avail_kb" -eq 0 ]; then
    echo "ERROR: Unable to reliably calculate root / partition available storage space." >&2
    exit 1
fi

echo "Space Analysis Results:"
echo "  - Migrated files size: \$required_size_kb KB"
echo "  - System Safety Buffer: \$safety_buffer_kb KB"
echo "  - Minimum space required on root: \$total_required_kb KB"
echo "  - Actual space available on /: \$avail_kb KB"

if [ "\$avail_kb" -lt "\$total_required_kb" ]; then
    echo "==========================================================" >&2
    echo "CRITICAL SAFETY EXCEPTION: INSUFFICIENT FLASH STORAGE SPACE" >&2
    echo "==========================================================" >&2
    echo "Restoring the data back to root flash requires \$total_required_kb KB." >&2
    echo "Your root partition has only \$avail_kb KB free space." >&2
    echo "Aborting rollback process immediately to prevent device filesystem bricking." >&2
    exit 1
fi

echo "Root storage is sufficient. Executing rollback sequence..."

# 3. Execution of rollback
echo "Unmounting \$TARGET_DIR..."
if ! umount "\$TARGET_DIR"; then
    echo "ERROR: Failed to unmount \$TARGET_DIR. Please stop any active applications using it." >&2
    exit 1
fi

echo "Restoring data from SD back to internal flash..."
if ! cp -a "\$sd_data_path"/. "\$TARGET_DIR/"; then
    echo "ERROR: Failed to copy data back to internal storage partition." >&2
    echo "Attempting to remount bind path to maintain partition usability..." >&2
    mount "\$TARGET_DIR" 2>/dev/null || true
    exit 1
fi

echo "Cleaning up /etc/fstab configurations..."
tmp_fstab="/etc/fstab.\$\$"
# Exclude lines mapping our mount points
grep -v -F "\$SD_MOUNT_POINT" /etc/fstab | grep -v -F "\$TARGET_DIR" > "\$tmp_fstab"
mv "\$tmp_fstab" /etc/fstab

echo "Removing startup synchronization scripts..."
rm -f "/etc/init.d/opt_sd_wait"
rm -f "/etc/rcS.d/\$INIT_SCRIPT_NAME"

echo "=========================================================="
echo "SUCCESS: Rollback complete. /opt resides back on internal flash."
echo "Please reboot your device to clean up lingering mounts."
echo "=========================================================="
EOF

chmod 755 "$RESTORE_SCRIPT"
echo "Rollback script dropped at $RESTORE_SCRIPT."

echo "=============================================================================="
echo "MIGRATION SETUP COMPLETED SUCCESSFULLY!"
echo "Please reboot the router (or restart relevant services) to apply changes safely."
echo "=============================================================================="
exit 0
