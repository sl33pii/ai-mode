;;;; odysseus.lisp
;;;;
;;;; Everything that depends on the API of Odysseus (a self-hosted AI workspace,
;;;; usually on another machine of the network): its address and token, the
;;;; check of whether it answers, its models, its conversations, and its
;;;; backend for the chat buffers (local-chat.lisp).  The API is not documented
;;;; for clients: what is here was read from its code (routes/, app.py) and
;;;; checked against a real instance, version 1.0.3; if a version changes it,
;;;; this is the file to correct.
;;;;
;;;; What it uses of Odysseus:
;;;;   GET   /api/health                 does it answer (no token needed)
;;;;   GET   /api/models                 its models, by endpoint; also says if the token is good
;;;;   GET   /api/sessions               its conversations
;;;;   GET   /api/history/<id>?limit=N   the messages of one
;;;;   POST  /api/session                a new conversation: endpoint_id, model
;;;;   PATCH /api/session/<id>           another model for it: model, endpoint_id, endpoint_url
;;;;                                     (not empty: FastAPI takes an empty field as missing)
;;;;   POST  /api/chat_stream            a question: session, mode=chat, message, and the
;;;;                                     model it is for (selected_model,
;;;;                                     selected_endpoint_id, as the web page sends);
;;;;                                     the answer is server-sent events (see the parser)
;;;;   POST  /api/chat/stop/<id>         stops an answer, with the header X-Odysseus-Run-Id
;;;; The token goes as "Authorization: Bearer ody_..." from a header file that
;;;; only this user can read (curl -H @file), never on a command line.  The
;;;; conversation lives on the instance: only the new message is sent.
;;;;
;;;; Threads: the checks and the requests that wait run in background jobs and
;;;; come back with `send-event'; the state below is read and written in the
;;;; editor thread.  Nothing here starts, stops or signals anything on the
;;;; other machine.

(in-package :lem-user)

(defvar *bonk-ai-odysseus-status* nil
  "What the last check said: a plist with :state (:up, :down, :odd, :auth or
:error), :text (a few words) and :time (universal time), or NIL if none yet.")

(defvar *bonk-ai-odysseus-models* '()
  "The models of the instance from the last check that could read them.")

(defvar *bonk-ai-odysseus-conversations* '()
  "Its conversations from the last check that read them (only with a, all).")

(defvar *bonk-ai-odysseus-in-flight* nil
  "Universal time at which the check that has not come back yet left, or NIL.")

(defvar *bonk-ai-odysseus-pending* nil
  "T if a forced check was asked for while another was under way: it is made
when that one comes back.")

(defvar *bonk-ai-odysseus-listed* 0
  "Universal time of the last check that read the models (and the token).")

(defvar *bonk-ai-odysseus-list-every* 30
  "Seconds between checks of the models and the token.  Every refresh only asks
/api/health, which needs no token (each request with a token costs the instance
a bcrypt check).")

(defvar *bonk-ai-odysseus-max-message* 50000
  "The longest message Odysseus takes (validate_message in its code).")

;;; --- address -----------------------------------------------------------------
(defun bonk/ai-odysseus-url ()
  "The address of the instance, cleaned, or NIL if Odysseus is off."
  (bonk/ai-odysseus-clean-url *bonk-ai-odysseus-url*))

(defun bonk/ai-odysseus-host (&optional (url (bonk/ai-odysseus-url)))
  "The host and port of URL, for showing (with the masks of
`*bonk-ai-path-masks*' applied, so a screenshot can hide it)."
  (if (null url)
      "?"
      (let* ((start (let ((scheme (search "://" url))) (if scheme (+ scheme 3) 0)))
             (end (or (position #\/ url :start start) (length url))))
        (bonk/ai-mask (subseq url start end)))))

(defun bonk/ai-odysseus-file (name)
  (merge-pathnames name *bonk-ai-odysseus-directory*))

(defun bonk/ai-odysseus-saved-url ()
  "The address `bonk-ai-odysseus-setup' saved, or NIL."
  (ignore-errors
   (bonk/ai-odysseus-clean-url
    (uiop:read-file-string (bonk/ai-odysseus-file "odysseus-url")))))

;; Without the environment variable (or a setf before this file), the address
;; saved by the setup.  The environment variable wins over the saved one.
(unless *bonk-ai-odysseus-url*
  (setf *bonk-ai-odysseus-url* (bonk/ai-odysseus-saved-url)))

;;; --- token -------------------------------------------------------------------
(defun bonk/ai-file-mode (file)
  "The permission bits of FILE, or NIL."
  (ignore-errors
   (parse-integer
    (string-trim '(#\space #\newline)
                 (uiop:run-program (list "stat" "-L" "-c" "%a" (uiop:native-namestring file))
                                   :output :string))
    :radix 8)))

(defun bonk/ai-private (path)
  "Leaves PATH (a file or a directory) readable only by this user."
  (uiop:run-program (list "chmod" (if (uiop:directory-pathname-p path) "700" "600")
                          (uiop:native-namestring path))))

(defun bonk/ai-odysseus-token ()
  "The token: LEM_AI_ODYSSEUS_TOKEN, or the first line of
`*bonk-ai-odysseus-token-file*'.  NIL if there is none.  Signals an error if
the file can be read by other users or the token has a line break."
  (let ((token (or (uiop:getenv "LEM_AI_ODYSSEUS_TOKEN")
                   (let ((file *bonk-ai-odysseus-token-file*))
                     (when (and file (probe-file file))
                       (let ((mode (bonk/ai-file-mode file)))
                         (unless (and mode (zerop (logand mode #o077)))
                           (error "the token file ~A can be read by other users: chmod 600 it"
                                  (uiop:native-namestring file))))
                       (first (uiop:read-file-lines file)))))))
    (when token
      (let ((token (string-trim '(#\space #\tab #\return #\newline) token)))
        (when (find-if (lambda (c) (< (char-code c) 32)) token)
          (error "the token has a control character"))
        (and (plusp (length token)) token)))))

(defvar *bonk-ai-odysseus-header-lock* (bt2:make-lock :name "bonk-ai odysseus headers"))

(defvar *bonk-ai-odysseus-headers* nil
  "The header file written last: (TOKEN . FILE).")

(defun bonk/ai-odysseus-header-directory ()
  "A directory only this user can read, for the header file: under
XDG_RUNTIME_DIR (memory, not disk) if there is one."
  (let ((runtime (uiop:getenv-absolute-directory "XDG_RUNTIME_DIR")))
    (if runtime
        (merge-pathnames "lem-ai-mode/" runtime)
        (merge-pathnames "run/" *bonk-ai-odysseus-directory*))))

(defun bonk/ai-odysseus-write-headers (token)
  "Writes the header file of TOKEN (only this user can read it) and returns it."
  (let* ((directory (bonk/ai-odysseus-header-directory))
         (file (merge-pathnames (format nil "odysseus-~D.headers"
                                        (or (ignore-errors (uiop:symbol-call :sb-posix :getpid))
                                            (random 1000000)))
                                directory)))
    (ensure-directories-exist directory)
    (bonk/ai-private directory)
    (with-open-file (out file :direction :output :if-exists :supersede :if-does-not-exist :create)
      (bonk/ai-private file)
      (format out "Authorization: Bearer ~A~%" token))
    file))

(defun bonk/ai-odysseus-header-arguments ()
  "The curl arguments that send the token (-H @file), or NIL if there is no
token.  Safe in any thread."
  (let ((token (bonk/ai-odysseus-token)))
    (bt2:with-lock-held (*bonk-ai-odysseus-header-lock*)
      (cond ((null token)
             (bonk/ai-odysseus-forget-headers)
             '())
            (t
             (unless (and *bonk-ai-odysseus-headers*
                          (string= token (car *bonk-ai-odysseus-headers*))
                          (probe-file (cdr *bonk-ai-odysseus-headers*)))
               (setf *bonk-ai-odysseus-headers*
                     (cons token (bonk/ai-odysseus-write-headers token))))
             (list "-H" (format nil "@~A" (uiop:native-namestring (cdr *bonk-ai-odysseus-headers*)))))))))

(defun bonk/ai-odysseus-forget-headers ()
  "Deletes the header file."
  (alexandria:when-let ((headers *bonk-ai-odysseus-headers*))
    (setf *bonk-ai-odysseus-headers* nil)
    (ignore-errors (delete-file (cdr headers)))))

(add-hook *exit-editor-hook* 'bonk/ai-odysseus-forget-headers)

;;; --- asking it (background threads) -----------------------------------------------
(defun bonk/ai-odysseus-curl-base (&optional (timeout *bonk-ai-odysseus-timeout*))
  "What every request to the instance starts with.  No redirects are followed
(curl does not without -L), so the token only goes to the configured host."
  (append (list "-sS" "--proto" "=http,https"
                "--connect-timeout" (princ-to-string *bonk-ai-odysseus-timeout*))
          (and timeout (list "--max-time" (princ-to-string timeout)))
          (bonk/ai-odysseus-header-arguments)))

(defun bonk/ai-odysseus-call (method path &key fields headers (timeout *bonk-ai-odysseus-timeout*)
                                                (url (bonk/ai-odysseus-url)))
  "Asks the instance METHOD PATH (with FIELDS, an alist sent as a form) and
waits.  Returns the HTTP status (0 if nothing answered), the body parsed as
JSON (or NIL), the body as text (for a redirect, which is not followed, where
it points), and curl's exit code."
  (let* ((marker "bonk-ai-http-status:")
         (arguments (append (bonk/ai-odysseus-curl-base timeout)
                            (unless (string= method "GET") (list "-X" method))
                            (loop :for (name . value) :in headers
                                  :append (list "-H" (format nil "~A: ~A" name value)))
                            (loop :for (name . value) :in fields
                                  :append (list "--data-urlencode" (format nil "~A=~A" name value)))
                            (list "-w" (format nil "\\n~A%{http_code} %{redirect_url}" marker)
                                  (concatenate 'string url path)))))
    (multiple-value-bind (output error-output code)
        (uiop:run-program (cons *bonk-ai-curl* arguments)
                          :output :string :error-output :string :ignore-error-status t
                          :external-format '(:utf-8 :replacement #\?))
      (declare (ignore error-output))
      (let* ((cut (search marker output :from-end t))
             (body (if cut (subseq output 0 (max 0 (1- cut))) output))
             (status (or (and cut (parse-integer output :start (+ cut (length marker))
                                                        :junk-allowed t))
                         0))
             (location (and cut (string-trim '(#\space #\newline)
                                             (subseq output (min (length output)
                                                                 (+ cut (length marker) 4)))))))
        (if (and (<= 300 status 399))
            (values status nil (format nil "a redirect to ~A" (if (plusp (length location)) location "?")) code)
            (values status (ignore-errors (yason:parse body)) body code))))))

(defun bonk/ai-odysseus-error-text (json &optional text)
  "What an error answer of Odysseus says: its error, detail or message field."
  (labels ((dig (value)
             (cond ((stringp value) value)
                   ((hash-table-p value)
                    (some #'dig (mapcar (lambda (key) (gethash key value))
                                        '("error" "message" "detail" "text"))))
                   (t nil))))
    (or (dig json)
        (and text (let ((text (bonk/ai-clean (string-trim '(#\space #\newline) text))))
                    (and (plusp (length text)) (bonk/ai-fit text (min 160 (length text)))))))))

(defun bonk/ai-odysseus-http-problem (status json text)
  "A line on an HTTP error STATUS of the instance, with a hint where there is one."
  (let ((said (bonk/ai-odysseus-error-text json text)))
    (cond ((and (eql status 401) (bonk/ai-odysseus-token-present-p))
           (format nil "the token was rejected (HTTP 401~@[: ~A~]): M-x bonk-ai-odysseus-setup" said))
          ((eql status 401)
           (format nil "the instance needs a token (HTTP 401~@[: ~A~]): M-x bonk-ai-odysseus-setup" said))
          ((eql status 403)
           (format nil "not allowed (HTTP 403~@[: ~A~]); the token needs the chat scope" said))
          ((and status (<= 300 status 399))
           ;; Odysseus answers /api/ paths with 401, not with a redirect to its
           ;; login page: a redirect means the address is not the right one.
           (format nil "HTTP ~D, ~A, not followed: is the address right? (M-x bonk-ai-odysseus-setup)"
                   status (bonk/ai-mask (or said "a redirect"))))
          (t (format nil "HTTP ~D~@[: ~A~]" status said)))))

(defun bonk/ai-odysseus-token-present-p ()
  (ignore-errors (and (bonk/ai-odysseus-token) t)))

(defun bonk/ai-odysseus-curl-problem (code &optional (host (bonk/ai-odysseus-host)))
  "A line on curl's exit CODE when nothing usable came back.  HOST NIL leaves
the host out (where the line already names it)."
  (case code
    (6 (format nil "cannot find the host~@[ ~A~]" host))
    (7 (format nil "~@[~A ~]does not answer (it may be off)" host))
    (28 (format nil "~@[~A ~]did not answer in time (it may be off)" host))
    ((18 52 56) (format nil "the connection~@[ to ~A~] was cut" host))
    (t (format nil "curl exited with ~A~@[ talking to ~A~]" code host))))

;;; --- models and conversations ---------------------------------------------------------
;;; A model of Odysseus is a plist like a local one (local-models.lisp), with:
;;;   :odysseus     T
;;;   :id           its id, as the endpoint serves it
;;;   :endpoint-id  the endpoint of Odysseus that serves it
;;;   :endpoint     the name of that endpoint
;;;   :url          the address Odysseus uses to reach it (sent back on a model change)
;;;   :name         what the pickers and the list show
;;;   :key          for the list of models: "ody-model:<endpoint>/<id>"
(defun bonk/ai-odysseus-parse-models (json)
  "The chat models of an answer of /api/models: {\"items\": [endpoint...]}."
  (let ((items (bonk/ai-json-get json "items"))
        (models '()))
    (dolist (item (if (listp items) items (coerce items 'list)))
      (when (and (hash-table-p item)
                 (member (gethash "model_type" item) '(nil "llm" "chat") :test #'equal)
                 (not (eq t (gethash "offline" item))))
        (let ((endpoint-id (bonk/ai-string (gethash "endpoint_id" item)))
              (endpoint (or (bonk/ai-string (gethash "endpoint_name" item)) ""))
              (url (bonk/ai-string (gethash "url" item))))
          (when endpoint-id
            (flet ((add (ids displays)
                     (let ((ids (if (listp ids) ids (coerce ids 'list)))
                           (displays (if (listp displays) displays (coerce displays 'list))))
                       (loop :for id :in ids
                             :for i :from 0
                             :when (bonk/ai-string id)
                               :do (let ((display (or (bonk/ai-string (nth i displays)) id)))
                                     (push (list :odysseus t :id id :endpoint-id endpoint-id
                                                 :endpoint endpoint :name display :url url
                                                 :key (format nil "ody-model:~A/~A" endpoint-id id))
                                           models))))))
              (add (gethash "models" item) (gethash "models_display" item))
              (add (gethash "models_extra" item) (gethash "models_extra_display" item)))))))
    ;; Two with the same name (the same model on two endpoints) get the endpoint
    ;; in the name, so the pickers can tell them apart.
    (let ((models (nreverse models)))
      (dolist (model models)
        (when (< 1 (count (getf model :name) models :key (lambda (m) (getf m :name)) :test #'equal))
          (setf (getf model :name) (format nil "~A @ ~A" (getf model :name) (getf model :endpoint)))))
      (remove-duplicates models :key (lambda (m) (getf m :key)) :test #'equal :from-end t))))

(defun bonk/ai-iso-time (text)
  "An ISO 8601 time of Odysseus (UTC, like 2026-12-11T10:20:30.123456) as Unix time, or NIL."
  (ignore-errors
   (flet ((part (start end) (parse-integer text :start start :end end)))
     (- (encode-universal-time (part 17 19) (part 14 16) (part 11 13)
                               (part 8 10) (part 5 7) (part 0 4) 0)
        2208988800))))

(defun bonk/ai-odysseus-parse-conversations (json)
  "The conversations of an answer of /api/sessions, as plists."
  (loop :for item :in (if (listp json) json (ignore-errors (coerce json 'list)))
        :when (and (hash-table-p item) (bonk/ai-string (gethash "id" item)))
          :collect (list :id (gethash "id" item)
                         :name (let ((name (bonk/ai-string (gethash "name" item))))
                                 (if (and name (plusp (length name))) name "(no name)"))
                         :model (bonk/ai-string (gethash "model" item))
                         :endpoint-id (bonk/ai-string (gethash "endpoint_id" item))
                         :endpoint (bonk/ai-string (gethash "endpoint_name" item))
                         :messages (bonk/ai-number (gethash "message_count" item))
                         :time (bonk/ai-iso-time (or (bonk/ai-string (gethash "last_message_at" item))
                                                     (bonk/ai-string (gethash "updated_at" item))
                                                     "")))))

(defun bonk/ai-odysseus-probe (&key list conversations (url (bonk/ai-odysseus-url)))
  "Checks the instance (background thread).  Always /api/health; with LIST,
also its models (which says whether the token is good); with CONVERSATIONS,
its conversations too.  Returns a plist: :state, :text and, if read, :models
and :conversations."
  (handler-case
      (multiple-value-bind (status json text code) (bonk/ai-odysseus-call "GET" "/api/health" :url url)
        (cond ((zerop status)
               (list :state :down :text (bonk/ai-odysseus-curl-problem code nil)))
              ((<= 300 status 399)
               (list :state :odd :text (bonk/ai-odysseus-http-problem status json text)))
              ((not (and (eql status 200) (equal (bonk/ai-json-get json "status") "healthy")))
               (list :state :odd
                     :text (format nil "answers, but not like Odysseus (/api/health: HTTP ~D)" status)))
              ((not list)
               (list :state :up :text "answers"))
              (t
               (multiple-value-bind (status json text) (bonk/ai-odysseus-call "GET" "/api/models" :url url)
                 (if (not (eql status 200))
                     (list :state (if (member status '(401 403)) :auth :error)
                           :text (bonk/ai-odysseus-http-problem status json text))
                     (let ((models (bonk/ai-odysseus-parse-models json)))
                       (append
                        (list :state :up
                              :text (format nil "answers · ~D model~:P" (length models))
                              :models models)
                        (when conversations
                          (multiple-value-bind (status json) (bonk/ai-odysseus-call "GET" "/api/sessions" :url url)
                            (when (eql status 200)
                              (list :conversations (bonk/ai-odysseus-parse-conversations json))))))))))))
    (error (condition)
      (list :state :error :text (bonk/ai-clean (princ-to-string condition))))))

(defun bonk/ai-odysseus-refresh (&optional force)
  "Checks the instance in the background, if it has an address and no check
is under way (a lost one is given up after 30 s).  The models and the token are
read every `*bonk-ai-odysseus-list-every*' seconds, or now with FORCE; the
conversations too if the list shows all (a)."
  (let ((url (bonk/ai-odysseus-url))
        (now (get-universal-time)))
    (when (and url force *bonk-ai-odysseus-in-flight*)
      (setf *bonk-ai-odysseus-pending* t))
    (when (and url (or (null *bonk-ai-odysseus-in-flight*)
                       (< 30 (- now *bonk-ai-odysseus-in-flight*))))
      (setf *bonk-ai-odysseus-pending* nil)
      (let ((list (or force
                      (< *bonk-ai-odysseus-list-every* (- now *bonk-ai-odysseus-listed*))
                      (not (eq :up (getf *bonk-ai-odysseus-status* :state)))))
            (conversations *bonk-ai-all*))
        (setf *bonk-ai-odysseus-in-flight* now)
        (call-background-job
         (lambda () (bonk/ai-odysseus-probe :list list :conversations conversations :url url))
         (lambda (answer)
           (setf *bonk-ai-odysseus-in-flight* nil)
           ;; A forced check waited for this one: it goes now.
           (when *bonk-ai-odysseus-pending*
             (bonk/ai-odysseus-refresh t))
           ;; The address changed meanwhile: this answer is about another instance.
           (when (equal url (bonk/ai-odysseus-url))
             (let ((was (getf *bonk-ai-odysseus-status* :state))
                   (before (list (getf *bonk-ai-odysseus-status* :text) *bonk-ai-odysseus-models*
                                 *bonk-ai-odysseus-conversations*)))
               (setf *bonk-ai-odysseus-status*
                     (list :state (getf answer :state) :text (getf answer :text)
                           :time (get-universal-time)))
               ;; A health check alone keeps the count of models in the line.
               (when (and (eq (getf answer :state) :up) (not list) (eq was :up))
                 (setf (getf *bonk-ai-odysseus-status* :text)
                       (format nil "answers · ~D model~:P" (length *bonk-ai-odysseus-models*))))
               (when (member :models answer)
                 (setf *bonk-ai-odysseus-models* (getf answer :models)
                       *bonk-ai-odysseus-listed* (get-universal-time)))
               (setf *bonk-ai-odysseus-conversations*
                     (if (member :conversations answer)
                         (getf answer :conversations)
                         (if conversations *bonk-ai-odysseus-conversations* '())))
               ;; Painted again only if something changed (or the line has a
               ;; time to update): most refreshes change nothing.
               (unless (and (equal before (list (getf *bonk-ai-odysseus-status* :text)
                                                *bonk-ai-odysseus-models*
                                                *bonk-ai-odysseus-conversations*))
                            (eq was (getf *bonk-ai-odysseus-status* :state))
                            (eq was :up))
                 (bonk/ai-local-changed))))))))))

(defun bonk/ai-odysseus-status-text ()
  "The line of the header about the instance, and its attribute."
  (let ((status *bonk-ai-odysseus-status*))
    (values (format nil "odysseus: ~A · ~A~@[ (checked ~A)~]"
                    (bonk/ai-odysseus-host)
                    (if status (getf status :text) "checking…")
                    (and status (not (eq (getf status :state) :up))
                         (multiple-value-bind (second minute hour)
                             (decode-universal-time (getf status :time))
                           (format nil "~2,'0D:~2,'0D:~2,'0D" hour minute second))))
            (case (and status (getf status :state))
              (:up 'bonk-ai-idle-attribute)
              ((:auth :error) 'bonk-ai-error-attribute)
              (t 'bonk-ai-dim-attribute)))))

(defun bonk/ai-odysseus-default-model ()
  "The model a new Odysseus chat starts with, or NIL if none is known."
  (or (find *bonk-ai-odysseus-default-model* *bonk-ai-odysseus-models*
            :key (lambda (model) (getf model :id)) :test #'equal)
      (first *bonk-ai-odysseus-models*)))

(defun bonk/ai-odysseus-choice (model)
  "How MODEL (one of Odysseus) is named among the choices of a form."
  (format nil "~A (odysseus)" (getf model :name)))

(defparameter *bonk-ai-odysseus-history-cache* (make-hash-table :test 'equal :synchronized t)
  "Conversation id -> (TIME . MESSAGES): the detail of a saved conversation
asks the instance at most every 30 s.")

(defun bonk/ai-odysseus-history (id &key (limit 40) fresh)
  "The messages of the conversation ID of the instance, as ((ROLE . TEXT) ...),
oldest first, and its model.  Signals an error with a readable line if it
cannot.  Background thread."
  (let ((cached (gethash id *bonk-ai-odysseus-history-cache*)))
    (if (and cached (not fresh) (< (- (get-universal-time) (car cached)) 30))
        (values-list (cdr cached))
        (multiple-value-bind (status json text code)
            (bonk/ai-odysseus-call "GET" (format nil "/api/history/~A?limit=~D" id limit)
                                   :timeout (* 3 *bonk-ai-odysseus-timeout*))
          (cond ((zerop status) (error "~A" (bonk/ai-odysseus-curl-problem code)))
                ((/= status 200) (error "~A" (bonk/ai-odysseus-http-problem status json text))))
          (let ((messages
                  (loop :for entry :in (let ((history (bonk/ai-json-get json "history")))
                                         (if (listp history) history (coerce history 'list)))
                        :for role := (bonk/ai-json-get entry "role")
                        :for content := (bonk/ai-json-get entry "content")
                        :when (member role '("user" "assistant") :test #'equal)
                          :collect (cons role (if (stringp content)
                                                  content
                                                  (bonk/ai-clean (princ-to-string content))))))
                (model (bonk/ai-string (bonk/ai-json-get json "model"))))
            (setf (gethash id *bonk-ai-odysseus-history-cache*)
                  (list (get-universal-time) messages model))
            (values messages model))))))

;;; --- the backend of an Odysseus chat ------------------------------------------------
(defmethod bonk/ai-backend-describe ((backend (eql :odysseus)))
  (format nil "on the Odysseus host ~A" (bonk/ai-odysseus-host)))

(defmethod bonk/ai-backend-server-p ((backend (eql :odysseus))) nil)

(defmethod bonk/ai-backend-models ((backend (eql :odysseus)))
  *bonk-ai-odysseus-models*)

(defun bonk/ai-odysseus-ensure-conversation (model remote remote-model)
  "Makes sure there is a conversation on the instance with MODEL (background
thread): REMOTE is its id, or NIL to start one; REMOTE-MODEL the model it has
there, (ENDPOINT-ID . ID).  Returns (T ID) or (NIL REASON)."
  (handler-case
      (let ((wanted (cons (getf model :endpoint-id) (getf model :id))))
        (cond ((null remote)
               (multiple-value-bind (status json text code)
                   (bonk/ai-odysseus-call "POST" "/api/session"
                                          :fields (list (cons "endpoint_id" (car wanted))
                                                        (cons "model" (cdr wanted)))
                                          :timeout (* 4 *bonk-ai-odysseus-timeout*))
                 (let ((id (bonk/ai-string (bonk/ai-json-get json "id"))))
                   (cond ((zerop status) (list nil (bonk/ai-odysseus-curl-problem code)))
                         ((and (eql status 200) id) (list t id))
                         (t (list nil (bonk/ai-odysseus-http-problem status json text)))))))
              ((equal wanted remote-model)
               (list t remote))
              (t
               (multiple-value-bind (status json text code)
                   ;; endpoint_url must not be empty (FastAPI would take it as
                                   ;; missing and skip the change, answering 200 anyway); with
                                   ;; an endpoint_id the instance puts the right one itself.
                   (bonk/ai-odysseus-call "PATCH" (format nil "/api/session/~A" remote)
                                          :fields (list (cons "model" (cdr wanted))
                                                        (cons "endpoint_id" (car wanted))
                                                        (cons "endpoint_url" (or (getf model :url) "-")))
                                          :timeout (* 4 *bonk-ai-odysseus-timeout*))
                 (cond ((zerop status) (list nil (bonk/ai-odysseus-curl-problem code)))
                       ((eql status 200) (list t remote))
                       (t (list nil (bonk/ai-odysseus-http-problem status json text))))))))
    (error (condition)
      (list nil (bonk/ai-clean (princ-to-string condition))))))

(defmethod bonk/ai-backend-connect ((backend (eql :odysseus)) chat then)
  (if (null (bonk/ai-odysseus-url))
      (funcall then nil "Odysseus has no address: M-x bonk-ai-odysseus-setup")
      (let ((model (bonk/ai-chat-model chat))
            (remote (bonk/ai-chat-remote chat))
            (remote-model (bonk/ai-chat-remote-model chat)))
        (call-background-job
         (lambda () (bonk/ai-odysseus-ensure-conversation model remote remote-model))
         (lambda (answer)
           (destructuring-bind (ok value) answer
             (when ok
               (setf (bonk/ai-chat-remote chat) value
                     (bonk/ai-chat-remote-model chat)
                     (cons (getf model :endpoint-id) (getf model :id))))
             (funcall then ok (and (not ok) value))))))))

(defmethod bonk/ai-backend-request ((backend (eql :odysseus)) chat text)
  (when (< *bonk-ai-odysseus-max-message* (length text))
    (error "Odysseus takes at most ~D characters in a message; this one has ~D"
           *bonk-ai-odysseus-max-message* (length text)))
  ;; -i: the headers come first, with the status and the id of the answer.
  ;; The message goes through standard input, URL-encoded by curl.
  (values (append (bonk/ai-odysseus-curl-base nil)
                  (list "-N" "-i"
                        "--data-urlencode" (format nil "session=~A" (bonk/ai-chat-remote chat))
                        "--data-urlencode" "mode=chat"
                        ;; The model this message is for: the instance moves the
                        ;; conversation to it if it had another one.
                        "--data-urlencode" (format nil "selected_model=~A" (getf (bonk/ai-chat-model chat) :id))
                        "--data-urlencode" (format nil "selected_endpoint_id=~A"
                                                   (getf (bonk/ai-chat-model chat) :endpoint-id))
                        "--data-urlencode" "message@-"
                        (format nil "~A/api/chat_stream" (bonk/ai-odysseus-url))))
          text))

(defmethod bonk/ai-backend-parser ((backend (eql :odysseus)))
  ;; The answer: HTTP headers, a blank line, then server-sent events, one per
  ;; `data:' line (routes/chat_routes.py, chat_stream; src/llm_core.py):
  ;;   data: {"delta": "text"}                 a piece of the answer
  ;;   data: {"delta": "...", "thinking": true}  reasoning, not shown
  ;;   data: {"type": "metrics", "data": {"input_tokens", "output_tokens",
  ;;          "tokens_per_second", "usage_source", ...}}
  ;;   event: error  +  data: {"status": N, "error" or "text": "..."}
  ;;   data: [DONE]
  ;; Anything else (turn_mode, model_info, message_saved, ...) is skipped.
  (let ((headers t) (status nil) (error-next nil) (done nil) (failed nil) (location nil)
        (body (make-string-output-stream)))
    (lambda (line)
      (cond ((eq line :eof)
             (cond ((and status (<= 300 status 399))
                    (list (cons :error (bonk/ai-odysseus-http-problem
                                        status nil (format nil "a redirect to ~A" (or location "?"))))))
                   ((and status (<= 400 status))
                    (let ((text (get-output-stream-string body)))
                      (list (cons :error (bonk/ai-odysseus-http-problem
                                          status (ignore-errors (yason:parse text)) text)))))
                   ((and status (not done) (not failed))
                    (list (cons :error "the answer was cut off: the stream ended before it was complete")))
                   (t '())))
            (headers
             (cond ((uiop:string-prefix-p "HTTP/" line)
                    (setf status (ignore-errors
                                  (parse-integer line :start (or (position #\space line) 0)
                                                      :junk-allowed t)))
                    '())
                   ((string= line "")
                    ;; 1xx answers have their own headers; the real ones follow.
                    (unless (and status (< status 200))
                      (setf headers nil))
                    '())
                   ((uiop:string-prefix-p "x-odysseus-run-id:" (string-downcase line))
                    (list (cons :run (string-trim " " (subseq line (1+ (position #\: line)))))))
                   ((uiop:string-prefix-p "location:" (string-downcase line))
                    (setf location (string-trim " " (subseq line (1+ (position #\: line)))))
                    '())
                   (t '())))
            ((and status (<= 300 status))
             (write-line line body)
             '())
            ((uiop:string-prefix-p "event: error" line)
             (setf error-next t)
             '())
            ((uiop:string-prefix-p "data: " line)
             (let ((payload (subseq line 6)))
               (if (string= payload "[DONE]")
                   (progn (setf done t) '())
                   (let ((json (ignore-errors (yason:parse payload))))
                     (cond (error-next
                            (setf error-next nil failed t)
                            (list (cons :error (format nil "Odysseus: ~A"
                                                       (or (bonk/ai-odysseus-error-text json payload)
                                                           "the model request failed")))))
                           ((not (hash-table-p json)) '())
                           ((and (bonk/ai-string (gethash "delta" json))
                                 (not (gethash "thinking" json)))
                            (list (cons :delta (gethash "delta" json))))
                           ((equal (gethash "type" json) "metrics")
                            (let* ((data (gethash "data" json))
                                   (in (bonk/ai-number (bonk/ai-json-get data "input_tokens")))
                                   (out (bonk/ai-number (bonk/ai-json-get data "output_tokens"))))
                              (when (and in out)
                                (list (cons :timings
                                            (list in out
                                                  (or (bonk/ai-number (bonk/ai-json-get data "tokens_per_second")) 0)
                                                  (equal (bonk/ai-json-get data "usage_source")
                                                         "estimated")))))))
                           ((equal (gethash "type" json) "error")
                            (setf failed t)
                            (list (cons :error (format nil "Odysseus: ~A"
                                                       (or (bonk/ai-odysseus-error-text json payload)
                                                           "error")))))
                           (t '()))))))
            (t '())))))

(defmethod bonk/ai-backend-explain ((backend (eql :odysseus)) text status)
  (let ((said (find-if (lambda (line) (plusp (length line)))
                       (mapcar (lambda (line) (string-trim '(#\space #\return) line))
                               (uiop:split-string (or text "") :separator '(#\newline))))))
    (cond ((member status '(6 7 28 18 52 56)) (bonk/ai-odysseus-curl-problem status))
          (said (bonk/ai-clean said))
          (t (format nil "curl exited with ~A" status)))))

(defmethod bonk/ai-backend-cancel ((backend (eql :odysseus)) chat)
  ;; On Odysseus the answer goes on if the connection closes (it is saved when
  ;; it ends), so it is stopped there too.  That needs the id of the answer.
  (let ((remote (bonk/ai-chat-remote chat))
        (run (bonk/ai-chat-run chat)))
    (when remote
      (bt2:make-thread
       (lambda ()
         (ignore-errors
          (bonk/ai-odysseus-call "POST" (format nil "/api/chat/stop/~A" remote)
                                 :headers (and run (list (cons "X-Odysseus-Run-Id" run))))))
       :name "bonk-ai odysseus stop"))))

;;; --- conversations of the instance ------------------------------------------------------
(defun bonk/ai-odysseus-open-ids ()
  "The ids of the conversations of the instance that have a chat open here."
  (loop :for chat :in *bonk-ai-chats*
        :when (and (eq (bonk/ai-chat-backend chat) :odysseus) (bonk/ai-chat-remote chat))
          :collect (bonk/ai-chat-remote chat)))

(defun bonk/ai-odysseus-rows ()
  "The rows of the conversations of the instance that are not open here: ody
rows, stopped.  Only while the list shows all (a)."
  (when (and *bonk-ai-all* (bonk/ai-odysseus-url))
    (let ((open (bonk/ai-odysseus-open-ids)))
      (loop :for conversation :in *bonk-ai-odysseus-conversations*
            :unless (member (getf conversation :id) open :test #'equal)
              :collect (list :key (format nil "ody-conversation:~A" (getf conversation :id))
                             :remote t :odysseus t :kind "odysseus"
                             :name (getf conversation :name)
                             :model-name (or (getf conversation :model) "?")
                             :started (getf conversation :time)
                             :chat-status :stopped
                             :conversation conversation
                             :host (bonk/ai-odysseus-host))))))

(defun bonk/ai-odysseus-conversation-model (conversation)
  "The model of CONVERSATION among those of the instance, or one made from
what the conversation says."
  (or (find-if (lambda (model)
                 (and (equal (getf model :id) (getf conversation :model))
                      (equal (getf model :endpoint-id) (getf conversation :endpoint-id))))
               *bonk-ai-odysseus-models*)
      (list :odysseus t :id (or (getf conversation :model) "?")
            :endpoint-id (getf conversation :endpoint-id)
            :endpoint (or (getf conversation :endpoint) "")
            :name (or (getf conversation :model) "?")
            :key (format nil "ody-model:~A/~A" (getf conversation :endpoint-id) (getf conversation :model)))))

(defun bonk/ai-chat-replay (chat messages)
  "Writes MESSAGES ((ROLE . TEXT) ...) into the buffer of CHAT, as if they had
been said here, and opens the next question."
  (let ((buffer (bonk/ai-chat-buffer chat)))
    (with-point ((point (bonk/ai-chat-input chat) :left-inserting))
      (dolist (message messages)
        (if (equal (car message) "user")
            (bonk/ai-chat-insert point (format nil "~A~%~%" (cdr message)))
            (progn
              (bonk/ai-chat-heading point (bonk/ai-model-name chat) 'bonk-ai-busy-attribute)
              (bonk/ai-chat-insert point (format nil "~A~%~%" (cdr message)))
              (bonk/ai-chat-heading point "You" 'bonk-ai-title-attribute))))
      (bonk/ai-chat-seal chat point))
    (setf (bonk/ai-chat-history chat) (copy-list messages))
    (move-point (buffer-point buffer) (buffer-end-point buffer))))

(defun bonk/ai-odysseus-continue (row)
  "Opens a chat with the conversation of ROW (one of the instance): its last
messages are fetched and written in, and the next question goes on there."
  (let* ((conversation (getf row :conversation))
         (chat (bonk/ai-new-chat (bonk/ai-odysseus-conversation-model conversation))))
    (setf (bonk/ai-chat-name chat) (getf conversation :name)
          (bonk/ai-chat-named chat) t
          (bonk/ai-chat-remote chat) (getf conversation :id)
          (bonk/ai-chat-remote-model chat) (cons (getf conversation :endpoint-id)
                                                 (getf conversation :model))
          (bonk/ai-chat-status chat) :starting)
    (bonk/ai-local-changed)
    (call-background-job
     (lambda ()
       (handler-case (list t (bonk/ai-odysseus-history (getf conversation :id) :limit 100 :fresh t))
         (error (condition) (list nil (bonk/ai-clean (princ-to-string condition))))))
     (lambda (answer)
       (destructuring-bind (ok value) answer
         (when (and (bonk/ai-chat-live-p chat) (eq (bonk/ai-chat-status chat) :starting))
           (setf (bonk/ai-chat-status chat) :idle)
           (if ok
               (bonk/ai-chat-replay chat value)
               (setf (bonk/ai-chat-problem chat) value
                     (bonk/ai-chat-failed chat) t)))
         (unless ok (message "AI: ~A: ~A" (bonk/ai-chat-name chat) value))
         (bonk/ai-local-changed))))
    chat))

;;; --- a chat from anywhere ------------------------------------------------------
(define-command bonk-ai-odysseus-chat () ()
  "Opens the Odysseus chat used last, or starts one with its default model
(`*bonk-ai-odysseus-default-model*', or the first it offers) if none is
active: what `bonk-ai-chat' is for the local models.  If the models of the
instance are not known yet, they are asked for first, in the background."
  (let ((url (bonk/ai-odysseus-url))
        (chat (first (bonk/ai-active-chats nil :odysseus))))
    (cond ((null url)
           (message "AI: Odysseus has no address yet: M-x bonk-ai-odysseus-setup"))
          (chat (bonk/ai-show-chat chat))
          ((bonk/ai-odysseus-default-model)
           (bonk/ai-show-chat (bonk/ai-launch-local (bonk/ai-odysseus-default-model))))
          (t
           (message "AI: asking Odysseus at ~A for its models…" (bonk/ai-odysseus-host))
           (call-background-job
            (lambda () (bonk/ai-odysseus-probe :list t :url url))
            (lambda (answer)
              ;; The address changed meanwhile: this answer is about another instance.
              (when (equal url (bonk/ai-odysseus-url))
                (setf *bonk-ai-odysseus-status*
                      (list :state (getf answer :state) :text (getf answer :text)
                            :time (get-universal-time)))
                (when (member :models answer)
                  (setf *bonk-ai-odysseus-models* (getf answer :models)
                        *bonk-ai-odysseus-listed* (get-universal-time)))
                (bonk/ai-local-changed)
                (let ((model (bonk/ai-odysseus-default-model)))
                  (cond ((null model)
                         (message "AI: odysseus at ~A: ~A" (bonk/ai-odysseus-host)
                                  (if (eq (getf answer :state) :up)
                                      "it offers no model"
                                      (getf answer :text))))
                        ;; Opened meanwhile (the command run twice): that one.
                        ((first (bonk/ai-active-chats nil :odysseus))
                         (bonk/ai-show-chat (first (bonk/ai-active-chats nil :odysseus))))
                        (t (bonk/ai-show-chat (bonk/ai-launch-local model))))))))))))

;;; --- setting it up -------------------------------------------------------------------
(defun bonk/ai-odysseus-save (url token)
  "Saves URL and, if not NIL, TOKEN (:forget deletes the saved one) in
`*bonk-ai-odysseus-directory*', readable only by this user."
  (let ((directory *bonk-ai-odysseus-directory*))
    (ensure-directories-exist directory)
    (bonk/ai-private directory)
    (with-open-file (out (bonk/ai-odysseus-file "odysseus-url") :direction :output
                                                                :if-exists :supersede)
      (write-line url out))
    (cond ((eq token :forget)
           (ignore-errors (delete-file *bonk-ai-odysseus-token-file*)))
          (token
           (ensure-directories-exist *bonk-ai-odysseus-token-file*)
           (with-open-file (out *bonk-ai-odysseus-token-file* :direction :output
                                                               :if-exists :supersede)
             (bonk/ai-private *bonk-ai-odysseus-token-file*)
             (write-line token out))))))

(defun bonk/ai-http-url-p (url)
  "Is URL an http:// or https:// address with a host?"
  (and (stringp url)
       (some (lambda (scheme)
               (and (uiop:string-prefix-p scheme url) (< (length scheme) (length url))))
             '("http://" "https://"))))

(define-command bonk-ai-odysseus-setup () ()
  "Sets up the Odysseus instance once: asks its address (as copied from the
browser is fine) and its API token (if it needs one), saves them outside any
repository (`*bonk-ai-odysseus-directory*') and checks that it answers.  The
environment variables LEM_AI_ODYSSEUS_URL and LEM_AI_ODYSSEUS_TOKEN win over
what is saved here."
  (block setup
  (let* ((text (prompt-for-string "Odysseus address (like http://odysseus.lan:7011): "
                                  :initial-value (or (bonk/ai-odysseus-url) "http://")))
         (url (bonk/ai-odysseus-clean-url text)))
    (unless (bonk/ai-http-url-p url)
      (message "AI: that is not an http:// or https:// address")
      (return-from setup))
    (let* ((saved (probe-file *bonk-ai-odysseus-token-file*))
           (answer (string-trim '(#\space #\tab)
                                (prompt-for-string
                                 (format nil "API token (shown as you type; empty: ~:[none~;keep the saved one~]~:[~;, - forgets it~]): "
                                         saved saved)
                                 :history-symbol 'bonk-ai-odysseus-token)))
           (token (cond ((string= answer "") nil)
                        ((string= answer "-") :forget)
                        (t answer))))
      (when (and (stringp token) (find-if (lambda (c) (< (char-code c) 32)) token))
        (message "AI: that token has a control character")
        (return-from setup))
      (handler-case (bonk/ai-odysseus-save url token)
        (error (condition)
          (message "AI: could not save: ~A" condition)
          (return-from setup)))
      (let ((environment (bonk/ai-odysseus-clean-url (uiop:getenv "LEM_AI_ODYSSEUS_URL"))))
        (setf *bonk-ai-odysseus-url* (or environment url)
              *bonk-ai-odysseus-status* nil
              *bonk-ai-odysseus-models* '()
              *bonk-ai-odysseus-conversations* '()
              *bonk-ai-odysseus-listed* 0)
        (message "AI: saved~@[; LEM_AI_ODYSSEUS_URL (~A) wins over it~]. Checking ~A…"
                 (and environment (not (equal environment url)) (bonk/ai-odysseus-host environment))
                 (bonk/ai-odysseus-host url))
        (let ((target (bonk/ai-odysseus-url)))
          (call-background-job
           (lambda () (bonk/ai-odysseus-probe :list t :url target))
           (lambda (answer)
             (when (equal target (bonk/ai-odysseus-url))
               (setf *bonk-ai-odysseus-status*
                     (list :state (getf answer :state) :text (getf answer :text)
                           :time (get-universal-time)))
               (when (member :models answer)
                 (setf *bonk-ai-odysseus-models* (getf answer :models)
                       *bonk-ai-odysseus-listed* (get-universal-time))))
             (message "AI: Odysseus at ~A: ~A~:[~; (saved anyway; the panel keeps checking)~]"
                      (bonk/ai-odysseus-host target) (getf answer :text)
                      (not (eq (getf answer :state) :up)))
             (bonk/ai-local-changed)))))))))
