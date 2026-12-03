#!/bin/zsh

# Measure how the YouTube video is shifted against our raw recording.
#
# Usage: ./yt-align.sh -e <episode> [-r] [-d <seconds>] [-v]
#   -r  measure again
#   -d  the video's duration on YouTube now (youtube-update.sh passes it): when it differs from the one in
#       stream-<ep>.json by more than YT_EDIT_TOLERANCE, the video was edited (trimmed in YouTube Studio)
#       and the offset is measured again
#
# The YouTube video doesn't always start where raw<ep>.mp3 starts: when the raw audio is YouTube's
# own download they match, but a local recording can have minutes of pre-show the video doesn't
# have (episode 142: 171.2 s). Every YouTube time (description timestamps, captions) is
#   youtube time = raw time - offset
#
# The offset is measured by matching words in our transcript (transcript-<ep>.raw.json) with
# YouTube's automatic captions (downloaded with yt-dlp, free): the median time difference of
# words that occur only once in both. Without automatic captions (they appear a while after the
# stream) it falls back to the difference in duration, if that is large. After an edit, captions that
# still run past the new end are from before the edit and aren't used; the fallback then assumes
# the video was trimmed at the start: new offset = old offset + how much shorter the video got.
#
# Output: youtube-offset-<ep>.txt  seconds, raw minus YouTube (%.3f)
#         youtube-offset-<ep>.info  method<TAB>evidence

SCRIPTS_DIR="${0:A:h}"
cd "$SCRIPTS_DIR"

. ./messages.sh
. ./logging.sh
. ./vars.sh
. ./utils.sh
. ./yt-helpers.sh

set -euo pipefail

EPISODE_NUMBER=""
REWRITE=false
CURRENT_DURATION=""

while getopts ":e:rd:v" opt; do
    case ${opt} in
        e ) EPISODE_NUMBER=$OPTARG ;;
        r ) REWRITE=true ;;
        d ) CURRENT_DURATION=$OPTARG ;;
        v ) set -x ;;
        * ) echo "Usage: $0 -e <episode> [-r] [-d <seconds>] [-v]" >&2; exit 1 ;;
    esac
done

if [ -z "$EPISODE_NUMBER" ]; then
    print_error "This script needs episode number in order to work"
    exit 1
fi

prepare_logging "yt-align"
prepare_dir "$EPISODE_NUMBER"

EP="$EPISODE_NUMBER"
OUTPUT="youtube-offset-$EP.txt"
INFO="youtube-offset-$EP.info"
STREAM_FILE="stream-$EP.json"
TRANSCRIPT="transcript-$EP.raw.json"
RAW="raw$EP.mp3"

# Edited on YouTube since the offset was measured?
EDITED=false
if [ -n "$CURRENT_DURATION" ] && [ -s "$OUTPUT" ] && [ -s "$STREAM_FILE" ]; then
    KNOWN_DURATION=$(jq -r '.duration // empty' "$STREAM_FILE")
    if [ -n "$KNOWN_DURATION" ] && (( CURRENT_DURATION - KNOWN_DURATION > YT_EDIT_TOLERANCE || KNOWN_DURATION - CURRENT_DURATION > YT_EDIT_TOLERANCE )); then
        EDITED=true
        REWRITE=true
        PREV_OFFSET=$(< "$OUTPUT")
        print_message "The video was edited on YouTube: it lasts $(printf %.0f "$CURRENT_DURATION") s now, $(printf %.0f "$KNOWN_DURATION") s before. Measuring the offset again"
        jq --argjson d "$CURRENT_DURATION" '.duration = $d' "$STREAM_FILE" > "$STREAM_FILE.tmp" && mv "$STREAM_FILE.tmp" "$STREAM_FILE"
    fi
fi

if [ -s "$OUTPUT" ] && [ "$REWRITE" = false ]; then
    print_message "YouTube offset: $(< "$OUTPUT") s ($(cut -f1 "$INFO" 2>/dev/null || echo cached))"
    exit 0
fi

for f in "$STREAM_FILE" "$TRANSCRIPT"; do
    if [ ! -s "$f" ]; then
        print_error "$f not found in $EPISODE_DIR (run stream.sh and audio.sh first)"
        exit 1
    fi
done

write_offset() {
    printf "%.3f\n" "$1" > "$OUTPUT"
    print -r -- "$2"$'\t'"$3" > "$INFO"
    print_success "YouTube offset: $(< "$OUTPUT") s, $2: $3"
}

