#!/bin/zsh

# Tell Discord the live has started: waits until YouTube says the broadcast is live, then posts in
# DISCORD_CHANNEL_ID, as a reply to live.sh's announcement. OBS starts it on Start Streaming (obs-live.lua).
#
# Usage: ./live-now.sh [-e <ep>] [-n] [-v]
#
#   -e  episode number. Default: the latest one prepared with live.sh
#   -n  dry run: shows the broadcast's status and the message, waits for nothing, posts nothing
#
# One message per live: its id is saved in live-<ep>.json, and a rerun posts nothing.
# Nobody sees a terminal when OBS runs it, so results are also macOS notifications (and in .logs).

SCRIPTS_DIR="${0:A:h}"
cd "$SCRIPTS_DIR"

. ./messages.sh
. ./logging.sh
. ./vars.sh
. ./secrets.sh
. ./yt-api.sh
. ./discord-api.sh
. ./template.sh

set -euo pipefail

EPISODE="" DRY_RUN=false
while getopts ":e:nv" opt; do
    case ${opt} in
        e ) EPISODE=$OPTARG ;;
        n ) DRY_RUN=true ;;
        v ) set -x ;;
        * ) echo "Usage: $0 [-e <ep>] [-n] [-v]" >&2; exit 1 ;;
    esac
done
[[ -z "$EPISODE" || "$EPISODE" == <-> ]] || { print_error "-e wants an episode number"; exit 1; }

prepare_logging "live-now"
exec > >(tee -a "$LOG") 2>&1
DISCORD_BOT_TOKEN="${DISCORD_BOT_TOKEN:-}"

notify() {
    [ "$DRY_RUN" = true ] || osascript -e 'on run a' -e 'display notification (item 1 of a) with title "Cowsay Live"' -e 'end run' -- "$1" > /dev/null 2>&1 || true
}
fail() { print_error "$1"; notify "⚠️ $1"; exit 1; }

# The live: the highest episode number with a live-<ep>.json
if [ -z "$EPISODE" ]; then
    STATES=("$COWSAY_DIR"/<->/live-<->.json(Nn))
    (( ${#STATES} )) || fail "No live prepared with live.sh, Discord not notified"
    EPISODE="${STATES[-1]:h:t}"
fi
STATE="$COWSAY_DIR/$EPISODE/live-$EPISODE.json"
[ -s "$STATE" ] || fail "Live $EPISODE wasn't prepared with live.sh, Discord not notified"
state_get() { jq -r "$1 // empty" "$STATE"; }

# One at a time: stopping and starting the stream in OBS runs this again while the first may still be waiting
if [ "$DRY_RUN" = false ]; then
    zmodload zsh/system
    LOCK="${TMPDIR:-/tmp}/cowsay-live-now-$EPISODE.lock"
    : >> "$LOCK"
    zsystem flock -t 0 "$LOCK" 2> /dev/null || { print_message "Already waiting for live $EPISODE"; exit 0; }
fi

if [ -n "$(state_get .discord.live_message_id)" ]; then
    print_message "Discord already knows about live $EPISODE: $(state_get .discord.live_message_url)"
    [ "$DRY_RUN" = true ] || exit 0
fi

YT_ID=$(state_get .youtube.id)
[ -n "$YT_ID" ] || fail "Live $EPISODE has no YouTube broadcast, Discord not notified"
[ -n "$DISCORD_BOT_TOKEN" ] && [ -n "$DISCORD_CHANNEL_ID" ] || fail "Discord isn't set up, not notified"
yt_access_token > /dev/null || fail "YouTube login expired. Run ./youtube-auth.sh, then ./live-now.sh"

# Wait for YouTube. A failed request is only retried: the network may be settling
START=$SECONDS LIFE=""
print_message "Live $EPISODE: waiting for YouTube ($YT_ID)"
while true; do
    BROADCAST=$(yt_api GET "$YT_API/liveBroadcasts?part=snippet,status&id=$YT_ID" | jq -c '.items[0] // empty') || BROADCAST=""
    LIFE=$(jq -r '.status.lifeCycleStatus // empty' <<< "$BROADCAST")
    [ "$DRY_RUN" = false ] || break
    case $LIFE in
        live ) break ;;
        complete|revoked ) fail "Live $EPISODE is already over on YouTube, Discord not notified" ;;
    esac
    (( SECONDS - START < LIVE_NOW_WAIT )) || fail "Live $EPISODE isn't live on YouTube (${LIFE:-no answer}), Discord not notified"
    sleep 15
done

# The title as it is on YouTube now: it may have been edited there, and live.sh saves none without subjects
TITLE=$(jq -r '.snippet.title // empty' <<< "$BROADCAST")
MESSAGE=$(render_template "$LIVE_TEMPLATE_DISCORD_LIVE" "MENTION=$DISCORD_LIVE_MENTION" "TITLE=${TITLE:-Live $EPISODE}" \
    "EPISODE=$EPISODE" "YOUTUBE_URL=$(state_get .youtube.url)") || fail "The Discord message template is broken, not notified"
BODY=$(jq -cn --arg c "$MESSAGE" --argjson m "$(discord_mentions "$DISCORD_LIVE_MENTION")" --arg r "$(state_get .discord.message_id)" \
    '{ content: $c, allowed_mentions: $m } + (if $r != "" then { message_reference: { message_id: $r, fail_if_not_exists: false } } else {} end)')

if [ "$DRY_RUN" = true ]; then
    print_message "YouTube status: ${LIFE:-no answer}. Would post:"
    print -r -- "$MESSAGE"
    jq 'del(.content)' <<< "$BODY"
    exit 0
fi

SENT=$(discord_api POST "/channels/$DISCORD_CHANNEL_ID/messages" "$BODY") || fail "Live $EPISODE is on, but the Discord message failed (see .logs)"
URL="${$(state_get .discord.message_url)%/*}/$(jq -r .id <<< "$SENT")"
jq --arg id "$(jq -r .id <<< "$SENT")" --arg url "$URL" '.discord.live_message_id = $id | .discord.live_message_url = $url' "$STATE" > "$STATE.tmp"
mv "$STATE.tmp" "$STATE"
print_success "Discord notified: $URL"
notify "🔴 Discord notified: live $EPISODE is on"
