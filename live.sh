#!/bin/zsh

# Prepare the next live: pick the subjects from the show's Trello list, then schedule the YouTube live,
# post it on the Facebook Page and Instagram, announce it on Discord (a message and a scheduled event) and add it to the
# hosts' and the public Google Calendar, all from the same title and texts (templates/, vars.sh "Live prep").
#
# Usage: ./live.sh [-e <ep>] [-d YYYY-MM-DD] [-t HH:MM] [-s "2,5,1"] [-p] [-T] [-y] [-n] [-v]
#        ./live.sh -k      list the YouTube streams (keys) to put in YT_LIVE_STREAM_ID
#        ./live.sh -c      list the Discord servers and channels the bot sees, for DISCORD_CHANNEL_ID
#
#   -e  episode number. Default: the last episode streamed on YouTube + 1
#   -d  date of the live, -t its time (in LIVE_TIMEZONE). Default: the next LIVE_WEEKDAY at LIVE_TIME
#   -s  the cards to put in the title, by their number in the list, in order (no question asked). Claude turns
#       them into short subjects for the title (LIVE_TITLE_LLM); the card names are used if it fails
#       No list or no cards yet: the live is made titled LIVE_TITLE_FORMAT_NO_SUBJECTS ("Live <n>") without the
#       Instagram post, and the next rerun picks the subjects and updates everything (and posts on Instagram).
#   -p  pick the subjects again (a rerun reuses the saved ones)
#   -T  no topics block in the description
#   -y  don't ask: create, and update what differs (an ambiguous match still stops)
#   -n  dry run: shows everything, changes nothing, saves nothing
#
# Reruns are safe. Everything made is saved in $COWSAY_DIR/<ep>/live-<ep>.json. On a rerun each item is
# compared with what it should be, and only what differs is updated (after asking). Items made by hand
# (a live scheduled in Studio, a calendar event) are found and offered for update, not duplicated.
# Headless (COWSAY_HEADLESS=1): gate "live" before anything is created or changed.

SCRIPTS_DIR="${0:A:h}"
cd "$SCRIPTS_DIR"

. ./messages.sh
. ./logging.sh
. ./vars.sh
. ./secrets.sh
. ./utils.sh
. ./yt-helpers.sh
. ./yt-api.sh
. ./gcal-api.sh
. ./discord-api.sh
. ./trello-api.sh
. ./template.sh
. ./transcript.sh   # claude_json, fill_template

set -euo pipefail

usage() { sed -n '/^# Usage/,/^#   -n/p' "$SCRIPTS_DIR/live.sh" | sed 's/^# \{0,1\}//' >&2; exit 1; }

EPISODE="" DAY="" TIME="" PICKS="" REPICK=false NO_TOPICS=false YES=false DRY_RUN=false LIST_KEYS=false LIST_CHANNELS=false
while getopts ":e:d:t:s:pTynkcv" opt; do
    case ${opt} in
        e ) EPISODE=$OPTARG ;;
        d ) DAY=$OPTARG ;;
        t ) TIME=$OPTARG ;;
        s ) PICKS=$OPTARG ;;
        p ) REPICK=true ;;
        T ) NO_TOPICS=true ;;
        y ) YES=true ;;
        n ) DRY_RUN=true ;;
        k ) LIST_KEYS=true ;;
        c ) LIST_CHANNELS=true ;;
        v ) set -x ;;
        * ) usage ;;
    esac
done
[[ -z "$DAY" || "$DAY" == <->-<->-<-> ]] || { print_error "-d wants YYYY-MM-DD"; exit 1; }
[[ -z "$TIME" || "$TIME" == <->:<-> ]] || { print_error "-t wants HH:MM"; exit 1; }
[[ -z "$PICKS" || "$PICKS" =~ '^[0-9]+( *, *[0-9]+)*$' ]] || { print_error "-s wants card numbers like \"2,5,1\""; exit 1; }

prepare_logging "live"
FB_PAGE_TOKEN="${FB_PAGE_TOKEN:-}"
DISCORD_BOT_TOKEN="${DISCORD_BOT_TOKEN:-}"
GCAL_HOSTS_GUESTS=(${GCAL_HOSTS_GUESTS[@]:-})

##################################################################################
# Small helpers

interactive() { ! headless && [ "$YES" = false ]; }

# ask <question> <default y|n>: true for yes. Not interactive: the default.
ask() {
    local answer
    if ! interactive; then [ "$2" = y ]; return; fi
    read -r "answer?$1 $([ "$2" = y ] && echo '[Y/n]' || echo '[y/N]') " < /dev/tty
    answer=${answer:-$2}
    [[ "$answer" == [yY]* ]]
}

# state_set <jq path> <json value>: saves a value in the state file (not in a dry run)
state_set() {
    [ "$DRY_RUN" = true ] && return 0
    jq --argjson v "$2" "$1 = \$v" "$STATE" > "$STATE.tmp" && mv "$STATE.tmp" "$STATE"
}
state_get() { jq -r "$1 // empty" "$STATE" 2>/dev/null || true; }

# differs <current json> <wanted json>: prints the differences, true if there are any
differs() { ! python3 -I "$SCRIPTS_DIR/live.py" diff "$1" "$2"; }

# choose_match <what> <matches: [{id, label}]>: prints the id to adopt, "new" to create one anyway, or "skip"
choose_match() {
    local what="$1" matches="$2" count answer
    count=$(jq length <<< "$matches")
    (( count == 0 )) && { echo new; return; }
    print_message "Found $count existing $what made earlier (by hand?):" >&2
    jq -r 'to_entries[] | "  \(.key + 1). \(.value.label)"' <<< "$matches" >&2
    if ! interactive; then
        if (( count == 1 )); then jq -r '.[0].id' <<< "$matches"; return; fi
        if headless; then
            echo "NEEDS_REVIEW: live (several existing $what, pick one by hand: rerun without -y)" >&2
            exit $NEEDS_REVIEW
        fi
        print_error "Several existing $what, rerun without -y to pick one" >&2; exit 1
    fi
    while true; do
        read -r "answer?Use which one? number (default 1), n = create a new one anyway, s = skip: " < /dev/tty
        answer=${answer:-1}
        case $answer in
            n ) echo new; return ;;
            s ) echo skip; return ;;
            <-> ) (( answer >= 1 && answer <= count )) && { jq -r --argjson i "$answer" '.[$i - 1].id' <<< "$matches"; return; } ;;
        esac
    done
}

# confirm_update <what>: after a printed diff, true to update the item
confirm_update() {
    if [ "$DRY_RUN" = true ]; then print_message "  (dry run, would ask to update the $1)"; return 1; fi
    ask "Update the $1 with these changes?" y
}

