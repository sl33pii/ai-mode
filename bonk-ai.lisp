;;;; bonk-ai.lisp
;;;;
;;;; ai-mode: one panel for the AI sessions, in the style of htop or lazydocker.
;;;; On the left the list of sessions: Claude Code ones (interactive and
;;;; background), chats with local models and, if it has an address, chats
;;;; with an Odysseus instance on another machine; on the right the latest output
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
;;;;   Tab       sessions -> agent definitions -> models (local, then Odysseus)
;;;;   Enter     enter the session (a Claude terminal or a chat), open the
;;;;             .md, or launch a chat with the model; on a conversation
;;;;             saved on Odysseus (shown with a), go on with it
;;;;   n         new session: a form with folder, prompt, model and permission
;;;;             mode; the models are the Claude ones, the local ones and
;;;;             those of Odysseus
;;;;   x         stop (end)   d   remove (close)          R   respawn (wake up)
;;;;   m         another model: a copy for Claude, the same chat for the others
;;;;   O         ask Odysseus about the Claude Code session under the cursor
;;;;
;;;; In a chat: C-c C-c send, C-c C-k stop the answer, C-c C-n new
;;;; conversation, C-c m model, C-c C-q end the session; in an Odysseus chat
;;;; also C-c n (a Claude Code session from the last answer, through the form
;;;; of n) and C-c w (copy the last answer).  Anywhere: `bonk-ai-chat' opens
;;;; the local chat used last (or launches one), `bonk-ai-ask' asks a local
;;;; model (or Odysseus) about the selection, and `bonk-ai-odysseus-setup'
;;;; sets the address and token of Odysseus once.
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
;;;;   terminals.lisp     sessions that live in a Lem terminal; opening one;
;;;;                      keeping its screen in view
;;;;   local-server.lisp  the local server: started on demand, stopped when no
;;;;                      active session uses its model
;;;;   local-chat.lisp    the chat buffers, and their backends: what a local
;;;;                      model needs (the methods of :local)
;;;;   odysseus.lisp      everything that depends on the API of Odysseus: its
;;;;                      address and token, the check, its models and
;;;;                      conversations, and the methods of :odysseus
;;;;   list.lisp          painting the list
;;;;   detail.lisp        painting the detail
;;;;   refresh.lisp       the refresh, the timers and the hooks
;;;;   commands.lisp      open, quit, move, filter, sort, enter
;;;;   form.lisp          the form n and m open in place of the list
;;;;   actions.lisp       new, stop, remove, respawn, model; O and the way
;;;;                      back from an Odysseus chat to Claude Code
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
;;;; `lem-terminal/ffi::terminal-pid'.  To keep the screen of a session in
;;;; view, an :after method on `lem-terminal/terminal:render' (for the class
;;;; `lem-terminal/terminal::terminal', reading `::terminal-buffer') and
;;;; `lem-terminal/terminal:buffer-windows'.
;;;; From Claude Code it depends on: the output of `claude agents --json' and
;;;; of `claude logs', and on two undocumented formats under ~/.claude/projects
;;;; (the .jsonl conversations and subagents/*.meta.json), read defensively.
;;;; For local models: curl, and a server with llama-server's /health,
;;;; /v1/models and /v1/chat/completions (streamed, with its "timings").
;;;;
;;;; Odysseus: off until it has an address (LEM_AI_ODYSSEUS_URL, or what
;;;; `bonk-ai-odysseus-setup' saved under ~/.local/share/lem/ai-mode/).  Each
;;;; refresh starts, in a thread of its own, a check of /api/health; every 30 s
;;;; (or with r) also its models, which says whether the token is good.  A host
;;;; that does not answer is a dim line, never a wait.  The conversations live
;;;; on the instance: a chat sends only the new message.  The token goes to
;;;; curl from a header file only this user can read, never on a command line.
;;;; Its API is undocumented for clients: it was read from its code and checked
;;;; against a real instance (version 1.0.3); all of it is in odysseus.lisp.  Nothing here starts or stops anything there.
;;;;
;;;; Written with Claude Code.  Licence: MIT (see LICENSE).

;; The sources are loaded as they are, without compiling them to files first:
;; a compiled copy would be shared by the SDL2 and the ncurses Lem (which do
;; not read the same code) and would outlive an update of Lem.
(let ((directory (uiop:pathname-directory-pathname
                  (or *load-truename* *default-pathname-defaults*))))
  (asdf:load-asd (merge-pathnames "ai-mode.asd" directory))
  (asdf:operate 'asdf:load-source-op "ai-mode"))