# 1. Word matching against YouTube's automatic captions
check_ytdlp
rm -f youtube-autosubs-$EP.*(N)
yt-dlp --skip-download --write-auto-subs --sub-langs "$YT_LANGUAGE,$YT_LANGUAGE-orig" --sub-format json3 \
    -o "youtube-autosubs-$EP.%(ext)s" "$(jq -r '.url' "$STREAM_FILE")" >> "$LOG" 2>&1 || true
SUBS=(youtube-autosubs-$EP.*.json3(N))
YT_DURATION=$(jq -r '.duration // empty' "$STREAM_FILE")

# Captions running past the end of the video were made before it was edited
if (( ${#SUBS} )) && [ -n "$YT_DURATION" ]; then
    SUBS_END=$(jq '[ .events[] | ((.tStartMs // 0) + (.dDurationMs // 0)) ] | max / 1000' "${SUBS[1]}")
    if (( SUBS_END > YT_DURATION + YT_EDIT_TOLERANCE )); then
        print_message "The automatic captions are from before the edit (they run to $(printf %.0f "$SUBS_END") s, the video lasts $(printf %.0f "$YT_DURATION") s)"
        SUBS=()
    fi
fi

if (( ${#SUBS} )); then
    RESULT=$(jq -n --slurpfile y "${SUBS[1]}" --slurpfile t "$TRANSCRIPT" '
        def norm: ascii_downcase | gsub("[^\\p{L}]"; "");
        def unique_words: map(select(.w | length >= 7)) | group_by(.w) | map(select(length == 1) | .[0] | { key: .w, value: .t }) | from_entries;
        ([ $y[0].events[] | select(.segs) | .tStartMs as $s | .segs[]
           | { w: (.utf8 | norm), t: (($s + (.tOffsetMs // 0)) / 1000) } ] | unique_words) as $Y
        | ([ $t[0].segments[] | .words[]? | { w: (.text | norm), t: .start } ] | unique_words) as $T
        | [ $Y | keys[] | select($T[.] != null) | $T[.] - $Y[.] ] | sort as $d
        | if ($d | length) == 0 then { matches: 0 }
          else ($d[($d | length / 2 | floor)]) as $m
            | { matches: ($d | length), median: $m, close: ([ $d[] | select(. - $m | fabs < 2) ] | length) } end')
    MATCHES=$(jq '.matches' <<< "$RESULT")
    CLOSE=$(jq '.close // 0' <<< "$RESULT")
    if (( MATCHES >= YT_ALIGN_MIN_MATCHES && CLOSE * 10 >= MATCHES * 8 )); then
        write_offset "$(jq '.median' <<< "$RESULT")" captions "$CLOSE of $MATCHES matched words within 2 s"
        exit 0
    fi
    print_message "The automatic captions don't match well enough ($CLOSE of $MATCHES words), falling back to the durations"
else
    print_message "No usable automatic captions on YouTube yet, falling back to the durations"
fi

# 2a. Edited video: assume the part cut away was at the start
if [ "$EDITED" = true ]; then
    TRIMMED=$(( KNOWN_DURATION - CURRENT_DURATION ))
    write_offset "$(( PREV_OFFSET + TRIMMED ))" trim "the video got $(printf %.0f "$TRIMMED") s shorter in an edit, assuming it was all cut from the start (approximate, run again with -r once YouTube has new captions)"
    exit 0
fi

# 2. Difference in duration: only trusted when it is large (a few seconds of difference is just the tail)
RAW_DURATION=$(ffprobe -v quiet -show_entries format=duration -of csv=p=0 "$RAW")
if [ -z "$YT_DURATION" ]; then
    write_offset 0 default "no stream duration, assuming the video starts with the raw audio"
elif [ -s "$RAW.obs" ]; then
    write_offset 0 obs "the raw audio was taken from the OBS recording at the stream's start"
elif (( RAW_DURATION - YT_DURATION > 15 )); then
    write_offset "$(( RAW_DURATION - YT_DURATION ))" duration "raw is $(printf %.0f $(( RAW_DURATION - YT_DURATION ))) s longer than the video, assuming it is all at the start (approximate, run again with -r once YouTube has captions)"
else
    write_offset 0 duration "raw and video last the same ($(printf %.0f "$RAW_DURATION") s vs $YT_DURATION s)"
fi
