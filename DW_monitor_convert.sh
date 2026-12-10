#!/bin/bash

# Monitors for video files and converts to Sonos-safe AC3.
# Logic: 
# 1. English Main + Forced Subs
# 2. English Main + Commentary + Forced Subs
# 3. No English Audio -> First Audio + First English Subs

# --- Load Shared Functions ---
if [ -f "/usr/local/bin/DW_common_functions.sh" ]; then
    source "/usr/local/bin/DW_common_functions.sh"
else
    echo "⚠️ /usr/local/bin/DW_common_functions.sh missing. Exiting."
    exit 1
fi

# --- Configuration ---
HOST=$(hostname -s)
SOURCE_DIR="$DIR_MEDIA_TORRENT/${HOST}/${HOST}_convert"
[[ $HOST == "pi"* ]] && HOME_DIR="/home/pi" || HOME_DIR="/home/dan"
CONVERT_DIR="$HOME_DIR/convert"
WORKING_DIR="$HOME_DIR/${HOST}_done"

POLL_INTERVAL=30
MIN_FILE_AGE=5

mkdir -p "$DIR_MEDIA_TORRENT/${HOST}" "$SOURCE_DIR" "$CONVERT_DIR" "$WORKING_DIR" "$DIR_MEDIA_SUBTITLES" "$DIR_MEDIA_FINISHED"
check_dependencies "HandBrakeCLI" "jq" "mkvpropedit" "mkvmerge" "ffprobe"
log_start "$SOURCE_DIR"

