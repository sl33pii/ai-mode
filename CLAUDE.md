# claude-mode

Lem extension (Common Lisp): one panel listing every Claude Code session, with
the screen or last messages of the one under the cursor and a key for each
action (attach, new, stop, remove, respawn, copy with another model). Think
htop for Claude sessions. Not a chat inside the editor.

## Layout

`bonk-claude.lisp` is what users load. Its header comment is the map of the
project (keys, what each `src/` file does, how the refresh works, and every
internal symbol it relies on); read it first and keep it current.

`claude-mode.asd` loads `src/` in order (`:serial t`): settings, state, text,
sessions, screen, transcript, plan, windows, terminals, list, detail, refresh,
commands, form, actions, keys. Names are prefixed `bonk` (the author's config
prefix).

## Running and checking

No test suite. Try changes in a real Lem built from source:

```lisp
(load "~/path/to/claude-mode/bonk-claude.lisp")   ; again after each change
```

Sources are loaded with `load-source-op` on purpose, without compiling to
files: a fasl would be shared by the SDL2 and ncurses Lem and outlive a Lem
update. The deps (lem, lem-terminal, lem-vi-mode, alexandria, yason) are not
`:depends-on` because a Lem binary cannot load them again.

## Threads

A timer fires every `*bonk-claude-interval*` ms. If the panel is visible, a
background thread runs `claude agents --json`, reads files and returns a
digested list; the editor thread only paints. Each request has a number and
late answers are dropped. Rules that follow:

- `sessions.lisp`, `screen.lisp`, `transcript.lisp`, `plan.lisp` and `text.lisp`
  run off the editor thread: no buffer or window access there.
- From `windows.lisp` on, code runs in the editor thread and must not block on
  `claude` or the filesystem.
- Actions (`actions.lisp`) run the CLI in a background thread under `timeout`
  (`*bonk-claude-action-timeout*`) and show its answer as is.

## Things to keep in mind

- Destructive actions (`x`, `d`) ask first and name the session. `claude rm` is
  never called with forcing options. `x`, `d`, `R`, `m` only touch background
  sessions.
- `claude attach` on a stopped session wakes it up.
- `claude agents --json` and `claude logs` are the supported sources. The
  `.jsonl` transcripts and `subagents/*.meta.json` under `~/.claude/projects`
  are undocumented: read only the end of files and parse defensively.
- `LEM_CLAUDE_PATH_MASKS` changes only what is drawn, never real paths.
- Must keep working in the ncurses frontend (it is all text).
- Linux only: terminals are matched to sessions through `/proc`.

## Style

Every file starts with a `;;;;` header saying what it holds. README.md is the
user guide, first person, with screenshots in `img/`; update it when keys or
settings change. `dotfiles` pins this repo at a commit in its `install.sh`.
