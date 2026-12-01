#!/bin/zsh

# Make the next show's Trello list, so its topics have somewhere to go. publish.sh runs it after a publish.
#
# Usage: ./trello-next.sh [-d YYYY-MM-DD] [-n] [-v]
#   -d  the show date (default: the next live, LIVE_WEEKDAY at LIVE_TIME in LIVE_TIMEZONE, like live.sh)
#   -n  dry run: say what would be made
#
# The list is named like "Dec 8" (the name live.sh and trello.sh look for) and goes first among the show
# lists, after the board's own lists. Nothing is made when a list for that date already exists (archived ones
# count too, see trello_list_for_time).

SCRIPTS_DIR="${0:A:h}"
cd "$SCRIPTS_DIR"

. ./messages.sh
. ./vars.sh
. ./secrets.sh
. ./trello-api.sh

set -euo pipefail

DAY="" DRY_RUN=false
while getopts ":d:nv" opt; do
    case ${opt} in
        d ) DAY=$OPTARG ;;
        n ) DRY_RUN=true ;;
        v ) set -x ;;
        * ) echo "Usage: $0 [-d YYYY-MM-DD] [-n] [-v]" >&2; exit 1 ;;
    esac
done

TIMES=$(python3 -I "$SCRIPTS_DIR/live.py" times "$DAY" "$LIVE_TIME" "$LIVE_WEEKDAY" "$LIVE_TIMEZONE" "$SHOW_TIMEZONE" "$LIVE_DURATION_MIN")
EPOCH=$(jq -r .epoch <<< "$TIMES")
NAME=$(TZ="$LIVE_TIMEZONE" date -r "$EPOCH" '+%b %-d')

LISTS=$(trello_lists)
EXISTING=$(trello_list_for_time "$LISTS" "$EPOCH" "$LIVE_TIMEZONE")
if [ -n "$EXISTING" ]; then
    print_message "The Trello list for the next show is already there: $(jq -r .name <<< "$EXISTING")"
    exit 0
fi

POS=$(trello_new_list_pos "$LISTS")
if [ "$DRY_RUN" = true ]; then
    print_message "Would make the Trello list \"$NAME\" (position $POS)"
    exit 0
fi
# boards/<id>/lists, not lists?idBoard=: TRELLO_BOARD_ID is the board's short link, which idBoard doesn't take
trello_post "boards/$TRELLO_BOARD_ID/lists" --data-urlencode "name=$NAME" --data-urlencode "pos=$POS" > /dev/null
print_success "Made the Trello list \"$NAME\" for the next show 📝"
