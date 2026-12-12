;;;; keys.lisp
;;;;
;;;; The keys of the panel.

(in-package :lem-user)

;; Inside a terminal everything typed goes to the program, except the commands
;; in this list: with this, the key bound to `bonk-ai' comes back to the
;; panel from a session.
(pushnew 'bonk-ai lem-terminal/terminal-mode::*bypass-commands*)

;; A chat (with a local model or with Odysseus).
(let ((keymap *bonk-ai-chat-mode-keymap*))
  (define-key keymap "C-c C-c" 'bonk-ai-chat-send)
  (define-key keymap "C-c C-k" 'bonk-ai-chat-stop)
  (define-key keymap "C-c C-n" 'bonk-ai-chat-clear)
  (define-key keymap "C-c m" 'bonk-ai-chat-model)
  (define-key keymap "C-c C-q" 'bonk-ai-chat-end)
  ;; Only in an Odysseus chat: its last answer to Claude Code.
  (define-key keymap "C-c n" 'bonk-ai-chat-to-claude)
  (define-key keymap "C-c w" 'bonk-ai-chat-copy-answer))

(let ((keymap *bonk-ai-mode-keymap*))
  (define-key keymap "j" 'bonk-ai-next)
  (define-key keymap "k" 'bonk-ai-previous)
  (define-key keymap "Down" 'bonk-ai-next)
  (define-key keymap "Up" 'bonk-ai-previous)
  (define-key keymap "g" 'bonk-ai-first)
  (define-key keymap "G" 'bonk-ai-last)
  (define-key keymap "/" 'bonk-ai-filter)
  (define-key keymap "o" 'bonk-ai-cycle-sort)
  (define-key keymap "a" 'bonk-ai-toggle-all)
  (define-key keymap "r" 'bonk-ai-refresh-now)
  (define-key keymap "i" 'bonk-ai-toggle-detail)
  (define-key keymap "J" 'bonk-ai-detail-down)
  (define-key keymap "K" 'bonk-ai-detail-up)
  (define-key keymap "Tab" 'bonk-ai-toggle-view)
  (define-key keymap "Return" 'bonk-ai-enter)
  (define-key keymap "n" 'bonk-ai-new)
  (define-key keymap "x" 'bonk-ai-stop)
  (define-key keymap "d" 'bonk-ai-remove)
  (define-key keymap "R" 'bonk-ai-respawn)
  (define-key keymap "m" 'bonk-ai-model)
  (define-key keymap "O" 'bonk-ai-ask-odysseus)
  (define-key keymap "q" 'bonk-ai-quit))

;; The form of n and m.
(let ((keymap *bonk-ai-form-mode-keymap*))
  (define-key keymap "j" 'bonk-ai-form-next)
  (define-key keymap "k" 'bonk-ai-form-previous)
  (define-key keymap "Down" 'bonk-ai-form-next)
  (define-key keymap "Up" 'bonk-ai-form-previous)
  (define-key keymap "l" 'bonk-ai-form-choose-next)
  (define-key keymap "h" 'bonk-ai-form-choose-previous)
  (define-key keymap "Right" 'bonk-ai-form-choose-next)
  (define-key keymap "Left" 'bonk-ai-form-choose-previous)
  (define-key keymap "Return" 'bonk-ai-form-edit)
  (define-key keymap "s" 'bonk-ai-form-start)
  (define-key keymap "q" 'bonk-ai-form-cancel)
  (define-key keymap "Escape" 'bonk-ai-form-cancel))