while true; do
    flatten_source_dir "$SOURCE_DIR"
    rm -f $CONVERT_DIR/* $WORKING_DIR/*
    find $SOURCE_DIR/ -type f \( -name "*.nfo" -o -name "*.txt" \) -delete
    log "find $SOURCE_DIR/ -type f \( -name *.nfo -o -name *.txt \) -delete"
    weekly_delete_files "$DIR_MEDIA_HOLD" "7"
    weekly_delete_files "$DIR_MEDIA_FINISHED" "7"
    weekly_delete_files "$DIR_MEDIA_YOUTUBE" "7"
    weekly_delete_files "$DIR_SYNOLOGY_YOUTUBE" "7"
    sonarr_weekly_shows
    find "$SOURCE_DIR" -type f -mmin +$MIN_FILE_AGE \
        \( -iname "*.mp4" -o -iname "*.mkv" -o -iname "*.avi" -o -iname "*.mov" -o -iname "*.mpg" \) \
        -print0 | while IFS= read -r -d $'\0' SOURCE_FILE; do
        FILENAME=$(basename "$SOURCE_FILE")
        BASE_NAME="${FILENAME%.*}"
        EXTENSION="${FILENAME##*.}"
        cp "$SOURCE_FILE" "$CONVERT_DIR/"
        FILE_TO_PROCESS="$CONVERT_DIR/$FILENAME"
        TEMP_OUTPUT="$WORKING_DIR/${BASE_NAME}_temp.mkv"
        FINAL_OUTPUT="$WORKING_DIR/$BASE_NAME.mkv"
        SUB_FILE="$DIR_MEDIA_SUBTITLES/$BASE_NAME.srt"
        
        # Initialize internal tracking states
        HAS_SUBTITLES=false
        FORCED_FLAG="no"
        SUB_NAME="English"

        # --- Subtitle Logic ---
        TRACK_JSON=$(mkvmerge -J "$FILE_TO_PROCESS")
        
        # 1. Try to find Forced English subtitles first (handles both true, "true", and 1 flags)
        SUB_TRACK_ID=$(echo "$TRACK_JSON" | jq -r '.tracks[] | select(.type == "subtitles" and .properties.language == "eng" and (.properties.forced_track == true or .properties.forced_track == 1 or .properties.forced_track == "1")) | .id' | head -n 1)
        
        if [[ -n "$SUB_TRACK_ID" && "$SUB_TRACK_ID" != "null" ]]; then
            SUB_NAME="Forced"
            FORCED_FLAG="yes"
            HAS_SUBTITLES=true
        else
            # 2. No Forced track found. Check if English Audio exists
            HAS_ENG_AUDIO=$(echo "$TRACK_JSON" | jq -r '.tracks[] | select(.type == "audio" and .properties.language == "eng") | .id' | head -n 1)
            
            # 3. If NO English audio exists, Fallback to the FIRST standard English subtitle track
            if [[ -z "$HAS_ENG_AUDIO" || "$HAS_ENG_AUDIO" == "null" ]]; then
                SUB_TRACK_ID=$(echo "$TRACK_JSON" | jq -r '.tracks[] | select(.type == "subtitles" and .properties.language == "eng") | .id' | head -n 1)
                
                if [[ -n "$SUB_TRACK_ID" && "$SUB_TRACK_ID" != "null" ]]; then
                    SUB_NAME="English"
                    HAS_SUBTITLES=true
                fi
            fi
        fi

        # Executing extraction only if a valid subtitle track was flagged
        if [ "$HAS_SUBTITLES" = true ]; then
            log "ℹ️ Extracting subtitle track $SUB_TRACK_ID to $SUB_FILE"
            if ! mkvextract tracks "$FILE_TO_PROCESS" "${SUB_TRACK_ID}:${SUB_FILE}"; then
                log "⚠️ Subtitle extraction command failed. Proceeding without external subs."
                HAS_SUBTITLES=false
            fi
        fi

        # --- Audio Logic ---
        AUDIO_IDS=$(echo "$TRACK_JSON" | jq -r '.tracks[] | select(.type == "audio") | .id')
        get_hb_index() {
            local search_id=$1; local count=1
            for id in $AUDIO_IDS; do [[ "$id" == "$search_id" ]] && echo "$count" && return; ((count++)); done
        }

        # Find Main English (No Commentary)
        MAIN_ID=$(echo "$TRACK_JSON" | jq -r '.tracks[] | select(.type == "audio" and .properties.language == "eng" and (.properties.track_name // "" | test("Commentary"; "i") | not)) | .id' | head -n 1)
        
        # Universal Fallback (Option 3)
        if [[ -z "$MAIN_ID" || "$MAIN_ID" == "null" ]]; then
            MAIN_ID=$(echo "$AUDIO_IDS" | head -n 1)
        fi

        # Find Commentary (English only)
        COMM_ID=$(echo "$TRACK_JSON" | jq -r '.tracks[] | select(.type == "audio" and .properties.language == "eng" and (.properties.track_name // "" | test("Commentary"; "i"))) | .id' | head -n 1)

        HB_MAIN=$(get_hb_index "$MAIN_ID")
        HB_COMM=$(get_hb_index "$COMM_ID")

        if [[ -n "$HB_COMM" && "$HB_COMM" != "$HB_MAIN" ]]; then
            AUDIO_PARAMS="--audio $HB_MAIN,$HB_COMM --aencoder ac3,ac3 --ab 640,192 --mixdown 5point1,stereo --aname English,Commentary"
        else
            AUDIO_PARAMS="--audio $HB_MAIN --aencoder ac3 --ab 640 --mixdown 5point1 --aname English"
        fi

        # --- Preset & Transcode ---
        LOWER_FILENAME=$(echo "$FILENAME" | tr '[:upper:]' '[:lower:]')
        if [[ "$LOWER_FILENAME" =~ "2160p" ]]; then PRESET="$PRESET_4K"
        elif [[ "$LOWER_FILENAME" =~ "1080p.x265" ]]; then PRESET="$PRESET_1080P_X265"
        elif [[ "$LOWER_FILENAME" =~ "1080p" ]]; then PRESET="$PRESET_1080P"
        elif [[ "$LOWER_FILENAME" =~ "720p" ]]; then PRESET="$PRESET_720P"
        elif [[ "$LOWER_FILENAME" =~ "576p" ]]; then PRESET="$PRESET_576P"
        else PRESET="$PRESET_SD"; fi

#        HandBrakeCLI --preset "$PRESET" -q 24.0 -i "$FILE_TO_PROCESS" -o "$TEMP_OUTPUT" $AUDIO_PARAMS --subtitle none --optimize --crop 0:0:0:0 < /dev/null
        HandBrakeCLI --preset "$PRESET" -q 24.0 -i "$FILE_TO_PROCESS" -o "$TEMP_OUTPUT" $AUDIO_PARAMS --subtitle none --optimize --crop-mode conservative < /dev/null

        # --- Remux ---
        if [[ -f "$TEMP_OUTPUT" ]]; then
            if [ "$HAS_SUBTITLES" = true ] && [[ -f "$SUB_FILE" ]]; then
                log "ℹ️ Remuxing subtitles: $FILENAME"
                
                MKV_ERROR=$(mkvmerge -o "$FINAL_OUTPUT" \
                    "$TEMP_OUTPUT" \
                    --language 0:eng \
                    --track-name 0:"${SUB_NAME}" \
                    --default-track-flag 0:"${FORCED_FLAG}" \
                    --forced-display-flag 0:"${FORCED_FLAG}" \
                    "$SUB_FILE" 2>&1)        
                if [[ ! -f "$FINAL_OUTPUT" ]]; then
                    log "❌ mkvmerge FAILED! Error details:"
                    log ">> $MKV_ERROR"
                    
                    if [[ -d "$DIR_MEDIA_HOLD" ]]; then
                        mv "$SOURCE_FILE" "$DIR_MEDIA_HOLD/"
                        log "✅ Source secured in HOLD."
                    fi
                    seerr_sync_issue "$BASE_NAME" "tv"
                    rm -f "$TEMP_OUTPUT"
                    continue 
                fi
            else
                mv "$TEMP_OUTPUT" "$FINAL_OUTPUT"
            fi

            # Audio Normalization
            sonos_audio_fix "$FINAL_OUTPUT"

            # --- The Critical Ingest Move ---
            if [[ -d "$DIR_MEDIA_COMPLETED_TV" ]]; then
                if mv "$FINAL_OUTPUT" "$DIR_MEDIA_COMPLETED_TV/"; then
                    log "✨ Successfully moved: $FILENAME"
                    # Only now do we clear the source and the torrent
                    mv "$SOURCE_FILE" "$DIR_MEDIA_FINISHED/$BASE_NAME-$(date +%H%M).$EXTENSION"
                    manage_remote_torrent "delete" "$BASE_NAME"
                    rm -f "$FILE_TO_PROCESS" "$TEMP_OUTPUT"
                else
                    log "❌ Move to Ingest FAILED. Sending source to HOLD."
                    mv "$SOURCE_FILE" "$DIR_MEDIA_HOLD/"
                    seerr_sync_issue "$BASE_NAME" "tv"
                    # Clean up working files but keep the source safe in HOLD
                    rm -f "$FILE_TO_PROCESS" "$TEMP_OUTPUT" "$FINAL_OUTPUT"
                fi
            else
                log "🚨 DIR_MEDIA_COMPLETED_TV ($DIR_MEDIA_COMPLETED_TV) NOT FOUND."
                mv "$SOURCE_FILE" "$DIR_MEDIA_HOLD/"
                seerr_sync_issue "$BASE_NAME" "tv"
                rm -f "$FILE_TO_PROCESS" "$TEMP_OUTPUT" "$FINAL_OUTPUT"
            fi
        fi
    done
    sleep "$POLL_INTERVAL"
done
