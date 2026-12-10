;;;; keys.lisp
;;;;
;;;; The keys of the panel.

(in-package :lem-user)

;; Inside a terminal everything typed goes to the program, except the commands
;; in this list: with this, the key bound to `bonk-claude' comes back to the
;; panel from a session.
(pushnew 'bonk-claude lem-terminal/terminal-mode::*bypass-commands*)

(let ((keymap *bonk-claude-mode-keymap*))
  (define-key keymap "j" 'bonk-claude-next)
  (define-key keymap "k" 'bonk-claude-previous)
  (define-key keymap "Down" 'bonk-claude-next)
  (define-key keymap "Up" 'bonk-claude-previous)
  (define-key keymap "g" 'bonk-claude-first)
  (define-key keymap "G" 'bonk-claude-last)
  (define-key keymap "/" 'bonk-claude-filter)
  (define-key keymap "o" 'bonk-claude-cycle-sort)
  (define-key keymap "a" 'bonk-claude-toggle-all)
  (define-key keymap "r" 'bonk-claude-refresh-now)
  (define-key keymap "i" 'bonk-claude-toggle-detail)
  (define-key keymap "J" 'bonk-claude-detail-down)
  (define-key keymap "K" 'bonk-claude-detail-up)
  (define-key keymap "Tab" 'bonk-claude-toggle-view)
  (define-key keymap "Return" 'bonk-claude-enter)
  (define-key keymap "n" 'bonk-claude-new)
  (define-key keymap "x" 'bonk-claude-stop)
  (define-key keymap "d" 'bonk-claude-remove)
  (define-key keymap "R" 'bonk-claude-respawn)
  (define-key keymap "m" 'bonk-claude-model)
  (define-key keymap "q" 'bonk-claude-quit))

;; The form of n and m.
(let ((keymap *bonk-claude-form-mode-keymap*))
  (define-key keymap "j" 'bonk-claude-form-next)
  (define-key keymap "k" 'bonk-claude-form-previous)
  (define-key keymap "Down" 'bonk-claude-form-next)
  (define-key keymap "Up" 'bonk-claude-form-previous)
  (define-key keymap "l" 'bonk-claude-form-choose-next)
  (define-key keymap "h" 'bonk-claude-form-choose-previous)
  (define-key keymap "Right" 'bonk-claude-form-choose-next)
  (define-key keymap "Left" 'bonk-claude-form-choose-previous)
  (define-key keymap "Return" 'bonk-claude-form-edit)
  (define-key keymap "s" 'bonk-claude-form-start)
  (define-key keymap "q" 'bonk-claude-form-cancel)
  (define-key keymap "Escape" 'bonk-claude-form-cancel))
