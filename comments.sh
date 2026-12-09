#!/bin/zsh

# What the hosts said about each topic, for the news radar's story pages (news.cowsay.show): 2-3 short
# comments per topic in Romanian, from the transcript, naming no host. They go in the post's front
# matter (topic_comments) and from there in cowsay.show/episodes.json, which the radar reads daily.
#
# Usage: ./comments.sh -e <episode> [-r] [-p] [-v]
#   -r  write them again (else kept while their topics' titles are Records-<ep>.csv's)
#   -p  put them in the episode's post in cowsay-source too (for episodes already published)
#
# Inputs (in $COWSAY_DIR/<ep>/):
#   transcript-<ep>.txt      podcast-timeline transcript (audio.sh)
#   Records-<ep>.csv         the reviewed topics and their times (topics.sh, or by hand)
# Outputs:
#   comments-<ep>.json       [ { title, comments: [...] } ], the topics' titles as in Records: edit it by hand freely
#   comments-<ep>.review.txt readable, shown at episode.sh's topics review

SCRIPTS_DIR="${0:A:h}"
cd "$SCRIPTS_DIR"

. ./messages.sh
. ./logging.sh
. ./vars.sh
. ./utils.sh
. ./transcript.sh

set -euo pipefail

EPISODE_NUMBER=""
REWRITE=false
TO_POST=false

while getopts ":e:rpv" opt; do
    case ${opt} in
        e ) EPISODE_NUMBER=$OPTARG ;;
        r ) REWRITE=true ;;
        p ) TO_POST=true ;;
        v ) set -x ;;
        \? ) echo "Invalid option: -$OPTARG (-e <episode> [-r] [-p] [-v])" >&2; exit 1 ;;
        : ) echo "Option -$OPTARG requires an argument (-e <episode> [-r] [-p] [-v])" >&2; exit 1 ;;
    esac
done

if [ -z "$EPISODE_NUMBER" ]; then
    print_error "This script needs episode number in order to work"
    exit 1
fi

prepare_logging "comments"
prepare_dir "$EPISODE_NUMBER"

TRANSCRIPT_TXT="transcript-$EPISODE_NUMBER.txt"
RECORDS="Records-$EPISODE_NUMBER.csv"
OUTPUT="comments-$EPISODE_NUMBER.json"
REVIEW="comments-$EPISODE_NUMBER.review.txt"
PROMPT_FILE="comments-$EPISODE_NUMBER.prompt.txt"

for f in "$TRANSCRIPT_TXT" "$RECORDS"; do
    if [ ! -f "$f" ]; then
        print_error "$f not found in $EPISODE_DIR. Run audio.sh and topics.sh first"
        exit 1
    fi
done

# The topics between Intro and Outro, each ending where the next starts
TOPICS=$(csvformat -T "$RECORDS" | jq -R -s "$JQ_TIME"'
    [ split("\n")[] | select(length > 0) | split("\t") | { start: .[0][0:8], title: .[1] } ]
    | [ range(0; length) as $i | .[$i] + { end: (.[$i + 1].start // null) } ]
    | map(select(.title != "Intro" and .title != "Outro" and .title != "moment" and .title != "cut" and .title != ""))
    | to_entries | map({ n: .key, title: .value.title, start: .value.start, end: .value.end })
')

if [ -s "$OUTPUT" ] && [ "$REWRITE" = false ] \
   && jq -e --argjson t "$TOPICS" '[ .[].title ] == [ $t[].title ]' "$OUTPUT" > /dev/null 2>&1; then
    print_message "$OUTPUT has these topics already, keeping it (-r writes it again)"
else
    if [ "$(jq length <<< "$TOPICS")" -eq 0 ]; then
        print_error "No topics in $RECORDS"
        exit 1
    fi

    fill_template "$SCRIPTS_DIR/prompts/comments.md" \
        TOPICS "$TOPICS" \
        TRANSCRIPT "$(< "$TRANSCRIPT_TXT")" > "$PROMPT_FILE"

    print_message "Asking Claude what the hosts said about each topic ($LLM_MODEL)... a minute or two"
    ANSWER=$(claude_json "$PROMPT_FILE" "$SCRIPTS_DIR/prompts/comments.schema.json") || {
        print_error "Writing the comments failed, see $LOG"
        exit 1
    }
    rm -f "$PROMPT_FILE"

    # Titles from Records (never the model's), at most 3 short comments each, no empty ones
    jq --argjson topics "$TOPICS" '
        (.topics | map({ key: (.n | tostring), value: .comments }) | from_entries) as $said
        | [ $topics[] | { title, comments: [ ($said[.n | tostring] // [])[] | gsub("\\s+"; " ") | ltrimstr(" ") | rtrimstr(" ")
                                              | select(length > 0) ][0:3] } ]
    ' <<< "$ANSWER" > "$OUTPUT"
fi

{
    print "What the hosts said, for the news radar's story pages ($OUTPUT, edit it freely):"
    jq -r '.[] | "\n  \(.title)", (if (.comments | length) == 0 then "    (none)" else (.comments[] | "    - \(.)") end)' "$OUTPUT"
} > "$REVIEW"

if [ "$TO_POST" = true ]; then
    POST=$(ls "$COWSAY_SOURCE"*-"$EPISODE_NUMBER".md 2> /dev/null | tail -1)
    if [ -z "$POST" ]; then
        print_error "No post for episode $EPISODE_NUMBER in $COWSAY_SOURCE"
        exit 1
    fi
    put_topic_comments "$POST" "$OUTPUT"
    print_message "Comments put in ${POST:t}"
fi

print_success "Comments for $(jq '[ .[] | select(.comments | length > 0) ] | length' "$OUTPUT") of $(jq length "$OUTPUT") topics: $OUTPUT 🐮"
