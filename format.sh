#!/bin/zsh

# Required parameters:
# @raycast.schemaVersion 1
# @raycast.title cow format-topics
# @raycast.mode fullOutput

# Optional parameters:
# @raycast.icon 🎼
# @raycast.argument1 { "type": "text", "placeholder": "Episode Number" }
# @raycast.packageName cowsay-audio
# @raycast.needsConfirmation true

# Documentation:
# @raycast.description download audio from youtube
# @raycast.author vladd
# @raycast.authorURL https://raycast.com/vladd

# Turn Records-<ep>.csv (podcast timeline) into:
#   topics-<ep>.txt    YouTube description list, on the uncut video timeline (+ cut offset)
#   topics-<ep>.md     website topic list
#   chapters-<ep>.yml  Octopod chapter marks for the post front matter
#
# Usage: ./format.sh <episode> [-v]

. ./messages.sh
. ./logging.sh
. ./vars.sh
. ./utils.sh

print_message "Preparing to execute the script"

set -euo pipefail

if [ "${2:-}" = "-v" ]; then
    set -x
fi

# Prepare the logs
prepare_logging "topics_format"

# Check on OS

OS="$(uname -s)"

if [ $OS != "Darwin" ]; then
    print_message "This script is meant to be running on macOS"
    exit 1
fi

# Check for episode number to be present

if [ -z "${1:-}" ]; then
    print_error "This script needs episode number in order to work"
    exit 1
fi

# Dirs

prepare_dir "$1"

INPUT_FILE="Records-$1.csv"
INTERMEDIETE_FILE="temp.csv"
YOUTUBE_TOPICS_FILE="topics-$1.txt"
EPISODE_TOPICS_FILE="topics-$1.md"
CHAPTERS_FILE="chapters-$1.yml"
CUT_FILE="cut-$1.txt"

if [ ! -f "$INPUT_FILE" ]; then
    print_error "$INPUT_FILE not found in $EPISODE_DIR"
    exit 1
fi

csvformat -D "¬" "$INPUT_FILE" > "$INTERMEDIETE_FILE" 2>> "$LOG"

rm -f "$YOUTUBE_TOPICS_FILE" "$EPISODE_TOPICS_FILE" "$CHAPTERS_FILE"
touch "$YOUTUBE_TOPICS_FILE" "$EPISODE_TOPICS_FILE" "$CHAPTERS_FILE"

