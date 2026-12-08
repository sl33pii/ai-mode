# claude-mode: a Claude Code sessions panel for Lem

One screen inside [Lem](https://github.com/lem-project/lem) that lists every
[Claude Code](https://claude.com/claude-code) session on the machine, shows the last output of
the one under the cursor, and gives one key per action. It is to Claude Code sessions what
`htop` is to processes or `lazydocker` to containers.

> **Written with AI.** This mode was designed and written with Claude Code (Anthropic's Claude),
> working from my brief and under my review; I did not hand-write the Lisp. It was tested on one
> machine (see [What was tested](#what-was-tested)). Read the code before you trust it with
> sessions you care about.

![The panel: list, detail and key bar](img/demo.gif)

It is not a chat inside the editor. To talk to a session you still use the `claude` interface,
which the panel opens for you in a Lem terminal. What it adds is the control panel: which
session is working, which has finished, and which is stopped waiting for an answer.

## What it shows

![Session list with the detail of a working session](img/overview.png)

- **Left, the list.** One row per session: state, name, kind (`bg` background, `int`
  interactive), project folder when the window is wide enough, and how long it has been open.
  Live subagents hang under their session (`└ test-writer · …`).
- **Right, the detail** of the row under the cursor: the screen of a background session
  (`claude logs`), or the last messages of the conversation for an interactive or stopped one,
  plus the model and the size of the last request.
- **Bottom, the keys.** The bar changes with the view.

The list refreshes by itself every 3 seconds, and only while the panel is in a window.

### The state you care about: waiting

![A session waiting for a permission](img/waiting.png)

A session that is blocked on a permission prompt or a question is marked `WAITING` in reverse
red, sorts first, and is counted in the header. The detail shows the question itself. The state
comes from the `status` and `waitingFor` fields of `claude agents --json`; it is not inferred.

### Stopped sessions, and agent definitions

| `a`: all sessions, stopped ones included | `Tab`: the agent definitions (`.md`) of the project and of `~/.claude/agents/` |
|---|---|
| ![All sessions](img/all.png) | ![Agent definitions](img/agents.png) |

`Enter` on a definition opens the file for editing.

## What it does

| Key | Action | Runs |
|---|---|---|
| `Enter` | enter the session in a Lem terminal, or jump to the Lem terminal it already lives in | `claude attach <id>` |
| `n` | new background session: asks folder and prompt | `claude --bg -- "<prompt>"` |
| `N` | the same, and asks model and permission mode too | `… --model M --permission-mode P` |
| `x` | stop (asks first) | `claude stop <id>` |
| `d` | remove from the list (asks first) | `claude rm <id>` |
| `R` | respawn (asks first if the session is working or waiting) | `claude respawn <id>` |
| `m` | open a copy of the session with another model (asks first) | `claude --bg --resume <session> --model M` |
| `j` `k` `g` `G` | move | |
| `/` `o` `a` | filter by text, change the sort order, active or all | |
| `i` `J` `K` | hide or show the detail, page it | |
| `r` `Tab` `q` | refresh now, sessions or agent definitions, quit | |

Creating a session, and the answer of the CLI painted under the header:

| `n`, then the prompt | Done: the new row appears by itself |
|---|---|
| ![Prompt for a new session](img/new-prompt.png) | ![The CLI's answer and the new row](img/new-done.png) |

Stopping asks first, naming the session, its id and its state:

![Confirmation before stopping](img/stop-confirm.png)

`Enter` on the waiting session opens it in a Lem terminal, where you answer it. Back in the
panel, the row carries a `»`: the session now has a Lem buffer, and `Enter` jumps to it.

| `Enter`: the session, in a Lem terminal | Back in the panel |
|---|---|
| ![claude attach inside Lem](img/attach.png) | ![The row is marked with »](img/back.png) |

Rules the panel keeps:

- `x`, `d`, `R` and `m` only act on background sessions. On an interactive one they say why not.
- `d` never passes `--discard-unpushed` or `--force-remove-worktree`. If `claude rm` refuses,
  you see what it said and nothing else happens.
- Every action runs in a separate thread with a 30 second limit; the editor never blocks.

## It also runs in a terminal

Everything is text, so the same panel works in the ncurses frontend:

```
 Claude · 4 sessions · 1 WAITING · sort: state · active ·… │lemtest-tests
   STATE    NAME                               KIND    AGE │working
 ● WAITING  lemtest-docs                       bg       4m │background · pid 233612 · id 3114bc37 · open 3m
 ● working  lemtest-tests                      bg       3m │~/projects/shop
     └ test-writer · Run slow_tests.sh and report · last … │claude-haiku-5-5 · last request: 49 k input tokens
 ○ done     lemtest-explain                    bg       4m │── screen (claude logs)
 ○ done     lemtest-new                        bg       1m │eport the result. While it runs, do nothing else.
                                                           │
                                                           │● test-writer(Run slow_tests.sh and report)
                                                           │  ⎿  Backgrounded agent (↓ to manage · ctrl+o to expand)
                                                           │
                                                           │● The test-writer agent is running ./slow_tests.sh now. I'm
                                                           │ not doing anything else while it runs, and I'll report the
                                                           │ exit code and pass/fail counts when it finishes.

                                                           │✻ Waiting for 1 background agent to finish
                                                           │
                                                           │──────────────────── lemtest-tests ─
                                                           │❯
                                                           │────────────────────
                                                           │  ~/projects/shop $  10:40:16
                                                           │  ⏵⏵ auto mode on · ← 1 agent · 2 background tasks · ↓ to m
                                                           │anage
                                                           │
                                                           │  ● main
 NORMAL    🔒*claude*      Claude Line numbers  4:0   All  │  ◯ test-writer  Waiting for slow_tests.sh to finish
 Enter enter  n new  x stop  d remove  R respawn  m model  │
 / filter  o sort  a all  r refresh  i detail  Tab agents  │                                                          3
 q quit  j/k move  g/G ends  J/K page detail               │m 53s · ↓ 7.6k tokens
```

## Install

It is one file, `bonk-claude.lisp`, loaded from your Lem config. Nothing is patched in Lem.

1. Copy `bonk-claude.lisp` to `~/.config/lem/`.
2. In `~/.config/lem/init.lisp`:

   ```lisp
   (in-package :lem-user)
   (load (merge-pathnames "bonk-claude.lisp" (lem-home)))
   (define-key *global-keymap* "C-c a" 'bonk-claude)   ; or any key you like
   ```

3. Restart Lem and press the key.

Needs:

- A recent Lem built from source, with the terminal extension working (`Enter` uses it).
- Claude Code on the `PATH` (written against 2.1.339), and `timeout` from coreutils.
- Linux, for one detail: "this session already lives in a Lem terminal" is read from `/proc`.

Everything is named `bonk-claude…` (`bonk` is the prefix of my own config) and lives in the
`lem-user` package.

## Settings

They are the variables at the top of the file. Set them after the `load`:

| Variable | Default | What it is |
|---|---|---|
| `*bonk-claude-program*` | `"claude"` | the executable |
| `*bonk-claude-interval*` | `3000` | milliseconds between refreshes |
| `*bonk-claude-timeout*` | `5` | seconds a read-only `claude` command may take |
| `*bonk-claude-action-timeout*` | `30` | seconds an action may take |
| `*bonk-claude-show-subagents*` | `t` | list live subagents (read from an internal file) |
| `*bonk-claude-path-masks*` | from the environment | folder names to hide, see below |

### Hiding folder names

Paths show up in the project column, in the detail and in what the CLI answers. To keep one out
of a screenshot or a screen share, tell the panel to paint it as something else:

```sh
LEM_CLAUDE_PATH_MASKS='/home/me/clients/acme=~/work:~/clients/acme=~/work' lem
```

The value is a list of `FROM=TO` pairs separated by colons; every `FROM` in a text the panel
shows is painted as `TO`. It only changes what is displayed: no command and no file is touched.
The session you open with `Enter` is the real `claude` in a terminal, so it is not masked.

## How it works

A timer fires every 3 seconds and does nothing unless the panel is in a window. When it is, a
background thread runs `claude agents --json`, reads what else it needs, and hands the editor
thread a finished list; the editor thread only paints. Each request carries a number, so an
answer that arrives late is dropped instead of overwriting a newer one.

| Data | Source |
|---|---|
| sessions, state, what a session waits for | `claude agents --json` |
| screen of a background session | `claude logs <id>`, replayed on a small terminal grid |
| last messages, model, tokens | the end of `~/.claude/projects/<folder>/<session>.jsonl` |
| live subagents | `subagents/*.meta.json` next to the conversation |
| "lives in a Lem terminal" | the session's ancestors in `/proc` against Lem's terminal PIDs |

## Limits, stated plainly

- **It depends on things that can change.** Two file formats of Claude Code are undocumented
  (the `.jsonl` conversations and `subagents/*.meta.json`); they are read defensively and a line
  that does not parse is skipped. It also uses unexported Lem symbols, listed at the top of the
  file: `lem/transient::show-transient`, and four of the terminal extension.
- **The CLI cannot change the model of a background session from outside.** `m` starts a copy
  (new id, same conversation, new model) and says so before doing it.
- An interactive session running in a terminal outside Lem cannot be entered from the panel; it
  tells you the PID instead.
- Cloud sessions are not listed.

## What was tested

On one machine: Fedora (aarch64), Lem built from source, Claude Code 2.1.339.

- In the ncurses frontend driven through tmux: every key in the table above, against real
  background sessions.
- In the SDL2 frontend inside a headless Wayland compositor: the list, the detail, `a`, `Tab`,
  the confirmation of `x`, `n` and `Enter` (these screenshots). `d`, `R`, `m` and `N` were only
  exercised in ncurses.
- The ugly cases, with a fake `claude`: no sessions, the program missing from the `PATH`,
  truncated JSON, a session vanishing under the cursor, an action that hangs past the limit,
  `claude rm` refusing, twenty rows in an 80x24 terminal.
- Loaded alone in an otherwise empty Lem config.

Most of that was done while the interface was still in Spanish; the strings were translated
afterwards, the code was checked to be otherwise unchanged, and the English version was run
again in both frontends for these pictures.

Not tested: macOS and Windows, other Claude Code versions, `claude rm` refusing for real
(the refusal was simulated), and long daily use.

## About these screenshots

They are frames of the real SDL2 Lem, taken in a headless compositor by `demo/capture.sh`. The
sessions are real Claude Code sessions, started for the pictures in a throwaway folder with
trivial prompts; a wrapper around `claude` hid every other session of the machine from the
list. The folder is shown as `~/projects/shop` through `LEM_CLAUDE_PATH_MASKS`; that is not its
real path.

## Licence

MIT. See [LICENSE](LICENSE).
