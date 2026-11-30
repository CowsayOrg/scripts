#!/bin/zsh

# Required parameters:
# @raycast.schemaVersion 1
# @raycast.title cow trello
# @raycast.mode fullOutput

# Optional parameters:
# @raycast.icon 📝
# @raycast.argument1 { "type": "text", "placeholder": "List Name" }
# @raycast.argument2 { "type": "text", "placeholder": "Episode Number" }
# @raycast.packageName cowsay-audio
# @raycast.needsConfirmation true

# Documentation:
# @raycast.description export the episode's Trello topics and their links
# @raycast.author vladd
# @raycast.authorURL https://raycast.com/vladd

# Export the episode's Trello cards (the planned topics) with all their links.
#
# Usage: ./trello.sh -e <episode> [-l "<list name>"] [-v]
#        ./trello.sh "<list name>" <episode>      (old form, still works)
#
# Without -l the list is found by the stream date (stream-<ep>.json, from stream.sh): the board has
# one list per show named after its date ("Nov 20", "28 July", "16th of September", "8 окт"...).
# Archived lists are searched too. Among lists with that day and month, the one created last
# before the stream wins.
#
# Links of a card: its attachments, then the URLs in its description (only the first one when there are
# more than 3 different ones: that's a pasted article, not a list of sources), without duplicates and
# without $TRELLO_LINK_EXCLUDE (private prep notes: Google Docs, chatgpt.site pages, uploads).
#
# Output: trello-<ep>.json  { list: {id, name}, cards: [ {name, links: [...], desc} ] }

SCRIPTS_DIR="${0:A:h}"
cd "$SCRIPTS_DIR"

. ./messages.sh
. ./vars.sh
. ./secrets.sh
. ./logging.sh
. ./utils.sh
. ./trello-api.sh

set -euo pipefail

EPISODE_NUMBER=""
LIST_NAME=""

if [ $# -eq 2 ] && [[ "$1" != -* ]]; then    # old form: "<list name>" <episode>
    LIST_NAME="$1"
    EPISODE_NUMBER="$2"
else
    while getopts ":e:l:v" opt; do
        case ${opt} in
            e ) EPISODE_NUMBER=$OPTARG ;;
            l ) LIST_NAME=$OPTARG ;;
            v ) set -x ;;
            * ) echo "Usage: $0 -e <episode> [-l \"<list name>\"] [-v]" >&2; exit 1 ;;
        esac
    done
fi

if [ -z "$EPISODE_NUMBER" ]; then
    print_error "This script needs episode number in order to work"
    exit 1
fi
if ! command -v jq > /dev/null 2>&1; then
    print_error "jq is not installed. Please install it to continue"
    exit 1
fi

prepare_logging "trello"
prepare_dir "$EPISODE_NUMBER"

OUTPUT="trello-$EPISODE_NUMBER.json"
STREAM_FILE="stream-$EPISODE_NUMBER.json"

LISTS=$(trello_lists)

if [ -n "$LIST_NAME" ]; then
    LIST=$(trello_list_by_name "$LISTS" "$LIST_NAME")
    if [ -z "$LIST" ]; then
        print_error "List '$LIST_NAME' not found on the board"
        exit 1
    fi
else
    if [ ! -s "$STREAM_FILE" ] || [ -z "$(jq -r '.streamed_at // empty' "$STREAM_FILE")" ]; then
        "$SCRIPTS_DIR/stream.sh" -e "$EPISODE_NUMBER" > /dev/null 2>&1 || true    # gets the stream date
    fi
    STREAMED_AT=$(jq -r '.streamed_at // empty' "$STREAM_FILE" 2>/dev/null || true)
    if [ -z "$STREAMED_AT" ]; then
        print_error "No stream date for episode $EPISODE_NUMBER, can't find its Trello list. Give the list name: -l \"<name>\""
        exit 1
    fi
    LIST=$(trello_list_for_time "$LISTS" "$STREAMED_AT")
    if [ -z "$LIST" ]; then
        print_error "No Trello list for $(TZ="$SHOW_TIMEZONE" date -r "$STREAMED_AT" "+%e %B" | sed 's/^ //') (the stream date of episode $EPISODE_NUMBER). Give the list name: -l \"<name>\""
        exit 1
    fi
fi

print_message "Trello list: $(jq -r '.name' <<< "$LIST")"

trello_cards "$LIST" > "$OUTPUT"

print_success "Exported $(jq '.cards | length' "$OUTPUT") topics with $(jq '[.cards[].links[]] | length' "$OUTPUT") links to $EPISODE_DIR/$OUTPUT"
jq -r '.cards[] | "  \(.name): \(.links | length) link(s)"' "$OUTPUT"
