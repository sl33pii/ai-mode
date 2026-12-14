# ai-mode

Lem extension (Common Lisp), formerly claude-mode: one panel listing every AI
session, with the screen or last messages of the one under the cursor and a key
for each action. Three kinds of session: Claude Code ones (attach, new, stop,
remove, respawn, copy with another model; not a chat inside the editor), local
ones, chat buffers with a model served on this machine, and Odysseus ones, chat
buffers with an Odysseus instance on another machine (only once it has an
address). Think htop for AI sessions.

## Layout

`bonk-ai.lisp` is what users load. Its header comment is the map of the
project (keys, what each `src/` file does, how the refresh works, and every
internal symbol it relies on); read it first and keep it current.

`ai-mode.asd` loads `src/` in order (`:serial t`): settings, state, text,
sessions, screen, transcript, local-models, plan, windows, terminals,
local-server, local-chat, odysseus, list, detail, refresh, commands, form,
actions, keys.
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
- Odysseus (`odysseus.lisp`): its check runs in its own background job, never
  inside the refresh of the list, so a host that is off cannot hold it back.
  Its state is editor-thread state; the requests that wait run in jobs.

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
- A chat has a backend (`:local` or `:odysseus`): generic functions in
  `local-chat.lisp` (`bonk/ai-backend-…`) with the `:local` methods there and
  the `:odysseus` ones in `odysseus.lisp`. Everything that depends on the API
  of Odysseus stays in `odysseus.lisp`: it was read from its code, not from
  docs, and may need correcting against a real instance.
- Odysseus rules: off (nothing changes anywhere) while
  `*bonk-ai-odysseus-url*` is NIL; the address and token are never written in
  the repo; the token reaches curl through a 600 header file (`-H @file`),
  never argv, and appears in no buffer or message; no redirects; the one
  server at a time rule is for this machine's GPU and does not apply to it;
  nothing is ever deleted or stopped on the instance except an answer with
  `C-c C-k`. Text from Claude sessions leaves the machine only after a form
  or prompt that says what and where.
- Test Odysseus against a stub server on a free port (it imitates what a real
  1.0.3 instance answers); a real instance only with its owner's go-ahead, with
  short prompts, one at a time, deleting nothing.
- The terminals the panel shows are put back on line 1 after each paint (an
  `:after` method on `lem-terminal/terminal:render`) and on `Enter`. Lem
  scrolls a terminal window down when it shrinks for a moment (the key popup)
  and never back, so the prompt of Claude Code, near the bottom, left the top
  of the screen hidden. Only a window the whole buffer fits in is moved, so
  the history (`C-x [`, the wheel) is not.
- Must keep working in the ncurses frontend (it is all text).
- Linux only: terminals are matched to sessions through `/proc`.

## Style

Every file starts with a `;;;;` header saying what it holds. README.md is the
user guide, first person, with screenshots in `img/`; update it when keys or
settings change. `dotfiles` does not pin this repo: its `init.lisp` clones it
into `~/.local/share/lem/extensions/` on first start and
`M-x bonk-update-extensions` pulls master, so a merge reaches it on the next
update and Lem restart.
