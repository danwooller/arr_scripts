#!/bin/bash

# --- Load Shared Functions ---
# Checking existence to prevent 'set -e' from killing the script cryptically
if [ -f "/usr/local/bin/DW_common_functions.sh" ]; then
    source "/usr/local/bin/DW_common_functions.sh"
else
    echo "⚠️ /usr/local/bin/DW_common_functions.sh missing. Exiting."
    exit 1
fi

# --- Flag Handling ---
SKIP_BACKUP=false
SKIP_UPDATE=false
if [[ "$1" == "--no-backup-update" ]]; then
    SKIP_BACKUP=true
    SKIP_UPDATE=true
elif [[ "$1" == "--no-backup" ]]; then
    SKIP_BACKUP=true
elif [[ "$1" == "--no-update" ]]; then
    SKIP_UPDATE=true
elif [ -z "$1" ]; then
    # 2. No flags provided? Enter Interactive Mode with 30s timeout
    echo "❓ No flags detected. Choose your options (Default is 'No' in 30s):"

    # Ask about Backup
    read -t 30 -p "   -> Skip Backup? (y/N): " RESP_BACKUP
    if [[ "$RESP_BACKUP" =~ ^[Yy]$ ]]; then
        SKIP_BACKUP=true
        log "ℹ️ Skipping Backup."
    fi

    # Ask about System Updates
    read -t 30 -p "   -> Skip OS apt Updates? (y/N): " RESP_UPDATE
    if [[ "$RESP_UPDATE" =~ ^[Yy]$ ]]; then
        SKIP_UPDATE=true
        log "ℹ️ Skipping Updates."
    fi
    echo "" # Clean line break
fi

# --- Configuration ---
DOCKER="/usr/bin/docker"
BACKUP_DEST="$DIR_MEDIA_BACKUP/${HOSTNAME}/opt"
REQUIRED_SPACE_MB=5000
LOG_LEVEL="debug"

# 1. System Updates
log_start

if [ "$SKIP_UPDATE" = false ]; then
    sudo apt update && sudo apt full-upgrade -y && sudo apt autoremove -y
fi

# 2. & 3. Safety Checks
if ! mountpoint -q "$MOUNT_ROOT"; then
    log "❌ $MOUNT_ROOT is not mounted!"
    exit 1
fi

# Only check space if we are actually backing up
if [ "$SKIP_BACKUP" = false ]; then
    AVAILABLE_SPACE_MB=$(df -m "$MOUNT_ROOT" | awk 'NR==2 {print $4}')
    if [ "$AVAILABLE_SPACE_MB" -lt "$REQUIRED_SPACE_MB" ]; then
        log "❌ Insufficient space for backup (${AVAILABLE_SPACE_MB}MB)."
        exit 1
    fi
fi

# --- Helper Function to find Compose files ---
find_compose() {
#    sudo find "$1" -maxdepth 1 \( -name "docker-compose.yml" -o -name "docker-compose.yaml" \) 2>/dev/null | head -n 1
    sudo find "$1" -maxdepth 1 \( -name "docker-compose.yaml" \) 2>/dev/null | head -n 1
}

# 4. Pre-fetch Images (with Error Logging)
ROOT_COMPOSE=$(find_compose "/opt")

if [ -n "$ROOT_COMPOSE" ]; then
    log "ℹ️ Pre-pulling images for: $ROOT_COMPOSE"

    # Get current available space in MB
    CURRENT_SPACE_MB=$(df -m /opt | awk 'NR==2 {print $4}')
    
    if [ "$CURRENT_SPACE_MB" -lt "$REQUIRED_SPACE_MB" ]; then
        log "⚠️ Skipping pull for $ROOT_COMPOSE. Low space: ${CURRENT_SPACE_MB}MB (Required: ${REQUIRED_SPACE_MB}MB)"
    else
        # Run pull, capturing stderr to log file on error instead of suppressing with -q
        PULL_ERRORS=$(sudo timeout 300s $DOCKER compose -f "$ROOT_COMPOSE" pull 2>&1)
        RESULT=$?

        if [ $RESULT -eq 124 ]; then
            log "❌ Pull TIMED OUT (300s exceeded) for $ROOT_COMPOSE"
        elif [ $RESULT -ne 0 ]; then
            log "❌ Pull FAILED (Exit Code: $RESULT) for $ROOT_COMPOSE"
            log "Details: $PULL_ERRORS"
        else
            [[ $LOG_LEVEL == "debug" ]] && log "✅ Pull successful for $ROOT_COMPOSE"
        fi
    fi
fi

