#!/bin/zsh

# OBS recordings (sourced by find-audio.sh and audio.sh). Needs vars.sh and transcript.sh (audio_duration).
#
# OBS records with the stream and goes on after it stops, into $OBS_RECORDINGS_DIR/YYYY-MM-DD_HH-MM-SS.mp3, named
# after the recording's start on this Mac's clock. One recording can hold several streams (a test, a restart), so
# an episode's recording is the one that covers its stream, from streamed_at for duration (stream-<ep>.json).

# obs_start <file>: when the recording started (epoch), nothing if the file isn't named like one
obs_start() {
    [[ "${1:t}" == <->-<->-<->_<->-<->-<->.mp3 ]] || return 0
    date -j -f '%Y-%m-%d_%H-%M-%S' "${1:t:r}" +%s 2> /dev/null || true
}

# obs_covers <file> <stream json>: true if the recording has the whole stream (within AUDIO_DURATION_TOLERANCE)
obs_covers() {
    local start at len dur
    start=$(obs_start "$1")
    at=$(jq -r '.streamed_at // empty' "$2" 2> /dev/null || true)
    len=$(jq -r '.duration // empty' "$2" 2> /dev/null || true)
    [ -n "$start" ] && [ -n "$at" ] && [ -n "$len" ] || return 1
    (( start <= at + AUDIO_DURATION_TOLERANCE )) || return 1
    dur=$(audio_duration "$1" 2> /dev/null || true)
    [[ "$dur" == <->(|.<->) ]] || return 1
    (( start + dur >= at + len - AUDIO_DURATION_TOLERANCE ))
}

# obs_find <stream json>: the newest recording that covers the stream, nothing if there is none
obs_find() {
    local f
    for f in "$OBS_RECORDINGS_DIR"/*.mp3(NOn); do
        if obs_covers "$f" "$1"; then print -r -- "$f"; return 0; fi
    done
    return 0
}

# obs_extract <file> <stream json> <out mp3>: the stream's part of the recording and up to OBS_TAIL seconds after it,
# without re-encoding. What was recorded before the stream is left out, so the result starts where the video does.
obs_extract() {
    local lead len
    (( lead = $(jq -r '.streamed_at' "$2") - $(obs_start "$1") ))
    (( lead > 0 )) || lead=0
    (( len = $(jq -r '.duration' "$2") + OBS_TAIL ))
    ffmpeg -nostdin -y -ss "$lead" -i "$1" -map 0:a:0 -t "$len" -c copy "$3" >> "${LOG:-/dev/null}" 2>&1
}
