#!/bin/zsh

# One-time Facebook/Instagram login for live.sh: turns a short-lived user token from the Graph API Explorer
# into a Page token that doesn't expire, finds the Page and its linked Instagram account, and saves them:
# FB_PAGE_TOKEN in secrets.sh, FB_PAGE_ID and IG_USER_ID in vars.sh. Run again if the token stops working
# (a password change or removing the app's access revokes it). Tokens are never printed.
#
# Usage: ./facebook-auth.sh
#
# Needs FB_APP_ID and FB_APP_SECRET in secrets.sh: a Meta app (type Business, Development mode is enough)
# where you are an admin. See WORKFLOW.md 5.13.

SCRIPTS_DIR="${0:A:h}"
cd "$SCRIPTS_DIR"

. ./messages.sh
. ./vars.sh
. ./secrets.sh

set -euo pipefail

GRAPH="https://graph.facebook.com/$FB_GRAPH_VERSION"
SCOPES=(pages_show_list pages_read_engagement pages_manage_posts instagram_basic instagram_content_publish business_management)

if [ -z "${FB_APP_ID:-}" ] || [ -z "${FB_APP_SECRET:-}" ]; then
    print_error "Put FB_APP_ID and FB_APP_SECRET in secrets.sh first (the app's Settings > Basic)"
    exit 1
fi
APP_TOKEN="$FB_APP_ID|$FB_APP_SECRET"

# graph <path> [curl args]: GET on the Graph API, fails with Meta's message
graph() {
    local endpoint="$1" body
    shift
    body=$(curl -s -G "$GRAPH/$endpoint" "$@")
    if [ -n "$(jq -r '.error.message // empty' <<< "$body" 2>/dev/null)" ]; then
        print_error "Facebook $endpoint: $(jq -r '.error.message' <<< "$body")" >&2
        return 1
    fi
    print -r -- "$body"
}

