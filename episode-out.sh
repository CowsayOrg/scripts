#!/bin/zsh

# Tell Discord a new episode is out: waits until it's on cowsay.show, Spotify and Apple Podcasts, then posts
# the links in DISCORD_EPISODE_CHANNEL_ID, pinging nobody. publish.sh starts it in the background for a new post.
#
# Usage: ./episode-out.sh -e <ep> [-a <apple url>] [-s <spotify url>] [-n] [-v]
#
#   -a  the episode's Apple Podcasts link (Share > Copy Link in the app): Apple isn't checked
#   -s  the episode's Spotify link: Spotify isn't checked
#   -n  dry run: checks once and shows the message, waits for nothing, posts nothing
#
# After EPISODE_OUT_CHECKS checks, a platform that still doesn't have it gets the show's link instead.
# Without the episode on cowsay.show nothing is posted.
# One message per episode: its id is saved in episode-out-<ep>.json, and a rerun posts nothing.
# Nobody sees a terminal when publish.sh runs it, so results are also macOS notifications (and in .logs).

SCRIPTS_DIR="${0:A:h}"
cd "$SCRIPTS_DIR"

. ./messages.sh
. ./logging.sh
. ./vars.sh
. ./secrets.sh
. ./discord-api.sh
. ./template.sh

set -euo pipefail

USAGE="Usage: $0 -e <ep> [-a <apple url>] [-s <spotify url>] [-n] [-v]"
EPISODE="" DRY_RUN=false APPLE_URL="" SPOTIFY_URL=""
while getopts ":e:a:s:nv" opt; do
    case ${opt} in
        e ) EPISODE=$OPTARG ;;
        a ) APPLE_URL=$OPTARG ;;
        s ) SPOTIFY_URL=$OPTARG ;;
        n ) DRY_RUN=true ;;
        v ) set -x ;;
        * ) echo "$USAGE" >&2; exit 1 ;;
    esac