for dir in /opt /opt/*/ ; do
    COMPOSE_FILE=$(find_compose "$dir")
    
    if [ -n "$COMPOSE_FILE" ]; then
        DIR_NAME=$(basename "$dir")
        [[ $LOG_LEVEL == "debug" ]] && log "ℹ️ Pre-pulling images for: $DIR_NAME"

        # Run pull with a 10-minute timeout
        # Using -q to keep the overnight logs clean
        sudo timeout 600s $DOCKER compose -f "$COMPOSE_FILE" pull -q
        PULL_RESULT=$?

        if [ $PULL_RESULT -eq 124 ]; then
            log "❌ Pull TIMED OUT (600s) for $DIR_NAME"
        elif [ $PULL_RESULT -ne 0 ]; then
            log "❌ Pull FAILED (Exit Code: $PULL_RESULT) for $DIR_NAME"
        else
            [[ $LOG_LEVEL == "debug" ]] && log "✅ Pull successful for $DIR_NAME"
        fi
    fi
done

if [ "$SKIP_BACKUP" = false ]; then
    log "ℹ️ Checking Plex activity via Tautulli..."
    
    for (( i=1; i<=$MAX_RETRIES; i++ )); do
        # Fetch the stream count
        STREAMS=$(curl -s "$TAUTULLI_URL/api/v2?apikey=$TAUTULLI_API_KEY&cmd=get_activity" | grep -oP '"stream_count":\s*"\K[0-9]+')
        STREAMS=${STREAMS:-0} # Default to 0 if null

        if [ "$STREAMS" -eq 0 ]; then
            log "✅ No active streams detected. Proceeding..."
            break
        else
            if [ $i -eq $MAX_RETRIES ]; then
                log "⚠️ Max retries reached. Users are still watching, but proceeding with backup anyway."
                # Alternatively, use 'exit 0' here if you'd rather skip the backup entirely
            else
                log "⏳ $STREAMS stream(s) active. Waiting 15m (Attempt $i/$MAX_RETRIES)..."
                sleep $WAIT_TIME
            fi
        fi
    done
fi

# 5. Stop Containers & Wait
[[ $LOG_LEVEL == "debug" ]] && log "ℹ️ Stopping all containers..."

RUNNING_CONTAINERS=$($DOCKER ps -q)
if [ -n "$RUNNING_CONTAINERS" ]; then
    $DOCKER stop -t 20 $RUNNING_CONTAINERS >/dev/null 2>&1
    
    COUNT=0
    while [ -n "$($DOCKER ps -q)" ] && [ $COUNT -lt 10 ]; do
        sleep 3
        ((COUNT++))
    done

    STUCK=$($DOCKER ps -q)
    if [ -n "$STUCK" ]; then
        log "⚠️ Killing stuck processes (Exit 137 imminent)..."
        $DOCKER kill $STUCK >/dev/null 2>&1
        sleep 5 
    fi
fi

# 6. Backup Data (Conditional)
if [ "$SKIP_BACKUP" = true ]; then
    log "⏩ Skipping rsync backup as requested."
else
    [[ $LOG_LEVEL == "debug" ]] && log "ℹ️ Syncing /opt/docker to $BACKUP_DEST..."
    
    # -r: recursive
    # -l: copy symlinks as symlinks
    # -t: preserve modification times (crucial for rsync efficiency)
    # -h: human readable
    # --delete: remove deleted files
    # --no-p -no-o -no-g: skip permissions/owner/group (SMB unfriendly)
    sudo rsync -rlth /opt/docker-compose.yaml /opt/docker "$BACKUP_DEST/" \
    --delete \
    --no-perms \
    --no-owner \
    --no-group \
    --timeout=180 \
    --quiet
        
    RSYNC_EXIT=$?
    if [ $RSYNC_EXIT -ne 0 ]; then
        log "❌ Rsync failed with exit code $RSYNC_EXIT"
    else
        [[ $LOG_LEVEL == "debug" ]] && log "✅ Rsync completed successfully."
    fi
fi

# 7. Restart
[[ $LOG_LEVEL == "debug" ]] && log "ℹ️ Restarting containers..."

PATHS_TO_CHECK=("/opt" /opt/*/)
for path in "${PATHS_TO_CHECK[@]}"; do
    CLEAN_PATH="${path%/}"
    DIR_NAME=$(basename "$CLEAN_PATH")
    COMPOSE_FILE=$(find_compose "$path")
    
    if [ -n "$COMPOSE_FILE" ]; then
        $DOCKER compose -f "$COMPOSE_FILE" --project-directory "$CLEAN_PATH" down >/dev/null 2>&1
        $DOCKER compose -f "$COMPOSE_FILE" --project-directory "$CLEAN_PATH" up -d --build
        
        if [ $? -eq 0 ]; then
            [[ $LOG_LEVEL = "debug" ]] && log "✅ $DIR_NAME is online."
        else
            log "❌ $DIR_NAME failed to start."
        fi
    fi
done

# 8. Cleanup
[[ $LOG_LEVEL == "debug" ]] && log "ℹ️ Pruning unused resources..."
$DOCKER image prune -f

if [ -f /var/run/reboot-required ]; then
    log "⚠️ reboot required"
else
    log "ℹ️ no reboot required"
fi

log_end
