#!/bin/zsh

# Prepare the episode audio: get the raw recording, transcribe it, detect the intro cut,
# crop, compress, tag, and optionally upload to Cloudflare R2.
#
# Usage: ./audio.sh -e <episode> (-l <mp3> | -y <youtube_url>) [-u] [-t] [-r] [-c] [-p] [-v]
#   -r  rebuild the raw copy and the final mp3 (the cut is kept)
#   -c  detect the cut again, replacing one set by hand
#   -p  headless, cut not approved yet: shift the transcript, print the cut review and exit $CUT_PENDING
#       without building anything, so episode.sh can place the topics and ask about both at once
#
# When the cut changes, an existing Records-<ep>.csv is moved with it (its times are podcast time),
# so the topics don't have to be placed again. Records-<ep>.cut holds the cut its times are based on.
#
# The episode also ends at end-<ep>.txt (detect-cut.sh: right after the sign-off). At the preview, "e <time>" sets
# it by hand and "e full" keeps everything; headless, COWSAY_END=<seconds|H:MM:SS|full>.
#
# The final mp3 is reused on a rerun when it was built from the same raw audio, cut, mode and tags
# (its recipe is saved in cow<ep>.mp3.build), so a rerun doesn't crop and compress again.

SCRIPTS_DIR="${0:A:h}"

. ./messages.sh
. ./logging.sh
. ./vars.sh
. ./utils.sh
. ./transcript.sh
. ./r2.sh
. ./obs-recording.sh

prepare_raw() {
    if [ -f "$RAW" ] && [ "$REWRITE" = false ]; then
        print_message "RAW file already exists"
        return 0
    fi
    if [ -n "$FILE_SOURCE" ] && [ "$FILE_SOURCE" = "${RAW:A}" ]; then
        print_message "Using the existing $RAW"
        return 0
    fi
    rm -f "$RAW" "$RAW.obs"

    if [ -n "$FILE_SOURCE" ] && obs_covers "$FILE_SOURCE" "$STREAM_FILE"; then
        check_ffmpeg
        print_message "Taking the stream's part of the OBS recording ${FILE_SOURCE:t}, and up to $OBS_TAIL s after it"
        obs_extract "$FILE_SOURCE" "$STREAM_FILE" "$RAW"
        print -r -- "${FILE_SOURCE:t}" > "$RAW.obs"
    elif [ -n "$FILE_SOURCE" ] && [[ "${(L)FILE_SOURCE:e}" == mp3 ]]; then
        cp "$FILE_SOURCE" "$RAW"
    elif [ -n "$FILE_SOURCE" ]; then
        # video or another audio format: keep only the audio, as mp3
        check_ffmpeg
        print_message "Extracting the audio from ${FILE_SOURCE:t}"
        ffmpeg -nostdin -y -i "$FILE_SOURCE" -vn -c:a libmp3lame -q:a 2 "$RAW" >> "$LOG" 2>&1
    elif [ -n "$YOUTUBE_URL" ]; then
        youtube_download
    else
        print_error "Script requires either youtube source URL or local file path (-y/-l)"
        exit 1
    fi
}

check_ffmpeg() {
    if ! command -v ffmpeg >> "$LOG" 2>&1
    then
        print_error "You miss FFmpeg. Please install all the dependencies from requirements.txt"
        exit 1
    fi
}

youtube_download() {
    if ! command -v yt-dlp >> "$LOG" 2>&1
    then
        print_error "You miss Youtube-dl. Please install all the dependencies from requirements.txt"
        exit 1
    fi

    print_message "Downloading audio from the video: $YOUTUBE_URL"
    yt-dlp -x --audio-format mp3 "$YOUTUBE_URL" -o "$RAW" >> "$LOG" 2>&1
}

transcribe_raw() {
    "$SCRIPTS_DIR/transcribe.sh" -e "$EPISODE_NUMBER" -i "$RAW" -o "$RAW_TRANSCRIPT" ${VERBOSE_FLAG[@]}
}

