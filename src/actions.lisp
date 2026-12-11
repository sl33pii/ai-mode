;;;; actions.lisp
;;;;
;;;; The commands that change something: new, stop, remove, respawn, model.

(in-package :lem-user)

;;; All of them take the same path: the editor thread asks what it needs and
;;; starts `claude ...' in a background thread; on return, whatever the CLI
;;; said is painted under the header (green if it exited with 0, red if not)
;;; and the list is refreshed.  The panel does not interpret the answer or
;;; retry with more options: if `claude rm' refuses, it shows why and stops.
(defun bonk/ai-output-lines (output successp)
  "The non-empty lines of OUTPUT, cleaned.  If the command went well
(SUCCESSP) the indented lines are dropped (the list of commands `claude --bg'
appends, which here are keys) and at most three remain; if it failed,
everything, up to eight."
  (let* ((raw (remove-if (lambda (line)
                           (or (string= "" (string-trim " " line))
                               (and successp (char= #\Space (char line 0)))))
                         (uiop:split-string output :separator '(#\newline))))
         (lines (mapcar (lambda (line)
                          (bonk/ai-mask (string-trim " " (bonk/ai-clean line))))
                        raw)))
    (subseq lines 0 (min (if successp 3 8) (length lines)))))

(defun bonk/ai-action (label arguments &key directory after)
  "Runs `claude ARGUMENTS' in a background thread (in DIRECTORY, if given) and
paints the result as a notice, headed by LABEL.  AFTER, if given, is called in
the editor thread with the exit code and the output."
  (setf *bonk-ai-notice*
        (cons 'bonk-ai-dim-attribute (list (format nil "~A…" label))))
  (bonk/ai-paint-list)
  (call-background-job
   (lambda ()
     (handler-case
         (multiple-value-bind (output code)
             (bonk/ai-claude-run arguments :directory directory :with-errors t
                                        :timeout *bonk-ai-action-timeout*)
           (list code output))
       (error (condition)
         (list -1 (princ-to-string condition)))))
   (lambda (answer)
     (destructuring-bind (code output) answer
       (let ((lines (bonk/ai-output-lines output (eql code 0))))
         (setf *bonk-ai-notice*
               (cons (if (eql code 0) 'bonk-ai-busy-attribute 'bonk-ai-error-attribute)
                     (cons (format nil "~A: ~A" label
                                   (cond ((eql code 0) (if lines "done" "done (no answer)"))
                                         ((eql code 127)
                                          (format nil "cannot find `~A' in the PATH"
                                                  *bonk-ai-claude-program*))
                                         ((eql code 124)
                                          (format nil "claude took more than ~D s"
                                                  *bonk-ai-action-timeout*))
                                         (t (format nil "claude exited with code ~A" code))))
                           lines))))
       (when (bonk/ai-live-buffer *bonk-ai-buffer*)
         (ignore-errors (bonk/ai-paint-list))
         (bonk/ai-refresh)
         (redraw-display))
       (when after
         (funcall after code output))))))

(defun bonk/ai-background-row (verb)
  "The row under the cursor if it is a background session with an id; if not,
says why VERB (a word for the action) does not apply there and returns NIL."
  (let ((row (bonk/ai-current-row)))
    (cond ((or (null row) (getf row :scope))
           (message "AI: no session under the cursor")
           nil)
          ((not (and (equal (getf row :kind) "background") (getf row :id)))
           (message "AI: ~A only works on background sessions; ~A is ~A"
                    verb (getf row :name)
                    (if (equal (getf row :kind) "interactive")
                        "interactive (close it in its own terminal)"
                        (or (getf row :kind) "of an unknown kind")))
           nil)
          (t row))))

(defun bonk/ai-row-chat ()
  "The local session under the cursor, or NIL."
  (let ((row (bonk/ai-current-row)))
    (and row (getf row :local) (getf row :chat))))

(define-command bonk-ai-stop () ()
  "Stops the session under the cursor, asking first.  A background Claude Code
session: `claude stop'; the conversation is kept, and Enter or R open it again.
A local one: it ends (its chat stays), and its model's server stops if no
other session uses it."
  (alexandria:if-let ((chat (bonk/ai-row-chat)))
    (cond ((eq (bonk/ai-chat-status chat) :stopped)
           (message "AI: ~A has already ended" (bonk/ai-chat-name chat)))
          ((prompt-for-y-or-n-p
            (format nil "End ~A (local, ~A)?~:[~; The ~A server stops: no other session uses it.~]"
                    (bonk/ai-chat-name chat) (bonk/ai-model-name chat)
                    (let ((id (getf (bonk/ai-chat-model chat) :id)))
                      (and *bonk-ai-server*
                           (string= id (getf (bonk/ai-server-model *bonk-ai-server*) :id))
                           (= 1 (length (bonk/ai-active-chats id)))))
                    (bonk/ai-model-name chat)))
           (bonk/ai-chat-end chat)))
    (bonk/ai-stop-claude)))

(defun bonk/ai-stop-claude ()
  (alexandria:when-let ((row (bonk/ai-background-row "stop")))
    (cond ((null (getf row :pid))
           (message "AI: ~A is already stopped" (getf row :name)))
          ((prompt-for-y-or-n-p (format nil "Stop ~A (~A, ~A)?" (getf row :name)
                                        (getf row :id) (bonk/ai-state row)))
           (bonk/ai-action (format nil "stop ~A" (getf row :name))
                               (list "stop" (getf row :id)))))))

(define-command bonk-ai-remove () ()
  "Removes the session under the cursor from the list, asking first.  A
background Claude Code session: `claude rm', never with --discard-unpushed or
--force-remove-worktree (if it refuses, what it says is shown).  A local one:
its chat is closed and its conversation forgotten."
  (alexandria:if-let ((chat (bonk/ai-row-chat)))
    (when (prompt-for-y-or-n-p (format nil "Close ~A (local, ~A) and forget its conversation?"
                                       (bonk/ai-chat-name chat) (bonk/ai-model-name chat)))
      (when (bonk/ai-chat-live-p chat)
        (delete-buffer (bonk/ai-chat-buffer chat))))
    (bonk/ai-remove-claude)))

(defun bonk/ai-remove-claude ()
  (alexandria:when-let ((row (bonk/ai-background-row "remove")))
    (when (prompt-for-y-or-n-p
           (format nil "Remove ~A (~A, ~A) from the list~:[~;, stopping it~]?" (getf row :name)
                   (getf row :id) (bonk/ai-state row) (getf row :pid)))
      (bonk/ai-action (format nil "remove ~A" (getf row :name))
                          (list "rm" (getf row :id))))))

(define-command bonk-ai-respawn () ()
  "Respawns the session under the cursor.  A background Claude Code session:
`claude respawn', asking first only if it is in the middle of something
(working or waiting).  A local one that ended or could not get its server:
wakes it up, starting its server."
  (alexandria:if-let ((chat (bonk/ai-row-chat)))
    (cond ((member (bonk/ai-chat-status chat) '(:starting :working))
           (message "AI: ~A is ~(~A~)" (bonk/ai-chat-name chat) (bonk/ai-state (bonk/ai-current-row))))
          ((and (eq (bonk/ai-chat-status chat) :idle) (not (bonk/ai-chat-failed chat)))
           (message "AI: ~A is already active" (bonk/ai-chat-name chat)))
          (t (bonk/ai-chat-connect chat)))
    (bonk/ai-respawn-claude)))

(defun bonk/ai-respawn-claude ()
  (alexandria:when-let ((row (bonk/ai-background-row "respawn")))
    (when (or (not (member (getf row :status) '("busy" "waiting") :test #'equal))
              (prompt-for-y-or-n-p
               (format nil "~A is in the middle of something (~A). Respawn it?" (getf row :name)
                       (bonk/ai-state row))))
      (bonk/ai-action (format nil "respawn ~A" (getf row :name))
                          (list "respawn" (getf row :id))))))

;; Changing the model.  The CLI does not change the model of a background
;; session from outside: each one keeps the options it was born with, and
;; `claude --bg --resume <session> --model M' answers that it "keeps its own
;; saved options" and starts a COPY (another id, the same conversation, the new
;; model), idle until you write to it.  That is what m does, and its form says
;; so.  To change it in the same session: Enter and `/model' inside.
(defun bonk/ai-model-field (choices)
  "The field to pick a model from CHOICES, starting on `*bonk-ai-default-model*'
if it is one of them."
  (make-bonk-ai-field :key :model :label "Model" :kind :choice
                          :choices choices
                          :value (if (member *bonk-ai-default-model* choices :test #'equal)
                                     *bonk-ai-default-model*
                                     (first choices))))

(defun bonk/ai-copy-with-model (row form)
  (let ((model (bonk/ai-form-value form :model)))
    (bonk/ai-action
     (format nil "copy of ~A with ~A" (getf row :name) model)
     (list "--bg" "--resume" (getf row :session-id) "--model" model)
     ;; From the directory of the session: `--resume' looks for the
     ;; conversation in the project of the current directory.
     :directory (getf row :cwd))))

(defun bonk/ai-local-choice (model)
  "How MODEL (a local one) is named among the choices of a form."
  (format nil "~A (local)" (getf model :name)))

(defun bonk/ai-choice-model (choice)
  "The local model a form CHOICE names, or NIL if it is a Claude model."
  (and choice
       (find choice (bonk/ai-local-models) :key #'bonk/ai-local-choice :test #'equal)))

(define-command bonk-ai-model () ()
  "Changes the model of the session under the cursor.  A background Claude
Code session: opens a copy with another model (`claude --bg --resume <session>
--model M'), leaving the original alone.  A local one: moves it to another
local model; the conversation goes on."
  (alexandria:if-let ((chat (bonk/ai-row-chat)))
    (let ((choices (mapcar #'bonk/ai-local-choice (bonk/ai-local-models))))
      (if (null (rest choices))
          (message "AI: there is no other local model in ~{~A~^:~}" *bonk-ai-model-path*)
          (bonk/ai-open-form
           (make-bonk-ai-form
            :title (format nil "Move ~A to another local model" (bonk/ai-chat-name chat))
            :note (format nil "The conversation goes on with the new model. The ~A server stops if no other session uses it."
                          (bonk/ai-model-name chat))
            :fields (list (make-bonk-ai-field :key :model :label "Model" :kind :choice
                                              :choices choices
                                              :value (bonk/ai-local-choice (bonk/ai-chat-model chat)))
                          (make-bonk-ai-field :label "Move it" :kind :button))
            :on-start (lambda (form)
                        (alexandria:when-let ((model (bonk/ai-choice-model
                                                      (bonk/ai-form-value form :model))))
                          (bonk/ai-chat-set-model chat model)))))))
    (bonk/ai-model-claude)))

(defun bonk/ai-model-claude ()
  (alexandria:when-let ((row (bonk/ai-background-row "model change")))
    (if (null (getf row :session-id))
        (message "AI: the CLI does not give the conversation id of ~A" (getf row :name))
        (bonk/ai-open-form
         (make-bonk-ai-form
          :title (format nil "Copy ~A with another model" (getf row :name))
          :note "This starts a COPY (another id, the same conversation); the original is unchanged."
          ;; "default" is not offered: the copy would keep the model it has.
          :fields (list (bonk/ai-model-field *bonk-ai-claude-models*)
                        (make-bonk-ai-field :label "Start the copy" :kind :button))
          :on-start (lambda (form) (bonk/ai-copy-with-model row form)))))))

(defun bonk/ai-offer-trust (directory)
  "After a \"Workspace not trusted\": offers to open `claude' in DIRECTORY, in a
Lem terminal, so that you accept the trust question there yourself."
  (when (and (eq (current-buffer) (bonk/ai-live-buffer *bonk-ai-buffer*))
             (not (active-prompt-window))
             (prompt-for-y-or-n-p
              (format nil "~A is not trusted. Open claude there so you can accept it?"
                      (bonk/ai-short-path directory 40))))
    ;; `sh -c' only for the cd: the directory and the program go as arguments
    ;; ($1 and $2), not pasted into the text of the command.
    (bonk/ai-open-terminal "*claude: trust*" "/bin/sh"
                               (list "sh" "-c" "cd \"$1\" && exec \"$2\"" "sh"
                                     directory *bonk-ai-claude-program*)
                               nil)))

(defun bonk/ai-start-session (form)
  "Starts `claude --bg' with what FORM says."
  (let ((directory (bonk/ai-form-value form :directory))
        (model (bonk/ai-form-value form :model))
        (mode (bonk/ai-form-value form :permission-mode)))
    (bonk/ai-action
     (format nil "new session in ~A with ~A" (bonk/ai-short-path directory 40)
             (or model "the default model"))
     (append (list "--bg")
             (and model (list "--model" model))
             (and mode (list "--permission-mode" mode))
             ;; `--' so that a prompt starting with a dash is not taken for an
             ;; option.
             (list "--" (bonk/ai-form-value form :prompt)))
     :directory directory
     :after (lambda (code output)
              (when (and (not (eql code 0))
                         (search "not trusted" output :test #'char-equal))
                (bonk/ai-offer-trust directory))))))

(defun bonk/ai-start-local (model form)
  "Launches a session with the local MODEL from what FORM says.  With a prompt
the panel stays, and the new row shows the server loading and the answer
coming in; without one, the empty chat opens."
  (let* ((prompt (bonk/ai-form-value form :prompt))
         (chat (bonk/ai-launch-local model prompt)))
    (if (string= prompt "")
        (bonk/ai-show-chat chat)
        (progn
          (setf *bonk-ai-notice*
                (cons 'bonk-ai-busy-attribute
                      (list (format nil "new local session with ~A: Enter opens its chat"
                                    (getf model :name)))))
          (bonk/ai-local-changed)))))

(defun bonk/ai-form-local-model (form)
  "The local model picked in FORM, or NIL."
  (bonk/ai-choice-model (bonk/ai-form-value form :model)))

(define-command bonk-ai-new () ()
  "New session: opens a form with the folder (by default, the project of the
buffer the panel was opened from), the prompt, the model and the permission
mode, with the cursor on the prompt.  The models are the Claude ones and the
local ones found in `*bonk-ai-model-path*'.  A Claude model starts a
background Claude Code session; a local one, a chat with it (its server starts
if it is not up), for which the folder and the permissions do not count and the
prompt may be empty."
  (bonk/ai-open-form
   (make-bonk-ai-form
    :title "New session"
    :note (lambda (form)
            (alexandria:when-let ((model (bonk/ai-form-local-model form)))
              (format nil "~A runs on this machine (~A). Folder and permissions do not count; without a prompt the chat opens empty."
                      (getf model :name) (bonk/ai-size-text (getf model :size)))))
    :fields (list (make-bonk-ai-field
                   :key :directory :label "Folder" :kind :directory
                   :value (or *bonk-ai-origin-project*
                              *bonk-ai-origin-directory*
                              (namestring (user-homedir-pathname))))
                  (make-bonk-ai-field :key :prompt :label "Prompt" :kind :text
                                      :value ""
                                      :required (lambda (form)
                                                  (null (bonk/ai-form-local-model form))))
                  (bonk/ai-model-field
                   (cons nil (append *bonk-ai-claude-models*
                                     (mapcar #'bonk/ai-local-choice (bonk/ai-local-models)))))
                  (make-bonk-ai-field :key :permission-mode :label "Permissions"
                                      :kind :choice
                                      :choices (cons nil *bonk-ai-permission-modes*))
                  (make-bonk-ai-field :label "Start the session" :kind :button))
    :cursor 1                           ; on the prompt
    :on-start (lambda (form)
                (alexandria:if-let ((model (bonk/ai-form-local-model form)))
                  (bonk/ai-start-local model form)
                  (bonk/ai-start-session form))))))
