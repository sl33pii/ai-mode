;;;; refresh.lisp
;;;;
;;;; What keeps the panel up to date: the refresh, its timers, and the hooks that
;;;; make the detail follow the cursor and close the windows on leaving.  The
;;;; refresh also starts the check of Odysseus (odysseus.lisp).

(in-package :lem-user)

(defun bonk/ai-refresh ()
  "Fetches the list in another thread and paints it on return.  The check of
Odysseus (if it has an address) goes in a thread of its own, so a host that
does not answer never holds the list back."
  (bonk/ai-odysseus-refresh)
  (let ((generation (incf *bonk-ai-generation*))
        (all *bonk-ai-all*)
        (origin *bonk-ai-origin-directory*))
    (setf *bonk-ai-in-flight* (get-universal-time))
    (call-background-job
     (lambda ()
       ;; Both functions catch their errors: this always returns something.
       (list :result (bonk/ai-fetch-claude-sessions all)
             :definitions (bonk/ai-fetch-definitions origin)
             :models (ignore-errors (bonk/ai-find-local-models))))
     (lambda (answer)
       ;; An old answer does not overwrite a newer one.
       (when (= generation *bonk-ai-generation*)
         (setf *bonk-ai-in-flight* nil)
         (let ((result (getf answer :result)))
           (cond ((getf result :error)
                  ;; The last good rows are kept; the header says so.
                  (setf *bonk-ai-error* (getf result :error)))
                 (t
                  (setf *bonk-ai-error* nil
                        *bonk-ai-claude-sessions* (getf result :sessions)
                        *bonk-ai-data-time* (get-universal-time)))))
         (setf *bonk-ai-definitions* (getf answer :definitions)
               *bonk-ai-local-models-found* (getf answer :models)
               *bonk-ai-models-fetched* t)
         (when (bonk/ai-live-buffer *bonk-ai-buffer*)
           (handler-case
               (progn
                 (bonk/ai-paint-list)
                 ;; The detail of the same row is refreshed too (the screen
                 ;; of a background session changes by itself).
                 (let ((same (equal (getf (bonk/ai-current-row) :key)
                                    *bonk-ai-detail-key*)))
                   (bonk/ai-request-detail same))
                 (redraw-display))
             (error (condition)
               (message "AI: error while painting: ~A" condition)))))))))

(defun bonk/ai-tick ()
  "What the timer runs.  With the panel off screen it does nothing; with a
request in flight, it waits (unless it has been lost for 20 s)."
  (handler-case
   (when (bonk/ai-list-window)
     ;; The windows are put back on the way (the bar, after a key popup).
     (when (and (eq (current-buffer) *bonk-ai-buffer*)
                (not (active-prompt-window)))
       (bonk/ai-open-windows))
     (when (or (null *bonk-ai-in-flight*)
               (< 20 (- (get-universal-time) *bonk-ai-in-flight*)))
       (bonk/ai-refresh)))
    (error (condition)
      (message "AI: error while refreshing: ~A" condition))))

(defun bonk/ai-start-timer ()
  (unless *bonk-ai-timer*
    (setf *bonk-ai-timer*
          (start-timer (make-timer 'bonk/ai-tick :name "bonk-ai")
                       *bonk-ai-interval* :repeat t))))

(defun bonk/ai-stop-timer ()
  (when *bonk-ai-timer*
    (stop-timer *bonk-ai-timer*)
    (setf *bonk-ai-timer* nil)))

(defun bonk/ai-detail-fire ()
  "The cursor has rested `*bonk-ai-detail-delay*' ms: fetch the detail."
  (setf *bonk-ai-detail-timer* nil)
  (ignore-errors
   (when (eq (current-buffer) *bonk-ai-buffer*)
     (bonk/ai-request-detail))))

(defun bonk/ai-schedule-detail ()
  (when *bonk-ai-detail-timer*
    (stop-timer *bonk-ai-detail-timer*))
  (setf *bonk-ai-detail-timer*
        (start-timer (make-idle-timer 'bonk/ai-detail-fire :name "bonk-ai-detail")
                     *bonk-ai-detail-delay*)))

(defun bonk/ai-after-command ()
  "Hook of `*post-command-hook*'.  With the panel in the current buffer it keeps
its windows and makes the detail follow the cursor; outside it, it closes them."
  (when (bonk/ai-live-buffer *bonk-ai-buffer*)
    (handler-case
        (cond ((active-prompt-window))  ; M-x and the filter close nothing
              ;; The detail and the bar are not for entering: back to the list.
              ((or (eq (current-window) (bonk/ai-detail-window))
                   (eq (current-window) (bonk/ai-help-window)))
               (alexandria:if-let ((window (bonk/ai-list-window)))
                 (switch-to-window window)
                 (bonk/ai-close-windows)))
              ((eq (current-buffer) *bonk-ai-buffer*)
               (bonk/ai-open-windows)
               (unless (equal (getf (bonk/ai-current-row) :key) *bonk-ai-detail-key*)
                 (bonk/ai-schedule-detail)))
              (t
               (bonk/ai-close-windows)))
      (error (condition)
        (ignore-errors (bonk/ai-close-windows))
        (message "AI: panel closed by an error: ~A" condition)))))

;; Negative weight: it runs after the hook of the key popup, which is the one
;; that releases the bottom window.
(add-hook *post-command-hook* 'bonk/ai-after-command -100)

;; The key popup (extensions/transient) uses the bottom window and assumes
;; that, if it exists, it is its own: it writes into whatever buffer is there.
;; Before the popup is shown, the bar gets out of the way.
(defmethod lem/transient::show-transient :before (keymap)
  (declare (ignore keymap))
  (when (bonk/ai-help-window)
    (delete-bottomside-window)))
