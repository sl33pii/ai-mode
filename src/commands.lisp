;;;; commands.lisp
;;;;
;;;; The commands that change nothing outside Lem: opening and closing the panel,
;;;; moving, filtering, sorting, and entering a session.

(in-package :lem-user)

(define-command bonk-ai () ()
  "Opens the Claude Code sessions panel."
  (unless (eq (current-buffer) (bonk/ai-live-buffer *bonk-ai-buffer*))
    ;; Where we come from: for the definitions of the project, for the default
    ;; directory of a new session, and to go back with q.
    (setf *bonk-ai-origin-directory* (ignore-errors (buffer-directory (current-buffer)))
          ;; `bonk/project-root' is a helper of the author's own init.lisp;
          ;; without it, the root Lem finds is used.
          *bonk-ai-origin-project* (ignore-errors
                                        (namestring
                                         (if (fboundp 'bonk/project-root)
                                             (funcall 'bonk/project-root (buffer-directory))
                                             (lem-core/commands/project:find-root
                                              (buffer-directory)))))
          *bonk-ai-previous-buffer* (current-buffer)))
  (switch-to-buffer (bonk/ai-buffer))
  (bonk/ai-open-windows)
  (bonk/ai-paint-list)
  (bonk/ai-start-timer)
  (bonk/ai-refresh))

(define-command bonk-ai-quit () ()
  "Closes the panel and goes back to the previous buffer."
  (bonk/ai-stop-timer)
  (bonk/ai-close-windows)
  (let ((previous (bonk/ai-live-buffer *bonk-ai-previous-buffer*))
        (panel (bonk/ai-live-buffer *bonk-ai-buffer*)))
    (when (and previous (not (eq previous panel)))
      (switch-to-buffer previous))
    (when panel
      (bury-buffer panel))))

(defun bonk/ai-move (function)
  "Moves the cursor to the selectable row FUNCTION says; it receives the list
of selectable lines and the current line and returns the target line."
  (let* ((buffer (bonk/ai-buffer))
         (point (buffer-point buffer))
         (lines (mapcar #'car (bonk/ai-selectable)))
         (target (and lines (funcall function lines (line-number-at-point point)))))
    (when target
      (move-to-line point target)
      (line-start point))))

(define-command bonk-ai-next () ()
  "Next row."
  (bonk/ai-move (lambda (lines current)
                      (or (find-if (lambda (line) (< current line)) lines)
                          (first (last lines))))))

(define-command bonk-ai-previous () ()
  "Previous row."
  (bonk/ai-move (lambda (lines current)
                      (or (find-if (lambda (line) (< line current)) lines :from-end t)
                          (first lines)))))

(define-command bonk-ai-first () ()
  "First row."
  (bonk/ai-move (lambda (lines current) (declare (ignore current)) (first lines)))
  ;; All the way up, so that the header shows too.
  (alexandria:when-let ((window (bonk/ai-list-window)))
    (move-point (window-view-point window) (buffer-start-point (bonk/ai-buffer)))))

(define-command bonk-ai-last () ()
  "Last row."
  (bonk/ai-move (lambda (lines current) (declare (ignore current)) (first (last lines)))))

(define-command bonk-ai-refresh-now () ()
  "Refreshes the list now (looking for local models again too) and clears the
notices of the last action and of the local server."
  (setf *bonk-ai-notice* nil
        *bonk-ai-server-note* nil)
  (bonk/ai-refresh)
  (bonk/ai-odysseus-refresh t)
  (message "AI: refreshing…"))

(define-command bonk-ai-toggle-all () ()
  "Toggles between only the active sessions and all (finished ones too)."
  (setf *bonk-ai-all* (not *bonk-ai-all*))
  (bonk/ai-refresh)
  ;; Odysseus' saved conversations are asked for only while all are shown.
  (bonk/ai-odysseus-refresh *bonk-ai-all*))

(define-command bonk-ai-cycle-sort () ()
  "Changes the order: state, age (newest first), name, project."
  (let ((orders '(:state :age :name :project)))
    (setf *bonk-ai-sort*
          (or (second (member *bonk-ai-sort* orders)) (first orders))))
  (bonk/ai-paint-list))

(define-command bonk-ai-filter () ()
  "Filters the rows by text (name, project, state).  Empty clears the filter."
  (let ((text (prompt-for-string "Filter (empty clears it): ")))
    (setf *bonk-ai-filter* (and (plusp (length text)) text)))
  (bonk/ai-paint-list)
  (setf *bonk-ai-detail-key* :stale))

(define-command bonk-ai-toggle-detail () ()
  "Hides or shows the detail column."
  (setf *bonk-ai-detail-on* (not *bonk-ai-detail-on*))
  (bonk/ai-open-windows)
  (bonk/ai-paint-list)
  (setf *bonk-ai-detail-key* :stale))

(define-command bonk-ai-toggle-view () ()
  "Goes round the views: sessions, agent definitions, local models."
  (setf *bonk-ai-view* (ecase *bonk-ai-view*
                         (:sessions :definitions)
                         (:definitions :models)
                         (:models :sessions))
        *bonk-ai-filter* nil)
  (bonk/ai-open-windows)             ; the bar may change height
  (bonk/ai-paint-help)
  (bonk/ai-paint-list)
  (bonk-ai-first)
  (setf *bonk-ai-detail-key* :stale))

(defun bonk/ai-scroll-detail (direction)
  "Moves the detail half a page: towards the oldest if DIRECTION is 1."
  (alexandria:when-let ((window (bonk/ai-detail-window)))
    (let ((half (max 1 (floor (window-height window) 2))))
      ;; In a file (read from the top) K goes up and J down; in a
      ;; conversation (the end is shown) K goes back in time.
      (incf *bonk-ai-detail-offset*
            (* half direction (if (getf *bonk-ai-detail-plan* :top) -1 1))))
    (bonk/ai-paint-detail)))

(define-command bonk-ai-detail-up () ()
  "Scrolls the detail up half a page."
  (bonk/ai-scroll-detail 1))

(define-command bonk-ai-detail-down () ()
  "Scrolls the detail down half a page."
  (bonk/ai-scroll-detail -1))

(define-command bonk-ai-enter () ()
  "In the definitions, opens the .md.  In the local models, launches a session
with the model under the cursor (its server starts) and opens its chat; on a
model of Odysseus, a chat with it.  In the sessions, enters the session: a
local or Odysseus one opens its chat; a conversation saved on Odysseus (shown
with a) opens a chat that goes on with it; a Claude Code one
jumps to its Lem terminal if it already has one; if it is a background
session, opens `claude attach' in a new terminal; if it is interactive and
lives in a terminal outside Lem, says so and opens nothing (opening it here
would be a second copy of a live conversation)."
  (let* ((row (bonk/ai-current-row))
         (buffer (and row (not (getf row :scope)) (not (getf row :file)) (not (getf row :local))
                      (not (getf row :ody-model)) (not (getf row :remote))
                      (bonk/ai-session-buffer row))))
    (cond ((null row)
           (message "AI: no row under the cursor"))
          ((getf row :scope)
           (find-file (getf row :key)))
          ((getf row :ody-model)
           (let ((model (find (getf row :key) *bonk-ai-odysseus-models*
                              :key (lambda (model) (getf model :key)) :test #'equal)))
             (if model
                 (progn (bonk/ai-show-chat (bonk/ai-launch-local model))
                        (message "AI: new chat with ~A on Odysseus (~A) · C-c C-c sends · run bonk-ai to come back"
                                 (getf model :name) (bonk/ai-odysseus-host)))
                 (message "AI: Odysseus no longer offers ~A" (getf row :name)))))
          ((getf row :remote)
           (bonk/ai-show-chat (bonk/ai-odysseus-continue row))
           (message "AI: ~A, from Odysseus (~A) · C-c C-c sends · run bonk-ai to come back"
                    (getf row :name) (bonk/ai-odysseus-host)))
          ((getf row :local)
           (let ((chat (getf row :chat)))
             (if (bonk/ai-chat-live-p chat)
                 (progn (bonk/ai-show-chat chat)
                        (message "AI: ~A · C-c C-c sends · run bonk-ai to come back"
                                 (bonk/ai-chat-name chat)))
                 (message "AI: that chat was closed"))))
          ((getf row :file)
           (let ((model (find (getf row :name) (bonk/ai-local-models)
                              :key (lambda (model) (getf model :name)) :test #'equal)))
             (if model
                 (progn (bonk/ai-show-chat (bonk/ai-launch-local model))
                        (message "AI: new chat with ~A · C-c C-c sends · run bonk-ai to come back"
                                 (getf model :name)))
                 (message "AI: ~A is no longer there" (getf row :name)))))
          (buffer
           (bonk/ai-show-session-buffer buffer))
          ((and (equal (getf row :kind) "background") (getf row :id))
           (let ((stopped (null (getf row :pid))))
             (bonk/ai-attach row)
             (message "AI: ~A~:[~; (it was stopped: attach wakes it up)~] · C-z detaches · run bonk-ai to come back"
                      (getf row :name) stopped)))
          ((equal (getf row :kind) "interactive")
           (message "AI: ~A lives in a terminal outside Lem~@[ (pid ~D)~]: it cannot be entered from here"
                    (getf row :name) (getf row :pid)))
          (t
           (message "AI: no way to enter a session of kind ~A" (getf row :kind))))))
