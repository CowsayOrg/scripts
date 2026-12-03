#!/bin/zsh

# Discord REST helpers (sourced by live.sh and live-now.sh). Needs secrets.sh (DISCORD_BOT_TOKEN) and messages.sh.

# discord_api <METHOD> <path> [json body]: prints the response, fails with Discord's reason (never the token).
# The body goes through stdin: the event's cover makes it too big for an argument. A 429 is waited out once.
discord_api() {
    local method="$1" endpoint="$2" data="${3:-}" body code attempt
    local -a args=(-s -w $'\n%{http_code}' -X "$method" "https://discord.com/api/v10$endpoint"
        -H "Authorization: Bot $DISCORD_BOT_TOKEN" -H "User-Agent: DiscordBot (https://cowsay.show, 1)")
    [ -z "$data" ] || args+=(-H "Content-Type: application/json" --data-binary @-)
    for attempt in 1 2; do
        body=$(print -r -- "$data" | curl "${args[@]}")
        code="${body##*$'\n'}"
        body="${body%$'\n'*}"
        [ "$code" = 429 ] && (( attempt == 1 )) || break
        sleep $(( $(jq -r '.retry_after // 1 | ceil' <<< "$body") + 1 ))
    done
    if [[ "$code" != 2* ]]; then
        print_error "Discord $method ${endpoint%%\?*} failed (HTTP $code): $(jq -r '.message // .' <<< "$body" 2>/dev/null || print -r -- "$body")" >&2
        print -r -- "$body" >> "${LOG:-/dev/null}"
        return 1
    fi
    print -r -- "${body:-{\}}"
}

# discord_mentions <"", @everyone, @here or <@&role id>>: the allowed_mentions that lets a message ping it, and nothing else
discord_mentions() {
    case $1 in
        @everyone|@here ) echo '{ "parse": ["everyone"] }' ;;
        "<@&"*">" ) jq -cn --arg r "${${1#<@&}%>}" '{ roles: [$r] }' ;;
        * ) echo '{ "parse": [] }' ;;
    esac
}