# YouTube time = podcast time + cut - YouTube offset (yt-align.sh: how much of the raw audio's start
# the video doesn't have). Without an offset file the video is assumed to start with the raw audio.
CUT=0
LEGACY_CUT=false
if [ -f "$CUT_FILE" ]; then
    CUT_VALUE=$(< "$CUT_FILE")
    if [[ "$CUT_VALUE" == *:* ]]; then    # old manual cut files (HH:MM:SS)
        IFS=: read -r h m sec <<< "$CUT_VALUE"
        CUT=$(( 10#$h * 3600 + 10#$m * 60 + 10#${sec%.*} ))
        LEGACY_CUT=true
    else
        CUT=$CUT_VALUE
    fi
fi
YT_OFFSET_FILE="youtube-offset-$1.txt"
if [ -f "$YT_OFFSET_FILE" ]; then
    YT_OFFSET=$(< "$YT_OFFSET_FILE")
elif [ "$LEGACY_CUT" = true ]; then
    YT_OFFSET=$CUT    # the old flow never shifted the YouTube times
else
    YT_OFFSET=0
fi
typeset -i OFFSET=$(printf "%.0f" $(( CUT - YT_OFFSET )))    # typeset -i turns "-0" into 0

# The video starts OFFSET s before the podcast's Intro: when that is long enough for a YouTube chapter
# (10 s), it is the pre-show, chaptered on its own; otherwise the Intro starts at 00:00:00
PRE_SHOW=false
if (( OFFSET >= 10 )); then
    PRE_SHOW=true
fi

# to_seconds HH:MM:SS -> seconds
to_seconds() {
    local h m s
    IFS=: read -r h m s <<< "$1"
    print -r -- $(( 10#$h * 3600 + 10#$m * 60 + 10#$s ))
}

# to_hms seconds -> HH:MM:SS
to_hms() {
    printf "%02d:%02d:%02d" $(( $1 / 3600 )) $(( $1 % 3600 / 60 )) $(( $1 % 60 ))
}

SQ="'"

# source_name <url>: the link's source for the show notes, like HackerNews or TheVerge: known sites by
# name, else the site's own name (lists.zx2c4.com -> Zx2c4)
source_name() {
    local host=${${${1#*://}%%/*}:l}
    host=${host#www.}
    case "$host" in
        news.ycombinator.com) print HackerNews ;;
        lobste.rs) print Lobsters ;;
        *.reddit.com|reddit.com) print Reddit ;;
        x.com|twitter.com) print X ;;
        bsky.app) print Bluesky ;;
        github.com) print GitHub ;;
        youtube.com|youtu.be|m.youtube.com) print YouTube ;;
        theverge.com) print TheVerge ;;
        techcrunch.com) print TechCrunch ;;
        arstechnica.com) print ArsTechnica ;;
        wired.com) print Wired ;;
        engadget.com) print Engadget ;;
        techmeme.com) print Techmeme ;;
        404media.co) print 404Media ;;
        theregister.com) print TheRegister ;;
        bbc.com|bbc.co.uk) print BBC ;;
        reuters.com) print Reuters ;;
        bloomberg.com) print Bloomberg ;;
        cnbc.com) print CNBC ;;
        nytimes.com) print NYTimes ;;
        wsj.com) print WSJ ;;
        ft.com) print FT ;;
        theguardian.com) print TheGuardian ;;
        9to5mac.com) print 9to5Mac ;;
        9to5google.com) print 9to5Google ;;
        macrumors.com) print MacRumors ;;
        tomshardware.com) print TomsHardware ;;
        zdnet.com) print ZDNet ;;
        *) local parts=(${(s:.:)host})
           local name=${parts[-2]:-$host}
           [[ "${parts[-2]}" == (co|com|org|net|ac|gov) && ${#parts} -ge 3 ]] && name=${parts[-3]}
           print -r -- "${(C)name}" ;;
    esac
}

print_message "Processing the file"

if [ "$PRE_SHOW" = true ]; then
    echo "00:00:00 - $YT_PRE_SHOW_TITLE" >> "$YOUTUBE_TOPICS_FILE"
fi

while IFS=¬ read -r col1 col2 col3
do
    TIME=${col1:0:-4}
    if [ "$col2" = "moment" ] || [ "$col2" = "cut" ] || [ "$col2" = "" ]; then
        continue
    fi

    VIDEO_SECONDS=$(( $(to_seconds "$TIME") + OFFSET ))
    if { [ "$col2" = "Intro" ] && [ "$PRE_SHOW" = false ]; } || (( VIDEO_SECONDS < 0 )); then
        VIDEO_SECONDS=0    # YouTube chapters need the first timestamp at 00:00:00
    fi
    VIDEO_TIME=$(to_hms $VIDEO_SECONDS)
    echo "  - '$col1 ${col2//$SQ/$SQ$SQ}'" >> "$CHAPTERS_FILE"

    if [ "$col2" = "Intro" ] || [ "$col2" = "Outro" ]; then
        echo "$VIDEO_TIME - $col2"  >> "$YOUTUBE_TOPICS_FILE"
    elif [ "$col3" = "" ]; then
        echo "$VIDEO_TIME - $col2"  >> "$YOUTUBE_TOPICS_FILE"
        echo "* $col2"  >> "$EPISODE_TOPICS_FILE"
    else
        # Links are separated by spaces: one link makes the whole title a link, several are listed
        # Links nobody else can open (TRELLO_LINK_EXCLUDE: private docs, chats, Trello uploads) are dropped,
        # also from old manual Records files
        LINKS=()
        for l in ${=col3}; do
            excluded=false
            for p in "${TRELLO_LINK_EXCLUDE[@]}"; do
                if print -r -- "$l" | grep -qiE "$p"; then excluded=true; break; fi
            done
            [ "$excluded" = false ] && LINKS+=("$l")
        done
        # The story's page on the news radar (a Trello card pushed from its app) is the title's link, the
        # others follow it named by their source: [HackerNews], [TheVerge]. Without one, a single link
        # is the title's and several are named the same way
        MAIN=""
        OTHERS=()
        for l in "${LINKS[@]}"; do
            if [ -z "$MAIN" ] && [[ "$l" == ${NEWS_STORY_PREFIX}* ]]; then MAIN="$l"; else OTHERS+=("$l"); fi
        done
        if [ -z "$MAIN" ] && [ ${#OTHERS} -eq 1 ]; then
            MAIN="${OTHERS[1]}"
            OTHERS=()
        fi
        MD_LINKS=()
        typeset -A SEEN_NAMES=()
        for l in "${OTHERS[@]}"; do
            name=$(source_name "$l")
            SEEN_NAMES[$name]=$(( ${SEEN_NAMES[$name]:-0} + 1 ))
            (( SEEN_NAMES[$name] > 1 )) && name="$name ${SEEN_NAMES[$name]}"
            MD_LINKS+=("[$name]($l)")
        done
        TITLE_MD="$col2"
        [ -n "$MAIN" ] && TITLE_MD="[$col2]($MAIN)"
        ALL=(${MAIN:+$MAIN} "${OTHERS[@]}")
        if [ ${#ALL} -eq 0 ]; then
            echo "$VIDEO_TIME - $col2"  >> "$YOUTUBE_TOPICS_FILE"
        else
            echo "$VIDEO_TIME - $col2: ${(j:, :)ALL}"  >> "$YOUTUBE_TOPICS_FILE"
        fi
        if [ ${#MD_LINKS} -eq 0 ]; then
            echo "* $TITLE_MD"  >> "$EPISODE_TOPICS_FILE"
        else
            echo "* $TITLE_MD (${(j:, :)MD_LINKS})"  >> "$EPISODE_TOPICS_FILE"
        fi
    fi
done <  "$INTERMEDIETE_FILE"

rm -f "$INTERMEDIETE_FILE"

# Chapters must be in time order (lines start with the zero-padded time)
sort -o "$CHAPTERS_FILE" "$CHAPTERS_FILE"

if [ "$OFFSET" != "0" ]; then
    print_message "YouTube timestamps shifted by $OFFSET s (cut $CUT s, the video starts $YT_OFFSET s into the raw audio)"
fi

print_success "The show notes and chapters have been formatted 🐮"
