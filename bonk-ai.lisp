;;;; bonk-ai.lisp
;;;;
;;;; ai-mode: one panel for the AI sessions, in the style of htop or lazydocker.
;;;; On the left the list of sessions: Claude Code ones (interactive and
;;;; background) and chats with local models; on the right the latest output
;;;; of the session under the cursor; at the bottom the key bar.  It refreshes
;;;; by itself while it is on screen.
;;;;
;;;; Load this file from your init.lisp, from wherever the repository is, and
;;;; bind `bonk-ai' to a key:
;;;;
;;;;   (load "~/path/to/ai-mode/bonk-ai.lisp")
;;;;   (define-key *global-keymap* "C-c a" 'bonk-ai)
;;;;
;;;;   j k g G   move               /   filter         o   change the sort order
;;;;   a         active / all       r   refresh        i   hide or show the detail
;;;;   J K       page the detail    q   quit
;;;;   Tab       sessions -> agent definitions -> local models
;;;;   Enter     enter the session (a Claude terminal or a local chat), open
;;;;             the .md, or launch a chat with the local model
;;;;   n         new session: a form with folder, prompt, model and permission
;;;;             mode; the models are the Claude ones and the local ones
;;;;   x         stop (end)   d   remove (close)          R   respawn (wake up)
;;;;   m         another model: a copy for Claude, the same chat for a local one
;;;;
;;;; In a local chat: C-c C-c send, C-c C-k stop the answer, C-c C-n new
;;;; conversation, C-c m model, C-c C-q end the session.  Anywhere:
;;;; `bonk-ai-chat' opens the local chat used last (or launches one) and
;;;; `bonk-ai-ask' asks a local model about the selection.
;;;;
;;;; The code is in src/, one file per part, loaded in this order (the system
;;;; is ai-mode.asd):
;;;;
;;;;   settings.lisp      what you may want to change, and the colours
;;;;   state.lisp         what the panel remembers
;;;;   text.lisp          text, time and JSON helpers
;;;;   sessions.lisp      `claude agents --json', subagents, agent definitions
;;;;   screen.lisp        `claude logs' read as a terminal would
;;;;   transcript.lisp    the last messages of a conversation (.jsonl)
;;;;   local-models.lisp  the .gguf files of `*bonk-ai-model-path*', and how
;;;;                      each is served
;;;;   plan.lisp          what the detail of a row will show
;;;;   windows.lisp       the mode, the buffers and the windows
;;;;   terminals.lisp     sessions that live in a Lem terminal; opening one
;;;;   local-server.lisp  the local server: started on demand, stopped when no
;;;;                      active session uses its model
;;;;   local-chat.lisp    sessions with a local model: the chat buffers
;;;;   list.lisp          painting the list
;;;;   detail.lisp        painting the detail
;;;;   refresh.lisp       the refresh, the timers and the hooks
;;;;   commands.lisp      open, quit, move, filter, sort, enter
;;;;   form.lisp          the form n and m open in place of the list
;;;;   actions.lisp       new, stop, remove, respawn, model
;;;;   keys.lisp          the keymaps
;;;;
;;;; How it works: a timer fires every `*bonk-ai-interval*' ms and checks
;;;; whether the panel is in a window.  If it is, a background thread runs
;;;; `claude agents --json', reads the files it needs, looks for local models
;;;; and returns a digested list; the editor thread only paints it.  Each
;;;; request carries a number: an answer that arrives late is dropped.  The
;;;; local sessions are not fetched: they live in this Lem, and their rows are
;;;; made when the list is painted.
;;;;
;;;; Entering (Enter) opens `claude attach <id>' in a Lem terminal, or jumps to
;;;; the Lem terminal the session already lives in.  Note: `claude attach' on a
;;;; stopped session wakes it up.
;;;; The actions that change something (n, x, d, R) run `claude --bg', `claude
;;;; stop', `claude rm' and `claude respawn' in a background thread and show
;;;; what the CLI answers, as is, under the header.  They only work on
;;;; background sessions; stop and remove ask first; `claude rm' is never
;;;; called with the forcing options.
;;;;
;;;; Local models: one server at a time, on `*bonk-ai-local-port*'.  Launching
;;;; a session with a local model starts its server (or uses the one already
;;;; serving it).  A session stays active until it is ended (x, C-c C-q) or its
;;;; buffer is closed, even if it sits idle; when the last active session of
;;;; the model goes, the server is stopped (SIGTERM to its process tree).  A
;;;; server of another model is replaced only if this Lem started it and no
;;;; active session uses it; a server started outside Lem is never stopped.
;;;;
;;;; Lem internals it uses (the first things that can break on an update):
;;;; `lem/transient::show-transient' (to stay out of the way of the key popup),
;;;; `lem-vi-mode/core:mode-specific-keymaps' and, to enter a session, four of
;;;; the terminal: `lem-terminal/terminal-mode::call-with-new-terminal-buffer',
;;;; `::resize-terminal', `lem-terminal/terminal::terminal-viscus' and
;;;; `lem-terminal/ffi::terminal-pid'.
;;;; From Claude Code it depends on: the output of `claude agents --json' and
;;;; of `claude logs', and on two undocumented formats under ~/.claude/projects
;;;; (the .jsonl conversations and subagents/*.meta.json), read defensively.
;;;; For local models: curl, and a server with llama-server's /health,
;;;; /v1/models and /v1/chat/completions (streamed, with its "timings").
;;;;
;;;; Written with Claude Code.  Licence: MIT (see LICENSE).

;; The sources are loaded as they are, without compiling them to files first:
;; a compiled copy would be shared by the SDL2 and the ncurses Lem (which do
;; not read the same code) and would outlive an update of Lem.
(let ((directory (uiop:pathname-directory-pathname
                  (or *load-truename* *default-pathname-defaults*))))
  (asdf:load-asd (merge-pathnames "ai-mode.asd" directory))
  (asdf:operate 'asdf:load-source-op "ai-mode"))