# The cut is detected once per audio: again only when the transcript is newer (new audio) or with -c.
# -r keeps it, so a cut set by hand survives a rebuild.
detect_cut() {
    if [ "$REDETECT_CUT" = true ] || [ ! -f "$CUT_FILE" ] || [[ "$RAW_TRANSCRIPT" -nt "$CUT_FILE" ]]; then
        "$SCRIPTS_DIR/detect-cut.sh" -e "$EPISODE_NUMBER" ${VERBOSE_FLAG[@]}
    elif [ "$(cut -f1 "$CUT_INFO" 2>/dev/null || true)" = manual ]; then
        print_message "Using the cut set by hand in $CUT_FILE (-c detects it again)"
    else
        print_message "Using the existing cut point from $CUT_FILE"
    fi
}

# read_cut: crop offset in seconds (accepts the old HH:MM:SS format too)
read_cut() {
    local value
    value=$(< "$CUT_FILE")
    if [[ "$value" == *:* ]]; then
        jq -rn --arg t "$value" "$JQ_TIME"'$t | secs'
    else
        print -r -- "$value"
    fi
}

# read_end: where the episode ends in the raw audio, nothing to keep it all
read_end() { [ ! -s "$END_FILE" ] || print -r -- "$(< "$END_FILE")"; }

# set_end <seconds|H:MM:SS|full>: sets the end by hand
set_end() {
    local value="$1"
    if [[ "$value" =~ '^[0-9]+:[0-9]{2}:[0-9]{2}([.][0-9]+)?$' ]]; then
        value=$(jq -rn --arg t "$value" "$JQ_TIME"'$t | secs')
    fi
    if [ "$value" = full ]; then
        value=""
    elif [[ ! "$value" =~ '^[0-9]+([.][0-9]+)?$' ]] || (( value <= CUT )); then
        print_error "The end must be seconds or H:MM:SS of the raw audio, after the intro cut, or \"full\""
        return 1
    fi
    print -r -- "$value" > "$END_FILE"
    print -r -- "manual"$'\t'"set by hand" > "$END_INFO"
    END="$value"
}

# show_end: where the episode ends and the transcript around it
show_end() {
    print_message "Episode end: $([ -n "$END" ] && jq -rn "$JQ_TIME"" $END | hmsms" || echo "the end of the recording") ($(cut -f1 "$END_INFO" 2>/dev/null || echo "not detected")) $(cut -f2- "$END_INFO" 2>/dev/null || true)"
    [ -n "$END" ] || return 0
    print_message "Raw transcript around the end (xx marks what is cut):"
    jq -r --argjson e "$END" "$JQ_TIME$JQ_UNTIL"'
        def line($mark): "\($mark) \(.start | hms) \(.speaker // "") \(.text[0:110])";
        (.segments | until_time($e) | .[] | select(.end > $e - 25) | line("  ")),
        (.segments[] | select(.start >= $e and .start < $e + 25) | line("xx"))' "$RAW_TRANSCRIPT"
}

# tag_values: sets TITLE and YEAR for the mp3 tags, from stream-<ep>.json
tag_values() {
    local streamed=""
    TITLE="Live $EPISODE_NUMBER"
    YEAR=$(date +%Y)
    if [ -s "$STREAM_FILE" ]; then
        TITLE=$(jq -r '.title' "$STREAM_FILE")
        streamed=$(jq -r '.date // empty' "$STREAM_FILE")
        [ -n "$streamed" ] && YEAR="${streamed[1,4]}"    # the year it was streamed, for old episodes
    fi
    return 0
}

# final_recipe: everything the final mp3 is built from, besides the raw audio and the cover (checked by date)
final_recipe() {
    tag_values
    print -rl -- "cut $CUT" ${END:+"end $END"} "mode $([ "$TESTRUN" = true ] && echo test || echo full)" "title $TITLE" "year $YEAR"
}

# final_up_to_date: the final mp3 was built from the current raw audio, cover, cut and tags
final_up_to_date() {
    [ "$REWRITE" = false ] && [ -f "$FINAL" ] && [ -f "$FINAL_RECIPE" ] \
        && [[ ! "$RAW" -nt "$FINAL" ]] && [[ ! "$COVER" -nt "$FINAL" ]] \
        && [ "$(< "$FINAL_RECIPE")" = "$(final_recipe)" ]
}

crop() {
    CUT=$(read_cut)
    PREVIEW_FILE="$CROPPED"
    rm -f "$CROPPED"
    local limit=()
    [ -z "$END" ] || limit=(-t "$(( END - CUT ))")

    check_ffmpeg
    if [ "$TESTRUN" = true ]; then
        print_message "Test run: fast crop at $CUT s (stream copy)"
        ffmpeg -nostdin -y -ss "$CUT" -i "$RAW" "${limit[@]}" -c copy "$CROPPED" >> "$LOG" 2>&1
    else
        print_message "Cutting the intro at $CUT s"
        ffmpeg -nostdin -y -i "$RAW" -ss "$CUT" "${limit[@]}" "$CROPPED" >> "$LOG" 2>&1
    fi
    CROPPED_CUT="$CUT $END"
}

