;;;; bonk-claude.lisp
;;;;
;;;; A control panel for Claude Code sessions, in the style of htop or
;;;; lazydocker: on the left the list of sessions (interactive and background),
;;;; on the right the latest output of the session under the cursor, at the
;;;; bottom the key bar.  It refreshes by itself while it is on screen.
;;;;
;;;; Load this file from your init.lisp, from wherever the repository is, and
;;;; bind `bonk-claude' to a key:
;;;;
;;;;   (load "~/path/to/claude-mode/bonk-claude.lisp")
;;;;   (define-key *global-keymap* "C-c a" 'bonk-claude)
;;;;
;;;;   j k g G   move               /   filter         o   change the sort order
;;;;   a         active / all       r   refresh        i   hide or show the detail
;;;;   J K       page the detail    Tab sessions / agent definitions
;;;;   Enter     enter the session (or open the .md)   q   quit
;;;;   n         new background session: a form with folder, prompt, model and
;;;;             permission mode (h and l go through the models)
;;;;   x         stop         d   remove from the list    R   respawn
;;;;   m         copy of the session with another model
;;;;
;;;; The code is in src/, one file per part, loaded in this order (the system
;;;; is claude-mode.asd):
;;;;
;;;;   settings.lisp    what you may want to change, and the colours
;;;;   state.lisp       what the panel remembers
;;;;   text.lisp        text, time and JSON helpers
;;;;   sessions.lisp    `claude agents --json', subagents, agent definitions
;;;;   screen.lisp      `claude logs' read as a terminal would
;;;;   transcript.lisp  the last messages of a conversation (.jsonl)
;;;;   plan.lisp        what the detail of a row will show
;;;;   windows.lisp     the mode, the buffers and the windows
;;;;   terminals.lisp   sessions that live in a Lem terminal; opening one
;;;;   list.lisp        painting the list
;;;;   detail.lisp      painting the detail
;;;;   refresh.lisp     the refresh, the timers and the hooks
;;;;   commands.lisp    open, quit, move, filter, sort, enter
;;;;   form.lisp        the form n and m open in place of the list
;;;;   actions.lisp     new, stop, remove, respawn, model
;;;;   keys.lisp        the keymap
;;;;
;;;; How it works: a timer fires every `*bonk-claude-interval*' ms and checks
;;;; whether the panel is in a window.  If it is, a background thread runs
;;;; `claude agents --json', reads the files it needs and returns a digested
;;;; list of sessions; the editor thread only paints it.  Each request carries
;;;; a number: an answer that arrives late is dropped.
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
;;;; Lem internals it uses (the first things that can break on an update):
;;;; `lem/transient::show-transient' (to stay out of the way of the key popup),
;;;; `lem-vi-mode/core:mode-specific-keymaps' and, to enter a session, four of
;;;; the terminal: `lem-terminal/terminal-mode::call-with-new-terminal-buffer',
;;;; `::resize-terminal', `lem-terminal/terminal::terminal-viscus' and
;;;; `lem-terminal/ffi::terminal-pid'.
;;;; From Claude Code it depends on: the output of `claude agents --json' and
;;;; of `claude logs', and on two undocumented formats under ~/.claude/projects
;;;; (the .jsonl conversations and subagents/*.meta.json), read defensively.
;;;;
;;;; Written with Claude Code.  Licence: MIT (see LICENSE).

;; The sources are loaded as they are, without compiling them to files first:
;; a compiled copy would be shared by the SDL2 and the ncurses Lem (which do
;; not read the same code) and would outlive an update of Lem.
(let ((directory (uiop:pathname-directory-pathname
                  (or *load-truename* *default-pathname-defaults*))))
  (asdf:load-asd (merge-pathnames "claude-mode.asd" directory))
  (asdf:operate 'asdf:load-source-op "claude-mode"))
