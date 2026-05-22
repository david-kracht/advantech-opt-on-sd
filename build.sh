#!/bin/sh
# ==============================================================================
# Build Script: Package the /opt SD Migrator into a Self-Extracting Archive
# ==============================================================================
# This script bundles 'src/setup.sh' and any auxiliary files into a single,
# executable '.run' archive using the makeself command-line tool.
#
# If makeself is not installed on the system, it will automatically download
# and extract a local portable copy within the workspace and clean up afterwards.
# ==============================================================================

set -eu

# ==========================================
# BUILD CONFIGURATION
# ==========================================
MAKESELF_OUTPUT_NAME="opt-migrator.run"  # The filename of the compiled executable to produce
SOURCE_DIR="./src"                       # The source folder containing setup.sh and assets
# ==========================================

echo "=============================================================================="
echo "Building Self-Extracting Archive: $MAKESELF_OUTPUT_NAME"
echo "=============================================================================="

# Ensure source directory exists and contains setup.sh
if [ ! -d "$SOURCE_DIR" ]; then
    echo "ERROR: Source directory '$SOURCE_DIR' does not exist." >&2
    exit 1
fi

if [ ! -f "$SOURCE_DIR/setup.sh" ]; then
    echo "ERROR: Source script '$SOURCE_DIR/setup.sh' is missing." >&2
    exit 1
fi

# Ensure setup.sh is executable
chmod +x "$SOURCE_DIR/setup.sh"

MAKESELF_CMD=""
TMP_BUILD_DIR="./.makeself_build"

# Check if makeself is globally available in system PATH
if command -v makeself >/dev/null 2>&1; then
    echo "Using system makeself found in PATH."
    MAKESELF_CMD="makeself"
else
    # Bootstrap makeself locally
    echo "makeself was not found in PATH. Bootstrapping makeself dynamically..."
    
    # Official makeself self-extracting installer release
    MAKESELF_URL="https://github.com/megastep/makeself/releases/download/release-2.5.0/makeself-2.5.0.run"
    
    mkdir -p "$TMP_BUILD_DIR"
    
    if command -v curl >/dev/null 2>&1; then
        echo "Downloading makeself using curl..."
        if ! curl -L -o "$TMP_BUILD_DIR/makeself.run" "$MAKESELF_URL"; then
            echo "ERROR: Failed to download makeself via curl." >&2
            rm -rf "$TMP_BUILD_DIR"
            exit 1
        fi
    elif command -v wget >/dev/null 2>&1; then
        echo "Downloading makeself using wget..."
        if ! wget "$MAKESELF_URL" -O "$TMP_BUILD_DIR/makeself.run"; then
            echo "ERROR: Failed to download makeself via wget." >&2
            rm -rf "$TMP_BUILD_DIR"
            exit 1
        fi
    else
        echo "ERROR: Neither curl nor wget is available in PATH. Cannot fetch makeself." >&2
        echo "Please install makeself or curl/wget on your host system and rerun." >&2
        rm -rf "$TMP_BUILD_DIR"
        exit 1
    fi

    # Extract the downloaded makeself package
    echo "Extracting makeself payload..."
    chmod +x "$TMP_BUILD_DIR/makeself.run"
    
    # Execute the self-extractor in a subshell
    (
        cd "$TMP_BUILD_DIR"
        # Run it to extract its contents locally
        if ! ./makeself.run --nox11 >/dev/null 2>&1; then
            # If standard run fails, try direct extraction or ignore warnings
            ./makeself.run --nox11 || true
        fi
    )
    
    # Search for makeself.sh recursively inside the extraction directory
    MAKESELF_SH=$(find "$TMP_BUILD_DIR" -name "makeself.sh" | head -n 1)
    
    if [ -z "$MAKESELF_SH" ] || [ ! -f "$MAKESELF_SH" ]; then
        echo "ERROR: Could not locate makeself.sh in the extracted folder." >&2
        rm -rf "$TMP_BUILD_DIR"
        exit 1
    fi
    
    MAKESELF_CMD="$MAKESELF_SH"
    echo "Bootstrapped makeself successfully: $MAKESELF_CMD"
fi

# Package the payload
echo "Compiling self-extracting archive using makeself..."
if ! "$MAKESELF_CMD" "$SOURCE_DIR" "$MAKESELF_OUTPUT_NAME" "Advantech Router /opt SD Card Migrator Utility" "./setup.sh"; then
    echo "ERROR: makeself bundling failed." >&2
    if [ -d "$TMP_BUILD_DIR" ]; then
        rm -rf "$TMP_BUILD_DIR"
    fi
    exit 1
fi

# Clean up temporary bootstrapping directory if it was created
if [ -d "$TMP_BUILD_DIR" ]; then
    echo "Cleaning up temporary makeself build directories..."
    rm -rf "$TMP_BUILD_DIR"
fi

echo "=============================================================================="
echo "BUILD SUCCESSFUL!"
echo "Generated executable archive: $MAKESELF_OUTPUT_NAME"
echo "To install on the target router, copy and execute this file from /tmp"
echo "=============================================================================="
exit 0
