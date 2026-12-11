;;;; local-chat.lisp
;;;;
;;;; Sessions with a local model: each one is a chat buffer.  The conversation
;;;; reads top to bottom; you type under the last "You" heading, C-c C-c sends,
;;;; and the answer streams in under it.  It talks to the local server
;;;; (local-server.lisp) through its OpenAI-compatible /v1/chat/completions,
;;;; with curl.
;;;;
;;;; A session is active from the moment it is launched until it is ended
;;;; (x in the list, C-c C-q here) or its buffer is closed; waiting for you
;;;; (idle) is still active.  While a model has an active session its server
;;;; stays up; when the last one goes, the server is stopped.  Sending from an
;;;; ended session wakes it up (and its server).

(in-package :lem-user)

(defstruct (bonk-ai-local-session (:conc-name bonk/ai-chat-))
  id
  name             ; what the list shows: "chat 3", then the first question
  model            ; the model it talks to (a plist of local-models.lisp)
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
  failed)          ; T if its server could not be had (R tries again)

(defvar *bonk-ai-chats* '()
  "Every local session whose buffer is open, newest first.")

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

(defun bonk/ai-active-chats (&optional id)
  "The active sessions (open and not ended); with ID, only those of that model."
  (remove-if-not (lambda (chat)
                   (and (bonk/ai-chat-live-p chat)
                        (not (eq (bonk/ai-chat-status chat) :stopped))
                        (or (null id) (string= id (getf (bonk/ai-chat-model chat) :id)))))
                 *bonk-ai-chats*))