# Shift the raw transcript onto the podcast timeline (the crop is a plain offset)
shift_to_podcast_timeline() {
    local before=""
    [ -f "$RECORDS" ] && [ ! -f "$RECORDS_CUT" ] && [ -f "$TRANSCRIPT" ] \
        && before=$(jq -r '.offset // empty' "$TRANSCRIPT")    # Records placed before Records-<ep>.cut existed
    shift_transcript "$RAW_TRANSCRIPT" "$TRANSCRIPT" "$CUT" "$END"
    transcript_to_text "$TRANSCRIPT" "$TRANSCRIPT_TXT"
    [ -n "$before" ] && print -r -- "$before" > "$RECORDS_CUT"
    move_records
}

# move_records: a new cut moves the podcast timeline, so move the topic times by the difference
move_records() {
    local base
    [ -f "$RECORDS" ] && [ -f "$RECORDS_CUT" ] || return 0
    base=$(< "$RECORDS_CUT")
    (( base == CUT )) && return 0
    awk -v d="$(( base - CUT ))" '
        function secs(t) { split(t, p, ":"); return p[1] * 3600 + p[2] * 60 + p[3] }
        function hms(s) { s = int(s * 1000 + 0.5); return sprintf("%02d:%02d:%02d.%03d", int(s / 3600000), int(s % 3600000 / 60000), int(s % 60000 / 1000), s % 1000) }
        match($0, /^"[0-9][0-9]:[0-9][0-9]:[0-9][0-9]\.[0-9][0-9][0-9]",/) && substr($0, 16, 7) != "\"Intro\"" \
            && substr($0, 16, 5) != "\"cut\"" && substr($0, 16, 8) != "\"moment\"" {
            t = secs(substr($0, 2, 12)) + d
            if (t < 0) t = 0
            $0 = "\"" hms(t) "\"" substr($0, 15)
        }
        { print }
    ' "$RECORDS" > "$RECORDS.tmp" && mv "$RECORDS.tmp" "$RECORDS"
    print -r -- "$CUT" > "$RECORDS_CUT"
    print_message "The cut moved by $(printf %.3f $(( CUT - base ))) s: moved the topic times in $RECORDS to match"
}

# Headless preview: the transcript around the cut instead of playing the audio.
# COWSAY_CUT=<seconds> sets the cut by hand (counts as approved, like typing it at the prompt).
preview_headless() {
    if [ -n "${COWSAY_END:-}" ]; then
        set_end "$COWSAY_END" || exit 1
        shift_to_podcast_timeline
    fi
    if [ -n "${COWSAY_CUT:-}" ]; then
        [[ "$COWSAY_CUT" =~ '^[0-9]+([.][0-9]+)?$' ]] || { print_error "COWSAY_CUT must be seconds"; exit 1; }
        if [ "$COWSAY_CUT" != "$CUT" ]; then
            print -r -- "$COWSAY_CUT" > "$CUT_FILE"
            print -r -- "manual"$'\t'"set with COWSAY_CUT" > "$CUT_INFO"
            CUT="$COWSAY_CUT"
            shift_to_podcast_timeline
        fi
        print_message "Intro cut set by hand at $CUT s"
        return 0
    fi
    print_message "Intro cut at $(jq -rn "$JQ_TIME"" $CUT | hmsms") ($(cut -f1 "$CUT_INFO" 2>/dev/null || echo existing)) $(cut -f2- "$CUT_INFO" 2>/dev/null || true)"
    if ! approved cut; then
        print_message "Raw transcript around the cut (>> marks the first kept line):"
        jq -r --argjson c "$CUT" "$JQ_TIME"'
            .segments[] | select(.start > $c - 25 and .start < $c + 25)
            | "\(if .start >= $c then ">>" else "  " end) \(.start | hms) \(.speaker // "") \(.text[0:110])"' "$RAW_TRANSCRIPT"
        show_end
    fi
    if ! approved cut && [ "$DEFER_CUT_REVIEW" = true ]; then
        print_message "The cut isn't approved yet: nothing built, the transcript is ready for the topics"
        exit $CUT_PENDING
    fi
    gate cut "the intro cut and the end; or set COWSAY_CUT=<seconds>, COWSAY_END=<seconds|H:MM:SS|full>"
}

