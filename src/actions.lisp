;;;; actions.lisp
;;;;
;;;; The commands that change something: new, stop, remove, respawn, model.

(in-package :lem-user)

;;; All of them take the same path: the editor thread asks what it needs and
;;; starts `claude ...' in a background thread; on return, whatever the CLI
;;; said is painted under the header (green if it exited with 0, red if not)
;;; and the list is refreshed.  The panel does not interpret the answer or
;;; retry with more options: if `claude rm' refuses, it shows why and stops.
(defun bonk/claude-output-lines (output successp)
  "The non-empty lines of OUTPUT, cleaned.  If the command went well
(SUCCESSP) the indented lines are dropped (the list of commands `claude --bg'
appends, which here are keys) and at most three remain; if it failed,
everything, up to eight."
  (let* ((raw (remove-if (lambda (line)
                           (or (string= "" (string-trim " " line))
                               (and successp (char= #\Space (char line 0)))))
                         (uiop:split-string output :separator '(#\newline))))
         (lines (mapcar (lambda (line)
                          (bonk/claude-mask (string-trim " " (bonk/claude-clean line))))
                        raw)))
    (subseq lines 0 (min (if successp 3 8) (length lines)))))

(defun bonk/claude-action (label arguments &key directory after)
  "Runs `claude ARGUMENTS' in a background thread (in DIRECTORY, if given) and
paints the result as a notice, headed by LABEL.  AFTER, if given, is called in
the editor thread with the exit code and the output."
  (setf *bonk-claude-notice*
        (cons 'bonk-claude-dim-attribute (list (format nil "~A…" label))))
  (bonk/claude-paint-list)
  (call-background-job
   (lambda ()
     (handler-case
         (multiple-value-bind (output code)
             (bonk/claude-run arguments :directory directory :with-errors t
                                        :timeout *bonk-claude-action-timeout*)
           (list code output))
       (error (condition)
         (list -1 (princ-to-string condition)))))
   (lambda (answer)
     (destructuring-bind (code output) answer
       (let ((lines (bonk/claude-output-lines output (eql code 0))))
         (setf *bonk-claude-notice*
               (cons (if (eql code 0) 'bonk-claude-busy-attribute 'bonk-claude-error-attribute)
                     (cons (format nil "~A: ~A" label
                                   (cond ((eql code 0) (if lines "done" "done (no answer)"))
                                         ((eql code 127)
                                          (format nil "cannot find `~A' in the PATH"
                                                  *bonk-claude-program*))
                                         ((eql code 124)
                                          (format nil "claude took more than ~D s"
                                                  *bonk-claude-action-timeout*))
                                         (t (format nil "claude exited with code ~A" code))))
                           lines))))
       (when (bonk/claude-live-buffer *bonk-claude-buffer*)
         (ignore-errors (bonk/claude-paint-list))
         (bonk/claude-refresh)
         (redraw-display))
       (when after
         (funcall after code output))))))

(defun bonk/claude-background-row (verb)
  "The row under the cursor if it is a background session with an id; if not,
says why VERB (a word for the action) does not apply there and returns NIL."
  (let ((row (bonk/claude-current-row)))
    (cond ((or (null row) (getf row :scope))
           (message "Claude: no session under the cursor")
           nil)
          ((not (and (equal (getf row :kind) "background") (getf row :id)))
           (message "Claude: ~A only works on background sessions; ~A is ~A"
                    verb (getf row :name)
                    (if (equal (getf row :kind) "interactive")
                        "interactive (close it in its own terminal)"
                        (or (getf row :kind) "of an unknown kind")))
           nil)
          (t row))))

(define-command bonk-claude-stop () ()
  "Stops the background session under the cursor (`claude stop').  Asks
first.  The conversation is kept: Enter or R open it again."
  (alexandria:when-let ((row (bonk/claude-background-row "stop")))
    (cond ((null (getf row :pid))
           (message "Claude: ~A is already stopped" (getf row :name)))
          ((prompt-for-y-or-n-p (format nil "Stop ~A (~A, ~A)?" (getf row :name)
                                        (getf row :id) (bonk/claude-state row)))
           (bonk/claude-action (format nil "stop ~A" (getf row :name))
                               (list "stop" (getf row :id)))))))

(define-command bonk-claude-remove () ()
  "Removes the background session under the cursor from the list (`claude rm').
Asks first.  It never passes --discard-unpushed or --force-remove-worktree:
if `claude rm' refuses, what it says is shown."
  (alexandria:when-let ((row (bonk/claude-background-row "remove")))
    (when (prompt-for-y-or-n-p
           (format nil "Remove ~A (~A, ~A) from the list~:[~;, stopping it~]?" (getf row :name)
                   (getf row :id) (bonk/claude-state row) (getf row :pid)))
      (bonk/claude-action (format nil "remove ~A" (getf row :name))
                          (list "rm" (getf row :id))))))

(define-command bonk-claude-respawn () ()
  "Respawns the background session under the cursor (`claude respawn').
Asks first only if the session is in the middle of something (working or waiting)."
  (alexandria:when-let ((row (bonk/claude-background-row "respawn")))
    (when (or (not (member (getf row :status) '("busy" "waiting") :test #'equal))
              (prompt-for-y-or-n-p
               (format nil "~A is in the middle of something (~A). Respawn it?" (getf row :name)
                       (bonk/claude-state row))))
      (bonk/claude-action (format nil "respawn ~A" (getf row :name))
                          (list "respawn" (getf row :id))))))

;; Changing the model.  The CLI does not change the model of a background
;; session from outside: each one keeps the options it was born with, and
;; `claude --bg --resume <session> --model M' answers that it "keeps its own
;; saved options" and starts a COPY (another id, the same conversation, the new
;; model), idle until you write to it.  That is what m does, and its form says
;; so.  To change it in the same session: Enter and `/model' inside.
(defun bonk/claude-model-field (choices)
  "The field to pick a model from CHOICES, starting on `*bonk-claude-default-model*'
if it is one of them."
  (make-bonk-claude-field :key :model :label "Model" :kind :choice
                          :choices choices
                          :value (if (member *bonk-claude-default-model* choices :test #'equal)
                                     *bonk-claude-default-model*
                                     (first choices))))

(defun bonk/claude-copy-with-model (row form)
  (let ((model (bonk/claude-form-value form :model)))
    (bonk/claude-action
     (format nil "copy of ~A with ~A" (getf row :name) model)
     (list "--bg" "--resume" (getf row :session-id) "--model" model)
     ;; From the directory of the session: `--resume' looks for the
     ;; conversation in the project of the current directory.
     :directory (getf row :cwd))))

(define-command bonk-claude-model () ()
  "Opens a copy of the background session under the cursor with another model
(`claude --bg --resume <session> --model M').  The original is left alone."
  (alexandria:when-let ((row (bonk/claude-background-row "model change")))
    (if (null (getf row :session-id))
        (message "Claude: the CLI does not give the conversation id of ~A" (getf row :name))
        (bonk/claude-open-form
         (make-bonk-claude-form
          :title (format nil "Copy ~A with another model" (getf row :name))
          :note "This starts a COPY (another id, the same conversation); the original is unchanged."
          ;; "default" is not offered: the copy would keep the model it has.
          :fields (list (bonk/claude-model-field *bonk-claude-models*)
                        (make-bonk-claude-field :label "Start the copy" :kind :button))
          :on-start (lambda (form) (bonk/claude-copy-with-model row form)))))))

(defun bonk/claude-offer-trust (directory)
  "After a \"Workspace not trusted\": offers to open `claude' in DIRECTORY, in a
Lem terminal, so that you accept the trust question there yourself."
  (when (and (eq (current-buffer) (bonk/claude-live-buffer *bonk-claude-buffer*))
             (not (active-prompt-window))
             (prompt-for-y-or-n-p
              (format nil "~A is not trusted. Open claude there so you can accept it?"
                      (bonk/claude-short-path directory 40))))
    ;; `sh -c' only for the cd: the directory and the program go as arguments
    ;; ($1 and $2), not pasted into the text of the command.
    (bonk/claude-open-terminal "*claude: trust*" "/bin/sh"
                               (list "sh" "-c" "cd \"$1\" && exec \"$2\"" "sh"
                                     directory *bonk-claude-program*)
                               nil)))

(defun bonk/claude-start-session (form)
  "Starts `claude --bg' with what FORM says."
  (let ((directory (bonk/claude-form-value form :directory))
        (model (bonk/claude-form-value form :model))
        (mode (bonk/claude-form-value form :permission-mode)))
    (bonk/claude-action
     (format nil "new session in ~A with ~A" (bonk/claude-short-path directory 40)
             (or model "the default model"))
     (append (list "--bg")
             (and model (list "--model" model))
             (and mode (list "--permission-mode" mode))
             ;; `--' so that a prompt starting with a dash is not taken for an
             ;; option.
             (list "--" (bonk/claude-form-value form :prompt)))
     :directory directory
     :after (lambda (code output)
              (when (and (not (eql code 0))
                         (search "not trusted" output :test #'char-equal))
                (bonk/claude-offer-trust directory))))))

(define-command bonk-claude-new () ()
  "New background session: opens a form with the folder (by default, the
project of the buffer the panel was opened from), the prompt, the model and the
permission mode, with the cursor on the prompt."
  (bonk/claude-open-form
   (make-bonk-claude-form
    :title "New background session"
    :fields (list (make-bonk-claude-field
                   :key :directory :label "Folder" :kind :directory
                   :value (or *bonk-claude-origin-project*
                              *bonk-claude-origin-directory*
                              (namestring (user-homedir-pathname))))
                  (make-bonk-claude-field :key :prompt :label "Prompt" :kind :text
                                          :value "" :required t)
                  (bonk/claude-model-field (cons nil *bonk-claude-models*))
                  (make-bonk-claude-field :key :permission-mode :label "Permissions"
                                          :kind :choice
                                          :choices (cons nil *bonk-claude-permission-modes*))
                  (make-bonk-claude-field :label "Start the session" :kind :button))
    :cursor 1                           ; on the prompt
    :on-start #'bonk/claude-start-session)))
