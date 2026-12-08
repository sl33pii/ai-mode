(in-package :lem-user)
;; The scene of the screenshots.  Needs the sessions of sessions.sh; capture.sh
;; points $CLAUDE_PROG at the wrapper that only lists those.  The scene creates
;; one more session (n) and attaches to one (Enter); it never answers a
;; session's question and never stops or removes one.
(setf *bonk-claude-program* (uiop:getenv "CLAUDE_PROG"))

(defun row (name)
  "Put the cursor on the row of the session called NAME."
  (k "g") (sleep 0.3)
  (let ((index (position name (bonk/claude-selectable)
                         :key (lambda (entry) (getf (cdr entry) :name))
                         :test #'equal)))
    (if index
        (dotimes (i index) (k "j"))
        (shot-log "no row ~A" name)))
  ;; The detail follows the cursor from an idle timer, which here would wait for
  ;; the next key: ask for it directly.
  (sleep 0.5)
  (ev (lambda () (bonk/claude-request-detail) (redraw-display)))
  (sleep 3)
  (ev (lambda () (redraw-display)))
  (sleep 0.5))

(sleep 2)
(k "C-c a")
;; Wait for the first list (a software-rendered frame this size is slow).
(loop :repeat 40 :until (bonk/claude-selectable) :do (sleep 0.5))
(sleep 4)
;; n proposes the project of the buffer the panel was opened from; the demo
;; folder is not a repository, so say it here.
(setf *bonk-claude-origin-project* (uiop:getenv "CLAUDE_DEMO_PROJECT"))

(row "lemtest-tests") (shot "overview")
(row "lemtest-docs") (shot "waiting")

(k "a") (sleep 4)
(row "lemtest-rename") (shot "all")
(k "a") (sleep 4)

(k "Tab") (sleep 3) (shot "agents")
(k "Tab") (sleep 3)

(row "lemtest-explain")
(k "x") (sleep 1) (shot "stop-confirm")
(k "n") (sleep 1)

(k "n") (sleep 1)
(k "Return") (sleep 1)
(type-text "list the files here") (sleep 0.5) (shot "new-prompt")
(k "Return") (sleep 9) (shot "new-done")

(row "lemtest-docs")
(k "Return") (sleep 7) (shot "attach")
;; Back to the panel.  Called directly: which key reaches Lem from inside a
;; terminal depends on your config.
(ev (lambda () (bonk-claude) (redraw-display))) (sleep 5) (shot "back")