preview() {
    local method evidence answer
    if headless; then preview_headless; return; fi
    while true; do
        method=$(cut -f1 "$CUT_INFO" 2>/dev/null || echo "existing")
        evidence=$(cut -f2- "$CUT_INFO" 2>/dev/null || echo "")
        print_message "Intro cut at $(jq -rn "$JQ_TIME"" $CUT | hmsms") ($method) $evidence"
        show_end
        print_message "Opening ${PREVIEW_FILE:t}. Close the preview, then answer."
        qlmanage -p "$PREVIEW_FILE" >> "$LOG" 2>&1
        print_message "Do you want to proceed with this variant? y / [n] / <seconds> to set the cut manually / e <seconds, H:MM:SS or full> to set the end"
        read answer

        if [ "$answer" = "y" ]; then
            print_message "Continuing..."
            return 0
        elif [[ "$answer" =~ '^[0-9]+([.][0-9]+)?$' ]]; then
            print -r -- "$answer" > "$CUT_FILE"
            print -r -- "manual"$'\t'"set at the preview" > "$CUT_INFO"
            crop
            shift_to_podcast_timeline
        elif [[ "$answer" == "e "* ]]; then
            if set_end "${answer#e }"; then
                crop
                shift_to_podcast_timeline
            fi
        else
            print_error "Not using this variant. Please run the script again"
            clean
            exit 0
        fi
    done
}

add_compression() {
    rm -f "$COMPRESSED"

    check_ffmpeg
    print_message "Adding some compression effect."
    ffmpeg -nostdin -y -i "$CROPPED" -af "acompressor" "$COMPRESSED" >> "$LOG" 2>&1
}

add_metadata() {
    rm -f "$FINAL" "$FINAL_RECIPE"

    check_ffmpeg
    print_message "Adding metadata to the mp3 file"

    tag_values
    ARTIST="Cowsay Show"
    GENRE="Podcast"

    ffmpeg -nostdin -y -i "$COMPRESSED" -i "$COVER" -map 0 -map 1 -metadata title="$TITLE" -metadata artist="$ARTIST" -metadata genre="$GENRE" -metadata year="$YEAR" -c copy "$FINAL" >> "$LOG" 2>&1
    final_recipe > "$FINAL_RECIPE"
}

clean() {
    if [ "$TESTRUN" = true ]; then
        print_message "No cleaning on test run"
        return 0
    fi

    print_message "Cleaning up the environment"
    rm -f "$CROPPED" "$COMPRESSED"
}

r2_upload() {
    local url code

    if ! command -v rclone >> "$LOG" 2>&1; then
        print_error "You miss rclone. Please install all the dependencies from requirements.txt"
        exit 1
    fi
    if ! rclone listremotes | grep -qx "$R2_REMOTE:"; then
        print_error "rclone remote '$R2_REMOTE' is not configured. Run: rclone config"
        exit 1
    fi

    local md5 choice name post
    md5=$(md5 -q "$FINAL")
    choice=$(r2_choose_name "$EPISODE_NUMBER" "$md5")
    name="${choice#* }"

    if [ "${choice%% *}" = "same" ]; then
        print_message "This audio is already uploaded as $name, skipping the upload"
    else
        if [ "$name" != "$FINAL" ]; then
            print_message "An older $FINAL is already in the locked bucket, uploading this revision as $name"
        fi
        print_message "Uploading $FINAL to R2 ($R2_REMOTE:$R2_BUCKET/$name)"
        # The R2 token can write objects but not list buckets, so skip the bucket and destination checks
        rclone copyto "$FINAL" "$R2_REMOTE:$R2_BUCKET/$name" \
            --s3-no-check-bucket --no-check-dest --s3-no-head >> "$LOG" 2>&1

        url="$PUBLIC_AUDIO_URL/$name"
        code=$(curl -s -o /dev/null -I -w '%{http_code}' "$url")
        if [ "$code" != "200" ]; then
            print_error "Upload finished but $url answers HTTP $code"
            exit 1
        fi
        r2_log uploaded "$EPISODE_NUMBER" "$name" "$md5"
        print_success "Available at $url (logged in $R2_UPLOAD_LOG)"
    fi

    # A fix of an already published episode: point its post to the new file
    post=$(find_post "$EPISODE_NUMBER")
    if [ -n "$post" ] && ! grep -qx "  mp3: $name" "$post"; then
        patch_post_audio "$post" "$name" "$(stat -f%z "$FINAL")" "$(post_duration "$FINAL")"
        print_success "Updated ${post:t} to $name, run publish.sh to deploy it"
    fi
}