done
[[ "$EPISODE" == <-> ]] || { echo "$USAGE" >&2; exit 1; }
APPLE_URL="${APPLE_URL%%&*}" SPOTIFY_URL="${SPOTIFY_URL%%\?*}"    # drop the tracking parameters (&uo=, ?si=)
[[ -z "$APPLE_URL" || "$APPLE_URL" == https://podcasts.apple.com/*\?i=<-> ]] || { echo "-a: not an Apple Podcasts episode link (https://podcasts.apple.com/...?i=...)" >&2; exit 1; }
[[ -z "$SPOTIFY_URL" || "$SPOTIFY_URL" =~ '^https://open\.spotify\.com/episode/[[:alnum:]]+$' ]] || { echo "-s: not a Spotify episode link (https://open.spotify.com/episode/...)" >&2; exit 1; }

prepare_logging "episode-out"
exec > >(tee -a "$LOG") 2>&1
DISCORD_BOT_TOKEN="${DISCORD_BOT_TOKEN:-}"

notify() {
    [ "$DRY_RUN" = true ] || osascript -e 'on run a' -e 'display notification (item 1 of a) with title "Cowsay Show"' -e 'end run' -- "$1" > /dev/null 2>&1 || true
}
fail() { print_error "$1"; notify "⚠️ $1"; exit 1; }

STATE="$COWSAY_DIR/$EPISODE/episode-out-$EPISODE.json"

# One at a time: a rerun by hand while the one from publish.sh is still waiting
if [ "$DRY_RUN" = false ]; then
    [ -d "${STATE:h}" ] || fail "No folder for episode $EPISODE in $COWSAY_DIR, Discord not notified"
    zmodload zsh/system
    LOCK="${TMPDIR:-/tmp}/cowsay-episode-out-$EPISODE.lock"
    : >> "$LOCK"
    zsystem flock -t 0 "$LOCK" 2> /dev/null || { print_message "Already waiting for episode $EPISODE"; exit 0; }
fi

if [ -s "$STATE" ]; then
    print_message "Discord already knows about episode $EPISODE: $(jq -r .url "$STATE")"
    [ "$DRY_RUN" = true ] || exit 0
fi

[ -n "$DISCORD_BOT_TOKEN" ] && [ -n "$DISCORD_EPISODE_CHANNEL_ID" ] || fail "Discord isn't set up, not notified"

# find_on <site|apple|spotify> <what to look for> <url>: prints what episode_out.py found, or nothing.
# A failed request or an odd answer is only logged: the next check tries again.
find_on() {
    curl -sfL --max-time 30 "$3" | python3 -I "$SCRIPTS_DIR/episode_out.py" "$1" "$2" || print_message "$1: the check failed" >&2
}

# Checks are counted, not hours: while the Mac sleeps nothing is checked, so that time doesn't count
SITE_URL="" TITLE="" CHECK=0
print_message "Episode $EPISODE: waiting for cowsay.show, Spotify and Apple Podcasts"
while true; do
    CHECK=$(( CHECK + 1 ))
    if [ -z "$SITE_URL" ]; then
        FOUND=$(find_on site "$EPISODE" "$SITE_FEED_URL")
        SITE_URL="${FOUND%%$'\t'*}" TITLE="${FOUND#*$'\t'}"
    fi
    if [ -n "$SITE_URL" ]; then    # the post's url and title are what the platforms are searched for
        # Apple: the show's page (the directory the Podcasts app reads), then the lookup API, which can lag behind it
        [ -n "$APPLE_URL" ] || APPLE_URL=$(find_on apple-page "$TITLE" "https://podcasts.apple.com/$APPLE_STORE/podcast/id$APPLE_PODCAST_ID")
        [ -n "$APPLE_URL" ] || APPLE_URL=$(find_on apple "$SITE_URL" "https://itunes.apple.com/lookup?id=$APPLE_PODCAST_ID&country=$APPLE_STORE&entity=podcastEpisode&limit=20")
        [ -n "$SPOTIFY_URL" ] || SPOTIFY_URL=$(find_on spotify "$TITLE" "https://open.spotify.com/embed/show/$SPOTIFY_SHOW_ID")
    fi
    print_message "$(date +%H:%M) cowsay.show: ${SITE_URL:-not yet}, Spotify: ${SPOTIFY_URL:-not yet}, Apple: ${APPLE_URL:-not yet}"
    [ -z "$SITE_URL" ] || [ -z "$APPLE_URL" ] || [ -z "$SPOTIFY_URL" ] || break
    [ "$DRY_RUN" = false ] && (( CHECK < EPISODE_OUT_CHECKS )) || break
    sleep $EPISODE_OUT_INTERVAL
done

[ -n "$SITE_URL" ] || fail "Episode $EPISODE isn't on cowsay.show, Discord not notified"

MESSAGE=$(render_template "$TEMPLATE_DISCORD_EPISODE" "TITLE=$TITLE" "EPISODE=$EPISODE" "SITE_URL=$SITE_URL" \
    "SPOTIFY_URL=${SPOTIFY_URL:-$SPOTIFY_SHOW_URL}" "APPLE_URL=${APPLE_URL:-$APPLE_SHOW_URL}") || fail "The Discord message template is broken, not notified"

if [ "$DRY_RUN" = true ]; then
    print_message "Would post:"
    print -r -- "$MESSAGE"
    exit 0
fi

BODY=$(jq -cn --arg c "$MESSAGE" --argjson m "$(discord_mentions "")" '{ content: $c, allowed_mentions: $m }')
SENT=$(discord_api POST "/channels/$DISCORD_EPISODE_CHANNEL_ID/messages" "$BODY") || fail "Episode $EPISODE is out, but the Discord message failed (see .logs)"
jq --arg s "$DISCORD_SERVER_ID" '{ message_id: .id, url: "https://discord.com/channels/\($s)/\(.channel_id)/\(.id)" }' <<< "$SENT" > "$STATE.tmp"
mv "$STATE.tmp" "$STATE"
print_success "Discord notified: $(jq -r .url "$STATE")"

MISSING=()
[ -n "$SPOTIFY_URL" ] || MISSING+=(Spotify)
[ -n "$APPLE_URL" ] || MISSING+=("Apple Podcasts")
notify "🎧 Discord notified: episode $EPISODE is out${MISSING:+ (not found on ${(j: and :)MISSING}, linked the show)}"
