#!/bin/sh
# ==============================================================================
# Remote Deployment Script: Build, Transfer, and Install on target router
# ==============================================================================
# This script automates compiling the local archive and deploying it over SSH
# to a remote ARM-based Advantech router.
# ==============================================================================

set -eu

# Default SSH Options
REMOTE_USER="root"
REMOTE_PORT="22"
IDENTITY_FILE=""
ARCHIVE_NAME="opt-migrator.run"

usage() {
    echo "Usage: $0 [options] <remote_host>"
    echo ""
    echo "Options:"
    echo "  -u <user>  SSH user (default: root)"
    echo "  -p <port>  SSH port (default: 22)"
    echo "  -i <key>   SSH private identity key file path"
    echo "  -h         Show this help summary"
    echo ""
    echo "Example:"
    echo "  $0 -u root -p 22 -i ~/.ssh/router_id_rsa 192.168.1.1"
    exit 1
}

# Parse options using POSIX getopts
while getopts "u:p:i:h" opt; do
    case "$opt" in
        u) REMOTE_USER="$OPTARG" ;;
        p) REMOTE_PORT="$OPTARG" ;;
        i) IDENTITY_FILE="$OPTARG" ;;
        h|*) usage ;;
    esac
done

shift $((OPTIND - 1))

# Verify target host is provided
if [ "$#" -lt 1 ]; then
    echo "ERROR: Target remote host IP or domain is required." >&2
    usage
fi

REMOTE_HOST="$1"

echo "=============================================================================="
echo "Initiating Local Build Sequence"
echo "=============================================================================="

# Run the local builder to ensure the archive is fresh
if [ -f "./build.sh" ]; then
    chmod +x ./build.sh
    if ! ./build.sh; then
        echo "ERROR: Local build failed. Aborting remote deployment." >&2
        exit 1
    fi
else
    echo "ERROR: Could not locate build.sh in the current folder." >&2
    exit 1
fi

# Formulate SSH and SCP option parameters dynamically
SSH_OPTS="-p $REMOTE_PORT"
SCP_OPTS="-P $REMOTE_PORT"

if [ -n "$IDENTITY_FILE" ]; then
    if [ ! -f "$IDENTITY_FILE" ]; then
        echo "ERROR: Private key file '$IDENTITY_FILE' does not exist." >&2
        exit 1
    fi
    SSH_OPTS="$SSH_OPTS -i $IDENTITY_FILE"
    SCP_OPTS="$SCP_OPTS -i $IDENTITY_FILE"
fi

echo "=============================================================================="
echo "Transferring Package to Target Device ($REMOTE_HOST)"
echo "=============================================================================="
echo "Uploading $ARCHIVE_NAME to /tmp/ on $REMOTE_HOST..."

if ! scp $SCP_OPTS "$ARCHIVE_NAME" "$REMOTE_USER@$REMOTE_HOST:/tmp/"; then
    echo "ERROR: Secure copy transfer failed. Verify connection settings and authentication." >&2
    exit 1
fi

echo "Transfer successful."

echo "=============================================================================="
echo "Executing Remote Installation on target device"
echo "=============================================================================="
echo "Running installer from RAM (/tmp)..."

# Connect via SSH, make the file executable, run the installer, and clean up the installer binary
REMOTE_CMD="chmod +x /tmp/$ARCHIVE_NAME && /tmp/$ARCHIVE_NAME && rm -f /tmp/$ARCHIVE_NAME"

if ! ssh $SSH_OPTS "$REMOTE_USER@$REMOTE_HOST" "$REMOTE_CMD"; then
    echo "ERROR: Remote installation failed during execution on the router." >&2
    exit 1
fi

echo "=============================================================================="
echo "DEPLOYMENT AND INSTALLATION SUCCESSFUL!"
echo "=============================================================================="
exit 0
