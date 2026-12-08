;;;; refresh.lisp
;;;;
;;;; What keeps the panel up to date: the refresh, its timers, and the hooks that
;;;; make the detail follow the cursor and close the windows on leaving.

(in-package :lem-user)

(defun bonk/claude-refresh ()
  "Fetches the list in another thread and paints it on return."
  (let ((generation (incf *bonk-claude-generation*))
        (all *bonk-claude-all*)
        (origin *bonk-claude-origin-directory*))
    (setf *bonk-claude-in-flight* (get-universal-time))
    (call-background-job
     (lambda ()
       ;; Both functions catch their errors: this always returns something.
       (list :result (bonk/claude-fetch-sessions all)
             :definitions (bonk/claude-fetch-definitions origin)))
     (lambda (answer)
       ;; An old answer does not overwrite a newer one.
       (when (= generation *bonk-claude-generation*)
         (setf *bonk-claude-in-flight* nil)
         (let ((result (getf answer :result)))
           (cond ((getf result :error)
                  ;; The last good rows are kept; the header says so.
                  (setf *bonk-claude-error* (getf result :error)))
                 (t
                  (setf *bonk-claude-error* nil
                        *bonk-claude-sessions* (getf result :sessions)
                        *bonk-claude-data-time* (get-universal-time)))))
         (setf *bonk-claude-definitions* (getf answer :definitions))
         (when (bonk/claude-live-buffer *bonk-claude-buffer*)
           (handler-case
               (progn
                 (bonk/claude-paint-list)
                 ;; The detail of the same row is refreshed too (the screen
                 ;; of a background session changes by itself).
                 (let ((same (equal (getf (bonk/claude-current-row) :key)
                                    *bonk-claude-detail-key*)))
                   (bonk/claude-request-detail same))
                 (redraw-display))
             (error (condition)
               (message "Claude: error while painting: ~A" condition)))))))))

(defun bonk/claude-tick ()
  "What the timer runs.  With the panel off screen it does nothing; with a
request in flight, it waits (unless it has been lost for 20 s)."
  (handler-case
   (when (bonk/claude-list-window)
     ;; The windows are put back on the way (the bar, after a key popup).
     (when (and (eq (current-buffer) *bonk-claude-buffer*)
                (not (active-prompt-window)))
       (bonk/claude-open-windows))
     (when (or (null *bonk-claude-in-flight*)
               (< 20 (- (get-universal-time) *bonk-claude-in-flight*)))
       (bonk/claude-refresh)))
    (error (condition)
      (message "Claude: error while refreshing: ~A" condition))))

(defun bonk/claude-start-timer ()
  (unless *bonk-claude-timer*
    (setf *bonk-claude-timer*
          (start-timer (make-timer 'bonk/claude-tick :name "bonk-claude")
                       *bonk-claude-interval* :repeat t))))

(defun bonk/claude-stop-timer ()
  (when *bonk-claude-timer*
    (stop-timer *bonk-claude-timer*)
    (setf *bonk-claude-timer* nil)))

(defun bonk/claude-detail-fire ()
  "The cursor has rested `*bonk-claude-detail-delay*' ms: fetch the detail."
  (setf *bonk-claude-detail-timer* nil)
  (ignore-errors
   (when (eq (current-buffer) *bonk-claude-buffer*)
     (bonk/claude-request-detail))))

(defun bonk/claude-schedule-detail ()
  (when *bonk-claude-detail-timer*
    (stop-timer *bonk-claude-detail-timer*))
  (setf *bonk-claude-detail-timer*
        (start-timer (make-idle-timer 'bonk/claude-detail-fire :name "bonk-claude-detail")
                     *bonk-claude-detail-delay*)))

(defun bonk/claude-after-command ()
  "Hook of `*post-command-hook*'.  With the panel in the current buffer it keeps
its windows and makes the detail follow the cursor; outside it, it closes them."
  (when (bonk/claude-live-buffer *bonk-claude-buffer*)
    (handler-case
        (cond ((active-prompt-window))  ; M-x and the filter close nothing
              ;; The detail and the bar are not for entering: back to the list.
              ((or (eq (current-window) (bonk/claude-detail-window))
                   (eq (current-window) (bonk/claude-help-window)))
               (alexandria:if-let ((window (bonk/claude-list-window)))
                 (switch-to-window window)
                 (bonk/claude-close-windows)))
              ((eq (current-buffer) *bonk-claude-buffer*)
               (bonk/claude-open-windows)
               (unless (equal (getf (bonk/claude-current-row) :key) *bonk-claude-detail-key*)
                 (bonk/claude-schedule-detail)))
              (t
               (bonk/claude-close-windows)))
      (error (condition)
        (ignore-errors (bonk/claude-close-windows))
        (message "Claude: panel closed by an error: ~A" condition)))))

;; Negative weight: it runs after the hook of the key popup, which is the one
;; that releases the bottom window.
(add-hook *post-command-hook* 'bonk/claude-after-command -100)

;; The key popup (extensions/transient) uses the bottom window and assumes
;; that, if it exists, it is its own: it writes into whatever buffer is there.
;; Before the popup is shown, the bar gets out of the way.
(defmethod lem/transient::show-transient :before (keymap)
  (declare (ignore keymap))
  (when (bonk/claude-help-window)
    (delete-bottomside-window)))
