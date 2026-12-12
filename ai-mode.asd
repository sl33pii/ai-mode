;;;; Needs lem, lem-terminal, lem-vi-mode, alexandria and yason, which the
;;;; running Lem already has.  They are not listed as :depends-on because a
;;;; Lem binary cannot load them again: load bonk-ai.lisp from your
;;;; init.lisp instead of this system.

(defsystem "ai-mode"
  :description "One panel for Claude Code sessions and chats with local models and Odysseus, in Lem."
  :license "MIT"
  :pathname "src"
  :serial t
  :components ((:file "settings")
               (:file "state")
               (:file "text")
               (:file "sessions")
               (:file "screen")
               (:file "transcript")
               (:file "local-models")
               (:file "plan")
               (:file "windows")
               (:file "terminals")
               (:file "local-server")
               (:file "local-chat")
               (:file "odysseus")
               (:file "list")
               (:file "detail")
               (:file "refresh")
               (:file "commands")
               (:file "form")
               (:file "actions")
               (:file "keys")))