(defun bonk/ai-buffer-chat (&optional (buffer (current-buffer)))
  "The session of BUFFER, or NIL."
  (and buffer (buffer-value buffer 'bonk-ai-chat)))

(defun bonk/ai-model-name (chat)
  (getf (bonk/ai-chat-model chat) :name))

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
          (bonk/ai-chat-problem chat) nil)
    (setf (buffer-read-only-p buffer) nil)
    (let ((*inhibit-read-only* t))
      (erase-buffer buffer))
    (with-point ((point (buffer-end-point buffer) :left-inserting))
      (bonk/ai-chat-insert
       point
       (format nil "Chat with ~A, on this machine (~A)~%C-c C-c send   C-c C-k stop the answer   C-c C-n new conversation   C-c m model   C-c C-q end the session~%~%"
               (bonk/ai-model-name chat) (bonk/ai-local-url))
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
    (bonk/ai-release-server)
    (bonk/ai-local-changed)))

(defun bonk/ai-new-chat (model)
  "A new session with MODEL: its buffer, not shown yet, and not connected yet."
  (let* ((id (incf *bonk-ai-chat-count*))
         (buffer (make-buffer (format nil "*ai: chat ~D*" id)))
         (chat (make-bonk-ai-local-session :id id :name (format nil "chat ~D" id) :model model
                                  :buffer buffer :started (bonk/ai-unix-now))))
    (change-buffer-mode buffer 'bonk-ai-chat-mode)
    (setf (buffer-value buffer 'bonk-ai-chat) chat)
    (add-hook (variable-value 'kill-buffer-hook :buffer buffer) 'bonk/ai-chat-killed)
    (push chat *bonk-ai-chats*)
    (bonk/ai-chat-reset chat)
    chat))

;;; --- the server of a session -----------------------------------------------------
(defun bonk/ai-chat-connect (chat &optional then)
  "Makes sure the server of the model of CHAT is up (starting it if needed), and
then calls THEN, if given.  If the server cannot be had, says why."
  (setf (bonk/ai-chat-status chat) :starting
        (bonk/ai-chat-problem chat) nil
        (bonk/ai-chat-failed chat) nil)
  (bonk/ai-local-changed)
  (bonk/ai-with-server
   (bonk/ai-chat-model chat)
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
    (ignore-errors (uiop:terminate-process process))))

(defun bonk/ai-chat-end (chat)
  "Ends the session CHAT: the answer coming in stops, the conversation stays
in its buffer, and its server stops if no other session uses it."
  (bonk/ai-chat-cancel chat)
  (setf (bonk/ai-chat-status chat) :stopped)
  (bonk/ai-release-server)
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

(defun bonk/ai-chat-explain (text status)
  "A line on a failed request: TEXT is what curl and the server said."
  (let* ((json (ignore-errors (yason:parse text)))
         (error (bonk/ai-json-get json "error"))
         (message (cond ((hash-table-p error) (bonk/ai-string (gethash "message" error)))
                        ((stringp error) error))))
    (cond (message message)
          ((eql status 7) (format nil "cannot connect to ~A" (bonk/ai-local-url)))
          ((plusp (length (string-trim '(#\space #\newline) text)))
           (bonk/ai-clean (string-trim '(#\space #\newline) text)))
          (t (format nil "curl exited with ~A" status)))))

(defun bonk/ai-chat-finish (chat point answer status problem timings)
  "The answer is complete, failed or was stopped: says how, keeps it, and opens
the next question."
  (setf (bonk/ai-chat-request chat) nil
        (bonk/ai-chat-partial chat) nil)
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
                 ((not (eql status 0))
                  (let ((line (bonk/ai-chat-explain problem status)))
                    (setf (bonk/ai-chat-problem chat) line)
                    (bonk/ai-chat-insert point (format nil "~%~A" line) 'bonk-ai-error-attribute)))
                 ((hash-table-p timings)
                  (let ((numbers (mapcar (lambda (key)
                                           (or (bonk/ai-number (gethash key timings)) 0))
                                         '("prompt_n" "predicted_n" "predicted_per_second"))))
                    (setf (bonk/ai-chat-timings chat) numbers)
                    (bonk/ai-chat-insert point
                                         (format nil "~%~D tokens in, ~D out at ~,1F tok/s"
                                                 (first numbers) (second numbers) (third numbers))
                                         'bonk-ai-dim-attribute))))
           (bonk/ai-chat-insert point (format nil "~%~%"))
           (bonk/ai-chat-heading point "You" 'bonk-ai-title-attribute)
           (bonk/ai-chat-seal chat point)
           (setf (buffer-read-only-p buffer) nil)
           (move-point (buffer-point buffer) (buffer-end-point buffer))))
    (ignore-errors (delete-point point))
    (bonk/ai-local-changed)
    (redraw-display)))

(defun bonk/ai-chat-read (chat process point)
  "Reads the answer from PROCESS (in its own thread) and streams it to POINT."
  (let ((answer (make-string-output-stream))
        (other (make-string-output-stream))
        (timings nil))
    (handler-case
        (loop :with output := (uiop:process-info-output process)
              :for line := (read-line output nil)
              :while line
              :do (let ((line (string-right-trim '(#\return) line)))
                    (cond ((and (uiop:string-prefix-p "data: " line)
                                (not (string= line "data: [DONE]")))
                           (let* ((json (ignore-errors (yason:parse (subseq line 6))))
                                  (delta (and (hash-table-p json) (bonk/ai-chat-delta json))))
                             (when (hash-table-p json)
                               (when (hash-table-p (gethash "timings" json))
                                 (setf timings (gethash "timings" json)))
                               (when (gethash "error" json)
                                 (write-line (subseq line 6) other)))
                             (when (and delta (plusp (length delta)))
                               (write-string delta answer)
                               (send-event
                                (lambda ()
                                  (when (bonk/ai-chat-live-p chat)
                                    (bonk/ai-chat-insert point delta)
                                    (alexandria:when-let ((partial (bonk/ai-chat-partial chat)))
                                      (loop :for character :across delta
                                            :do (vector-push-extend character partial)))
                                    (redraw-display)))))))
                          ((plusp (length line))
                           (unless (uiop:string-prefix-p "data:" line)
                             (write-line line other))))))
      (error (condition)
        (format other "~A~%" condition)))
    (let ((status (ignore-errors (uiop:wait-process process)))
          (errors (ignore-errors
                   (uiop:slurp-stream-string (uiop:process-info-error-output process)))))
      (send-event
       (lambda ()
         (bonk/ai-chat-finish chat point (get-output-stream-string answer) status
                              (concatenate 'string (get-output-stream-string other) (or errors ""))
                              timings))))))

(defun bonk/ai-chat-submit (chat)
  "Sends what is under the last \"You\" heading.  The server is up."
  (let ((buffer (bonk/ai-chat-buffer chat))
        (text (bonk/ai-chat-input-text chat)))
    (when (string= text "")
      (message "AI: nothing to send: type under the last \"You\" heading")
      (return-from bonk/ai-chat-submit))
    (when (null (bonk/ai-chat-history chat))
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
          (let ((process (uiop:launch-program
                          (list *bonk-ai-curl* "-sS" "-N" "--fail-with-body"
                                "-H" "Content-Type: application/json" "--data-binary" "@-"
                                (format nil "~A/v1/chat/completions" (bonk/ai-local-url)))
                          :input :stream :output :stream :error-output :stream
                          :external-format :utf-8)))
            (let ((input (uiop:process-info-input process)))
              (write-string (bonk/ai-chat-body chat) input)
              (close input))
            (setf (bonk/ai-chat-request chat) process)
            (bt2:make-thread (lambda () (bonk/ai-chat-read chat process point))
                             :name "bonk-ai answer"))
        (error (condition)
          (bonk/ai-chat-finish chat point "" 1 (princ-to-string condition) nil))))))

(defun bonk/ai-chat-send (chat)
  "Sends the question of CHAT, starting its server first if needed."
  (cond ((bonk/ai-chat-request chat)
         (message "AI: still answering; C-c C-k stops it"))
        ((eq (bonk/ai-chat-status chat) :starting)
         (message "AI: waiting for the ~A server" (bonk/ai-model-name chat)))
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

(defun bonk/ai-launch-local (model &optional prompt)
  "Launches a session with MODEL: the chat, and its server.  With a PROMPT it
is sent as soon as the server is up; the session is returned."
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
  "Moves CHAT to MODEL.  The conversation goes on; the server of the old model
stops if nothing else uses it, and the new one starts if the session is active."
  (cond ((bonk/ai-chat-request chat)
         (message "AI: stop the answer first (C-c C-k)"))
        ((string= (getf model :id) (getf (bonk/ai-chat-model chat) :id))
         (message "AI: ~A already talks to ~A" (bonk/ai-chat-name chat) (getf model :name)))
        (t
         (let ((active (not (eq (bonk/ai-chat-status chat) :stopped))))
           (setf (bonk/ai-chat-model chat) model
                 (bonk/ai-chat-status chat) (if active :idle :stopped)
                 (bonk/ai-chat-problem chat) nil
                 (bonk/ai-chat-failed chat) nil)
           (when (null (bonk/ai-chat-history chat))
             (bonk/ai-chat-reset chat))
           (bonk/ai-release-server)
           (if active
               (bonk/ai-chat-connect chat)
               (bonk/ai-local-changed))
           (message "AI: ~A now talks to ~A" (bonk/ai-chat-name chat) (getf model :name))))))

(defun bonk/ai-prompt-local-model (prompt &optional exclude)
  "Asks for a local model by name (with completion); EXCLUDE is a name not to
offer.  The model, or NIL."
  (let* ((models (remove exclude (bonk/ai-local-models t)
                         :key (lambda (model) (getf model :name)) :test #'equal))
         (names (mapcar (lambda (model) (getf model :name)) models)))
    (if (null names)
        (progn (message "AI: no other local model in ~{~A~^:~}" *bonk-ai-model-path*) nil)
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
  "Starts a new conversation in this session (the old one is forgotten)."
  (alexandria:when-let ((chat (bonk/ai-current-chat)))
    (if (bonk/ai-chat-request chat)
        (message "AI: stop the answer first (C-c C-k)")
        (bonk/ai-chat-reset chat))))

(define-command bonk-ai-chat-model () ()
  "Moves this session to another local model."
  (alexandria:when-let* ((chat (bonk/ai-current-chat))
                         (model (bonk/ai-prompt-local-model
                                 (format nil "Model (now ~A): " (bonk/ai-model-name chat))
                                 (bonk/ai-model-name chat))))
    (bonk/ai-chat-set-model chat model)))

(define-command bonk-ai-chat-end () ()
  "Ends this session: its conversation stays here, and its server stops if no
other session uses it.  Sending again wakes it up."
  (alexandria:when-let ((chat (bonk/ai-current-chat)))
    (if (eq (bonk/ai-chat-status chat) :stopped)
        (message "AI: this session has already ended")
        (progn (bonk/ai-chat-end chat)
               (message "AI: ~A ended" (bonk/ai-chat-name chat))))))

(define-command bonk-ai-ask () ()
  "Asks a local model about the selection, or the whole buffer if nothing is
selected: the question is read in the minibuffer and the text goes along as a
code block, in the local session used last (or a new one)."
  (block ask
    (let* ((source (current-buffer))
           (marked (buffer-mark-p source))
           (text (if marked
                     (points-to-string (region-beginning source) (region-end source))
                     (points-to-string (buffer-start-point source) (buffer-end-point source))))
           (language (or (and (buffer-filename source) (pathname-type (buffer-filename source))) ""))
           (chat (first (bonk/ai-active-chats)))
           (model (and (null chat) (bonk/ai-default-local-model))))
      (when (and (null chat) (null model))
        (message "AI: no local model in ~{~A~^:~}" *bonk-ai-model-path*)
        (return-from ask))
      (when (and chat (or (bonk/ai-chat-request chat) (eq (bonk/ai-chat-status chat) :starting)))
        (message "AI: ~A is busy; try again when the answer is done" (bonk/ai-chat-name chat))
        (return-from ask))
      (let ((question (prompt-for-string (if marked "Ask about the selection: " "Ask about this buffer: "))))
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
