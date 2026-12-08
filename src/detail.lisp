;;;; detail.lisp
;;;;
;;;; Painting the detail of the row under the cursor.

(in-package :lem-user)

(defun bonk/claude-paint-detail ()
  "Paints `*bonk-claude-detail-plan*': the fixed header and, under it, the
piece of the body that fits.  The end (the newest) is shown, scrolled up
`*bonk-claude-detail-offset*' lines; a file, from the top."
  (alexandria:when-let ((window (bonk/claude-detail-window)))
    (let* ((buffer (bonk/claude-detail-buffer))
           (plan *bonk-claude-detail-plan*)
           (header (getf plan :header))
           (body (getf plan :body))
           (room (max 1 (- (window-height window) (length header))))
           (most (max 0 (- (length body) room)))
           (offset (setf *bonk-claude-detail-offset*
                         (max 0 (min *bonk-claude-detail-offset* most))))
           (start (if (getf plan :top) offset (- most offset))))
      (bonk/claude-with-writable (buffer point)
        (dolist (line header)
          (bonk/claude-insert-line point line))
        (loop :for line :in (nthcdr start body)
              :repeat room
              :do (bonk/claude-insert-line point line))
        (buffer-start point))
      (move-point (window-view-point window) (buffer-start-point buffer)))))

(defun bonk/claude-request-detail (&optional keep-offset)
  "Fetches the detail of the row under the cursor.  The plan is made in another
thread and painted on return if no other was requested meanwhile.  With
KEEP-OFFSET (a refresh of the same row) what was scrolled with K is kept."
  (let ((row (bonk/claude-current-row))
        (window (bonk/claude-detail-window))
        (generation (incf *bonk-claude-detail-generation*)))
    (setf *bonk-claude-detail-key* (getf row :key))
    (cond ((null window))
          ((null row)
           (setf *bonk-claude-detail-plan* '()
                 *bonk-claude-detail-offset* 0)
           (bonk/claude-paint-detail))
          (t
           (let ((width (max 20 (- (window-width window) 1))))
             (call-background-job
              (lambda () (bonk/claude-safe-plan row width))
              (lambda (plan)
                (when (= generation *bonk-claude-detail-generation*)
                  (unless keep-offset
                    (setf *bonk-claude-detail-offset* 0))
                  ;; If nothing changed it is not repainted: no flicker.
                  (unless (and keep-offset (equal plan *bonk-claude-detail-plan*))
                    (setf *bonk-claude-detail-plan* plan)
                    (bonk/claude-paint-detail)
                    (redraw-display))))))))))
