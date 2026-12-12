;;;; local-chat.lisp
;;;;
;;;; Chat sessions: each one is a chat buffer.  The conversation reads top to
;;;; bottom; you type under the last "You" heading, C-c C-c sends, and the
;;;; answer streams in under it, through curl.
;;;;
;;;; Who answers is the BACKEND of the session: :local, a model of this machine
;;;; behind the local server (local-server.lisp) and its OpenAI-compatible
;;;; /v1/chat/completions; or :odysseus, an Odysseus instance (odysseus.lisp).
;;;; A backend says where it is, how a question becomes a curl command, how a
;;;; line of the stream is read, what a failure means, what has to be ready
;;;; before asking, and whether it has a server of this machine to manage.  The
;;;; methods of :local are here; those of :odysseus, in odysseus.lisp.
;;;;
;;;; A session is active from the moment it is launched until it is ended
;;;; (x in the list, C-c C-q here) or its buffer is closed; waiting for you
;;;; (idle) is still active.  While a model has an active session its server
;;;; stays up; when the last one goes, the server is stopped.  Sending from an
;;;; ended session wakes it up (and its server).

(in-package :lem-user)

(defstruct (bonk-ai-local-session (:conc-name bonk/ai-chat-))
  id
  (backend :local) ; who answers: :local or :odysseus
  name             ; what the list shows: "chat 3", then the first question
  model            ; the model it talks to (a plist of local-models.lisp, or of
                   ; odysseus.lisp)
  buffer
  (history '())    ; the conversation: (ROLE . TEXT), oldest first
  input            ; a point at the start of the next question
  request          ; the curl process of the answer coming in, or NIL
  stopped          ; T when that answer was stopped with C-c C-k
  (status :idle)   ; :starting (waiting for the server), :working, :idle, :stopped
  started          ; Unix time it was launched
  partial          ; the answer coming in, so far (for the detail), or NIL
  timings          ; of the last answer: (TOKENS-IN TOKENS-OUT TOKENS-PER-SECOND)
  problem          ; the last thing that went wrong, a string, or NIL
  failed           ; T if its server could not be had (R tries again)
  named            ; T if NAME was given, not to be taken from the first question
  remote           ; Odysseus: the id of the conversation on the instance, or NIL
  remote-model     ; Odysseus: the model that conversation has there
  run)             ; Odysseus: the id of the answer coming in (to stop it)

(defvar *bonk-ai-chats* '()
  "Every chat session whose buffer is open (local and Odysseus), newest first.")

(defvar *bonk-ai-chat-count* 0)

(defvar *bonk-ai-chat-mode-keymap* (make-keymap :description "ai chat"))

(define-major-mode bonk-ai-chat-mode ()
    (:name "AI chat"
     :keymap *bonk-ai-chat-mode-keymap*)
  (setf (variable-value 'line-wrap :buffer (current-buffer)) t))

(defmethod lem-vi-mode/core:mode-specific-keymaps ((mode bonk-ai-chat-mode))
  (list *bonk-ai-chat-mode-keymap*))

(defun bonk/ai-chat-live-p (chat)
  (bonk/ai-live-buffer (bonk/ai-chat-buffer chat)))

(defun bonk/ai-active-chats (&optional id (backend :local))
  "The active sessions (open and not ended) of BACKEND (:local by default: the
ones that keep the local server up); with ID, only those of that model."
  (remove-if-not (lambda (chat)
                   (and (bonk/ai-chat-live-p chat)
                        (eq backend (bonk/ai-chat-backend chat))
                        (not (eq (bonk/ai-chat-status chat) :stopped))
                        (or (null id) (string= id (getf (bonk/ai-chat-model chat) :id)))))
                 *bonk-ai-chats*))

(defun bonk/ai-buffer-chat (&optional (buffer (current-buffer)))
  "The session of BUFFER, or NIL."
  (and buffer (buffer-value buffer 'bonk-ai-chat)))

(defun bonk/ai-model-name (chat)
  (getf (bonk/ai-chat-model chat) :name))

;;; --- backends --------------------------------------------------------------
(defgeneric bonk/ai-backend-describe (backend)
  (:documentation "Where BACKEND answers from, in a few words for the chat and the detail."))

(defgeneric bonk/ai-backend-server-p (backend)
  (:documentation "Does BACKEND have a server of this machine to start and stop?"))

(defgeneric bonk/ai-backend-connect (backend chat then)
  (:documentation "Gets BACKEND ready for CHAT and then calls THEN, in the
editor thread, with T, or with NIL and the reason as a sentence."))

(defgeneric bonk/ai-backend-request (backend chat text)
  (:documentation "The curl command that asks TEXT in CHAT: the arguments after
the program, and what goes to its standard input.  Two values."))

(defgeneric bonk/ai-backend-parser (backend)
  (:documentation "A function that reads one line of the answer (or :eof at
the end) and returns a list of events: (:delta . TEXT), (:timings . (IN OUT
TOKENS-PER-SECOND ESTIMATED)), (:error . LINE), (:other . LINE), (:run . ID)."))

(defgeneric bonk/ai-backend-explain (backend text status)
  (:documentation "One line on a failed answer: TEXT is what curl, the server
and the parser said; STATUS is the exit code of curl."))

(defgeneric bonk/ai-backend-cancel (backend chat)
  (:documentation "What else stopping an answer of CHAT needs, besides ending its curl.")
  (:method (backend chat) (declare (ignore backend chat)) nil))

(defgeneric bonk/ai-backend-models (backend)
  (:documentation "The models a session of BACKEND can move to."))

(defmethod bonk/ai-backend-describe ((backend (eql :local)))
  (format nil "on this machine (~A)" (bonk/ai-local-url)))

(defmethod bonk/ai-backend-server-p ((backend (eql :local))) t)

(defmethod bonk/ai-backend-models ((backend (eql :local)))
  (bonk/ai-local-models t))

;;; --- the buffer ----------------------------------------------------------------
(defun bonk/ai-chat-insert (point text &optional attribute)
  "Inserts TEXT at POINT, past read-only text, in ATTRIBUTE if given."
  (let ((*inhibit-read-only* t))
    (if attribute
        (insert-string point text :attribute attribute)
        (insert-string point text))))

(defun bonk/ai-chat-heading (point who attribute)
  (bonk/ai-chat-insert point (format nil "▌ ~A~%" who) attribute))

(defun bonk/ai-chat-seal (chat point)
  "Makes the buffer read-only up to POINT, and starts the next question there."
  (let ((buffer (bonk/ai-chat-buffer chat)))
    (let ((*inhibit-read-only* t))
      (put-text-property (buffer-start-point buffer) point :read-only t))
    (when (bonk/ai-chat-input chat)
      (delete-point (bonk/ai-chat-input chat)))
    (setf (bonk/ai-chat-input chat) (copy-point point :right-inserting))))

(defun bonk/ai-chat-reset (chat)
  "Empties the buffer and the conversation of CHAT, and puts up the first \"You\"."
  (let ((buffer (bonk/ai-chat-buffer chat)))
    (setf (bonk/ai-chat-history chat) '()
          (bonk/ai-chat-timings chat) nil
          (bonk/ai-chat-problem chat) nil
          ;; Odysseus keeps the conversation: a new one is started there.
          (bonk/ai-chat-remote chat) nil
          (bonk/ai-chat-remote-model chat) nil)
    (setf (buffer-read-only-p buffer) nil)
    (let ((*inhibit-read-only* t))
      (erase-buffer buffer))
    (with-point ((point (buffer-end-point buffer) :left-inserting))
      (bonk/ai-chat-insert
       point
       (format nil "Chat with ~A, ~A~%C-c C-c send   C-c C-k stop the answer   C-c C-n new conversation   C-c m model   C-c C-q end the session~%~@[~A~%~]~%"
               (bonk/ai-model-name chat) (bonk/ai-backend-describe (bonk/ai-chat-backend chat))
               (and (eq (bonk/ai-chat-backend chat) :odysseus)
                    "C-c n a Claude Code session from the last answer   C-c w copy the last answer"))
       'bonk-ai-dim-attribute)
      (bonk/ai-chat-heading point "You" 'bonk-ai-title-attribute)
      (bonk/ai-chat-seal chat point))
    (move-point (buffer-point buffer) (buffer-end-point buffer))))

(defun bonk/ai-chat-input-text (chat)
  (string-trim '(#\space #\tab #\newline #\return)
               (points-to-string (bonk/ai-chat-input chat)
                                 (buffer-end-point (bonk/ai-chat-buffer chat)))))

(defun bonk/ai-chat-title (text)
  "The name of a session whose first question is TEXT: its first line, cut."
  (let ((line (bonk/ai-clean text)))
    (bonk/ai-fit line (min 48 (length line)))))

(defun bonk/ai-chat-killed (buffer)
  "Hook of `kill-buffer-hook' of a chat: the session ends with its buffer."
  (alexandria:when-let ((chat (bonk/ai-buffer-chat buffer)))
    (bonk/ai-chat-cancel chat)
    (setf (bonk/ai-chat-status chat) :stopped
          *bonk-ai-chats* (remove chat *bonk-ai-chats*))
    (when (bonk/ai-backend-server-p (bonk/ai-chat-backend chat))
      (bonk/ai-release-server))
    (bonk/ai-local-changed)))

(defun bonk/ai-model-backend (model)
  "The backend that serves MODEL."
  (if (getf model :odysseus) :odysseus :local))

(defun bonk/ai-new-chat (model)
  "A new session with MODEL: its buffer, not shown yet, and not connected yet."
  (let* ((id (incf *bonk-ai-chat-count*))
         (buffer (make-buffer (format nil "*ai: chat ~D*" id)))
         (chat (make-bonk-ai-local-session :id id :name (format nil "chat ~D" id) :model model
                                           :backend (bonk/ai-model-backend model)
                                           :buffer buffer :started (bonk/ai-unix-now))))
    (change-buffer-mode buffer 'bonk-ai-chat-mode)
    (setf (buffer-value buffer 'bonk-ai-chat) chat)
    (add-hook (variable-value 'kill-buffer-hook :buffer buffer) 'bonk/ai-chat-killed)
    (push chat *bonk-ai-chats*)
    (bonk/ai-chat-reset chat)
    chat))

;;; --- the server of a session -----------------------------------------------------
(defmethod bonk/ai-backend-connect ((backend (eql :local)) chat then)
  (bonk/ai-with-server (bonk/ai-chat-model chat) then))

(defun bonk/ai-chat-connect (chat &optional then)
  "Makes sure the backend of CHAT is ready (for a local model, that its server
is up, starting it if needed), and then calls THEN, if given.  If it cannot be,
says why."
  (setf (bonk/ai-chat-status chat) :starting
        (bonk/ai-chat-problem chat) nil
        (bonk/ai-chat-failed chat) nil)
  (bonk/ai-local-changed)
  (bonk/ai-backend-connect
   (bonk/ai-chat-backend chat)
   chat
   (lambda (ok reason)
     ;; Ended or closed meanwhile: nothing to do.
     (when (and (bonk/ai-chat-live-p chat) (eq (bonk/ai-chat-status chat) :starting))
       (setf (bonk/ai-chat-status chat) :idle)
       (cond ((not ok)
              (setf (bonk/ai-chat-problem chat) reason
                    (bonk/ai-chat-failed chat) t)
              (message "AI: ~A: ~A" (bonk/ai-chat-name chat) reason))
             (then (funcall then))
             (t (message "AI: ~A is ready" (bonk/ai-model-name chat)))))
     (bonk/ai-local-changed))))

(defun bonk/ai-chat-cancel (chat)
  "Stops the answer of CHAT that is coming in, if any."
  (alexandria:when-let ((process (bonk/ai-chat-request chat)))
    (setf (bonk/ai-chat-stopped chat) t)
    (ignore-errors (bonk/ai-backend-cancel (bonk/ai-chat-backend chat) chat))
    (ignore-errors (uiop:terminate-process process))))

(defun bonk/ai-chat-end (chat)
  "Ends the session CHAT: the answer coming in stops, the conversation stays
in its buffer, and its server (if it has one) stops if no other session uses it."
  (bonk/ai-chat-cancel chat)
  (setf (bonk/ai-chat-status chat) :stopped)
  (when (bonk/ai-backend-server-p (bonk/ai-chat-backend chat))
    (bonk/ai-release-server))
  (bonk/ai-local-changed))

;;; --- asking --------------------------------------------------------------------
(defun bonk/ai-chat-body (chat)
  "The JSON of the request: the whole conversation, streamed."
  (flet ((object (&rest pairs)
           (let ((table (make-hash-table :test 'equal)))
             (loop :for (key value) :on pairs :by #'cddr
                   :do (setf (gethash key table) value))
             table)))
    (let ((body (object "model" (getf (bonk/ai-chat-model chat) :id)
                        "stream" t
                        "max_tokens" *bonk-ai-chat-max-tokens*
                        "messages" (coerce
                                    (mapcar (lambda (message)
                                              (object "role" (car message) "content" (cdr message)))
                                            (append (when *bonk-ai-chat-system-prompt*
                                                      (list (cons "system" *bonk-ai-chat-system-prompt*)))
                                                    (bonk/ai-chat-history chat)))
                                    'vector))))
      (when *bonk-ai-chat-temperature*
        (setf (gethash "temperature" body) *bonk-ai-chat-temperature*))
      (with-output-to-string (stream)
        (yason:encode body stream)))))

(defun bonk/ai-chat-delta (json)
  "The text of one streamed chunk, or NIL."
  (let* ((choices (bonk/ai-json-get json "choices"))
         (choice (if (listp choices) (first choices) (and (plusp (length choices)) (elt choices 0)))))
    (bonk/ai-string (bonk/ai-json-get choice "delta" "content"))))

(defmethod bonk/ai-backend-request ((backend (eql :local)) chat text)
  (declare (ignore text))             ; it is already the last of the history
  (values (list "-sS" "-N" "--fail-with-body"
                "-H" "Content-Type: application/json" "--data-binary" "@-"
                (format nil "~A/v1/chat/completions" (bonk/ai-local-url)))
          (bonk/ai-chat-body chat)))

(defmethod bonk/ai-backend-parser ((backend (eql :local)))
  (lambda (line)
    (cond ((eq line :eof) '())
          ((and (uiop:string-prefix-p "data: " line)
                (not (string= line "data: [DONE]")))
           (let ((json (ignore-errors (yason:parse (subseq line 6))))
                 (events '()))
             (when (hash-table-p json)
               (let ((timings (gethash "timings" json)))
                 (when (hash-table-p timings)
                   (push (cons :timings
                               (append (mapcar (lambda (key)
                                                 (or (bonk/ai-number (gethash key timings)) 0))
                                               '("prompt_n" "predicted_n" "predicted_per_second"))
                                       (list nil)))
                         events)))
               ;; An error inside the stream only goes with the rest of what
               ;; the server said; curl's exit code tells whether it failed.
               (when (gethash "error" json)
                 (push (cons :other (subseq line 6)) events))
               (let ((delta (bonk/ai-chat-delta json)))
                 (when (and delta (plusp (length delta)))
                   (push (cons :delta delta) events))))
             (nreverse events)))
          ((and (plusp (length line)) (not (uiop:string-prefix-p "data:" line)))
           (list (cons :other line))))))

(defmethod bonk/ai-backend-explain ((backend (eql :local)) text status)
  (let* ((json (ignore-errors (yason:parse text)))
         (error (bonk/ai-json-get json "error"))
         (message (cond ((hash-table-p error) (bonk/ai-string (gethash "message" error)))
                        ((stringp error) error))))
    (cond (message message)
          ((eql status 7) (format nil "cannot connect to ~A" (bonk/ai-local-url)))
          ((plusp (length (string-trim '(#\space #\newline) text)))
           (bonk/ai-clean (string-trim '(#\space #\newline) text)))
          (t (format nil "curl exited with ~A" status)))))

(defun bonk/ai-timings-line (timings)
  "The line under an answer: tokens in and out and the speed."
  (format nil "~D tokens in, ~D out at ~,1F tok/s~:[~; (estimated by Odysseus)~]"
          (first timings) (second timings) (third timings) (fourth timings)))

(defun bonk/ai-chat-finish (chat point answer status problem timings &optional failed)
  "The answer is complete, failed or was stopped: says how, keeps it, and opens
the next question.  FAILED: the backend saw an error even if curl exited well."
  (setf (bonk/ai-chat-request chat) nil
        (bonk/ai-chat-partial chat) nil
        (bonk/ai-chat-run chat) nil)
  (unless (eq (bonk/ai-chat-status chat) :stopped)
    (setf (bonk/ai-chat-status chat) :idle))
  (unwind-protect
       (when (bonk/ai-chat-live-p chat)
         (let ((buffer (bonk/ai-chat-buffer chat)))
           (if (plusp (length answer))
               (setf (bonk/ai-chat-history chat)
                     (append (bonk/ai-chat-history chat) (list (cons "assistant" answer))))
               ;; A question without an answer leaves the conversation.
               (setf (bonk/ai-chat-history chat) (butlast (bonk/ai-chat-history chat))))
           (cond ((bonk/ai-chat-stopped chat)
                  (bonk/ai-chat-insert point (format nil "~%[stopped]") 'bonk-ai-dim-attribute))
                 ((or failed (not (eql status 0)))
                  (let ((line (bonk/ai-backend-explain (bonk/ai-chat-backend chat) problem status)))
                    (setf (bonk/ai-chat-problem chat) line)
                    (bonk/ai-chat-insert point (format nil "~%~A" line) 'bonk-ai-error-attribute)))
                 (timings
                  (setf (bonk/ai-chat-timings chat) timings)
                  (bonk/ai-chat-insert point (format nil "~%~A" (bonk/ai-timings-line timings))
                                       'bonk-ai-dim-attribute)))
           (bonk/ai-chat-insert point (format nil "~%~%"))
           (bonk/ai-chat-heading point "You" 'bonk-ai-title-attribute)
           (bonk/ai-chat-seal chat point)
           (setf (buffer-read-only-p buffer) nil)
           (move-point (buffer-point buffer) (buffer-end-point buffer))))
    (ignore-errors (delete-point point))
    (bonk/ai-local-changed)
    (redraw-display)))

(defun bonk/ai-chat-read (chat process point parser)
  "Reads the answer from PROCESS (in its own thread), each line through PARSER
(of the backend), and streams it to POINT."
  (let ((answer (make-string-output-stream))
        (other (make-string-output-stream))
        (timings nil)
        (failed nil))
    (flet ((handle (events)
             (loop :for (kind . value) :in events
                   :do (case kind
                         (:timings (setf timings value))
                         (:error (setf failed t) (write-line value other))
                         (:other (write-line value other))
                         (:run (send-event (lambda () (when (bonk/ai-chat-request chat)
                                                        (setf (bonk/ai-chat-run chat) value)))))
                         (:delta
                          (let ((delta value))
                            (write-string delta answer)
                            (send-event
                             (lambda ()
                               (when (bonk/ai-chat-live-p chat)
                                 (bonk/ai-chat-insert point delta)
                                 (alexandria:when-let ((partial (bonk/ai-chat-partial chat)))
                                   (loop :for character :across delta
                                         :do (vector-push-extend character partial)))
                                 (redraw-display))))))))))
      (handler-case
          (progn
            (loop :with output := (uiop:process-info-output process)
                  :for line := (read-line output nil)
                  :while line
                  :do (handle (funcall parser (string-right-trim '(#\return) line))))
            (handle (funcall parser :eof)))
        (error (condition)
          (format other "~A~%" condition))))
    (let ((status (ignore-errors (uiop:wait-process process)))
          (errors (ignore-errors
                   (uiop:slurp-stream-string (uiop:process-info-error-output process)))))
      (send-event
       (lambda ()
         (bonk/ai-chat-finish chat point (get-output-stream-string answer) status
                              (concatenate 'string (get-output-stream-string other) (or errors ""))
                              timings failed))))))

(defun bonk/ai-chat-submit (chat)
  "Sends what is under the last \"You\" heading.  The backend is ready."
  (let ((buffer (bonk/ai-chat-buffer chat))
        (text (bonk/ai-chat-input-text chat))
        (backend (bonk/ai-chat-backend chat)))
    (when (string= text "")
      (message "AI: nothing to send: type under the last \"You\" heading")
      (return-from bonk/ai-chat-submit))
    (when (and (null (bonk/ai-chat-history chat)) (not (bonk/ai-chat-named chat)))
      ;; The first question names the session.
      (setf (bonk/ai-chat-name chat) (bonk/ai-chat-title text)))
    (let ((point (copy-point (buffer-end-point buffer) :left-inserting)))
      ;; The question as it stays in the conversation, then the answer's heading.
      (let ((*inhibit-read-only* t))
        (delete-between-points (bonk/ai-chat-input chat) (buffer-end-point buffer)))
      (bonk/ai-chat-insert point (format nil "~A~%~%" text))
      (bonk/ai-chat-heading point (bonk/ai-model-name chat) 'bonk-ai-busy-attribute)
      (let ((*inhibit-read-only* t))
        (put-text-property (buffer-start-point buffer) point :read-only t))
      (setf (buffer-read-only-p buffer) t)
      (move-point (buffer-point buffer) point)
      (setf (bonk/ai-chat-history chat) (append (bonk/ai-chat-history chat) (list (cons "user" text)))
            (bonk/ai-chat-stopped chat) nil
            (bonk/ai-chat-problem chat) nil
            (bonk/ai-chat-status chat) :working
            (bonk/ai-chat-partial chat) (make-array 0 :element-type 'character
                                                      :adjustable t :fill-pointer t))
      (bonk/ai-local-changed)
      (handler-case
          (multiple-value-bind (arguments input) (bonk/ai-backend-request backend chat text)
            (let ((process (uiop:launch-program (cons *bonk-ai-curl* arguments)
                                                :input :stream :output :stream :error-output :stream
                                                :external-format :utf-8))
                  (parser (bonk/ai-backend-parser backend)))
              (let ((stream (uiop:process-info-input process)))
                (write-string input stream)
                (close stream))
              (setf (bonk/ai-chat-request chat) process)
              (bt2:make-thread (lambda () (bonk/ai-chat-read chat process point parser))
                               :name "bonk-ai answer")))
        (error (condition)
          (bonk/ai-chat-finish chat point "" 1 (princ-to-string condition) nil))))))

(defun bonk/ai-chat-send (chat)
  "Sends the question of CHAT, getting its backend ready first (for a local
model, starting its server) if needed."
  (cond ((bonk/ai-chat-request chat)
         (message "AI: still answering; C-c C-k stops it"))
        ((eq (bonk/ai-chat-status chat) :starting)
         (message "AI: waiting for ~:[the ~A server~;~A on Odysseus~]"
                  (eq (bonk/ai-chat-backend chat) :odysseus) (bonk/ai-model-name chat)))
        ((string= "" (bonk/ai-chat-input-text chat))
         (message "AI: nothing to send: type under the last \"You\" heading"))
        (t
         (bonk/ai-chat-connect chat (lambda () (bonk/ai-chat-submit chat))))))

;;; --- launching ---------------------------------------------------------------------
(defun bonk/ai-local-models (&optional fresh)
  "The local models found by the last refresh of the list; with FRESH, or if
the list never looked, found now."
  (when (or fresh (not *bonk-ai-models-fetched*))
    (setf *bonk-ai-local-models-found* (bonk/ai-find-local-models)
          *bonk-ai-models-fetched* t))
  *bonk-ai-local-models-found*)

(defun bonk/ai-default-local-model ()
  "The model `bonk-ai-chat' starts with, or NIL if there is none."
  (let ((models (bonk/ai-local-models t)))
    (or (find *bonk-ai-default-local-model* models
              :key (lambda (model) (getf model :name)) :test #'equal)
        (first models))))

(defun bonk/ai-same-model-p (one other)
  "Are the models ONE and OTHER the same (the same id, and for Odysseus the
same endpoint)?"
  (and (equal (getf one :id) (getf other :id))
       (equal (getf one :endpoint-id) (getf other :endpoint-id))
       (eq (bonk/ai-model-backend one) (bonk/ai-model-backend other))))

(defun bonk/ai-launch-local (model &optional prompt)
  "Launches a session with MODEL (a local one or one of Odysseus): the chat,
and its server if it has one.  With a PROMPT it is sent as soon as the backend
is ready; the session is returned."
  (let ((chat (bonk/ai-new-chat model)))
    (if (and prompt (plusp (length prompt)))
        (progn
          ;; Named now, so the list shows what it is about while the server loads.
          (setf (bonk/ai-chat-name chat) (bonk/ai-chat-title prompt))
          (with-point ((point (buffer-end-point (bonk/ai-chat-buffer chat)) :left-inserting))
            (insert-string point prompt))
          (bonk/ai-chat-send chat))
        (bonk/ai-chat-connect chat))
    chat))

(defun bonk/ai-show-chat (chat)
  "Shows the buffer of CHAT in the current window (the panel's, if it is on screen)."
  (bonk/ai-show-session-buffer (bonk/ai-chat-buffer chat))
  (move-point (buffer-point (bonk/ai-chat-buffer chat))
              (buffer-end-point (bonk/ai-chat-buffer chat))))

(defun bonk/ai-chat-set-model (chat model)
  "Moves CHAT to MODEL, of the same backend.  The conversation goes on; for a
local model, the server of the old one stops if nothing else uses it, and the
new one starts if the session is active."
  (cond ((bonk/ai-chat-request chat)
         (message "AI: stop the answer first (C-c C-k)"))
        ((bonk/ai-same-model-p model (bonk/ai-chat-model chat))
         (message "AI: ~A already talks to ~A" (bonk/ai-chat-name chat) (getf model :name)))
        (t
         (let ((active (not (eq (bonk/ai-chat-status chat) :stopped))))
           (setf (bonk/ai-chat-model chat) model
                 (bonk/ai-chat-status chat) (if active :idle :stopped)
                 (bonk/ai-chat-problem chat) nil
                 (bonk/ai-chat-failed chat) nil)
           (when (null (bonk/ai-chat-history chat))
             (bonk/ai-chat-reset chat))
           (when (bonk/ai-backend-server-p (bonk/ai-chat-backend chat))
             (bonk/ai-release-server))
           (if active
               (bonk/ai-chat-connect chat)
               (bonk/ai-local-changed))
           (message "AI: ~A now talks to ~A" (bonk/ai-chat-name chat) (getf model :name))))))

(defun bonk/ai-prompt-local-model (prompt &optional exclude (backend :local))
  "Asks for a model of BACKEND by name (with completion); EXCLUDE is a name not
to offer.  The model, or NIL."
  (let* ((models (remove exclude (bonk/ai-backend-models backend)
                         :key (lambda (model) (getf model :name)) :test #'equal))
         (names (mapcar (lambda (model) (getf model :name)) models)))
    (if (null names)
        (progn (if (eq backend :local)
                   (message "AI: no other local model in ~{~A~^:~}" *bonk-ai-model-path*)
                   (message "AI: Odysseus offers no other model"))
               nil)
        (let ((name (prompt-for-string prompt
                                       :completion-function (lambda (text) (completion-strings text names))
                                       :test-function (lambda (text) (member text names :test #'string=)))))
          (find name models :key (lambda (model) (getf model :name)) :test #'equal)))))

;;; --- commands ------------------------------------------------------------------
(defun bonk/ai-current-chat ()
  "The session of the current buffer; if it has none, says so."
  (or (bonk/ai-buffer-chat)
      (progn (message "AI: this is not a chat buffer") nil)))

(define-command bonk-ai-chat () ()
  "Opens the local session used last, or launches one with the default local
model (`*bonk-ai-default-local-model*') if none is active."
  (let ((chat (first (bonk/ai-active-chats))))
    (cond (chat (bonk/ai-show-chat chat))
          ((bonk/ai-default-local-model)
           (bonk/ai-show-chat (bonk/ai-launch-local (bonk/ai-default-local-model))))
          (t (message "AI: no local model in ~{~A~^:~}" *bonk-ai-model-path*)))))

(define-command bonk-ai-chat-send () ()
  "Sends what is under the last \"You\" heading."
  (alexandria:when-let ((chat (bonk/ai-current-chat)))
    (bonk/ai-chat-send chat)))

(define-command bonk-ai-chat-stop () ()
  "Stops the answer coming in."
  (alexandria:when-let ((chat (bonk/ai-current-chat)))
    (if (bonk/ai-chat-request chat)
        (bonk/ai-chat-cancel chat)
        (message "AI: no answer to stop"))))

(define-command bonk-ai-chat-clear () ()
  "Starts a new conversation in this session (the old one is forgotten here;
an Odysseus instance keeps it in its own list)."
  (alexandria:when-let ((chat (bonk/ai-current-chat)))
    (if (bonk/ai-chat-request chat)
        (message "AI: stop the answer first (C-c C-k)")
        (bonk/ai-chat-reset chat))))

(define-command bonk-ai-chat-model () ()
  "Moves this session to another model of the same kind (local, or Odysseus)."
  (alexandria:when-let* ((chat (bonk/ai-current-chat))
                         (model (bonk/ai-prompt-local-model
                                 (format nil "Model (now ~A): " (bonk/ai-model-name chat))
                                 (bonk/ai-model-name chat)
                                 (bonk/ai-chat-backend chat))))
    (bonk/ai-chat-set-model chat model)))

(define-command bonk-ai-chat-end () ()
  "Ends this session: its conversation stays here, and its server (if it has
one) stops if no other session uses it.  Sending again wakes it up."
  (alexandria:when-let ((chat (bonk/ai-current-chat)))
    (if (eq (bonk/ai-chat-status chat) :stopped)
        (message "AI: this session has already ended")
        (progn (bonk/ai-chat-end chat)
               (message "AI: ~A ended" (bonk/ai-chat-name chat))))))

(defvar *bonk-ai-ask-target* "local"
  "Who `bonk-ai-ask' asked last: \"local\" or \"odysseus\".")

(defun bonk/ai-ask-backend ()
  "Who `bonk-ai-ask' asks: always the local model if Odysseus has no address;
if it has one, whoever you pick (the last one is offered).  NIL if cancelled."
  (if (null (bonk/ai-odysseus-url))
      :local
      (let* ((choices '("local" "odysseus"))
             (answer (prompt-for-string
                      (format nil "Ask whom (local / odysseus at ~A): " (bonk/ai-odysseus-host))
                      :initial-value *bonk-ai-ask-target*
                      :completion-function (lambda (text) (completion-strings text choices))
                      :test-function (lambda (text) (member text choices :test #'string=)))))
        (setf *bonk-ai-ask-target* answer)
        (if (string= answer "odysseus") :odysseus :local))))

(define-command bonk-ai-ask () ()
  "Asks a model about the selection, or the whole buffer if nothing is
selected: the question is read in the minibuffer and the text goes along as a
code block, in the session used last (or a new one).  The model is a local
one; if Odysseus has an address, it asks first whether to ask it instead."
  (block ask
    (let* ((source (current-buffer))
           (marked (buffer-mark-p source))
           (text (if marked
                     (points-to-string (region-beginning source) (region-end source))
                     (points-to-string (buffer-start-point source) (buffer-end-point source))))
           (language (or (and (buffer-filename source) (pathname-type (buffer-filename source))) ""))
           (backend (or (bonk/ai-ask-backend) (return-from ask)))
           (chat (first (bonk/ai-active-chats nil backend)))
           (model (and (null chat)
                       (if (eq backend :odysseus)
                           (bonk/ai-odysseus-default-model)
                           (bonk/ai-default-local-model)))))
      (when (and (null chat) (null model))
        (if (eq backend :odysseus)
            (message "AI: Odysseus has no model to offer yet (~A)" (bonk/ai-odysseus-status-text))
            (message "AI: no local model in ~{~A~^:~}" *bonk-ai-model-path*))
        (return-from ask))
      (when (and chat (or (bonk/ai-chat-request chat) (eq (bonk/ai-chat-status chat) :starting)))
        (message "AI: ~A is busy; try again when the answer is done" (bonk/ai-chat-name chat))
        (return-from ask))
      (let ((question (prompt-for-string
                       (if (eq backend :odysseus)
                           ;; It leaves this machine: the prompt says what and where to.
                           (format nil "Ask Odysseus at ~A about ~:[this buffer~;the selection~] (~D characters): "
                                   (bonk/ai-odysseus-host) marked (length text))
                           (if marked "Ask about the selection: " "Ask about this buffer: ")))))
        (when (and (< *bonk-ai-ask-max-chars* (length text))
                   (not (prompt-for-y-or-n-p
                         (format nil "That is about ~D tokens, more than the context may hold. Send anyway?"
                                 (round (length text) 4)))))
          (return-from ask))
        ;; The session is made only now, so a cancelled question leaves none behind.
        (unless chat
          (setf chat (bonk/ai-new-chat model)))
        (let ((buffer (bonk/ai-chat-buffer chat)))
          (let ((*inhibit-read-only* t))
            (delete-between-points (bonk/ai-chat-input chat) (buffer-end-point buffer)))
          (with-point ((point (buffer-end-point buffer) :left-inserting))
            (insert-string point (format nil "~A~%~%```~A~%~A~%```" question language
                                         (string-right-trim '(#\newline) text))))
          (bonk/ai-show-chat chat)
          (bonk/ai-chat-send chat))))))
