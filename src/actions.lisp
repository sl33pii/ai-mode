;;;; actions.lisp
;;;;
;;;; The commands that change something: new, stop, remove, respawn, model; and
;;;; the two bridges between Odysseus and Claude Code: O asks Odysseus about a
;;;; Claude Code session, and from an Odysseus chat its last answer becomes the
;;;; prompt of a new Claude Code session (or is copied).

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
  "The chat session (local or Odysseus) under the cursor, or NIL."
  (let ((row (bonk/ai-current-row)))
    (and row (getf row :local) (getf row :chat))))

(defun bonk/ai-remote-row ()
  "The row under the cursor if it is a conversation saved on Odysseus (not
open here), or NIL."
  (let ((row (bonk/ai-current-row)))
    (and row (getf row :remote) row)))

(defun bonk/ai-chat-kind-words (chat)
  "How a chat is described in a question: (local, MODEL) or (Odysseus, MODEL)."
  (format nil "~:[local~;Odysseus~], ~A"
          (eq (bonk/ai-chat-backend chat) :odysseus) (bonk/ai-model-name chat)))

(define-command bonk-ai-stop () ()
  "Stops the session under the cursor, asking first.  A background Claude Code
session: `claude stop'; the conversation is kept, and Enter or R open it again.
A local one: it ends (its chat stays), and its model's server stops if no
other session uses it.  An Odysseus one: it ends; nothing is stopped there."
  (alexandria:if-let ((chat (bonk/ai-row-chat)))
    (cond ((eq (bonk/ai-chat-status chat) :stopped)
           (message "AI: ~A has already ended" (bonk/ai-chat-name chat)))
          ((eq (bonk/ai-chat-backend chat) :odysseus)
           (when (prompt-for-y-or-n-p
                  (format nil "End ~A (~A)? Its chat stays here and the conversation on the instance."
                          (bonk/ai-chat-name chat) (bonk/ai-chat-kind-words chat)))
             (bonk/ai-chat-end chat)))
          ((prompt-for-y-or-n-p
            (format nil "End ~A (local, ~A)?~:[~; The ~A server stops: no other session uses it.~]"
                    (bonk/ai-chat-name chat) (bonk/ai-model-name chat)
                    (let ((id (getf (bonk/ai-chat-model chat) :id)))
                      (and *bonk-ai-server*
                           (string= id (getf (bonk/ai-server-model *bonk-ai-server*) :id))
                           (= 1 (length (bonk/ai-active-chats id)))))
                    (bonk/ai-model-name chat)))
           (bonk/ai-chat-end chat)))
    (if (bonk/ai-remote-row)
        (message "AI: ~A is a conversation saved on Odysseus; nothing runs" (getf (bonk/ai-remote-row) :name))
        (bonk/ai-stop-claude))))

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
its chat is closed and its conversation forgotten.  An Odysseus one: its chat
is closed; the conversation stays on the instance (nothing is deleted there)."
  (alexandria:if-let ((chat (bonk/ai-row-chat)))
    (when (prompt-for-y-or-n-p
           (if (eq (bonk/ai-chat-backend chat) :odysseus)
               (format nil "Close ~A (~A)? The conversation stays on the instance (a lists it)."
                       (bonk/ai-chat-name chat) (bonk/ai-chat-kind-words chat))
               (format nil "Close ~A (local, ~A) and forget its conversation?"
                       (bonk/ai-chat-name chat) (bonk/ai-model-name chat))))
      (when (bonk/ai-chat-live-p chat)
        (delete-buffer (bonk/ai-chat-buffer chat))))
    (if (bonk/ai-remote-row)
        (message "AI: ~A lives on Odysseus; delete it there if you want it gone" (getf (bonk/ai-remote-row) :name))
        (bonk/ai-remove-claude))))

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
wakes it up, starting its server.  An Odysseus one: tries to reach it again;
a conversation saved there: opens it, like Enter."
  (alexandria:if-let ((chat (bonk/ai-row-chat)))
    (cond ((member (bonk/ai-chat-status chat) '(:starting :working))
           (message "AI: ~A is ~(~A~)" (bonk/ai-chat-name chat) (bonk/ai-state (bonk/ai-current-row))))
          ((and (eq (bonk/ai-chat-status chat) :idle) (not (bonk/ai-chat-failed chat)))
           (message "AI: ~A is already active" (bonk/ai-chat-name chat)))
          (t (bonk/ai-chat-connect chat)))
    (alexandria:if-let ((row (bonk/ai-remote-row)))
      (bonk/ai-show-chat (bonk/ai-odysseus-continue row))
      (bonk/ai-respawn-claude))))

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
  "The local or Odysseus model a form CHOICE names, or NIL if it is a Claude model."
  (and choice
       (or (find choice (bonk/ai-local-models) :key #'bonk/ai-local-choice :test #'equal)
           (find choice *bonk-ai-odysseus-models* :key #'bonk/ai-odysseus-choice :test #'equal))))

(define-command bonk-ai-model () ()
  "Changes the model of the session under the cursor.  A background Claude
Code session: opens a copy with another model (`claude --bg --resume <session>
--model M'), leaving the original alone.  A local one: moves it to another
local model; an Odysseus one, to another model of the instance.  The
conversation goes on."
  (alexandria:if-let ((chat (bonk/ai-row-chat)))
    (if (eq (bonk/ai-chat-backend chat) :odysseus)
        (bonk/ai-model-odysseus chat)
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
                              (bonk/ai-chat-set-model chat model))))))))
    (if (bonk/ai-remote-row)
        (message "AI: open ~A first (Enter); then m moves it" (getf (bonk/ai-remote-row) :name))
        (bonk/ai-model-claude))))

