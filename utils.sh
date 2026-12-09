#!/bin/zsh

prepare_dir() {
    EPISODE_DIR=""$COWSAY_DIR"/$1"

    if [ ! -d "$EPISODE_DIR" ]; then
        mkdir -p "$EPISODE_DIR"
    fi
    cd "$EPISODE_DIR"
}
# topic_comments_line <comments.json>: the post's front matter line with the hosts' comments per topic
# (comments.sh), as one line of JSON, which YAML reads as it is. Empty without the file or a comment.
topic_comments_line() {
    if [ -s "$1" ] && jq -e 'any(.[]; (.comments | length) > 0)' "$1" > /dev/null 2>&1; then
        print -r -- "topic_comments: $(jq -c '[ .[] | select(.comments | length > 0) ]' "$1")"
    fi
}

# put_topic_comments <post.md> <comments.json>: the post's topic_comments line, replaced or added at the
# end of its front matter (an already published episode)
put_topic_comments() {
    local line tmp
    line=$(topic_comments_line "$2")
    tmp=$(mktemp)
    awk -v line="$line" '
        NR == 1 && $0 == "---" { fm = 1; print; next }
        fm && /^topic_comments:/ { next }
        fm && $0 == "---" { if (line != "") print line; fm = 0; print; next }
        { print }
    ' "$1" > "$tmp" && mv "$tmp" "$1"
}