##################################################################################

print_message "Preparing to execute the script"

set -euo pipefail

# Prepare the logs
prepare_logging "audio"

# Check on OS

OS="$(uname -s)"

if [ $OS != "Darwin" ]; then
    print_error "This script is meant to be running on macOS"
    exit 1
fi

# Init and check arguments

# Default values
EPISODE_NUMBER=""
FILE_SOURCE=""
YOUTUBE_URL=""
UPLOAD=false
TESTRUN=false
REWRITE=false
REDETECT_CUT=false
DEFER_CUT_REVIEW=false
VERBOSE_FLAG=()

# Read Arguments

while getopts ":e:y:l:utrcpv" opt; do
    case ${opt} in
        e )
            EPISODE_NUMBER=$OPTARG
            ;;
        y )
            YOUTUBE_URL=$OPTARG
            ;;
        l )
            FILE_SOURCE=${OPTARG:A}
            ;;
        u )
            UPLOAD=true
            ;;
        t )
            TESTRUN=true
            ;;
        r )
            REWRITE=true
            ;;
        c )
            REDETECT_CUT=true
            ;;
        p )
            DEFER_CUT_REVIEW=true
            ;;
        v )
            VERBOSE_FLAG=(-v)
            set -x
            ;;
        \? )
            echo "Invalid option: -$OPTARG (-e -y/-l [-u] [-t] [-r] [-c] [-p] [-v])" >&2
            exit 1
            ;;
        : )
            echo "Option -$OPTARG requires an argument (-e -y/-l [-u] [-t] [-r] [-c] [-p] [-v])" >&2
            exit 1
            ;;
    esac
done

if [ -z "$EPISODE_NUMBER" ]; then
    print_error "This script needs episode number in order to work"
    exit 1
fi

# Files
RAW="raw$EPISODE_NUMBER.mp3"
CROPPED="cropped$EPISODE_NUMBER.mp3"
COMPRESSED="compressed$EPISODE_NUMBER.mp3"
FINAL="cow$EPISODE_NUMBER.mp3"
FINAL_RECIPE="$FINAL.build"
STREAM_FILE="stream-$EPISODE_NUMBER.json"
RAW_TRANSCRIPT="transcript-$EPISODE_NUMBER.raw.json"
TRANSCRIPT="transcript-$EPISODE_NUMBER.json"
TRANSCRIPT_TXT="transcript-$EPISODE_NUMBER.txt"
CUT_FILE="cut-$EPISODE_NUMBER.txt"
CUT_INFO="cut-$EPISODE_NUMBER.info"
END_FILE="end-$EPISODE_NUMBER.txt"
END_INFO="end-$EPISODE_NUMBER.info"
RECORDS="Records-$EPISODE_NUMBER.csv"
RECORDS_CUT="Records-$EPISODE_NUMBER.cut"
CROPPED_CUT=""

prepare_dir "$EPISODE_NUMBER"

prepare_raw
transcribe_raw
detect_cut
CUT=$(read_cut)
END=$(read_end)
if final_up_to_date; then
    print_message "$FINAL is already built from this audio and cut, reusing it"
    PREVIEW_FILE="$FINAL"
elif ! headless; then
    crop    # for Quick Look; the headless review shows transcript lines, so it crops once the cut is approved
fi
shift_to_podcast_timeline
preview

if ! final_up_to_date; then    # also after a new cut set at the preview
    [ "$CROPPED_CUT" = "$CUT $END" ] || crop
    if [ "$TESTRUN" = false ]; then
        add_compression
    else
        print_message "No compression on test run"
        COMPRESSED="$CROPPED"
    fi
    add_metadata
fi

if [ "$UPLOAD" = "false" ]; then
    print_success "The script has finished successfuly without file upload 🐮."
    clean
    exit 0
fi

r2_upload
print_success "Audio file is successfully prepared and uploaded 🐮."
clean
