#!/bin/sh
# Starts the sessions the screenshots show, in the project made by project.sh.
# All are real `claude --bg' sessions on haiku, named lemtest-*, with prompts
# chosen so that each one ends in a different state:
#   lemtest-tests     working, with a live subagent (it runs a slow script)
#   lemtest-docs      waiting for a permission (manual mode, asked to edit a file)
#   lemtest-explain   done
#   lemtest-rename    stopped (only visible with `a')
# Remove them afterwards with: sh sessions.sh clean
set -eu
here=$(cd "$(dirname "$0")" && pwd)
claude=$here/claude-wrapper.sh
dir=${CLAUDE_DEMO_DIR:-$HOME/.lemtest-claude}/shop

ids() {  # ids of the background sessions under the demo folder
    "$claude" agents --json --all | python3 -c '
import json, sys
for s in json.load(sys.stdin):
    if s.get("kind") == "background" and s.get("id"):
        print(s["id"])'
}

if [ "${1:-}" = clean ]; then
    for id in $(ids); do "$claude" rm "$id" || true; done
    exit
fi

cd "$dir"
"$claude" --bg -n lemtest-explain -- \
    "Explain what total() in cart.py does, in two short sentences. Do not use tools other than Read."
"$claude" --bg -n lemtest-rename -- \
    "Read cart.py and suggest a better name for the function total(). One sentence."
"$claude" --bg -n lemtest-docs --permission-mode manual -- \
    "Add a 'Usage' section with one example call of total() to README.md."
# auto mode: with acceptEdits the subagent stops to ask about each shell command.
"$claude" --bg -n lemtest-tests --permission-mode auto -- \
    "Use the test-writer agent to run ./slow_tests.sh (it takes several minutes, run it in the foreground and wait) and report the result. While it runs, do nothing else."
sleep 45
# The stopped one: found by name, stopped by id.
"$claude" agents --json | python3 -c '
import json, sys
for s in json.load(sys.stdin):
    if s.get("name") == "lemtest-rename":
        print(s["id"])' | while read -r id; do "$claude" stop "$id"; done