##################################################################################
# -c: the Discord servers, channels and roles the bot sees

if [ "$LIST_CHANNELS" = true ]; then
    [ -n "$DISCORD_BOT_TOKEN" ] || { print_error "Put the bot token in secrets.sh first: DISCORD_BOT_TOKEN=\"...\""; exit 1; }
    discord_api GET /users/@me | jq -r '"Bot: \(.username)"'
    for G in $(discord_api GET /users/@me/guilds | jq -r '.[].id'); do
        discord_api GET "/guilds/$G" | jq -r '"Server: \(.name) (\(.id))"'
        discord_api GET "/guilds/$G/channels" \
            | jq -r 'sort_by(.position)[] | select(.type == 0 or .type == 5) | "  \(.id)  #\(.name)"'
        discord_api GET "/guilds/$G/roles" | jq -r '"  roles: " + ([ .[] | select(.name != "@everyone") | "\(.name) = <@&\(.id)>" ] | join(", "))'
    done
    print_message "Put the announcement channel's id in DISCORD_CHANNEL_ID (vars.sh)"
    exit 0
fi

##################################################################################
# -k: the named streams (keys) of the channel. The ones titled with a video id were made for a single
# broadcast and are left out. (Asking for the cdn or contentDetails parts makes the API fail with HTTP 500.)

if [ "$LIST_KEYS" = true ]; then
    PAGE="" ALL="[]"
    while true; do
        R=$(yt_api GET "$YT_API/liveStreams?part=snippet,status&mine=true&maxResults=50${PAGE:+&pageToken=$PAGE}")
        ALL=$(jq -c --argjson a "$ALL" '$a + .items' <<< "$R")
        PAGE=$(jq -r '.nextPageToken // empty' <<< "$R")
        [ -n "$PAGE" ] || break
    done
    jq -r '[ .[] | select(.snippet.title | test("^[A-Za-z0-9_-]{11}$") | not) ] | sort_by(.snippet.publishedAt) | reverse | .[]
        | "\(.id)  \(.snippet.title)  (\(.status.streamStatus), made \(.snippet.publishedAt[0:10]))"' <<< "$ALL"
    print_message "Put the id of the stream your streaming setup sends to in YT_LIVE_STREAM_ID (vars.sh),"
    print_message "or \"new\" for a new key for every live (printed when it's made)"
    exit 0
fi

##################################################################################
# Tokens first: nothing is created until every service can be reached

YT_OK=true GCAL_OK=true FB_OK=true

# google_ok <token file> <login flag> <name>: true if the token works, offers a login when it doesn't
google_ok() {
    local file="$1" flag="$2" name="$3"
    while true; do
        if [ -s "$file" ] && google_access_token "$file" "./youtube-auth.sh $flag" > /dev/null 2>> "$LOG"; then
            return 0
        fi
        print_error "$name login needed (the token is missing or expired, Google drops it after 7 days)"
        if headless || [ "$YES" = true ]; then
            print_error "Run: ./youtube-auth.sh $flag"
            return 1
        fi
        ask "Log in to $name now?" y || return 1
        "$SCRIPTS_DIR/youtube-auth.sh" ${=flag} || true
    done
}

google_ok "$YT_TOKEN_FILE" "" YouTube || YT_OK=false
google_ok "$GCAL_TOKEN_FILE" "-c" "Google Calendar" || GCAL_OK=false

if [ -z "$FB_PAGE_ID" ] || [ -z "$FB_PAGE_TOKEN" ]; then
    FB_OK=skip
    print_message "Facebook not set up (FB_PAGE_ID in vars.sh, FB_PAGE_TOKEN in secrets.sh), the post is skipped"
