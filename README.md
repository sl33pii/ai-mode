# claude-mode: a Claude Code sessions panel for Lem

I usually have a few [Claude Code](https://claude.com/claude-code) sessions running in the
background and kept losing track of which one was done and which one was sitting there waiting
for me to answer something. This is one screen inside [Lem](https://github.com/lem-project/lem)
that lists them all, shows what the one under the cursor is up to, and has a key for each thing
I'd otherwise type in a terminal. Think `htop`, but for Claude sessions.

![The panel: list, detail and key bar](img/demo.gif)

It's not a chat inside the editor. To talk to a session you still use the normal `claude`
interface; the panel just opens it for you in a Lem terminal.

Heads up: this was written with Claude Code, from my brief and with me reviewing it. I didn't
hand-write the Lisp. Read it before you trust it with sessions you care about.

## What it looks like

![Session list with the detail of a working session](img/overview.png)

The list is on the left: state, name, whether it's a background or an interactive session, and
how long it's been open. Subagents hang under their session. On the right is the screen of the
session under the cursor, or its last messages if it has no screen. It refreshes every 3
seconds while the panel is visible.

The state I care about most is this one:

![A session waiting for a permission](img/waiting.png)

A session stuck on a permission prompt or a question shows as `WAITING` in red, jumps to the
top, and the right side shows what it's asking.

| `a`: stopped sessions too | `Tab`: agent definitions |
|---|---|
| ![All sessions](img/all.png) | ![Agent definitions](img/agents.png) |

## Keys

| Key | |
|---|---|
| `Enter` | open the session in a Lem terminal (`claude attach`) |
| `n` | new background session: a form with folder, prompt, model and permission mode |
| `x` | stop |
| `d` | remove from the list |
| `R` | respawn |
| `m` | reopen a copy with another model |
| `/` `o` `a` | filter, change sort order, show stopped ones |
| `i` `J` `K` | hide the detail, scroll it |
| `Tab` | switch to the agent definitions; `Enter` there opens the file |
| `r` `q` | refresh, quit |

Anything destructive asks first, and tells you which session it's about:

![Confirmation before stopping](img/stop-confirm.png)

`n` opens a form instead of asking one thing after another. The cursor starts on the prompt;
`Enter` writes it, `h`/`l` go through the models and permission modes (no typing model names),
and `s` starts it. Model and permission mode always have one selected: `default` means no
`--model` flag, so you get whatever your Claude Code settings say.

| `n`: the form | Prompt written, `l` to pick a model |
|---|---|
| ![The new session form](img/new-form.png) | ![A model picked in the form](img/new-model.png) |

| `s`: the new row shows up by itself | `m`: same model picker for the copy |
|---|---|
| ![The CLI's answer and the new row](img/new-done.png) | ![The form of m](img/model-copy.png) |

| `Enter`: the session, in a Lem terminal | Back in the panel |
|---|---|
| ![claude attach inside Lem](img/attach.png) | ![The row is marked with »](img/back.png) |

`x`, `d`, `R` and `m` only work on background sessions. `d` never forces anything: if
`claude rm` refuses, you see why and that's it.

It works in the ncurses frontend too, since it's all text.

## Install

```sh
git clone https://github.com/sl33pii/claude-mode ~/.local/share/lem/extensions/claude-mode
```

and in `~/.config/lem/init.lisp`:

```lisp
(in-package :lem-user)
(load "~/.local/share/lem/extensions/claude-mode/bonk-claude.lisp")
(define-key *global-keymap* "C-c a" 'bonk-claude)   ; I use SPC a
```

`bonk-claude.lisp` only loads the rest: the code is in `src/`, one file per part, and the top
of `bonk-claude.lisp` says what's in each.

You need a recent Lem built from source with the terminal extension working, Claude Code on
your `PATH` (I wrote this against 2.1.339), and `timeout` from coreutils. Linux only for now,
because it reads `/proc` to find out which sessions already live in a Lem terminal.

The names start with `bonk` because that's the prefix of my own config.

## Settings

Variables in `src/settings.lisp`; set them after the `load`.

| Variable | Default | |
|---|---|---|
| `*bonk-claude-program*` | `"claude"` | the executable |
| `*bonk-claude-interval*` | `3000` | ms between refreshes |
| `*bonk-claude-action-timeout*` | `30` | seconds an action may take |
| `*bonk-claude-show-subagents*` | `t` | list subagents under their session |
| `*bonk-claude-models*` | `("fable" "opus" "sonnet" "haiku")` | what `n` and `m` let you pick |
| `*bonk-claude-default-model*` | `nil` | the one picked when the form opens (`nil` is `default`) |

If you don't want a folder name showing up in a screenshot or a screen share, you can have the
panel paint it as something else:

```sh
LEM_CLAUDE_PATH_MASKS='/home/me/clients/acme=~/work' lem
```

Pairs are `FROM=TO`, separated by colons. It only changes what's drawn. The terminal you get
with `Enter` is the real `claude`, so it isn't masked.

## Things to know

- It leans on stuff that can change under it. Sessions and their state come from
  `claude agents --json`, which is fine, but the last messages and the subagents are read from
  Claude Code's own files, which aren't documented. It also uses a few unexported Lem symbols
  (listed at the top of `bonk-claude.lisp`).
- You can't change the model of a running background session from outside, so `m` starts a
  copy with the new model and tells you that before doing it.
- An interactive session running in some terminal outside Lem can't be opened from the panel.
  It gives you the PID.
- Cloud sessions aren't listed.
- Tried on one Linux machine with one Claude Code version. Never on macOS or Windows.

The screenshots are the real SDL2 Lem with real sessions, started in a throwaway folder just
for the pictures. `~/projects/shop` isn't a real path, it's the mask above.

## Licence

MIT. See [LICENSE](LICENSE).
