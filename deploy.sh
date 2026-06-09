#!/bin/sh
# ==============================================================================
# deploy.sh — Upload and run opt-sd-migrator.sh on a remote Advantech router
# ==============================================================================
#
# USAGE
#   deploy.sh [options] <host> [command]
#
# COMMANDS
#   install    (default) Migrate /opt to SD card
#   uninstall  Restore /opt to MTD flash
#   status     Show current /opt mount state
#   help       Show opt-sd-migrator.sh help on the router
#
# OPTIONS
#   -u <user>  SSH user (default: root)
#   -p <port>  SSH port (default: 22)
#   -i <key>   SSH private key file
#   -h         Show this help
#
# EXAMPLES
#   ./deploy.sh 192.168.1.1
#   ./deploy.sh 192.168.1.1 uninstall
#   ./deploy.sh -p 2222 -i ~/.ssh/router_key 192.168.1.1 status
# ==============================================================================

set -eu

SCRIPT_NAME="opt-sd-migrator.sh"
REMOTE_USER="root"
REMOTE_PORT="22"
IDENTITY_FILE=""

usage() {
    sed -n '/^# USAGE/,/^# ===/{ /^# ===/d; s/^# \{0,1\}//; p }' "$0"
    exit 1
}

while getopts "u:p:i:h" opt; do
    case "$opt" in
        u) REMOTE_USER="$OPTARG" ;;
        p) REMOTE_PORT="$OPTARG" ;;
        i) IDENTITY_FILE="$OPTARG" ;;
        h|*) usage ;;
    esac
done

shift $((OPTIND - 1))

if [ "$#" -lt 1 ]; then
    echo "ERROR: Target host required." >&2
    usage
fi

REMOTE_HOST="$1"
COMMAND="${2:-install}"

if [ ! -f "$SCRIPT_NAME" ]; then
    echo "ERROR: $SCRIPT_NAME not found in current directory." >&2
    exit 1
fi

SSH_OPTS="-p $REMOTE_PORT"
SCP_OPTS="-P $REMOTE_PORT"

if [ -n "$IDENTITY_FILE" ]; then
    if [ ! -f "$IDENTITY_FILE" ]; then
        echo "ERROR: Key file '$IDENTITY_FILE' not found." >&2
        exit 1
    fi
    SSH_OPTS="$SSH_OPTS -i $IDENTITY_FILE"
    SCP_OPTS="$SCP_OPTS -i $IDENTITY_FILE"
fi

echo "Uploading $SCRIPT_NAME to $REMOTE_HOST:/tmp/ ..."
# shellcheck disable=SC2086
scp $SCP_OPTS "$SCRIPT_NAME" "$REMOTE_USER@$REMOTE_HOST:/tmp/"

echo "Running: $SCRIPT_NAME $COMMAND"
echo "=============================================================================="
# shellcheck disable=SC2086
ssh $SSH_OPTS "$REMOTE_USER@$REMOTE_HOST" \
    "chmod +x /tmp/$SCRIPT_NAME && /tmp/$SCRIPT_NAME $COMMAND"
echo "=============================================================================="
