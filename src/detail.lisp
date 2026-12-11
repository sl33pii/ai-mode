;;;; detail.lisp
;;;;
;;;; Painting the detail of the row under the cursor.

(in-package :lem-user)

(defun bonk/ai-paint-detail ()
  "Paints `*bonk-ai-detail-plan*': the fixed header and, under it, the
piece of the body that fits.  The end (the newest) is shown, scrolled up
`*bonk-ai-detail-offset*' lines; a file, from the top."
  (alexandria:when-let ((window (bonk/ai-detail-window)))
    (let* ((buffer (bonk/ai-detail-buffer))
           (plan *bonk-ai-detail-plan*)
           (header (getf plan :header))
           (body (getf plan :body))
           (room (max 1 (- (window-height window) (length header))))
           (most (max 0 (- (length body) room)))
           (offset (setf *bonk-ai-detail-offset*
                         (max 0 (min *bonk-ai-detail-offset* most))))
           (start (if (getf plan :top) offset (- most offset))))
      (bonk/ai-with-writable (buffer point)
        (dolist (line header)
          (bonk/ai-insert-line point line))
        (loop :for line :in (nthcdr start body)
              :repeat room
              :do (bonk/ai-insert-line point line))
        (buffer-start point))
      (move-point (window-view-point window) (buffer-start-point buffer)))))

(defun bonk/ai-request-detail (&optional keep-offset)
  "Fetches the detail of the row under the cursor.  The plan is made in another
thread and painted on return if no other was requested meanwhile.  With
KEEP-OFFSET (a refresh of the same row) what was scrolled with K is kept."
  (let ((row (bonk/ai-current-row))
        (window (bonk/ai-detail-window))
        (generation (incf *bonk-ai-detail-generation*)))
    (setf *bonk-ai-detail-key* (getf row :key))
    (cond ((null window))
          ((null row)
           (setf *bonk-ai-detail-plan* '()
                 *bonk-ai-detail-offset* 0)
           (bonk/ai-paint-detail))
          (t
           (let ((width (max 20 (- (window-width window) 1))))
             (call-background-job
              (lambda () (bonk/ai-safe-plan row width))
              (lambda (plan)
                (when (= generation *bonk-ai-detail-generation*)
                  (unless keep-offset
                    (setf *bonk-ai-detail-offset* 0))
                  ;; If nothing changed it is not repainted: no flicker.
                  (unless (and keep-offset (equal plan *bonk-ai-detail-plan*))
                    (setf *bonk-ai-detail-plan* plan)
                    (bonk/ai-paint-detail)
                    (redraw-display))))))))))