# 1. A user token from the Graph API Explorer
print_message "1. Open the Graph API Explorer: https://developers.facebook.com/tools/explorer/"
print_message "   Meta App: Văcuța ($FB_APP_ID). User or Page: User Token."
print_message "   Permissions: add these, then press Generate Access Token:"
print_message "     ${(j:, :)SCOPES}"
print_message "   In the dialog, allow the Cowsay Facebook Page and the Instagram account (\"opt in to all\" is fine)."
print_message "2. Copy the Access Token from the Explorer and paste it here (it stays hidden), then Enter:"
read -rs "USER_TOKEN?Token: " < /dev/tty
echo
USER_TOKEN=${USER_TOKEN//[[:space:]]/}
[ -n "$USER_TOKEN" ] || { print_error "No token pasted"; exit 1; }

INFO=$(graph debug_token --data-urlencode "input_token=$USER_TOKEN" --data-urlencode "access_token=$APP_TOKEN") || exit 1
if [ "$(jq -r '.data.is_valid' <<< "$INFO")" != true ] || [ "$(jq -r '.data.app_id' <<< "$INFO")" != "$FB_APP_ID" ]; then
    print_error "That token isn't a valid user token of the Văcuța app ($(jq -r '.data.error.message // "made by another app?"' <<< "$INFO"))"
    exit 1
fi
MISSING=$(jq -r --argjson want "$(print -rl -- "${SCOPES[@]}" | jq -R . | jq -s .)" '$want - (.data.scopes // []) | join(", ")' <<< "$INFO")
if [ -n "$MISSING" ]; then
    print_error "The token lacks: $MISSING. Add them in the Explorer, generate a new token, and run this again"
    exit 1
fi

# 2. Long-lived user token (60 days), then the Page token made from it, which doesn't expire
LONG=$(graph oauth/access_token --data-urlencode "grant_type=fb_exchange_token" --data-urlencode "client_id=$FB_APP_ID" \
    --data-urlencode "client_secret=$FB_APP_SECRET" --data-urlencode "fb_exchange_token=$USER_TOKEN" | jq -r '.access_token // empty') || exit 1
[ -n "$LONG" ] || { print_error "Facebook didn't return a long-lived token"; exit 1; }

PAGES=$(graph me/accounts --data-urlencode "fields=id,name,access_token,instagram_business_account{id,username}" \
    --data-urlencode "limit=100" --data-urlencode "access_token=$LONG" | jq -c '.data') || exit 1
COUNT=$(jq length <<< "$PAGES")
(( COUNT > 0 )) || { print_error "No Page came with the token: in the dialog, allow the Cowsay Page"; exit 1; }

PICK=$(jq -r '[ to_entries[] | select(.value.name | test("cowsay"; "i")) | .key + 1 ] | first // empty' <<< "$PAGES")
if (( COUNT > 1 )) || [ -z "$PICK" ]; then
    print_message "Pages this token can post on:"
    jq -r 'to_entries[] | "  \(.key + 1). \(.value.name) (\(.value.id))"' <<< "$PAGES"
    read -r "ANSWER?Which one? [${PICK:-1}] " < /dev/tty
    PICK=${ANSWER:-${PICK:-1}}
fi
PAGE=$(jq -c --argjson i "$PICK" '.[$i - 1] // empty' <<< "$PAGES")
[ -n "$PAGE" ] || { print_error "No page number $PICK"; exit 1; }
PAGE_ID=$(jq -r .id <<< "$PAGE")
PAGE_TOKEN=$(jq -r .access_token <<< "$PAGE")
IG_ID=$(jq -r '.instagram_business_account.id // empty' <<< "$PAGE")

EXPIRES=$(graph debug_token --data-urlencode "input_token=$PAGE_TOKEN" --data-urlencode "access_token=$APP_TOKEN" | jq -r '.data.expires_at // 0')
print_success "Page: $(jq -r .name <<< "$PAGE") ($PAGE_ID), token $([ "$EXPIRES" = 0 ] && echo "doesn't expire" || echo "expires $(date -r "$EXPIRES" '+%Y-%m-%d')")"
if [ -n "$IG_ID" ]; then
    print_success "Instagram: @$(jq -r '.instagram_business_account.username // "?"' <<< "$PAGE") ($IG_ID)"
else
    print_error "No Instagram account linked to this Page (or not allowed in the dialog): the Instagram post will be skipped."
    print_error "Link a professional Instagram account to the Page (Page settings > Linked accounts), then run this again"
fi

# 3. Save: the token in secrets.sh (gitignored, made private), the ids in vars.sh
# set_line <file> <name> <value>: replaces NAME=... or appends it
set_line() {
    python3 -I -c '
import re, sys
path, name, value = sys.argv[1:4]
text = open(path, encoding="utf-8").read()
line = f"{name}=\"{value}\""
pattern = re.compile(rf"^{re.escape(name)}=.*$", re.M)
text = pattern.sub(lambda m: line, text, count=1) if pattern.search(text) else text.rstrip("\n") + "\n" + line + "\n"
open(path, "w", encoding="utf-8").write(text)
' "$1" "$2" "$3"
}
set_line secrets.sh FB_PAGE_TOKEN "$PAGE_TOKEN"
chmod 600 secrets.sh
set_line vars.sh FB_PAGE_ID "$PAGE_ID"
set_line vars.sh IG_USER_ID "$IG_ID"

# 4. Check with what was saved
. ./vars.sh
. ./secrets.sh
[ "$(graph me --data-urlencode "fields=id" --data-urlencode "access_token=$FB_PAGE_TOKEN" | jq -r .id)" = "$FB_PAGE_ID" ] \
    || { print_error "The saved token doesn't answer as the Page"; exit 1; }
if [ -n "$IG_USER_ID" ]; then
    graph "$IG_USER_ID" --data-urlencode "fields=username" --data-urlencode "access_token=$FB_PAGE_TOKEN" > /dev/null \
        || { print_error "The token can't reach the Instagram account"; exit 1; }
fi
print_success "Saved: FB_PAGE_TOKEN in secrets.sh, FB_PAGE_ID${IG_USER_ID:+ and IG_USER_ID} in vars.sh. live.sh can post now 🐮"
