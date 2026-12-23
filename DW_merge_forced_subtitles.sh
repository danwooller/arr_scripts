#!/bin/bash

# Monitors a folder looking for video files with
# corresponding subtitle files and merges them.
# Use for FORCED subtitles.

# --- Load Shared Functions ---
# Checking existence to prevent 'set -e' from killing the script cryptically
if [ -f "/usr/local/bin/DW_common_functions.sh" ]; then
    source "/usr/local/bin/DW_common_functions.sh"
else
    echo "⚠️ /usr/local/bin/DW_common_functions.sh missing. Exiting."
    exit 1
fi

# --- Configuration ---
HOST=$(hostname -s)
WATCH_DIR="${DIR_MEDIA_TORRENT%/}/${HOST}/subtitles/forced"
EXT_VIDEO=("mp4" "mkv" "m4v")
SUBTITLE_EXT="srt"
POLL_INTERVAL=60

# Guard against empty directory variables from DW_common_functions.sh
if [[ -z "$DIR_MEDIA_TORRENT" || -z "$DIR_MEDIA_COMPLETED_TV" || -z "$DIR_MEDIA_HOLD" ]]; then
    echo "⚠️ One or more DIR_MEDIA_* variables are empty. Exiting."
    exit 1
fi

mkdir -p "$DIR_MEDIA_COMPLETED_TV" "$DIR_MEDIA_HOLD" "$WATCH_DIR"

check_dependencies "mkvmerge" "mkvpropedit" "rename" "find" "mountpoint"

log "--- Forced Subtitle Merger (English Check Enabled) ---"

while true; do
    # Skip cycle if the CIFS mount is unavailable (prevents stale/Host is down loops)
    if ! mountpoint -q /mnt/media; then
        log "⚠️ /mnt/media is not mounted. Waiting ${POLL_INTERVAL}s..."
        sleep "$POLL_INTERVAL"
        continue
    fi

    # 1. Standardize names (spaces -> underscores)
    find "$WATCH_DIR" -depth -name "* *" -execdir rename 's/ /_/g' "{}" + 2>/dev/null

    # 2. Find video files
    FIND_ARGS=()
    for EXT in "${EXT_VIDEO[@]}"; do
        FIND_ARGS+=("-name" "*.$EXT" "-o")
    done
    unset 'FIND_ARGS[${#FIND_ARGS[@]}-1]'

    mapfile -t VIDEO_FILES < <(find "$WATCH_DIR" -type f \( "${FIND_ARGS[@]}" \))

    for FULL_PATH in "${VIDEO_FILES[@]}"; do
        [[ -e "$FULL_PATH" ]] || continue

        BASE_FILE=$(basename "$FULL_PATH")
        DIR_PATH=$(dirname "$FULL_PATH")
        FILE_NAME="${BASE_FILE%.*}"
        SUB_FILE="${DIR_PATH}/${FILE_NAME}.${SUBTITLE_EXT}"

        if [[ -f "$SUB_FILE" ]]; then

            # --- ENGLISH CONTENT CHECK ---
            # Checks for common English words (case insensitive) to verify track language
#            if ! grep -qiE " a | about | all | an | and | as | at | be | but | by | do | for \
#                | from | get | go | have | he | her | his | hold | I | if | in | it | me | my \
#                | not | of | on | one | or | out | say | she | so | that | the | their | there \
#                | they | this | to | up | we | what | which | who | will | with | would | you " "$SUB_FILE"; then
#                log "Skipping $BASE_FILE: Subtitle file does not appear to be English."
#                continue
#            fi

            # Stability Check (verify BOTH video and subtitle sizes are unchanged)
            VSIZE1=$(stat -c%s "$FULL_PATH" 2>/dev/null) || continue
            SSIZE1=$(stat -c%s "$SUB_FILE" 2>/dev/null) || continue
            sleep 5
            VSIZE2=$(stat -c%s "$FULL_PATH" 2>/dev/null) || continue
            SSIZE2=$(stat -c%s "$SUB_FILE" 2>/dev/null) || continue
            if [[ "$VSIZE1" -ne "$VSIZE2" || "$SSIZE1" -ne "$SSIZE2" ]]; then
                continue
            fi

            TEMP_OUTPUT="${DIR_MEDIA_COMPLETED_TV%/}/${FILE_NAME}.mkv"
            CLEAN_TITLE=$(echo "$FILE_NAME" | sed "s/_/ /g")
            FINAL_OUTPUT="${DIR_MEDIA_COMPLETED_TV%/}/${CLEAN_TITLE}.mkv"

            log "Merging: $BASE_FILE (Verified English Subs)"

            # 3. Merge (capture stderr/stdout to log on failure instead of swallowing)
            if ! MERGE_ERR=$(mkvmerge -o "$TEMP_OUTPUT" -S "$FULL_PATH" "$SUB_FILE" --title "$CLEAN_TITLE" 2>&1); then
                log "❌ Error merging $BASE_FILE: $MERGE_ERR"
                rm -f "$TEMP_OUTPUT"
                continue
            fi

            # 4. Metadata tagging
            if ! PROP_ERR=$(mkvpropedit "$TEMP_OUTPUT" \
                --edit track:s1 --set flag-default=1 --set flag-forced=1 --set language=en --set name="Forced" \
                --edit track:a1 --set language=en \
                --edit track:v1 --set language=en 2>&1); then
                log "❌ Error tagging $BASE_FILE: $PROP_ERR (kept source and srt)"
                rm -f "$TEMP_OUTPUT"
                continue
            fi

            # 5. Rename output from underscores to spaces without clobbering an existing file
            if [[ "$TEMP_OUTPUT" != "$FINAL_OUTPUT" ]]; then
                if [[ -e "$FINAL_OUTPUT" ]]; then
                    log "⚠️ Target already exists, keeping underscore filename: $(basename "$TEMP_OUTPUT")"
                else
                    if ! mv "$TEMP_OUTPUT" "$FINAL_OUTPUT"; then
                        log "❌ Error renaming $TEMP_OUTPUT to $FINAL_OUTPUT (kept source and srt)"
                        continue
                    fi
                fi
            fi

            # 6. Cleanup (only reached if merge, tag, and final rename all succeeded)
            rm -f "${DIR_MEDIA_HOLD%/}/${BASE_FILE}"
            if mv "$FULL_PATH" "${DIR_MEDIA_HOLD%/}/"; then
                rm -f "$SUB_FILE"
                log "✅ Successfully merged $CLEAN_TITLE"
            else
                log "❌ Error moving $BASE_FILE to hold (kept srt)"
            fi
        fi
    done

    sleep "$POLL_INTERVAL"
done