(defun bonk/ai-model-odysseus (chat)
  "The form of m for an Odysseus chat: another model of the instance."
  (let ((choices (mapcar #'bonk/ai-odysseus-choice *bonk-ai-odysseus-models*))
        (now (bonk/ai-odysseus-choice (bonk/ai-chat-model chat))))
    (if (null (remove now choices :test #'string=))
        (message "AI: Odysseus offers no other model (~A)" (bonk/ai-odysseus-status-text))
        (bonk/ai-open-form
         (make-bonk-ai-form
          :title (format nil "Move ~A to another model of Odysseus" (bonk/ai-chat-name chat))
          :note "The conversation goes on, on the instance, with the new model."
          :fields (list (make-bonk-ai-field :key :model :label "Model" :kind :choice
                                            :choices choices
                                            :value (if (member now choices :test #'string=)
                                                       now
                                                       (first choices)))
                        (make-bonk-ai-field :label "Move it" :kind :button))
          :on-start (lambda (form)
                      (alexandria:when-let ((model (bonk/ai-choice-model
                                                    (bonk/ai-form-value form :model))))
                        (bonk/ai-chat-set-model chat model))))))))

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
                      (list (format nil "new ~:[local~;Odysseus~] session with ~A: Enter opens its chat"
                                    (getf model :odysseus) (getf model :name)))))
          (bonk/ai-local-changed)))))

(defun bonk/ai-form-local-model (form)
  "The local model picked in FORM, or NIL."
  (bonk/ai-choice-model (bonk/ai-form-value form :model)))

