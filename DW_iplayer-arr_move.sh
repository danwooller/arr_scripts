#!/bin/bash

# --- Load Shared Functions ---
# Checking existence to prevent 'set -e' from killing the script cryptically
if [ -f "/usr/local/bin/DW_common_functions.sh" ]; then
    source "/usr/local/bin/DW_common_functions.sh"
else
    echo "⚠️ /usr/local/bin/DW_common_functions.sh missing. Exiting."
    exit 1
fi

LOCAL_DIR="/opt/docker/iplayer-arr/downloads"

# Ensure target directory exists
mkdir -p "$DIR_MEDIA_UBUNTU9_CONVERT"

# Check if local directory exists and is not empty
if [ -d "$LOCAL_DIR" ] && [ "$(ls -A "$LOCAL_DIR")" ]; then
    # Copy only .mp4 files recursively, preserving directory structure
    rsync -av --exclude='incomplete/' --include='*/' --include='*.mp4' --exclude='*' "$LOCAL_DIR/" "$DIR_MEDIA_UBUNTU9_CONVERT/"

    # Wipe the local downloads directory clean (deletes synced mp4s and everything else)
    find "$LOCAL_DIR" -mindepth 1 -maxdepth 1 ! -name 'incomplete' -exec rm -rf -- {} +

fi
