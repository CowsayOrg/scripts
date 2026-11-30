#!/bin/zsh

# Text templates (sourced by live.sh and template-yt.sh). Templates live in templates/.
#
#   {{NAME}}                 replaced by the value of NAME
#   {{#NAME}} ... {{/NAME}}  a block kept only when NAME is not empty (the marker lines themselves are dropped)
#
# A placeholder with no value given is an error, so a typo in a template can't slip into a published text.

# render_template <template file> NAME=value ...: prints the filled template
render_template() {
    python3 -I -c '
import re, sys
path, pairs = sys.argv[1], sys.argv[2:]
values = dict(p.split("=", 1) for p in pairs)
text = open(path, encoding="utf-8").read()

def block(m):
    return m.group(2) if values.get(m.group(1), "") else ""
text = re.sub(r"^\{\{#(\w+)\}\}\n(.*?)^\{\{/\1\}\}\n", block, text, flags=re.S | re.M)

missing = sorted(set(re.findall(r"\{\{(\w+)\}\}", text)) - values.keys())
if missing:
    sys.exit("No value for " + ", ".join(missing) + " in " + path)
print(re.sub(r"\{\{(\w+)\}\}", lambda m: values[m.group(1)], text), end="")
' "$@"
}