else
    FB_ME=$(curl -s -G "https://graph.facebook.com/$FB_GRAPH_VERSION/me" --data-urlencode "fields=id,name" --data-urlencode "access_token=$FB_PAGE_TOKEN")
    if [ "$(jq -r '.id // empty' <<< "$FB_ME")" != "$FB_PAGE_ID" ]; then
        FB_OK=false
        print_error "The Facebook token doesn't work for page $FB_PAGE_ID: $(jq -r '.error.message // "it belongs to \(.name // "?")"' <<< "$FB_ME")"
    fi
fi

IG_OK=true
if [ -z "$IG_USER_ID" ] || [ -z "$FB_PAGE_TOKEN" ]; then
    IG_OK=skip
    print_message "Instagram not set up (./facebook-auth.sh fills IG_USER_ID), the post is skipped"
elif [ "$(curl -s -G "https://graph.facebook.com/$FB_GRAPH_VERSION/$IG_USER_ID" --data-urlencode "fields=id" \
        --data-urlencode "access_token=$FB_PAGE_TOKEN" | jq -r '.id // empty')" != "$IG_USER_ID" ]; then
    IG_OK=false
    print_error "The Facebook token can't reach the Instagram account $IG_USER_ID: run ./facebook-auth.sh again"
fi

DISCORD_OK=true
if [ -z "$DISCORD_BOT_TOKEN" ] || [ -z "$DISCORD_CHANNEL_ID" ]; then
    DISCORD_OK=skip
    print_message "Discord not set up (DISCORD_CHANNEL_ID in vars.sh, DISCORD_BOT_TOKEN in secrets.sh), skipped"
elif ! DISCORD_CHANNEL=$(discord_api GET "/channels/$DISCORD_CHANNEL_ID") || ! DISCORD_GUILD_ID=$(jq -er '.guild_id' <<< "$DISCORD_CHANNEL"); then
    DISCORD_OK=false
    print_error "The Discord bot can't see the channel $DISCORD_CHANNEL_ID (./live.sh -c lists what it sees)"
fi

if [ "$YT_OK$GCAL_OK" != truetrue ] || [ "$FB_OK" = false ] || [ "$IG_OK" = false ] || [ "$DISCORD_OK" = false ]; then
    if [ "$DRY_RUN" = true ]; then
        print_message "Dry run: going on without the services above"
    else
        print_error "Fix the logins above first, nothing was created"
        exit 1
    fi
fi

##################################################################################
# Episode, time, state

if [ -z "$EPISODE" ]; then
    LAST=$(streams_json | jq '[ .[] | select(.episode != null and .duration != null) | .episode ] | max // empty')
    [ -n "$LAST" ] || { print_error "Could not find the last episode on YouTube, give it with -e"; exit 1; }
    EPISODE=$(( LAST + 1 ))
fi
if [ "$DRY_RUN" = true ] && [ ! -d "$COWSAY_DIR/$EPISODE" ]; then
    EPISODE_DIR=$(mktemp -d)    # a dry run leaves nothing behind
    cd "$EPISODE_DIR"
else
    prepare_dir "$EPISODE"
fi
STATE="$EPISODE_DIR/live-$EPISODE.json"
if [ ! -s "$STATE" ]; then
    [ "$DRY_RUN" = false ] || STATE=$(mktemp)    # a dry run saves nothing
    jq -n --argjson ep "$EPISODE" '{ episode: $ep }' > "$STATE"
fi

DAY=${DAY:-$(state_get .date)}
TIME=${TIME:-$(state_get .time)}
TIME=${TIME:-$LIVE_TIME}
TIMES=$(python3 -I "$SCRIPTS_DIR/live.py" times "$DAY" "$TIME" "$LIVE_WEEKDAY" "$LIVE_TIMEZONE" "$SHOW_TIMEZONE" "$LIVE_DURATION_MIN")
t() { jq -r ".$1" <<< "$TIMES"; }
if [ "$(t in_past)" = true ]; then
    print_error "$(t when_live) is in the past. Give the date with -d"
    exit 1
fi
state_set .date "\"$(t date)\""
state_set .time "\"$TIME\""
print_message "Live $EPISODE: $(t when_live), $(t when_audience)"

##################################################################################
# Subjects and title

# title_subjects <cards>: the picked cards ([{name, desc}], in order) as short subjects for the title, written by
# Claude (prompts/live-title.md, LIVE_TITLE_MODEL) in the tone of the last LIVE_TITLE_EXAMPLES post titles.
# Prints a JSON array, one subject per card; fails when Claude does or answers with the wrong number of them.
title_subjects() {
    local cards=$1 count examples prompt answer
    count=$(jq length <<< "$cards")
    examples=$(for f in ${COWSAY_SOURCE%/}/*.md(NOn[1,$LIVE_TITLE_EXAMPLES]); do
        grep -m1 '^title:' "$f" | sed -E "s/^title: *['\"]?//; s/['\"]? *$//; s/^/- /"
    done)
    prompt=$(mktemp)
    fill_template "$SCRIPTS_DIR/prompts/live-title.md" \
        EXAMPLES "${examples:-(none)}" COUNT "$count" MAX_SUBJECT 25 \
        CARDS "$(jq -r 'to_entries[] | "\(.key + 1). \(.value.name)\(if (.value.desc // "") != "" then "\n   " + (.value.desc[:400] | gsub("\\s+"; " ")) else "" end)"' <<< "$cards")" \
        > "$prompt"
    print_message "Asking Claude for the title ($LIVE_TITLE_MODEL)..." >&2
    answer=$(LLM_MODEL=$LIVE_TITLE_MODEL claude_json "$prompt" "$SCRIPTS_DIR/prompts/live-title.schema.json") || { rm -f "$prompt"; return 1; }
    rm -f "$prompt"
    jq -e --argjson n "$count" '.subjects | length == $n' > /dev/null <<< "$answer" || {
        print_error "Claude wrote $(jq '.subjects | length' <<< "$answer") subjects for $count cards" >&2; return 1; }
    jq -c '.subjects | map(gsub("^\\s+|\\s+$"; ""))' <<< "$answer"
}

TITLE=$(state_get .title)
NO_SUBJECTS=false PICKING=false COUNT=0
if [ -z "$TITLE" ] || [ "$REPICK" = true ] || [ -n "$PICKS" ]; then
    PICKING=true
    LIST=$(trello_list_for_time "$(trello_lists)" "$(t epoch)" "$LIVE_TIMEZONE")
    if [ -z "$LIST" ]; then
        WHY="No Trello list for $(t date) on the board (named like \"$(TZ=$LIVE_TIMEZONE date -r "$(t epoch)" '+%b %-d')\")"
    else
        CARDS=$(trello_cards "$LIST")
        COUNT=$(jq '.cards | length' <<< "$CARDS")
        WHY="The Trello list \"$(jq -r .name <<< "$LIST")\" has no cards"
    fi
fi

# No topics yet: the live is made with a title without subjects, which isn't saved, so the next rerun goes back
# to Trello and puts the subjects in the title and texts. Instagram waits for that run: its caption can't be edited.
if [ "$PICKING" = true ] && (( COUNT == 0 )); then
    [ -z "$PICKS" ] || { print_error "$WHY, nothing to pick with -s"; exit 1; }
    NO_SUBJECTS=true
    PLACEHOLDER=$(render_template =(print -r -- "$LIVE_TITLE_FORMAT_NO_SUBJECTS") "EPISODE=$EPISODE")
    TITLE="$PLACEHOLDER"
    print_message "$WHY: making the live without subjects, as \"$TITLE\""
    print_message "Rerun once the cards are in: it puts the subjects in the title and texts, and posts on Instagram"
    if interactive; then
        print_message "Edit the title if needed (Enter to keep; a changed title is kept on reruns, -p to pick again):"
        vared -p "Title: " TITLE < /dev/tty
    fi
    if [ "$TITLE" = "$PLACEHOLDER" ]; then
        state_set .title null
    else
        NO_SUBJECTS=false
        state_set .title "$(jq -Rn --arg t "$TITLE" '$t')"
    fi
    state_set .cards '[]'
    state_set .subjects '[]'
    CARD_NAMES='[]'
elif [ "$PICKING" = true ]; then
    print_message "Trello list \"$(jq -r .name <<< "$LIST")\":"
    jq -r '.cards | to_entries[] | "  \(.key + 1). \(.value.name)\(if (.value.links | length) > 0 then "  (\(.value.links | length) link\(if (.value.links | length) > 1 then "s" else "" end))" else "" end)"' <<< "$CARDS"

    while true; do
        if [ -z "$PICKS" ]; then
            if ! interactive; then print_error "Give the subjects with -s \"2,5,1\""; exit 1; fi
            read -r "PICKS?Subjects for the title, up to $LIVE_MAX_TOPICS, in order (e.g. 3,1,5): " < /dev/tty
        fi
        NUMS=(${(s:,:)${PICKS// /}})
        if (( ${#NUMS} >= 1 && ${#NUMS} <= LIVE_MAX_TOPICS )) && [[ "${NUMS[*]}" =~ '^[0-9 ]+$' ]] \
            && [ -z "$(for n in $NUMS; do (( n >= 1 && n <= COUNT )) || echo bad; done)" ] \
            && (( ${#${(@u)NUMS}} == ${#NUMS} )); then
            break
        fi
        print_error "Pick 1 to $LIVE_MAX_TOPICS different numbers between 1 and $COUNT"
        interactive || exit 1
        PICKS=""
    done

    SUBJECTS=$(jq -c --argjson picks "[${(j:,:)NUMS}]" '[ $picks[] as $i | .cards[$i - 1].name ]' <<< "$CARDS")
    TITLE_SUBJECTS=$SUBJECTS
    if [ "$LIVE_TITLE_LLM" = true ]; then
        PICKED=$(jq -c --argjson picks "[${(j:,:)NUMS}]" '[ $picks[] as $i | .cards[$i - 1] | {name, desc} ]' <<< "$CARDS")
        if WRITTEN=$(title_subjects "$PICKED"); then
            TITLE_SUBJECTS=$WRITTEN
        else
            print_error "Claude didn't write the title: using the card names"
        fi
    fi
    TITLE=$(render_template =(print -r -- "$LIVE_TITLE_FORMAT") "EPISODE=$EPISODE" "SUBJECTS=$(jq -r 'join(", ")' <<< "$TITLE_SUBJECTS")")
    if interactive; then
        print_message "Edit the title if needed (Enter to keep):"
        vared -p "Title: " TITLE < /dev/tty
    fi
    state_set .trello_list "$LIST"
    state_set .cards "$(jq -c '[ .cards[].name ]' <<< "$CARDS")"
    state_set .subjects "$SUBJECTS"
    state_set .title "$(jq -Rn --arg t "$TITLE" '$t')"
    CARD_NAMES=$(jq -c '[ .cards[].name ]' <<< "$CARDS")
else
    CARD_NAMES=$(jq -c '.cards // []' "$STATE")
    print_message "Saved title (-p to pick again): $TITLE"
fi

if [ "$NO_TOPICS" = true ]; then
    TOPICS=""
else
    TOPICS=$(jq -r '.[] | "- " + .' <<< "$CARD_NAMES")
fi

##################################################################################
# Texts

# render <template file> [<youtube url> <facebook url>]: a template with every value it may use.
# DATE and TIME are the audience's (SHOW_TIMEZONE, in Romanian). The links are empty until they exist.
render() {
    render_template "$1" "TITLE=$TITLE" "EPISODE=$EPISODE" "DATE=$(t date_ro)" "TIME=$(t time_ro)" "TOPICS=$TOPICS" \
        "DESCRIPTION=${DESCRIPTION:-}" "ROOM_URL=$LIVE_ROOM_URL" "DIRECTOR_URL=$LIVE_DIRECTOR_URL" \
        "TRELLO_URL=$LIVE_TRELLO_URL" "TRELLO_BOARD_ID=$TRELLO_BOARD_ID" \
        "YOUTUBE_URL=${2:-}" "FACEBOOK_URL=${3:-}" "EPOCH=$(t epoch)" "MENTION=$DISCORD_MENTION" \
        "LIVE_URL=$( [ -n "$LIVE_SHORT_SLUG" ] && print -r -- "https://cwsy.link/$LIVE_SHORT_SLUG" || print -r -- "${2:-}" )"
}
render_title() { render_template =(print -r -- "$1") "TITLE=$TITLE" "EPISODE=$EPISODE"; }

DESCRIPTION=""
DESCRIPTION=$(render "$LIVE_TEMPLATE_DESC")
FB_MESSAGE=$(render "$LIVE_TEMPLATE_FB")
IG_CAPTION=$(render "$LIVE_TEMPLATE_IG")
HOSTS_TITLE=$(render_title "$LIVE_CAL_HOSTS_TITLE")
PUBLIC_TITLE=$(render_title "$LIVE_CAL_PUBLIC_TITLE")

print_message "=== Title ==="
print -r -- "$TITLE"
print_message "=== Description (YouTube) ==="
print -r -- "$DESCRIPTION"
if [ "$FB_OK" != skip ]; then
    print_message "=== Facebook post (with the YouTube link) ==="
    print -r -- "$FB_MESSAGE"
fi
if [ "$IG_OK" != skip ] && [ "$NO_SUBJECTS" = true ]; then
    print_message "=== Instagram post: waits for the subjects ==="
elif [ "$IG_OK" != skip ]; then
    print_message "=== Instagram post (the cover, from the live's YouTube thumbnail) ==="
    print -r -- "$IG_CAPTION"
fi
if [ "$DISCORD_OK" != skip ]; then
    print_message "=== Discord message in #$(jq -r '.name // "?"' <<< "${DISCORD_CHANNEL:-{\}}") ==="
    render "$LIVE_TEMPLATE_DISCORD_MSG" "<YouTube link>"
    if [ "$DISCORD_EVENT" = true ]; then
        print_message "=== Discord event: ${TITLE[1,100]} ==="
        render "$LIVE_TEMPLATE_DISCORD_EVENT" "<YouTube link>"
    fi
fi
print_message "=== Hosts' calendar: $HOSTS_TITLE ==="
render "$LIVE_TEMPLATE_CAL_HOSTS" "<YouTube link>" "<Facebook link>"
print_message "=== Public calendar: $PUBLIC_TITLE ==="
render "$LIVE_TEMPLATE_CAL_PUBLIC" "<YouTube link>" "$([ "$FB_OK" = skip ] || echo "<Facebook link>")"

if [ "$DRY_RUN" = false ]; then
    if headless; then
        gate live "create or update the live on YouTube, Facebook, Instagram, Discord and both calendars"
    elif [ "$YES" = false ]; then
        ask "Go on with YouTube, Facebook, Instagram, Discord and the calendars?" y || { print_message "Stopped, nothing created"; exit $NEEDS_REVIEW; }
    fi
fi

##################################################################################
# YouTube

YT_URL=$(state_get .youtube.url)

youtube_step() {
    local id current wanted matches choice body video snippet
    wanted=$(jq -n --arg t "$TITLE" --arg d "$DESCRIPTION" --arg s "$(t start_utc)" --arg e "$(t end_utc)" \
        '{ title: $t, description: $d, scheduledStartTime: $s, scheduledEndTime: $e }')
    id=$(state_get .youtube.id)
    current=""
    if [ -n "$id" ]; then
        current=$(yt_api GET "$YT_API/liveBroadcasts?part=snippet,contentDetails,status&id=$id" | jq '.items[0] // empty')
        [ -n "$current" ] || print_message "The saved YouTube live $id is gone, looking for another one"
    fi
    if [ -z "$current" ]; then
        matches=$(yt_api GET "$YT_API/liveBroadcasts?part=snippet,contentDetails,status&broadcastStatus=upcoming&broadcastType=all&maxResults=50" \
            | jq -c --arg re "(?i)live[^0-9]*$EPISODE(?![0-9])" '[ .items[] | select((.snippet.title | test($re)) and (.snippet.title | test("📱\\s*$") | not)) ]')
        choice=$(choose_match "YouTube live(s) for episode $EPISODE" \
            "$(jq -c '[ .[] | { id, label: "\(.snippet.title)  \(.snippet.scheduledStartTime)  https://youtu.be/\(.id)" } ]' <<< "$matches")") || exit $?
        case $choice in
            skip ) print_message "YouTube skipped"; return 0 ;;
            new ) ;;
            * ) id=$choice; current=$(jq -c --arg id "$id" '.[] | select(.id == $id)' <<< "$matches") ;;
        esac
    fi

    if [ -z "$current" ]; then
        print_message "YouTube: will schedule \"$TITLE\" at $(t when_live)"
        [ "$DRY_RUN" = true ] && return 0
        body=$(jq -n --argjson s "$wanted" --arg p "$YT_LIVE_PRIVACY" --argjson auto "$YT_LIVE_AUTO_START" \
            '{ snippet: $s, status: { privacyStatus: $p, selfDeclaredMadeForKids: false },
               contentDetails: { enableAutoStart: $auto, enableAutoStop: $auto } }')
        current=$(yt_api_json POST "$YT_API/liveBroadcasts?part=snippet,contentDetails,status" "$body")
        id=$(jq -r .id <<< "$current")
        print_success "YouTube live scheduled: https://youtu.be/$id"
    else
        print_message "YouTube live: https://youtu.be/$id"
        if differs "$(jq -c '.snippet | { title, description, scheduledStartTime, scheduledEndTime }' <<< "$current")" "$wanted"; then
            if confirm_update "YouTube live"; then
                yt_api_json PUT "$YT_API/liveBroadcasts?part=snippet" "$(jq -n --arg id "$id" --argjson s "$wanted" '{ id: $id, snippet: $s }')" > /dev/null
                print_success "YouTube live updated"
            fi
        else
            print_message "  up to date"
        fi
    fi
    YT_URL="https://www.youtube.com/watch?v=$id"
    state_set .youtube.id "$(jq -n --arg id "$id" '$id')"
    state_set .youtube.url "$(jq -n --arg u "$YT_URL" '$u')"
    [ "$DRY_RUN" = true ] && return 0

    # The stream key: normally none, OBS binds its own stream when it picks this broadcast
    local bound
    bound=$(jq -r '.contentDetails.boundStreamId // empty' <<< "$current")
    if [ -z "$YT_LIVE_STREAM_ID" ]; then
        :
    elif [ -z "$bound" ] && [ "$YT_LIVE_STREAM_ID" = new ]; then
        local stream
        stream=$(yt_api_json POST "$YT_API/liveStreams?part=snippet,cdn,contentDetails" "$(jq -n --arg t "$id" \
            '{ snippet: { title: $t }, cdn: { ingestionType: "rtmp", resolution: "variable", frameRate: "variable" },
               contentDetails: { isReusable: false } }')")
        yt_api POST "$YT_API/liveBroadcasts/bind?id=$id&part=id&streamId=$(jq -r .id <<< "$stream")" > /dev/null
        print_success "  new stream key made and bound:"
        jq -r '"    server: \(.cdn.ingestionInfo.ingestionAddress)\n    key:    \(.cdn.ingestionInfo.streamName)"' <<< "$stream"
    elif [ -z "$bound" ]; then
        yt_api POST "$YT_API/liveBroadcasts/bind?id=$id&part=id&streamId=$YT_LIVE_STREAM_ID" > /dev/null
        print_success "  bound to the stream $YT_LIVE_STREAM_ID"
    elif [ "$bound" != "$YT_LIVE_STREAM_ID" ]; then
        print_message "  bound to another stream ($bound), left as it is"
    fi

    # Category, language and tags (the broadcast can't set them)
    video=$(yt_video "$id")
    if [ "$(jq -r '"\(.snippet.categoryId)|\(.snippet.defaultLanguage // "")|\(.snippet.defaultAudioLanguage // "")"' <<< "$video")" != "$YT_CATEGORY_ID|$YT_LANGUAGE|$YT_LANGUAGE" ]; then
        snippet=$(jq -c --argjson w "$wanted" --arg cat "$YT_CATEGORY_ID" --arg lang "$YT_LANGUAGE" \
            --argjson tags "$(print -rl -- "${YT_BASE_TAGS[@]}" | jq -R . | jq -s .)" \
            '.snippet | { title: $w.title, description: $w.description, categoryId: $cat, defaultLanguage: $lang,
                          defaultAudioLanguage: $lang, tags: (if (.tags // []) == [] then $tags else .tags end) }' <<< "$video")
        yt_api_json PUT "$YT_API/videos?part=snippet" "$(jq -n --arg id "$id" --argjson s "$snippet" '{ id: $id, snippet: $s }')" > /dev/null
        print_success "  category, language and tags set"
    fi

    local in_playlist=0
    yt_in_playlist "$YT_LIVES_PLAYLIST" "$id" || in_playlist=$?
    if (( in_playlist == 1 )); then
        yt_add_to_playlist "$YT_LIVES_PLAYLIST" "$id"
        print_success "  added to the Lives playlist"
    fi

    # The cover as thumbnail (without one YouTube shows the channel banner, cropped). Set once per live,
    # and again when the cover file changes.
    if [ "$YT_SET_THUMBNAIL" = true ]; then
        local hash
        if [ ! -s "$LIVE_COVER" ]; then
            print_error "  no cover at $LIVE_COVER, thumbnail not set"
        else
            hash=$(md5 -q "$LIVE_COVER")
            if [ "$(state_get .youtube.thumbnail)" != "$hash" ]; then
                set_thumbnail "$id" "$LIVE_COVER" && state_set .youtube.thumbnail "\"$hash\""
            fi
        fi
    fi
}

# set_thumbnail <video id> <image>: uploads the image as the video's thumbnail. YouTube wants it under 2 MB
# (a bigger one is sent as a 1280x720 JPEG), ideally 16:9.
set_thumbnail() {
    local image="$2" type tmp=""
    if (( $(stat -f %z "$image") > 2000000 )); then
        tmp=$(mktemp -t cover).jpg
        sips -s format jpeg -s formatOptions 85 -Z 1280 "$image" --out "$tmp" > /dev/null
        image=$tmp
    fi
    case ${(L)image:e} in
        png ) type=image/png ;;
        jpg|jpeg ) type=image/jpeg ;;
        * ) print_error "  the cover must be a PNG or a JPEG"; return 1 ;;
    esac
    if yt_api POST "$YT_UPLOAD_API/thumbnails/set?videoId=$1" -H "Content-Type: $type" --data-binary "@$image" > /dev/null; then
        print_success "  thumbnail set from $(basename "$2")"
    else
        print_error "  could not set the thumbnail (custom thumbnails need a phone-verified channel)"
        [ -z "$tmp" ] || rm -f "$tmp"
        return 1
    fi
    [ -z "$tmp" ] || rm -f "$tmp"
}

##################################################################################
# Facebook

FB_URL=$(state_get .facebook.url)

fb_api() {    # fb_api <METHOD> <path> [curl args]: Graph API call with the page token, fails on errors
    local method="$1" endpoint="$2" body
    shift 2
    body=$(curl -s -X "$method" "https://graph.facebook.com/$FB_GRAPH_VERSION/$endpoint" --data-urlencode "access_token=$FB_PAGE_TOKEN" "$@")
    if [ -n "$(jq -r '.error.message // empty' <<< "$body" 2>/dev/null)" ] || ! jq -e . > /dev/null 2>&1 <<< "$body"; then
        print_error "Facebook $method $endpoint failed: $(jq -r '.error.message // .' <<< "$body" 2>/dev/null || print -r -- "$body")" >&2
        print -r -- "$body" >> "$LOG"
        return 1
    fi
    print -r -- "$body"
}

facebook_step() {
    local id current post
    id=$(state_get .facebook.id)
    if [ -n "$id" ]; then
        current=$(fb_api GET "$id" -G --data-urlencode "fields=message,permalink_url" 2> /dev/null || true)
        if [ -z "$current" ]; then
            print_message "The saved Facebook post $id is gone"
            id=""
        fi
    fi
    if [ -z "$id" ]; then
        print_message "Facebook: will post on the page, linking $YT_URL"
        [ "$DRY_RUN" = true ] && return 0
        post=$(fb_api POST "$FB_PAGE_ID/feed" --data-urlencode "message=$FB_MESSAGE" --data-urlencode "link=$YT_URL")
        id=$(jq -r .id <<< "$post")
        current=$(fb_api GET "$id" -G --data-urlencode "fields=message,permalink_url")
        print_success "Facebook post: $(jq -r .permalink_url <<< "$current")"
    else
        print_message "Facebook post: $(jq -r .permalink_url <<< "$current")"
        if differs "$(jq -c '{ message }' <<< "$current")" "$(jq -n --arg m "$FB_MESSAGE" '{ message: $m }')"; then
            if confirm_update "Facebook post"; then
                fb_api POST "$id" --data-urlencode "message=$FB_MESSAGE" > /dev/null
                print_success "Facebook post updated (its link can't change: delete the post and rerun for a new one)"
            fi
        else
            print_message "  up to date"
        fi
    fi
    FB_URL=$(jq -r .permalink_url <<< "$current")
    state_set .facebook "$(jq -n --arg id "$id" --arg u "$FB_URL" '{ id: $id, url: $u }')"
}

##################################################################################
# The short link (cwsy.link/<LIVE_SHORT_SLUG>), always pointing at the next live: it's Instagram's bio link
# and the address named in the Instagram caption, since the API can't edit a bio.

short_link_step() {
    local current
    if ! command -v cwsy > /dev/null; then
        print_error "cwsy not installed, cwsy.link/$LIVE_SHORT_SLUG not updated"
        return 0
    fi
    current=$(cwsy --json show "$LIVE_SHORT_SLUG" 2> /dev/null | jq -r '.url // empty' || true)
    if [ "$current" = "$YT_URL" ]; then
        print_message "cwsy.link/$LIVE_SHORT_SLUG: up to date"
    elif [ "$DRY_RUN" = true ]; then
        print_message "cwsy.link/$LIVE_SHORT_SLUG: will point to $YT_URL (now: ${current:-no such link})"
    elif [ -n "$current" ]; then
        cwsy edit --url "$YT_URL" "$LIVE_SHORT_SLUG" > /dev/null && print_success "cwsy.link/$LIVE_SHORT_SLUG now points to $YT_URL"
    else
        cwsy add --no-copy -t cowsay "$YT_URL" "$LIVE_SHORT_SLUG" > /dev/null && print_success "cwsy.link/$LIVE_SHORT_SLUG made, pointing to $YT_URL"
    fi
}

##################################################################################
# Instagram: a photo post (the cover) with the caption. Instagram fetches the image from a public URL: the
# live's YouTube thumbnail, which is the cover once YouTube has it. Captions can't be edited through the API,
# and links in them aren't clickable.

instagram_step() {
    local id current container media image state tries
    id=$(state_get .instagram.id)
    if [ -n "$id" ]; then
        current=$(fb_api GET "$id" -G --data-urlencode "fields=caption,permalink" 2> /dev/null || true)
        if [ -z "$current" ]; then
            print_message "The saved Instagram post is gone"
            id=""
        else
            print_message "Instagram post: $(jq -r .permalink <<< "$current")"
            if differs "$(jq -c '{ caption }' <<< "$current")" "$(jq -n --arg c "$IG_CAPTION" '{ caption: $c }')"; then
                print_message "  Instagram captions can't be edited through the API: edit it in the app, or delete the post and rerun"
            else
                print_message "  up to date"
            fi
            return 0
        fi
    fi

    # The thumbnail URL, with the cover's hash so Instagram doesn't get a cached older image
    image="https://i.ytimg.com/vi/${YT_URL##*=}/maxresdefault.jpg?v=$(state_get .youtube.thumbnail)"
    print_message "Instagram: will post the cover with the caption above ($image)"
    [ "$DRY_RUN" = true ] && return 0

    container=$(fb_api POST "$IG_USER_ID/media" --data-urlencode "image_url=$image" --data-urlencode "caption=$IG_CAPTION" | jq -r .id) || return 1
    for tries in {1..10}; do    # an image is usually ready at once
        state=$(fb_api GET "$container" -G --data-urlencode "fields=status_code" | jq -r .status_code)
        [ "$state" = FINISHED ] && break
        [ "$state" = ERROR ] && { print_error "Instagram couldn't use the image $image"; return 1; }
        sleep 3
    done
    media=$(fb_api POST "$IG_USER_ID/media_publish" --data-urlencode "creation_id=$container" | jq -r .id) || return 1
    current=$(fb_api GET "$media" -G --data-urlencode "fields=permalink")
    print_success "Instagram post: $(jq -r .permalink <<< "$current")"
    state_set .instagram "$(jq -c --arg id "$media" '{ id: $id, url: .permalink }' <<< "$current")"
}

##################################################################################
# Discord: the announcement message and the scheduled event

discord_step() {
    local id current wanted mentions url
    # The message. Editing it later doesn't ping anyone again.
    mentions=$(discord_mentions "$DISCORD_MENTION")
    wanted=$(jq -n --arg c "$(render "$LIVE_TEMPLATE_DISCORD_MSG" "$YT_URL")" '{ content: $c }')
    id=$(state_get .discord.message_id)
    current=""
    if [ -n "$id" ]; then
        current=$(discord_api GET "/channels/$DISCORD_CHANNEL_ID/messages/$id" 2> /dev/null || true)
        [ -n "$current" ] || { print_message "The saved Discord message is gone"; id=""; }
    fi
    if [ -z "$current" ]; then
        print_message "Discord: will post the announcement${DISCORD_MENTION:+ ($DISCORD_MENTION)}"
        if [ "$DRY_RUN" = false ]; then
            current=$(discord_api POST "/channels/$DISCORD_CHANNEL_ID/messages" "$(jq -c --argjson m "$mentions" '. + { allowed_mentions: $m }' <<< "$wanted")")
            id=$(jq -r .id <<< "$current")
            url="https://discord.com/channels/$DISCORD_GUILD_ID/$DISCORD_CHANNEL_ID/$id"
            print_success "Discord message: $url"
        fi
    else
        url="https://discord.com/channels/$DISCORD_GUILD_ID/$DISCORD_CHANNEL_ID/$id"
        print_message "Discord message: $url"
        if differs "$(jq -c '{ content }' <<< "$current")" "$wanted"; then
            if confirm_update "Discord message"; then
                discord_api PATCH "/channels/$DISCORD_CHANNEL_ID/messages/$id" "$(jq -c '. + { allowed_mentions: { parse: [] } }' <<< "$wanted")" > /dev/null
                print_success "  updated"
            fi
        else
            print_message "  up to date"
        fi
    fi
    if [ -n "$id" ]; then
        state_set .discord.message_id "$(jq -n --arg v "$id" '$v')"
        state_set .discord.message_url "$(jq -n --arg v "$url" '$v')"
    fi

    [ "$DISCORD_EVENT" = true ] || return 0

    # The scheduled event ("Interested", a reminder when it starts). An external event: its location is the
    # YouTube link. Discord's limits: name 100, location 100, description 1000 characters.
    local event_path="/guilds/$DISCORD_GUILD_ID/scheduled-events" body hash image=""
    wanted=$(jq -n --arg n "$TITLE" --arg d "$(render "$LIVE_TEMPLATE_DISCORD_EVENT" "$YT_URL")" --arg l "$YT_URL" \
        --arg s "$(t start_utc)" --arg e "$(t end_utc)" \
        '{ name: $n[0:100], description: $d[0:1000], location: $l[0:100], scheduled_start_time: $s, scheduled_end_time: $e }')
    id=$(state_get .discord.event_id)
    current=""
    if [ -n "$id" ]; then
        current=$(discord_api GET "$event_path/$id" 2> /dev/null | jq 'select(.status == 1 or .status == 2)' || true)
        [ -n "$current" ] || { print_message "The saved Discord event is gone or over"; id=""; }
    fi
    if [ -z "$current" ]; then
        current=$(discord_api GET "$event_path" | jq -c --arg re "(?i)live[^0-9]*$EPISODE(?![0-9])" \
            '[ .[] | select((.status == 1 or .status == 2) and (.name | test($re))) ] | first // empty')
        if [ -n "$current" ]; then
            id=$(jq -r .id <<< "$current")
            print_message "Found a Discord event made earlier: $(jq -r .name <<< "$current")"
        fi
    fi

    if [ -s "$LIVE_COVER" ]; then
        hash=$(md5 -q "$LIVE_COVER")
        if [ -z "$id" ] || [ "$(state_get .discord.event_cover)" != "$hash" ]; then
            # a 1280px JPEG keeps the request small (the PNG would be ~1.7 MB of base64)
            image=$(mktemp)
            sips -s format jpeg -s formatOptions 85 -Z 1280 "$LIVE_COVER" --out "$image.jpg" > /dev/null
            { printf 'data:image/jpeg;base64,'; base64 -i "$image.jpg" | tr -d '\n'; } > "$image"
            rm -f "$image.jpg"
        fi
    fi
    # body <json>: the API's shape of an event, with the cover when it's new or changed
    event_body() {
        jq -c ${image:+--rawfile} ${image:+img} ${image:+"$image"} \
            '{ name, description, scheduled_start_time, scheduled_end_time, entity_metadata: { location } }
             + (if $ARGS.named.img then { image: $ARGS.named.img } else {} end)' <<< "$1"
    }

    if [ -z "$current" ]; then
        print_message "Discord: will create the event \"$(jq -r .name <<< "$wanted")\""
        if [ "$DRY_RUN" = false ]; then
            current=$(discord_api POST "$event_path" "$(event_body "$wanted" | jq -c '. + { privacy_level: 2, entity_type: 3 }')")
            id=$(jq -r .id <<< "$current")
            print_success "Discord event: https://discord.com/events/$DISCORD_GUILD_ID/$id"
            [ -z "$image" ] || state_set .discord.event_cover "\"$hash\""
        fi
    else
        print_message "Discord event: https://discord.com/events/$DISCORD_GUILD_ID/$id"
        if differs "$(jq -c '{ name, description, location: .entity_metadata.location, scheduled_start_time, scheduled_end_time }' <<< "$current")" "$wanted" \
            || [ -n "$image" ]; then
            [ -z "$image" ] || print_message "  cover: new or changed"
            if confirm_update "Discord event"; then
                discord_api PATCH "$event_path/$id" "$(event_body "$wanted")" > /dev/null
                [ -z "$image" ] || state_set .discord.event_cover "\"$hash\""
                print_success "  updated"
            fi
        else
            print_message "  up to date"
        fi
    fi
    [ -z "$image" ] || rm -f "$image"
    if [ -n "$id" ]; then
        state_set .discord.event_id "$(jq -n --arg v "$id" '$v')"
        state_set .discord.event_url "$(jq -n --arg v "https://discord.com/events/$DISCORD_GUILD_ID/$id" '$v')"
    fi
}

##################################################################################
# Calendars

# calendar_step <key: hosts|public> <calendar id> <title> <template> <location> <reminder minutes> <guests...>
calendar_step() {
    local key="$1" cal="$2" title="$3" template="$4" location="$5" reminder="$6"
    shift 6
    local -a guests=("$@")
    local url id current wanted matches choice body missing send=none event
    url=$(gcal_calendar_url "$cal")
    (( ${#guests} > 0 )) && send=all

    wanted=$(jq -n --arg t "$title" --arg d "$(render "$template" "$YT_URL" "$FB_URL")" --arg l "$location" \
        --arg s "$(t start)" --arg e "$(t end)" --arg tz "$LIVE_TIMEZONE" --argjson r "$reminder" \
        '{ summary: $t, description: $d, location: $l,
           start: { dateTime: $s, timeZone: $tz }, end: { dateTime: $e, timeZone: $tz },
           reminders: { useDefault: false, overrides: [ { method: "popup", minutes: $r } ] } }')

    id=$(state_get ".calendar_$key.id")
    current=""
    if [ -n "$id" ]; then
        current=$(gcal_api GET "$url/$id" 2> /dev/null | jq 'select(.status != "cancelled")' || true)
        [ -n "$current" ] || print_message "The saved $key calendar event is gone, looking for another one"
    fi
    if [ -z "$current" ]; then
        matches=$(gcal_api GET "$url" -G --data-urlencode "timeMin=$(t day_min)" --data-urlencode "timeMax=$(t day_max)" \
                --data-urlencode "singleEvents=true" --data-urlencode "maxResults=50" --data-urlencode "timeZone=UTC" \
            | jq -c --arg re "(?i)live[^0-9]*$EPISODE(?![0-9])" --arg s "$(t start_utc)" --arg e "$(t end_utc)" '
                # times come back in UTC ("...Z"), so they compare as strings; all-day events have no dateTime
                [ .items[] | select(.status != "cancelled")
                  | select((.summary // "" | test($re)) or
                           ((.summary // "" | test("cowsay"; "i")) and .start.dateTime != null
                            and .start.dateTime < $e and .end.dateTime > $s)) ]')
        choice=$(choose_match "$key calendar event(s)" \
            "$(jq -c '[ .[] | { id, label: "\(.summary)  \(.start.dateTime // .start.date)" } ]' <<< "$matches")") || exit $?
        case $choice in
            skip ) print_message "The $key calendar skipped"; return 0 ;;
            new ) ;;
            * ) id=$choice; current=$(jq -c --arg id "$id" '.[] | select(.id == $id)' <<< "$matches") ;;
        esac
    fi

    if [ -z "$current" ]; then
        print_message "Calendar ($key): will add \"$title\"$( (( ${#guests} > 0 )) && echo ", inviting ${#guests} host(s)")"
        [ "$DRY_RUN" = true ] && return 0
        body=$(jq -c --argjson g "$(print -rl -- "${guests[@]}" | jq -R 'select(. != "")' | jq -s .)" \
            '. + (if ($g | length) > 0 then { attendees: [ $g[] | { email: . } ] } else {} end)' <<< "$wanted")
        event=$(gcal_api_json POST "$url?sendUpdates=$send" "$body")
        id=$(jq -r .id <<< "$event")
        print_success "Calendar ($key): $(jq -r '.htmlLink | sub("&ctz=[^&]*"; "")' <<< "$event")"
    else
        event=$current
        print_message "Calendar ($key): $(jq -r '.htmlLink | sub("&ctz=[^&]*"; "")' <<< "$current")"
        missing=$(jq -c --argjson g "$(print -rl -- "${guests[@]}" | jq -R 'select(. != "")' | jq -s .)" \
            '((.attendees // []) | map(.email | ascii_downcase)) as $have | [ $g[] | select(ascii_downcase as $e | any($have[]; . == $e) | not) ]' <<< "$current")
        if differs "$(jq -c '{ summary, description, location, start: .start.dateTime, end: .end.dateTime,
                    reminders: (if .reminders.useDefault then "calendar default" else [ .reminders.overrides[]?.minutes ] end),
                    guests_to_add: [] }' <<< "$current")" \
                   "$(jq -c --argjson m "$missing" '{ summary, description, location, start: .start.dateTime, end: .end.dateTime,
                    reminders: [ .reminders.overrides[].minutes ], guests_to_add: $m }' <<< "$wanted")"; then
            if confirm_update "$key calendar event"; then
                # guests are only ever added: the ones already invited (and their answers) stay
                body=$(jq -c --argjson cur "$current" --argjson m "$missing" \
                    '. + { attendees: (($cur.attendees // []) + [ $m[] | { email: . } ]) }' <<< "$wanted")
                event=$(gcal_api_json PATCH "$url/$id?sendUpdates=$send" "$body")
                print_success "  updated"
            fi
        else
            print_message "  up to date"
        fi
    fi
    state_set ".calendar_$key" "$(jq -c '{ id, url: (.htmlLink | sub("&ctz=[^&]*"; "")) }' <<< "$event")"
}

##################################################################################
# Run

if [ "$YT_OK" = true ]; then youtube_step; else print_message "YouTube skipped (no login)"; fi
if [ -z "$YT_URL" ]; then
    [ "$DRY_RUN" = true ] || { print_error "No YouTube live, stopping before Facebook and the calendars"; exit 1; }
    YT_URL="<YouTube link>"
fi

if [ "$FB_OK" = true ]; then facebook_step; fi
[ -z "$LIVE_SHORT_SLUG" ] || [ "$YT_URL" = "<YouTube link>" ] || short_link_step
if [ "$IG_OK" = true ]; then
    if [ "$NO_SUBJECTS" = true ]; then print_message "Instagram waits for the subjects (its caption can't be edited): rerun once they're in Trello"
    else instagram_step; fi
fi
if [ "$DISCORD_OK" = true ]; then discord_step; fi
if [ -z "$FB_URL" ] && [ "$DRY_RUN" = true ] && [ "$FB_OK" = true ]; then FB_URL="<Facebook link>"; fi

if [ "$GCAL_OK" = true ]; then
    calendar_step hosts "$GCAL_HOSTS_ID" "$HOSTS_TITLE" "$LIVE_TEMPLATE_CAL_HOSTS" "$LIVE_ROOM_URL" "$GCAL_HOSTS_REMINDER_MIN" "${GCAL_HOSTS_GUESTS[@]}"
    calendar_step public "$GCAL_PUBLIC_ID" "$PUBLIC_TITLE" "$LIVE_TEMPLATE_CAL_PUBLIC" "" "$GCAL_PUBLIC_REMINDER_MIN"
else
    print_message "Calendars skipped (no login)"
fi

if [ "$DRY_RUN" = true ]; then
    print_success "Dry run, nothing created or saved"
    exit 0
fi
print_success "Live $EPISODE ready 🐮"
jq -r '"  YouTube:  \(.youtube.url // "-")\n  Facebook: \(.facebook.url // "-")\n  Instagram: \(.instagram.url // "-")\n  Discord:  \(.discord.message_url // "-")\n  Event:    \(.discord.event_url // "-")\n  Hosts:    \(.calendar_hosts.url // "-")\n  Public:   \(.calendar_public.url // "-")"' "$STATE"
