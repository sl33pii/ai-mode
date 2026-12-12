;;;; plan.lisp
;;;;
;;;; The detail plan of a row (background thread).  A plan is a plist:
;;;;   :header  fixed lines at the top, each a STRING or (STRING . ATTRIBUTE)
;;;;   :body    lines that can be paged with J/K; the end is shown
;;;;   :top     not NIL if the body is read from the top (a file)
;;;; The body is the screen of the session (screen.lisp) or, failing that, its
;;;; last messages (transcript.lisp).  A conversation saved on Odysseus asks
;;;; the instance for its messages (odysseus.lisp).

(in-package :lem-user)

;;; --- the state of a session, in words -----------------------------------------
(defun bonk/ai-state (session)
  "Returns three values for SESSION: the word for its state, its attribute and
its rank in the order by state.  It only uses what the CLI says: `waiting' is
the one waiting for an answer.  An unknown value is shown as is."
  (let ((status (getf session :status))
        (state (getf session :state)))
    (cond ((or (getf session :local) (getf session :remote))
           (ecase (getf session :chat-status)
             (:starting (values (if (getf session :odysseus) "connect" "loading")
                                'bonk-ai-busy-attribute 1))
             (:working (values "working" 'bonk-ai-busy-attribute 1))
             (:idle (cond ((getf session :failed) (values "failed" 'bonk-ai-error-attribute 2))
                          ((getf session :problem) (values "idle" 'bonk-ai-error-attribute 2))
                          (t (values "idle" 'bonk-ai-idle-attribute 2))))
             (:stopped (values "stopped" 'bonk-ai-dim-attribute 4))))
          ((equal status "waiting") (values "WAITING" 'bonk-ai-waiting-attribute 0))
          ;; Stopped: the CLI has said `stopped' at times, and at others it keeps
          ;; the previous `state' and only drops the `pid'.  No process: stopped.
          ((or (equal state "stopped")
               (and (null (getf session :pid))
                    (equal (getf session :kind) "background")))
           (values "stopped" 'bonk-ai-dim-attribute 4))
          ((equal status "busy") (values "working" 'bonk-ai-busy-attribute 1))
          ((equal state "done") (values "done" 'bonk-ai-dim-attribute 3))
          ((equal status "idle") (values "idle" 'bonk-ai-idle-attribute 2))
          (t (values (or status state "?") 'bonk-ai-dim-attribute 5)))))

(defun bonk/ai-kind (session)
  (let ((kind (getf session :kind)))
    (cond ((equal kind "interactive") "int")
          ((equal kind "background") "bg")
          ((equal kind "local") "loc")
          ((equal kind "odysseus") "ody")
          (t (or kind "?")))))

(defun bonk/ai-wrap-header (width lines)
  "LINES (STRING, (STRING . ATTRIBUTE) or NIL) without the NILs and with the
lines that do not fit in WIDTH split in several, each piece with its attribute."
  (loop :for line :in lines
        :when line
          :append (let ((text (if (consp line) (car line) line)))
                    (mapcar (lambda (piece)
                              (if (consp line) (cons piece (cdr line)) piece))
                            (bonk/ai-wrap text width)))))

(defun bonk/ai-session-plan (session width)
  "The detail plan of SESSION for a window WIDTH columns wide."
  (multiple-value-bind (word attribute) (bonk/ai-state session)
    (let* ((background (equal (getf session :kind) "background"))
           (alive (getf session :pid))
           (transcript (ignore-errors
                        (bonk/ai-transcript (getf session :session-id) width)))
           (logs (and background alive (getf session :id)
                      (ignore-errors (bonk/ai-logs-body (getf session :id) width))))
           (body (or logs
                     (getf transcript :body)
                     (bonk/ai-wrap-header
                      width
                      (list (cons (if (getf session :session-id)
                                      "cannot find the conversation of this session"
                                      "the CLI does not give the conversation id")
                                  'bonk-ai-dim-attribute))))))
      (list
       :header
       (bonk/ai-wrap-header
        width
               (list
                (cons (bonk/ai-fit (getf session :name) (min width (length (getf session :name))))
                      'bonk-ai-title-attribute)
                (cons (format nil "~A~@[: ~A~]" word (getf session :waiting-for)) attribute)
                (format nil "~A~@[ · pid ~D~]~@[ · id ~A~]~@[ · open ~A~]"
                        (cond ((equal (getf session :kind) "interactive") "interactive")
                              (background "background")
                              (t (or (getf session :kind) "?")))
                        (getf session :pid)
                        (getf session :id)
                        (and (getf session :started)
                             (bonk/ai-age (- (bonk/ai-unix-now) (getf session :started)))))
                (bonk/ai-short-path (getf session :cwd) width)
                (and (or (getf transcript :model) (getf transcript :input-tokens))
                     (format nil "~@[~A~]~@[ · last request: ~D k input tokens~]"
                             (getf transcript :model)
                             (and (getf transcript :input-tokens)
                                  (round (getf transcript :input-tokens) 1000))))
                (and (getf transcript :title)
                     (bonk/ai-fit (format nil "title: ~A" (getf transcript :title))
                                      (min width (+ 7 (length (getf transcript :title))))))
                (cons (format nil "── ~A "
                              (if logs "screen (claude logs)" "conversation"))
                      'bonk-ai-dim-attribute)))
       :body body))))

(defun bonk/ai-definition-plan (definition width)
  "The detail plan of an agent definition: the beginning of the file."
  (let* ((file (getf definition :key))
         (lines (handler-case
                    (with-open-file (in file :external-format '(:utf-8 :replacement #\?))
                      (loop :repeat 300
                            :for line := (read-line in nil)
                            :while line
                            :append (or (bonk/ai-wrap (bonk/ai-clean line) width)
                                        (list ""))))
                  (error (condition)
                    (list (cons (bonk/ai-clean (princ-to-string condition))
                                'bonk-ai-error-attribute))))))
    (list :header (list (cons (getf definition :name) 'bonk-ai-title-attribute)
                        (bonk/ai-short-path file width)
                        (cons "── file " 'bonk-ai-dim-attribute))
          :body lines
          :top t)))                     ; a file is read from the top

(defun bonk/ai-alive-p (row)
  "Is ROW a session that is running: a Claude Code one with a process, or a
local one that has not ended?"
  (if (getf row :local)
      (not (eq (getf row :chat-status) :stopped))
      (getf row :pid)))

;;; --- local sessions and models ---------------------------------------------------
;;; Their rows are made in the editor thread (local-chat.lisp, list.lisp) with a
;;; copy of everything the detail needs, so these only read the row.
(defun bonk/ai-conversation-lines (history partial name width)
  "The lines of a local conversation: HISTORY ((ROLE . TEXT) ...) and, if not
NIL, the answer still coming in (PARTIAL).  NAME heads the model's lines."
  (let ((body '()))
    (flet ((add (who text)
             (let* ((text (if (< 4000 (length text))
                              (concatenate 'string "[…] " (subseq text (- (length text) 4000)))
                              text))
                    (lines (bonk/ai-wrap (format nil "~A: ~A" (if (eq who :user) "you" name) text)
                                         width)))
               (push "" body)
               (dolist (line lines)
                 (push (if (eq who :user) (cons line 'bonk-ai-user-attribute) line) body)))))
      ;; The last 40 messages are enough.
      (dolist (message (last history 40))
        (add (if (equal (car message) "user") :user :assistant) (cdr message)))
      (when partial
        (add :assistant (if (string= partial "") "…" (concatenate 'string partial " …")))))
    (nreverse body)))

(defun bonk/ai-local-plan (row width)
  "The detail plan of a local session."
  (multiple-value-bind (word attribute) (bonk/ai-state row)
    (let ((timings (getf row :timings)))
      (list
       :header
       (bonk/ai-wrap-header
        width
        (list (cons (getf row :name) 'bonk-ai-title-attribute)
              (cons (format nil "~A~@[: ~A~]" word (getf row :problem))
                    (if (getf row :problem) 'bonk-ai-error-attribute attribute))
              (format nil "~:[local~;odysseus~] · ~A · open ~A · buffer ~A"
                      (getf row :odysseus)
                      (getf row :model-name)
                      (bonk/ai-age (- (bonk/ai-unix-now) (getf row :started)))
                      (getf row :buffer-name))
              (format nil "~:[server: ~;~]~A" (getf row :odysseus) (getf row :server))
              (and timings
                   (format nil "last answer: ~A" (bonk/ai-timings-line timings)))
              (cons "── conversation " 'bonk-ai-dim-attribute)))
       :body (or (bonk/ai-conversation-lines (getf row :history) (getf row :partial)
                                             (getf row :model-name) width)
                 (list (cons (cond ((eq (getf row :chat-status) :stopped)
                                    "nothing said; Enter opens it, R wakes it up")
                                   ((and (getf row :failed) (getf row :odysseus))
                                    "nothing said: R tries to reach Odysseus again")
                                   ((getf row :failed)
                                    "nothing said: R tries to start its server again")
                                   (t "nothing said yet: Enter opens the chat"))
                             'bonk-ai-dim-attribute)))))))

(defun bonk/ai-model-plan (row width)
  "The detail plan of a local model."
  (let ((command (ignore-errors (bonk/ai-server-command row))))
    (list
     :header
     (bonk/ai-wrap-header
      width
      (list (cons (getf row :name) 'bonk-ai-title-attribute)
            (cons (or (getf row :served) "not running") (if (getf row :served)
                                                            'bonk-ai-busy-attribute
                                                            'bonk-ai-dim-attribute))
            (format nil "served as ~A · ~A" (getf row :id) (bonk/ai-size-text (getf row :size)))
            (bonk/ai-short-path (getf row :file) 1000)
            (cons "── served with " 'bonk-ai-dim-attribute)))
     :body (append (bonk/ai-wrap (format nil "~{~A~^ ~}"
                                         (mapcar (lambda (part) (bonk/ai-short-path part 10000))
                                                 command))
                                 width)
                   (list ""
                         (cons "Enter launches a session with it: the chat opens, and"
                               'bonk-ai-dim-attribute)
                         (cons "its server starts if it is not up." 'bonk-ai-dim-attribute)))
     :top t)))

;;; --- Odysseus: its models and its saved conversations -------------------------------
(defun bonk/ai-odysseus-model-plan (row width)
  "The detail plan of a model of Odysseus."
  (list
   :header
   (bonk/ai-wrap-header
    width
    (list (cons (getf row :name) 'bonk-ai-title-attribute)
          (format nil "~A · endpoint ~A" (getf row :id) (getf row :endpoint))
          (format nil "on the Odysseus host ~A" (getf row :host))
          (cons "── " 'bonk-ai-dim-attribute)))
   :body (list (cons "Enter starts a chat with it. The questions go to that host," 'bonk-ai-dim-attribute)
               (cons "which keeps the conversation (a lists it here)." 'bonk-ai-dim-attribute))
   :top t))

(defun bonk/ai-odysseus-remote-plan (row width)
  "The detail plan of a conversation saved on the Odysseus instance: its last
messages, asked to the instance (at most every 30 s)."
  (let* ((conversation (getf row :conversation))
         (messages (handler-case (bonk/ai-odysseus-history (getf conversation :id))
                     (error (condition) (bonk/ai-clean (princ-to-string condition))))))
    (list
     :header
     (bonk/ai-wrap-header
      width
      (list (cons (getf row :name) 'bonk-ai-title-attribute)
            (cons "saved on the Odysseus host: Enter continues it here" 'bonk-ai-dim-attribute)
            (format nil "odysseus · ~A~@[ · ~D messages~]~@[ · last ~A ago~]"
                    (getf row :model-name) (getf conversation :messages)
                    (and (getf row :started) (bonk/ai-age (- (bonk/ai-unix-now) (getf row :started)))))
            (format nil "Odysseus at ~A · conversation ~A" (getf row :host) (getf conversation :id))
            (cons "── conversation " 'bonk-ai-dim-attribute)))
     :body (if (stringp messages)
               (list (cons messages 'bonk-ai-error-attribute))
               (or (bonk/ai-conversation-lines messages nil (getf row :model-name) width)
                   (list (cons "no messages" 'bonk-ai-dim-attribute)))))))

(defun bonk/ai-safe-plan (row width)
  "The plan of ROW (session, definition or model); an error becomes a line of the plan."
  (handler-case
      (cond ((getf row :scope) (bonk/ai-definition-plan row width))
            ((getf row :ody-model) (bonk/ai-odysseus-model-plan row width))
            ((getf row :remote) (bonk/ai-odysseus-remote-plan row width))
            ((getf row :local) (bonk/ai-local-plan row width))
            ((getf row :file) (bonk/ai-model-plan row width))
            (t (bonk/ai-session-plan row width)))
    (error (condition)
      (list :header (list (cons (or (getf row :name) "") 'bonk-ai-title-attribute))
            :body (list (cons (format nil "no detail: ~A"
                                      (bonk/ai-clean (princ-to-string condition)))
                              'bonk-ai-error-attribute))))))
