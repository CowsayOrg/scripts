#!/bin/zsh

# Google Calendar API v3 helpers (sourced by live.sh, after yt-api.sh).
#
# Same OAuth client as YouTube, own token: the YouTube token belongs to the @cowsay channel (brand account),
# while the calendars belong to the Cowsay Admin account. One-time login: ./youtube-auth.sh -c
# The Calendar API must be enabled in the same Google Cloud project as the YouTube Data API.

GCAL_API="https://www.googleapis.com/calendar/v3"
GCAL_SCOPE="https://www.googleapis.com/auth/calendar.events"   # read/write events, nothing else

# gcal_configured: true if the client and the calendar token exist
gcal_configured() {
    [ -s "$YT_CLIENT_FILE" ] && [ -s "$GCAL_TOKEN_FILE" ]
}

# gcal_api <METHOD> <url> [curl args...]: calls the Calendar API, prints the response body, fails on HTTP errors
gcal_api() {
    google_api "$GCAL_TOKEN_FILE" "./youtube-auth.sh -c" Calendar "$@"
}

# gcal_api_json <METHOD> <url> <json>: same with a JSON body
gcal_api_json() {
    gcal_api "$1" "$2" -H "Content-Type: application/json" --data-binary "$3"
}

# gcal_calendar_url <calendar id>: the events URL of a calendar (the id url-encoded)
gcal_calendar_url() {
    print -r -- "$GCAL_API/calendars/$(jq -rn --arg c "$1" '$c | @uri')/events"
}
