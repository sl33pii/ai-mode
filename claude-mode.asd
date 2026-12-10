;;;; Needs lem, lem-terminal, lem-vi-mode, alexandria and yason, which the
;;;; running Lem already has.  They are not listed as :depends-on because a
;;;; Lem binary cannot load them again: load bonk-claude.lisp from your
;;;; init.lisp instead of this system.

(defsystem "claude-mode"
  :description "A control panel for Claude Code sessions in Lem."
  :license "MIT"
  :pathname "src"
  :serial t
  :components ((:file "settings")
               (:file "state")
               (:file "text")
               (:file "sessions")
               (:file "screen")
               (:file "transcript")
               (:file "plan")
               (:file "windows")
               (:file "terminals")
               (:file "list")
               (:file "detail")
               (:file "refresh")
               (:file "commands")
               (:file "form")
               (:file "actions")
               (:file "keys")))