(defun bonk/ai-open-new-form (&key (prompt "") extra-note (cursor 1))
  "Opens the form of n.  PROMPT fills its prompt; EXTRA-NOTE, if given, is a
line on what the form was opened with."
  (bonk/ai-open-form
   (make-bonk-ai-form
    :title "New session"
    :note (lambda (form)
            (let ((model-note
                    (alexandria:when-let ((model (bonk/ai-form-local-model form)))
                      (if (getf model :odysseus)
                          (format nil "~A runs on the Odysseus host ~A: the prompt goes there. Folder and permissions do not count; without a prompt the chat opens empty."
                                  (getf model :name) (bonk/ai-odysseus-host))
                          (format nil "~A runs on this machine (~A). Folder and permissions do not count; without a prompt the chat opens empty."
                                  (getf model :name) (bonk/ai-size-text (getf model :size)))))))
              (if (and extra-note model-note)
                  (format nil "~A ~A" extra-note model-note)
                  (or extra-note model-note))))
    :fields (list (make-bonk-ai-field
                   :key :directory :label "Folder" :kind :directory
                   :value (or *bonk-ai-origin-project*
                              *bonk-ai-origin-directory*
                              (namestring (user-homedir-pathname))))
                  (make-bonk-ai-field :key :prompt :label "Prompt" :kind :text
                                      :value prompt
                                      :required (lambda (form)
                                                  (null (bonk/ai-form-local-model form))))
                  (bonk/ai-model-field
                   (cons nil (append *bonk-ai-claude-models*
                                     (mapcar #'bonk/ai-local-choice (bonk/ai-local-models))
                                     ;; Odysseus' after the local ones (none without an address).
                                     (and (bonk/ai-odysseus-url)
                                          (mapcar #'bonk/ai-odysseus-choice *bonk-ai-odysseus-models*)))))
                  (make-bonk-ai-field :key :permission-mode :label "Permissions"
                                      :kind :choice
                                      :choices (cons nil *bonk-ai-permission-modes*))
                  (make-bonk-ai-field :label "Start the session" :kind :button))
    :cursor cursor
    :on-start (lambda (form)
                (alexandria:if-let ((model (bonk/ai-form-local-model form)))
                  (bonk/ai-start-local model form)
                  (bonk/ai-start-session form))))))

(define-command bonk-ai-new () ()
  "New session: opens a form with the folder (by default, the project of the
buffer the panel was opened from), the prompt, the model and the permission
mode, with the cursor on the prompt.  The models are the Claude ones and the
local ones found in `*bonk-ai-model-path*' (and, after them, those of
Odysseus).  A Claude model starts a background Claude Code session; a local
one, a chat with it (its server starts if it is not up), and one of Odysseus a
chat on the instance; for those the folder and the permissions do not count
and the prompt may be empty."
  (bonk/ai-open-new-form))

;;; --- Odysseus and Claude Code ------------------------------------------------------
;;; A: O on a Claude Code session asks Odysseus about it.  Its last messages
;;; (what the detail shows) go to the instance with a question; the form says
;;; how many, how much and where before anything is sent.
;;; B: in an Odysseus chat, C-c n opens the form of n with the last answer as
;;; the prompt, and C-c w copies it.  Nothing is sent to a running Claude Code
;;; session: you paste it there yourself.
(defun bonk/ai-ask-odysseus-text (row messages count question)
  "The message O sends: the last COUNT of MESSAGES of the Claude Code session
ROW as context, and QUESTION.  Cut from the oldest end if it is too long."
  (let* ((context (bonk/ai-transcript-context messages count))
         (room (- *bonk-ai-odysseus-max-message* (length question) 600))
         (context (if (< room (length context))
                      (concatenate 'string "[…] " (subseq context (- (length context) (max 0 room))))
                      context)))
    (format nil "Below are the last messages of a Claude Code session (\"~A\", in ~A). I would like a second opinion.~%~%<session>~%~A</session>~%~%~A"
            (getf row :name)
            ;; The real folder, with the home as ~ (the masks are only for the screen).
            (let ((cwd (or (getf row :cwd) "?"))
                  (home (string-right-trim "/" (uiop:native-namestring (user-homedir-pathname)))))
              (if (uiop:string-prefix-p home cwd) (concatenate 'string "~" (subseq cwd (length home))) cwd))
            context question)))

(defun bonk/ai-ask-odysseus-form (row messages)
  "The form of O for the Claude Code session ROW, whose MESSAGES were read."
  (let* ((choices (mapcar #'bonk/ai-odysseus-choice *bonk-ai-odysseus-models*))
         (default (bonk/ai-odysseus-default-model))
         (counts (remove-duplicates (list "4" (princ-to-string *bonk-ai-odysseus-context-messages*) "16" "32")
                                    :test #'string= :from-end t)))
    (flet ((count-of (form) (or (ignore-errors (parse-integer (bonk/ai-form-value form :count)))
                                *bonk-ai-odysseus-context-messages*)))
      (bonk/ai-open-form
       (make-bonk-ai-form
        :title (format nil "Ask Odysseus about ~A" (getf row :name))
        :note (lambda (form)
                (let ((text (bonk/ai-ask-odysseus-text row messages (count-of form)
                                                       (bonk/ai-form-value form :question))))
                  (format nil "Sends the last ~D message~:P of this Claude Code session and your question (~D characters in all) to the Odysseus host ~A, another machine. The answer comes in a new ody row."
                          (min (count-of form) (length messages)) (length text) (bonk/ai-odysseus-host))))
        :fields (list (make-bonk-ai-field :key :question :label "Question" :kind :text :value ""
                                          :required t)
                      (make-bonk-ai-field :key :count :label "Messages" :kind :choice
                                          :choices counts
                                          :value (princ-to-string *bonk-ai-odysseus-context-messages*))
                      (make-bonk-ai-field :key :model :label "Model" :kind :choice
                                          :choices choices
                                          :value (bonk/ai-odysseus-choice default))
                      (make-bonk-ai-field :label (format nil "Send to ~A" (bonk/ai-odysseus-host))
                                          :kind :button))
        :cursor 0
        :on-start (lambda (form)
                    (alexandria:when-let ((model (bonk/ai-choice-model (bonk/ai-form-value form :model))))
                      (let ((chat (bonk/ai-launch-local
                                   model
                                   (bonk/ai-ask-odysseus-text row messages (count-of form)
                                                              (bonk/ai-form-value form :question)))))
                        (setf (bonk/ai-chat-name chat)
                              (bonk/ai-chat-title (format nil "about ~A: ~A" (getf row :name)
                                                          (bonk/ai-form-value form :question)))
                              (bonk/ai-chat-named chat) t)
                        (setf *bonk-ai-notice*
                              (cons 'bonk-ai-busy-attribute
                                    (list (format nil "asked Odysseus (~A) about ~A: Enter on the new ody row opens its chat"
                                                  (bonk/ai-odysseus-host) (getf row :name)))))
                        (bonk/ai-local-changed)))))))))

(define-command bonk-ai-ask-odysseus () ()
  "On a Claude Code session: asks Odysseus about it.  A form takes the
question, how many of its last messages go along and the model, and says what
is sent and where; the answer comes in a new ody row."
  (let ((row (bonk/ai-current-row)))
    (cond ((null (bonk/ai-odysseus-url))
           (message "AI: Odysseus has no address: M-x bonk-ai-odysseus-setup"))
          ((or (null row) (getf row :scope) (getf row :local) (getf row :remote)
               (getf row :file) (getf row :ody-model))
           (message "AI: O asks Odysseus about a Claude Code session; put the cursor on one"))
          ((null (getf row :session-id))
           (message "AI: the CLI does not give the conversation id of ~A" (getf row :name)))
          ((null *bonk-ai-odysseus-models*)
           (message "AI: Odysseus has no model to offer yet (~A)" (bonk/ai-odysseus-status-text)))
          (t
           (call-background-job
            (lambda () (ignore-errors (getf (bonk/ai-transcript-read (getf row :session-id)) :messages)))
            (lambda (messages)
              (cond ((null messages)
                     (message "AI: cannot read the conversation of ~A" (getf row :name)))
                    ((not (eq (current-buffer) (bonk/ai-live-buffer *bonk-ai-buffer*)))
                     (message "AI: the panel was left; O again"))
                    (t (bonk/ai-ask-odysseus-form row messages)))))))))

(defun bonk/ai-last-answer (chat)
  "The last answer of CHAT, or NIL."
  (cdr (find "assistant" (bonk/ai-chat-history chat) :key #'car :test #'equal :from-end t)))

(defun bonk/ai-odysseus-chat-answer ()
  "The chat of this buffer and its last answer, if it is an Odysseus chat with
one; if not, says why and returns NIL."
  (alexandria:when-let ((chat (bonk/ai-current-chat)))
    (let ((answer (bonk/ai-last-answer chat)))
      (cond ((not (eq (bonk/ai-chat-backend chat) :odysseus))
             (message "AI: this works in an Odysseus chat") nil)
            ((null answer)
             (message "AI: no answer yet") nil)
            (t (values chat answer))))))

(define-command bonk-ai-chat-to-claude () ()
  "In an Odysseus chat: opens the panel and the form of n with the last answer
as the prompt, to start a Claude Code session from it (s starts it; nothing is
sent before)."
  (multiple-value-bind (chat answer) (bonk/ai-odysseus-chat-answer)
    (when chat
      (bonk-ai)
      (bonk/ai-open-new-form
       :prompt answer
       :extra-note (format nil "The prompt is the last answer of ~A (~D characters, from Odysseus); with a Claude model, s sends it to a new Claude Code session in the folder."
                           (bonk/ai-chat-name chat) (length answer))
       :cursor 2))))

(define-command bonk-ai-chat-copy-answer () ()
  "In an Odysseus chat: copies the last answer (kill ring and clipboard), to
paste it into a Claude Code session yourself."
  (multiple-value-bind (chat answer) (bonk/ai-odysseus-chat-answer)
    (when chat
      (copy-to-clipboard-with-killring answer)
      (message "AI: the last answer of ~A (~D characters) is copied; paste it where you want it"
               (bonk/ai-chat-name chat) (length answer)))))
