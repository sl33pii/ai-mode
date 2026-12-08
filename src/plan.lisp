;;;; plan.lisp
;;;;
;;;; The detail plan of a row (background thread).  A plan is a plist:
;;;;   :header  fixed lines at the top, each a STRING or (STRING . ATTRIBUTE)
;;;;   :body    lines that can be paged with J/K; the end is shown
;;;;   :top     not NIL if the body is read from the top (a file)
;;;; The body is the screen of the session (screen.lisp) or, failing that, its
;;;; last messages (transcript.lisp).

(in-package :lem-user)

;;; --- the state of a session, in words -----------------------------------------
(defun bonk/claude-state (session)
  "Returns three values for SESSION: the word for its state, its attribute and
its rank in the order by state.  It only uses what the CLI says: `waiting' is
the one waiting for an answer.  An unknown value is shown as is."
  (let ((status (getf session :status))
        (state (getf session :state)))
    (cond ((equal status "waiting") (values "WAITING" 'bonk-claude-waiting-attribute 0))
          ;; Stopped: the CLI has said `stopped' at times, and at others it keeps
          ;; the previous `state' and only drops the `pid'.  No process: stopped.
          ((or (equal state "stopped")
               (and (null (getf session :pid))
                    (equal (getf session :kind) "background")))
           (values "stopped" 'bonk-claude-dim-attribute 4))
          ((equal status "busy") (values "working" 'bonk-claude-busy-attribute 1))
          ((equal state "done") (values "done" 'bonk-claude-dim-attribute 3))
          ((equal status "idle") (values "idle" 'bonk-claude-idle-attribute 2))
          (t (values (or status state "?") 'bonk-claude-dim-attribute 5)))))

(defun bonk/claude-kind (session)
  (let ((kind (getf session :kind)))
    (cond ((equal kind "interactive") "int")
          ((equal kind "background") "bg")
          (t (or kind "?")))))

(defun bonk/claude-wrap-header (width lines)
  "LINES (STRING, (STRING . ATTRIBUTE) or NIL) without the NILs and with the
lines that do not fit in WIDTH split in several, each piece with its attribute."
  (loop :for line :in lines
        :when line
          :append (let ((text (if (consp line) (car line) line)))
                    (mapcar (lambda (piece)
                              (if (consp line) (cons piece (cdr line)) piece))
                            (bonk/claude-wrap text width)))))

(defun bonk/claude-session-plan (session width)
  "The detail plan of SESSION for a window WIDTH columns wide."
  (multiple-value-bind (word attribute) (bonk/claude-state session)
    (let* ((background (equal (getf session :kind) "background"))
           (alive (getf session :pid))
           (transcript (ignore-errors
                        (bonk/claude-transcript (getf session :session-id) width)))
           (logs (and background alive (getf session :id)
                      (ignore-errors (bonk/claude-logs-body (getf session :id) width))))
           (body (or logs
                     (getf transcript :body)
                     (bonk/claude-wrap-header
                      width
                      (list (cons (if (getf session :session-id)
                                      "cannot find the conversation of this session"
                                      "the CLI does not give the conversation id")
                                  'bonk-claude-dim-attribute))))))
      (list
       :header
       (bonk/claude-wrap-header
        width
               (list
                (cons (bonk/claude-fit (getf session :name) (min width (length (getf session :name))))
                      'bonk-claude-title-attribute)
                (cons (format nil "~A~@[: ~A~]" word (getf session :waiting-for)) attribute)
                (format nil "~A~@[ · pid ~D~]~@[ · id ~A~]~@[ · open ~A~]"
                        (cond ((equal (getf session :kind) "interactive") "interactive")
                              (background "background")
                              (t (or (getf session :kind) "?")))
                        (getf session :pid)
                        (getf session :id)
                        (and (getf session :started)
                             (bonk/claude-age (- (bonk/claude-unix-now) (getf session :started)))))
                (bonk/claude-short-path (getf session :cwd) width)
                (and (or (getf transcript :model) (getf transcript :input-tokens))
                     (format nil "~@[~A~]~@[ · last request: ~D k input tokens~]"
                             (getf transcript :model)
                             (and (getf transcript :input-tokens)
                                  (round (getf transcript :input-tokens) 1000))))
                (and (getf transcript :title)
                     (bonk/claude-fit (format nil "title: ~A" (getf transcript :title))
                                      (min width (+ 7 (length (getf transcript :title))))))
                (cons (format nil "── ~A "
                              (if logs "screen (claude logs)" "conversation"))
                      'bonk-claude-dim-attribute)))
       :body body))))

(defun bonk/claude-definition-plan (definition width)
  "The detail plan of an agent definition: the beginning of the file."
  (let* ((file (getf definition :key))
         (lines (handler-case
                    (with-open-file (in file :external-format '(:utf-8 :replacement #\?))
                      (loop :repeat 300
                            :for line := (read-line in nil)
                            :while line
                            :append (or (bonk/claude-wrap (bonk/claude-clean line) width)
                                        (list ""))))
                  (error (condition)
                    (list (cons (bonk/claude-clean (princ-to-string condition))
                                'bonk-claude-error-attribute))))))
    (list :header (list (cons (getf definition :name) 'bonk-claude-title-attribute)
                        (bonk/claude-short-path file width)
                        (cons "── file " 'bonk-claude-dim-attribute))
          :body lines
          :top t)))                     ; a file is read from the top

(defun bonk/claude-safe-plan (row width)
  "The plan of ROW (session or definition); an error becomes a line of the plan."
  (handler-case
      (if (getf row :scope)
          (bonk/claude-definition-plan row width)
          (bonk/claude-session-plan row width))
    (error (condition)
      (list :header (list (cons (or (getf row :name) "") 'bonk-claude-title-attribute))
            :body (list (cons (format nil "no detail: ~A"
                                      (bonk/claude-clean (princ-to-string condition)))
                              'bonk-claude-error-attribute))))))
