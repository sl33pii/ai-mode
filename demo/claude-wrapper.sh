#!/bin/sh
# Stands in for `claude' while taking the screenshots (*bonk-claude-program*
# points here).  It is the real CLI with two changes:
#   - `agents' only lists the sessions that live under $CLAUDE_DEMO_DIR, so your
#     own sessions never appear in a picture and cannot be stopped by the demo;
#   - a new background session uses haiku unless a model is given (they cost
#     quota), and gets a lemtest- name unless one is given.
real=${CLAUDE_REAL:-claude}
demo=${CLAUDE_DEMO_DIR:-$HOME/.lemtest-claude}
if [ "${1:-}" = agents ]; then
    "$real" "$@" | python3 -c '
import json, sys
print(json.dumps([s for s in json.load(sys.stdin)
                  if str(s.get("cwd", "")).startswith(sys.argv[1])]))' "$demo"
    exit
fi
case " $* " in
    *" --bg "*)
        # Never start a session outside the demo folder, whatever the scene typed.
        case "$PWD/" in "$demo"/*) ;; *) echo "demo wrapper: not starting a session in $PWD" >&2; exit 1 ;; esac
        case " $* " in *" -n "*) ;; *) set -- -n lemtest-new "$@" ;; esac
        case " $* " in
            *" --model "*) ;;
            *) exec "$real" --model haiku "$@" ;;
        esac ;;
esac
exec "$real" "$@"
