# ai-mode: one panel for Claude Code sessions and local models, in Lem

I usually have a few [Claude Code](https://claude.com/claude-code) sessions running in the
background and kept losing track of which one was done and which one was sitting there waiting
for me to answer something. I also run models on my own machine, and starting their server,
remembering to stop it, and chatting with them was a separate thing. This is one screen inside
[Lem](https://github.com/lem-project/lem) for both: it lists every session, Claude Code or
local, shows what the one under the cursor is up to, and has a key for each thing I'd otherwise
type in a terminal. Think `htop`, but for AI sessions.

![The panel: list, detail and key bar](img/demo.gif)

It used to be called claude-mode and only knew about Claude Code.

Heads up: this was written with Claude Code, from my brief and with me reviewing it. I didn't
hand-write the Lisp. Read it before you trust it with sessions you care about.

## What it looks like

![A Claude Code session and a local chat in the same list](img/overview.png)

The list is on the left: state, name, kind (`bg` and `int` for Claude Code, `loc` for a local
model), the project (or the model, for a local one) and how long it's been open. Subagents hang
under their session. On the right is the screen of the session under the cursor, or its last
messages. It refreshes every 3 seconds while the panel is visible.

The state I care about most is this one:

![A session waiting for a permission](img/waiting.png)

A session stuck on a permission prompt or a question shows as `WAITING` in red, jumps to the
top, and the right side shows what it's asking.

## Local models

`Tab` goes round three views: sessions, agent definitions and local models. The models are the
`.gguf` files in the folders of `*bonk-ai-model-path*` (or `LEM_AI_MODEL_PATH`). `Enter` on one
starts a chat with it.

![The local models found, with how each one is served](img/models.png)

`n` offers them too, next to the Claude models. With a local model the folder and permissions
don't count, and the prompt can be empty (then the chat opens straight away). With a prompt the
panel stays, and the new row shows the server loading and the answer streaming in:

| `n` with a local model | The answer coming in |
|---|---|
| ![The form with a local model picked](img/new-local.png) | ![A local session working](img/local-working.png) |

`Enter` on a local row opens its chat: you type under the last "You", `C-c C-c` sends, and
each answer ends with the tokens read and written and the speed.

![The chat with a local model](img/chat.png)

The server is handled for you:

- Launching a session with a local model starts its server, or uses the one already serving it.
- A session stays active until you end it (`x` here, `C-c C-q` in the chat) or close its
  buffer. Sitting idle doesn't end it, so an idle chat keeps the server up.
- When the last active session of a model goes, its server is stopped (the whole process tree,
  so launcher scripts are fine), and the header says so.
- One local server at a time, on one port: the models share the GPU. A session with another
  model is refused while the first one is in use, and shows as `failed`; `R` tries again later.
- A server I didn't start from Lem (one in a terminal, say) is used if it serves the right model,
  and never stopped.

| One model at a time | `x` on the last session says the server goes too |
|---|---|
| ![A second model refused](img/one-model.png) | ![Ending the last local session](img/local-stop.png) |

![Afterwards: the server is stopped, the conversations stay](img/local-stopped.png)

Anywhere in Lem, `bonk-ai-chat` opens the local chat I used last (or starts one with the default
model), and `bonk-ai-ask` asks it about the selection, or the whole buffer, as a code block.

## Claude Code sessions

| `a`: stopped sessions too | `Tab`: agent definitions |
|---|---|
| ![All sessions](img/all.png) | ![Agent definitions](img/agents.png) |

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

## Keys

| Key | Claude Code session | Local session |
|---|---|---|
| `Enter` | open it in a Lem terminal (`claude attach`) | open its chat |
| `n` | new session: a form with folder, prompt, model and permission mode | the same form, with a local model |
| `x` | stop | end it (its server stops if nothing else uses it) |
| `d` | remove from the list | close it and forget the conversation |
| `R` | respawn | wake it up, or retry its server |
| `m` | reopen a copy with another model | move it to another local model |

| Key | |
|---|---|
| `/` `o` `a` | filter, change sort order, show stopped ones |
| `i` `J` `K` | hide the detail, scroll it |
| `Tab` | sessions → agent definitions → local models |
| `r` `q` | refresh (and look for models again), quit |

In a chat: `C-c C-c` send, `C-c C-k` stop the answer, `C-c C-n` new conversation, `C-c m`
another model, `C-c C-q` end the session.

`x`, `d`, `R` and `m` only work on background Claude Code sessions (and local ones). `d` never
forces anything: if `claude rm` refuses, you see why and that's it.

It works in the ncurses frontend too, since it's all text.

## Install

```sh
git clone https://github.com/sl33pii/claude-mode ~/.local/share/lem/extensions/ai-mode
```

and in `~/.config/lem/init.lisp`:

```lisp
(in-package :lem-user)
(load "~/.local/share/lem/extensions/ai-mode/bonk-ai.lisp")
(define-key *global-keymap* "C-c a" 'bonk-ai)        ; I use SPC a
(define-key *global-keymap* "C-c m" 'bonk-ai-chat)   ; SPC m
(setf *bonk-ai-model-path* '("~/models/"))
```

`bonk-ai.lisp` only loads the rest: the code is in `src/`, one file per part, and the top of
`bonk-ai.lisp` says what's in each.

You need a recent Lem built from source with the terminal extension working, Claude Code on
your `PATH` (I wrote this against 2.1.345), `timeout` from coreutils, and `curl` for the local
models, which talk to `llama-server` (or anything with its `/health`, `/v1/models` and streamed
`/v1/chat/completions`). Linux only for now, because it reads `/proc` to find out which sessions
already live in a Lem terminal and which processes a server started.

The names start with `bonk` because that's the prefix of my own config.

## Settings

Variables in `src/settings.lisp`; set them after the `load`.

| Variable | Default | |
|---|---|---|
| `*bonk-ai-claude-program*` | `"claude"` | the executable |
| `*bonk-ai-interval*` | `3000` | ms between refreshes |
| `*bonk-ai-action-timeout*` | `30` | seconds an action may take |
| `*bonk-ai-show-subagents*` | `t` | list subagents under their session |
| `*bonk-ai-claude-models*` | `("fable" "opus" "sonnet" "haiku")` | the Claude models `n` and `m` offer |
| `*bonk-ai-default-model*` | `nil` | the one picked when the form opens (`nil` is `default`) |
| `*bonk-ai-model-path*` | `LEM_AI_MODEL_PATH`, or `("~/models/")` | folders with local `.gguf` models |
| `*bonk-ai-local-models*` | `()` | models that need their own launcher, see below |
| `*bonk-ai-llama-server-command*` | `llama-server -m {file} --port {port} -a {id}` | how any other `.gguf` is served |
| `*bonk-ai-default-local-model*` | `nil` | what `bonk-ai-chat` starts with (`nil`: the first found) |
| `*bonk-ai-local-port*` | `8080` | the port of the local server (on `*bonk-ai-local-host*`) |
| `*bonk-ai-server-start-timeout*` | `300` | seconds a model may take to load |
| `*bonk-ai-server-log*` | `~/.cache/lem/ai-server.log` | where the servers' output goes |
| `*bonk-ai-chat-max-tokens*` | `1024` | the longest answer |
| `*bonk-ai-chat-system-prompt*`, `*bonk-ai-chat-temperature*` | `nil` | sent with every question if set |

A model that isn't served by plain `llama-server` (a pack with its own launcher, a wrapper
script) gets an entry; it's offered only if its file is in one of the folders:

```lisp
(setf *bonk-ai-local-models*
      (list (list :file "qwen4-3.5-10.6.index.gguf" :name "Qwen4" :id "qwen4-35b-a3b"
                  :command (list "env" "LAMQ_INDEX={file}" "~/lamq/tools/qwen4-server" "{port}"))))
```

`:id` is the name the server serves it under; it's how the panel tells which model a running
server has. Vocabulary files, vision projectors, `.index.gguf` files and the later parts of a
split model are skipped unless an entry names them.

If you don't want a folder name showing up in a screenshot or a screen share, you can have the
panel paint it as something else:

```sh
LEM_AI_PATH_MASKS='/home/me/clients/acme=~/work' lem
```

Pairs are `FROM=TO`, separated by colons (`LEM_CLAUDE_PATH_MASKS` still works). It only changes
what is drawn. The terminal you get with `Enter` is the real `claude`, so it isn't masked.

## Things to know

- It leans on stuff that can change under it. Sessions and their state come from
  `claude agents --json`, which is fine, but the last messages and the subagents are read from
  Claude Code's own files, which aren't documented. It also uses a few unexported Lem symbols
  (listed at the top of `bonk-ai.lisp`).
- You can't change the model of a running background session from outside, so `m` starts a
  copy with the new model and tells you that before doing it.
- An interactive session running in some terminal outside Lem can't be opened from the panel.
  It gives you the PID.
- Cloud sessions aren't listed.
- Local sessions live in this Lem: they aren't saved, and quitting Lem stops their server.
  The whole conversation is sent with each question; when it outgrows the server's context,
  the server says so in red and `C-c C-n` starts over.
- Tried on one Linux machine with one Claude Code version. Never on macOS or Windows.

The screenshots are the real SDL2 Lem with real sessions: Claude Code ones started in a
throwaway folder just for the pictures, and a real Qwen3.5-4B on this machine's GPU.
`~/projects/shop` and `~/lamq` aren't real paths, they're the mask above.

## Licence

MIT. See [LICENSE](LICENSE).
