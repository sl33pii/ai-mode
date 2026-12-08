#!/bin/sh
# Creates the throwaway project the screenshots run in: $CLAUDE_DEMO_DIR/shop.
# `claude --bg' refuses folders that are not trusted, so point CLAUDE_DEMO_DIR at
# a place under a tree where you have already accepted Claude Code's trust prompt.
# It is a plain folder on purpose: a repository of its own would need its own
# trust prompt, a plain folder inherits the one of the tree above it.
set -eu
dir=${CLAUDE_DEMO_DIR:-$HOME/.lemtest-claude}/shop
[ -e "$dir" ] && { echo "$dir already exists" >&2; exit 1; }
mkdir -p "$dir/.claude/agents"
cd "$dir"
printf '# shop\n\nTiny demo project for the Claude panel screenshots.\n' > README.md
printf 'def total(items):\n    return sum(i["price"] * i["qty"] for i in items)\n' > cart.py
printf 'from cart import total\n\ndef test_total():\n    assert total([{"price": 2, "qty": 3}]) == 6\n' > test_cart.py
printf '#!/bin/sh\n# Stands in for a slow test suite.\npython3 -c "import time; time.sleep(900)"\necho "1 passed in 900.02s"\n' > slow_tests.sh
chmod +x slow_tests.sh
cat > .claude/agents/reviewer.md <<'MD'
---
name: reviewer
description: Reads a diff and lists real bugs only, most severe first.
tools: Read, Grep, Glob
model: haiku
---

You review one diff at a time. Report bugs with file and line; no style notes.
MD
cat > .claude/agents/test-writer.md <<'MD'
---
name: test-writer
description: Writes pytest tests for one function at a time.
tools: Read, Edit, Write, Bash
model: haiku
---

Write the smallest tests that pin the behaviour down. Run them before reporting.
MD
echo "created $dir"
