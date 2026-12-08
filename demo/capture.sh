#!/bin/sh
# Retakes the screenshots of the README (img/*.png) and img/demo.gif.
#
# It runs the real SDL2 `lem' inside a private `weston --backend=headless':
# nothing appears on your screen and your own Lem windows are not touched.
# driver-init.lisp sends the keys of scene.lisp and saves the frames.
# Lem ignores SIGTERM, so the run ends with `timeout -s KILL': the "Killed"
# line is expected.
#
#   export CLAUDE_DEMO_DIR=<a folder under an already-trusted tree>/.lemtest-claude
#   sh project.sh && sh sessions.sh && sh capture.sh && sh sessions.sh clean
#
# The real folder never shows: the panel is told to paint it as ~/projects
# (LEM_CLAUDE_PATH_MASKS).  If your Claude Code status line abbreviates the path
# some other way, add pairs of your own in CLAUDE_DEMO_EXTRA_MASKS (FROM=TO:...).
#
# Needs: lem (SDL2), weston with weston-screenshooter, python3, ImageMagick and
# ffmpeg (for the GIF).
set -eu
here=$(cd "$(dirname "$0")" && pwd)
repo=$(dirname "$here")
img=$repo/img
lem=${LEM:-lem}
demo=${CLAUDE_DEMO_DIR:-$HOME/.lemtest-claude}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/home" "$work/raw" "$img"
cp "$here/driver-init.lisp" "$work/home/init.lisp"
# Theme and font, if you have them set.
[ -f "$HOME/.config/lem/settings.sexp" ] && cp "$HOME/.config/lem/settings.sexp" "$work/home/"

tilde=$(printf '%s' "$demo" | sed "s|^$HOME|~|")
masks="$demo=~/projects:$tilde=~/projects${CLAUDE_DEMO_EXTRA_MASKS:+:$CLAUDE_DEMO_EXTRA_MASKS}"

sock=wl-lemshot-$$
weston --backend=headless --socket="$sock" --shell=kiosk --debug --renderer=pixman \
    --width="${SHOT_W:-2240}" --height="${SHOT_H:-1300}" --idle-time=0 >"$work/weston.log" 2>&1 &
wpid=$!
sleep 1.5
(cd "$demo/shop" && env -u DISPLAY WAYLAND_DISPLAY="$sock" SDL_VIDEODRIVER=wayland \
    LEM_HOME="$work/home/" SHOT_SCRIPT="$here/scene.lisp" SHOT_PANEL="$repo/bonk-claude.lisp" \
    SHOT_RAW="$work/raw/" SHOT_OUT="$img/" SHOT_LOG="$work/driver.log" \
    CLAUDE_PROG="$here/claude-wrapper.sh" CLAUDE_DEMO_DIR="$demo" \
    CLAUDE_DEMO_PROJECT="$demo/shop/" LEM_CLAUDE_PATH_MASKS="$masks" \
    timeout -s KILL 150 "$lem" cart.py >"$work/lem.log" 2>&1) || true
kill "$wpid" 2>/dev/null || true
wait "$wpid" 2>/dev/null || true
cat "$work/driver.log"

# The GIF: the frames in order, at half size.
i=0
for f in overview waiting all agents stop-confirm new-prompt new-done attach back; do
    [ -f "$img/$f.png" ] || continue
    i=$((i + 1))
    magick "$img/$f.png" -resize 50% "$work/f$i.png"
done
[ "$i" -gt 0 ] && ffmpeg -y -loglevel error -framerate 0.6 -i "$work/f%d.png" \
    -vf "split[a][b];[a]palettegen=max_colors=64[p];[b][p]paletteuse=dither=none" \
    -loop 0 "$img/demo.gif"
