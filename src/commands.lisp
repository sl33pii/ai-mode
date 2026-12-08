;;;; commands.lisp
;;;;
;;;; The commands that change nothing outside Lem: opening and closing the panel,
;;;; moving, filtering, sorting, and entering a session.

(in-package :lem-user)

(define-command bonk-claude () ()
  "Opens the Claude Code sessions panel."
  (unless (eq (current-buffer) (bonk/claude-live-buffer *bonk-claude-buffer*))
    ;; Where we come from: for the definitions of the project, for the default
    ;; directory of a new session, and to go back with q.
    (setf *bonk-claude-origin-directory* (ignore-errors (buffer-directory (current-buffer)))
          ;; `bonk/project-root' is a helper of the author's own init.lisp;
          ;; without it, the root Lem finds is used.
          *bonk-claude-origin-project* (ignore-errors
                                        (namestring
                                         (if (fboundp 'bonk/project-root)
                                             (funcall 'bonk/project-root (buffer-directory))
                                             (lem-core/commands/project:find-root
                                              (buffer-directory)))))
          *bonk-claude-previous-buffer* (current-buffer)))
  (switch-to-buffer (bonk/claude-buffer))
  (bonk/claude-open-windows)
  (bonk/claude-paint-list)
  (bonk/claude-start-timer)
  (bonk/claude-refresh))

(define-command bonk-claude-quit () ()
  "Closes the panel and goes back to the previous buffer."
  (bonk/claude-stop-timer)
  (bonk/claude-close-windows)
  (let ((previous (bonk/claude-live-buffer *bonk-claude-previous-buffer*))
        (panel (bonk/claude-live-buffer *bonk-claude-buffer*)))
    (when (and previous (not (eq previous panel)))
      (switch-to-buffer previous))
    (when panel
      (bury-buffer panel))))

(defun bonk/claude-move (function)
  "Moves the cursor to the selectable row FUNCTION says; it receives the list
of selectable lines and the current line and returns the target line."
  (let* ((buffer (bonk/claude-buffer))
         (point (buffer-point buffer))
         (lines (mapcar #'car (bonk/claude-selectable)))
         (target (and lines (funcall function lines (line-number-at-point point)))))
    (when target
      (move-to-line point target)
      (line-start point))))

(define-command bonk-claude-next () ()
  "Next row."
  (bonk/claude-move (lambda (lines current)
                      (or (find-if (lambda (line) (< current line)) lines)
                          (first (last lines))))))

(define-command bonk-claude-previous () ()
  "Previous row."
  (bonk/claude-move (lambda (lines current)
                      (or (find-if (lambda (line) (< line current)) lines :from-end t)
                          (first lines)))))

(define-command bonk-claude-first () ()
  "First row."
  (bonk/claude-move (lambda (lines current) (declare (ignore current)) (first lines)))
  ;; All the way up, so that the header shows too.
  (alexandria:when-let ((window (bonk/claude-list-window)))
    (move-point (window-view-point window) (buffer-start-point (bonk/claude-buffer)))))

(define-command bonk-claude-last () ()
  "Last row."
  (bonk/claude-move (lambda (lines current) (declare (ignore current)) (first (last lines)))))

(define-command bonk-claude-refresh-now () ()
  "Refreshes the list now and clears the notice of the last action."
  (setf *bonk-claude-notice* nil)
  (bonk/claude-refresh)
  (message "Claude: refreshing…"))

(define-command bonk-claude-toggle-all () ()
  "Toggles between only the active sessions and all (finished ones too)."
  (setf *bonk-claude-all* (not *bonk-claude-all*))
  (bonk/claude-refresh))

(define-command bonk-claude-cycle-sort () ()
  "Changes the order: state, age (newest first), name, project."
  (let ((orders '(:state :age :name :project)))
    (setf *bonk-claude-sort*
          (or (second (member *bonk-claude-sort* orders)) (first orders))))
  (bonk/claude-paint-list))

(define-command bonk-claude-filter () ()
  "Filters the rows by text (name, project, state).  Empty clears the filter."
  (let ((text (prompt-for-string "Filter (empty clears it): ")))
    (setf *bonk-claude-filter* (and (plusp (length text)) text)))
  (bonk/claude-paint-list)
  (setf *bonk-claude-detail-key* :stale))

(define-command bonk-claude-toggle-detail () ()
  "Hides or shows the detail column."
  (setf *bonk-claude-detail-on* (not *bonk-claude-detail-on*))
  (bonk/claude-open-windows)
  (bonk/claude-paint-list)
  (setf *bonk-claude-detail-key* :stale))

(define-command bonk-claude-toggle-view () ()
  "Toggles between the sessions and the agent definitions."
  (setf *bonk-claude-view* (if (eq *bonk-claude-view* :sessions) :definitions :sessions)
        *bonk-claude-filter* nil)
  (bonk/claude-open-windows)             ; the bar may change height
  (bonk/claude-paint-help)
  (bonk/claude-paint-list)
  (bonk-claude-first)
  (setf *bonk-claude-detail-key* :stale))

(defun bonk/claude-scroll-detail (direction)
  "Moves the detail half a page: towards the oldest if DIRECTION is 1."
  (alexandria:when-let ((window (bonk/claude-detail-window)))
    (let ((half (max 1 (floor (window-height window) 2))))
      ;; In a file (read from the top) K goes up and J down; in a
      ;; conversation (the end is shown) K goes back in time.
      (incf *bonk-claude-detail-offset*
            (* half direction (if (getf *bonk-claude-detail-plan* :top) -1 1))))
    (bonk/claude-paint-detail)))

(define-command bonk-claude-detail-up () ()
  "Scrolls the detail up half a page."
  (bonk/claude-scroll-detail 1))

(define-command bonk-claude-detail-down () ()
  "Scrolls the detail down half a page."
  (bonk/claude-scroll-detail -1))

(define-command bonk-claude-enter () ()
  "In the definitions, opens the .md.  In the sessions, enters the session:
jumps to its Lem terminal if it already has one; if it is a background
session, opens `claude attach' in a new terminal; if it is interactive and
lives in a terminal outside Lem, says so and opens nothing (opening it here
would be a second copy of a live conversation)."
  (let* ((row (bonk/claude-current-row))
         (buffer (and row (not (getf row :scope)) (bonk/claude-session-buffer row))))
    (cond ((null row)
           (message "Claude: no row under the cursor"))
          ((getf row :scope)
           (find-file (getf row :key)))
          (buffer
           (bonk/claude-show-session-buffer buffer))
          ((and (equal (getf row :kind) "background") (getf row :id))
           (let ((stopped (null (getf row :pid))))
             (bonk/claude-attach row)
             (message "Claude: ~A~:[~; (it was stopped: attach wakes it up)~] · C-z detaches · run bonk-claude to come back"
                      (getf row :name) stopped)))
          ((equal (getf row :kind) "interactive")
           (message "Claude: ~A lives in a terminal outside Lem~@[ (pid ~D)~]: it cannot be entered from here"
                    (getf row :name) (getf row :pid)))
          (t
           (message "Claude: no way to enter a session of kind ~A" (getf row :kind))))))
