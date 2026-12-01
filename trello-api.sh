#!/bin/zsh

# Trello helpers (sourced by trello.sh and live.sh). Needs vars.sh, secrets.sh (API_KEY, TOKEN) and messages.sh.
#
# The board ($TRELLO_BOARD_ID) has one list per show named after its date: "Nov 20", "28 July",
# "16th of September", "8 окт"... Archived lists count too.

TRELLO_API="https://api.trello.com/1"

# trello_get <path> [curl args...]: GET on the Trello API, prints the JSON
trello_get() {
    local response
    if ! response=$(curl -s --fail-with-body -G "$TRELLO_API/$1" --data-urlencode "key=$API_KEY" --data-urlencode "token=$TOKEN" "${@:2}"); then
        print_error "Trello request failed: $1: $response" >&2    # stderr: callers capture stdout
        return 1
    fi
    print -r -- "$response"
}

# jq helpers for list names: hex (a Trello id's first 8 characters are its creation time), month_of and day_of
# (the month and day in a list name: "Nov 20", "28 July", "8 окт", or null)
TRELLO_JQ_DATES='
    def hex: ascii_downcase | explode | reduce .[] as $c (0; . * 16 + (if $c >= 97 then $c - 87 else $c - 48 end));
    def month_of:
        [ ("jan|ian|янв"), ("feb|фев"), ("mar|мар"), ("apr|апр"), ("may|mai|мая|май"), ("jun|iun|июн"),
          ("jul|iul|июл"), ("aug|авг"), ("sep|сен"), ("oct|окт"), ("nov|noi|ноя"), ("dec|дек") ] as $m
        | . as $name | [ range(0; 12) as $i | select($name | test("(^|[^\\p{L}])(" + $m[$i] + ")"; "i")) | $i + 1 ] | first;
    def day_of: [ match("(?<![0-9])([0-3]?[0-9])(?![0-9])"; "g") | .captures[0].string | tonumber | select(. >= 1 and . <= 31) ] | first;
'

# trello_post <path> [curl args...]: POST on the Trello API, prints the JSON
trello_post() {
    local response
    if ! response=$(curl -s --fail-with-body -X POST "$TRELLO_API/$1" --data-urlencode "key=$API_KEY" --data-urlencode "token=$TOKEN" "${@:2}"); then
        print_error "Trello request failed: POST $1: $response" >&2
        return 1
    fi
    print -r -- "$response"
}

# trello_lists: every list of the board, archived ones included: [{id, name, closed, pos}]
trello_lists() {
    trello_get "boards/$TRELLO_BOARD_ID/lists" --data-urlencode "filter=all" --data-urlencode "fields=name,closed,pos"
}

# trello_list_by_name <lists json> <name>: {id, name, closed} of the last list with exactly that name, empty if none
trello_list_by_name() {
    jq -c --arg n "$2" '[ .[] | select(.name == $n) ] | last // empty' <<< "$1"
}

# trello_list_for_time <lists json> <epoch> [time zone]: {id, name} of the show's list for that moment, empty if none.
# The list name must carry the day and month of <epoch> in the time zone (default $SHOW_TIMEZONE). Among those,
# the one created last, between 90 days before and one day after <epoch>, wins (names repeat every year).
trello_list_for_time() {
    local tz="${3:-$SHOW_TIMEZONE}" day month
    day=$(TZ="$tz" date -r "$2" +%e | tr -d ' ')
    month=$(TZ="$tz" date -r "$2" +%m | sed 's/^0//')
    jq -c --argjson day "$day" --argjson month "$month" --argjson ts "$2" "$TRELLO_JQ_DATES"'
        [ .[] | . + { created: (.id[0:8] | hex), day: (.name | day_of), month: (.name | month_of) }
          | select(.day == $day and .month == $month and .created <= $ts + 86400 and .created >= $ts - 90 * 86400) ]
        | sort_by(.created) | last // empty | { id, name }' <<< "$1"
}

# trello_cards <list json>: the list's cards in board order, with their links:
#   { list, cards: [ {name, links: [...], desc} ] }
# Links of a card: its attachments, then the URLs in its description (only the first one when there are more
# than 3 different ones: that's a pasted article, not a list of sources), without duplicates, tracking
# parameters and $TRELLO_LINK_EXCLUDE (private prep notes: Google Docs, chatgpt.site pages, uploads).
trello_cards() {
    local list_id cards
    list_id=$(jq -r '.id' <<< "$1")
    cards=$(trello_get "lists/$list_id/cards" --data-urlencode "fields=name,desc,pos" \
        --data-urlencode "attachments=true" --data-urlencode "attachment_fields=url,isUpload") || return 1

    jq --argjson list "$1" --argjson exclude "$(print -rl -- "${TRELLO_LINK_EXCLUDE[@]}" | jq -R . | jq -s .)" '
        def excluded: . as $u | any($exclude[]; . as $p | $u | test($p; "i"));
        def clean: sub("[).,;:!?\\]>*_]+$"; "");
        def untrack: (split("#") | .[0]) as $u | ($u | split("?")) as $p
            | if ($p | length) < 2 then .
              else ($p[1] | split("&") | map(select(test("^(utm_[^=]*|fbclid|gclid|mc_[^=]*|_bhlid|ref_src)=") | not)) | join("&")) as $q
                | $p[0] + (if $q == "" then "" else "?" + $q end) end;
        { list: $list,
          cards: [ sort_by(.pos)[] | {
              name,
              links: ([ (.attachments[]? | select(.isUpload | not) | .url),
                        # more than 3 different links in the description: a pasted article, keep only its first link
                        (.desc | [ match("https?://[^\\s)\\]<>\"]+"; "g") | .string | clean ] | (reduce .[] as $l ([]; if index([$l]) then . else . + [$l] end))
                                 | if length > 3 then .[0:1] else . end | .[]) ]
                      | map(untrack | select(excluded | not)) | reduce .[] as $l ([]; if index([$l]) then . else . + [$l] end)),
              desc: (.desc // "") } ] }' <<< "$cards"
}

# trello_new_list_pos <lists json>: where a new show list goes. Show lists are newest first, after the board's own
# lists ("Drop Zone", "Topic of the Day"): halfway between the first dated open list and the list before it.
trello_new_list_pos() {
    jq -r "$TRELLO_JQ_DATES"'
        [ .[] | select(.closed | not) ] | sort_by(.pos) as $l
        | ([ range(0; $l | length) | select(($l[.].name | day_of) != null and ($l[.].name | month_of) != null) ] | first) as $i
        | if $i == null then "bottom" elif $i == 0 then $l[0].pos / 2 else ($l[$i - 1].pos + $l[$i].pos) / 2 end' <<< "$1"
}
