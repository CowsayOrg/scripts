#!/bin/zsh

# Required parameters:
# @raycast.schemaVersion 1
# @raycast.title cow template-yt
# @raycast.mode fullOutput

# Optional parameters:
# @raycast.icon 🎥
# @raycast.argument1 { "type": "text", "placeholder": "Episode Number" }
# @raycast.packageName cowsay-audio
# @raycast.needsConfirmation true

# Documentation:
# @raycast.description download audio from youtube
# @raycast.author vladd
# @raycast.authorURL https://raycast.com/vladd

#1 episode number 
#2 episode duration
#3 episode title
#4 audio file size

. ./messages.sh
. ./logging.sh
. ./vars.sh
. ./template.sh

# Prepare the logs
prepare_logging "youtube"

set -euo pipefail
# set -x

print_message "Preparing to execute the script"

# Check for episode number to be present
if [ -z "$1" ]; then
    print_error "This script needs episode number in order to work"
    exit 1
fi

# Check on OS

OS="$(uname -s)"

if [ $OS != "Darwin" ]; then
    print_message "This script is meant to be running on macOS"
    exit 1
fi

# Dirs

EPISODE_DIR=""$COWSAY_DIR"/$1"

if [ ! -d "$EPISODE_DIR" ]; then
    mkdir -p "$EPISODE_DIR" > "$LOG" 2>&1
fi
cd "$EPISODE_DIR" > "$LOG" 2>&1

TOPICS_FILE="topics-"$1".txt"
OUTPUT_FILE="youtube-"$1".txt"
rm -f "$OUTPUT_FILE" > "$LOG" 2>&1

# The text lives in templates/live-description.txt, shared with live.sh
render_template "$LIVE_TEMPLATE_DESC" "TOPICS=$(< "$TOPICS_FILE")" > "$OUTPUT_FILE"

if headless; then
    print_message "Description: $OUTPUT_FILE (headless, not copied to the clipboard)"
else
    pbcopy < "$OUTPUT_FILE" > "$LOG" 2>&1
fi

print_success "Youtube(Facebook) show notes have been successfully created"