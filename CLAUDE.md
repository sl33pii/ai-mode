# ai-mode

Lem extension (Common Lisp), formerly claude-mode: one panel listing every AI
session, with the screen or last messages of the one under the cursor and a key
for each action. Two kinds of session: Claude Code ones (attach, new, stop,
remove, respawn, copy with another model; not a chat inside the editor) and
local ones, chat buffers with a model served on this machine. Think htop for AI
sessions.

## Layout

`bonk-ai.lisp` is what users load. Its header comment is the map of the
project (keys, what each `src/` file does, how the refresh works, and every
internal symbol it relies on); read it first and keep it current.

`ai-mode.asd` loads `src/` in order (`:serial t`): settings, state, text,
sessions, screen, transcript, local-models, plan, windows, terminals,
local-server, local-chat, list, detail, refresh, commands, form, actions, keys.
Names are prefixed `bonk-ai` / `bonk/ai-` (the author's config prefix); things
only about the Claude CLI say `claude` in the name (`*bonk-ai-claude-program*`).
Lem's `define-command` makes a class with the command's name, so a `defstruct`
must not share a name with a command (hence `bonk-ai-local-session`).

## Running and checking

No test suite. Try changes in a real Lem built from source:

```lisp
(load "~/path/to/ai-mode/bonk-ai.lisp")   ; again after each change
```

Sources are loaded with `load-source-op` on purpose, without compiling to
files: a fasl would be shared by the SDL2 and ncurses Lem and outlive a Lem
update. The deps (lem, lem-terminal, lem-vi-mode, alexandria, yason) are not
`:depends-on` because a Lem binary cannot load them again.

## Threads

A timer fires every `*bonk-ai-interval*` ms. If the panel is visible, a
background thread runs `claude agents --json`, reads files and returns a
digested list; the editor thread only paints. Each request has a number and
late answers are dropped. Rules that follow:

- `sessions.lisp`, `screen.lisp`, `transcript.lisp`, `local-models.lisp`,
  `plan.lisp` and `text.lisp` run off the editor thread: no buffer or window
  access there. Local rows are built in the editor thread with a copy of what
  the detail needs, so `plan.lisp` only reads the row.
- From `windows.lisp` on, code runs in the editor thread and must not block on
  `claude` or the filesystem.
- Actions (`actions.lisp`) run the CLI in a background thread under `timeout`
  (`*bonk-ai-action-timeout*`) and show its answer as is.
- The local server (`local-server.lisp`) is editor-thread state; curl probes,
  waiting for the model to load and killing the process tree run in threads and
  come back with `send-event`.

## Things to keep in mind

- Destructive actions (`x`, `d`) ask first and name the session. `claude rm` is
  never called with forcing options. `x`, `d`, `R`, `m` only touch background
  sessions.
- `claude attach` on a stopped session wakes it up.
- `claude agents --json` and `claude logs` are the supported sources. The
  `.jsonl` transcripts and `subagents/*.meta.json` under `~/.claude/projects`
  are undocumented: read only the end of files and parse defensively.
- `LEM_AI_PATH_MASKS` (or the old `LEM_CLAUDE_PATH_MASKS`) changes only what
  is drawn, never real paths.
- Local server rules: one at a time on `*bonk-ai-local-port*`; started when a
  session needs it; stopped when no active session uses its model (idle is
  active; ended with `x`/`C-c C-q` or a closed buffer is not); another model is
  refused while the current one is in use; a server not started from Lem is
  used but never stopped. Test against a stub server on another port, never on
  a port a real model may be using.
- Must keep working in the ncurses frontend (it is all text).
- Linux only: terminals are matched to sessions through `/proc`.

## Style

Every file starts with a `;;;;` header saying what it holds. README.md is the
user guide, first person, with screenshots in `img/`; update it when keys or
settings change. `dotfiles` pins this repo at a commit in its `install.sh`.
