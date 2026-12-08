;;;; list.lisp
;;;;
;;;; Painting the list: the rows of the current view, filtered and sorted.

(in-package :lem-user)

(defun bonk/claude-rows ()
  "The rows of the current view, filtered and sorted."
  (let* ((definitions-p (eq *bonk-claude-view* :definitions))
         (rows (copy-list (if definitions-p *bonk-claude-definitions* *bonk-claude-sessions*)))
         (filter (and *bonk-claude-filter* (string-downcase *bonk-claude-filter*))))
    (when filter
      (setf rows
            (remove-if-not
             (lambda (row)
               (search filter
                       (string-downcase
                        (if definitions-p
                            (format nil "~A ~A" (getf row :name) (getf row :scope))
                            (format nil "~A ~A ~A ~A" (getf row :name) (getf row :cwd)
                                    (bonk/claude-state row) (bonk/claude-kind row))))))
             rows)))
    (if definitions-p
        rows
        (flet ((started (row) (or (getf row :started) 0))
               (rank (row) (nth-value 2 (bonk/claude-state row))))
          (ecase *bonk-claude-sort*
            ;; By state: the waiting ones first; within a state, the oldest.
            (:state (stable-sort (sort rows #'< :key #'started) #'< :key #'rank))
            (:age (sort rows #'> :key #'started))
            (:name (sort rows #'string-lessp :key (lambda (row) (getf row :name))))
            (:project (stable-sort (sort rows #'< :key #'started) #'string-lessp
                                    :key (lambda (row) (or (getf row :cwd) "")))))))))

(defun bonk/claude-selectable ()
  "The selectable rows of the buffer: a list of (LINE-NUMBER . ROW)."
  (alexandria:when-let ((buffer (bonk/claude-live-buffer *bonk-claude-buffer*)))
    (buffer-value buffer 'bonk-claude-rows)))

(defun bonk/claude-current-row ()
  "The row under the cursor of the list, or NIL."
  (alexandria:when-let ((buffer (bonk/claude-live-buffer *bonk-claude-buffer*)))
    (cdr (assoc (line-number-at-point (buffer-point buffer))
                (bonk/claude-selectable)))))

(defun bonk/claude-insert-session (point session width terminals)
  "One session row and, under it, its subagents.  TERMINALS is the table of
`bonk/claude-terminal-table': a session that already has a buffer in Lem gets
a `»' after its kind (Enter jumps to it)."
  (multiple-value-bind (word attribute) (bonk/claude-state session)
    (let* ((age (if (getf session :started)
                    (bonk/claude-age (- (bonk/claude-unix-now) (getf session :started)))
                    ""))
           (project-p (<= 60 width))    ; on narrow screens the project goes to the detail
           (rest (- width (if project-p 26 24)))
           (name-width (if project-p (max 12 (floor (* rest 45/100))) (max 8 rest)))
           (project-width (- rest name-width)))
      (insert-string point (if (getf session :pid)
                               (if (member word '("WAITING" "working") :test #'string=) " ● " " ○ ")
                               " ✕ ")
                     :attribute attribute)
      (insert-string point (bonk/claude-fit word 8) :attribute attribute)
      (insert-string point (format nil " ~A ~A " (bonk/claude-fit (getf session :name) name-width)
                                   (bonk/claude-fit
                                    (format nil "~A~:[~;»~]" (bonk/claude-kind session)
                                            (bonk/claude-session-buffer session terminals))
                                    4)))
      (when project-p
        (insert-string point (format nil "~A " (bonk/claude-fit
                                                (bonk/claude-short-path (getf session :cwd)
                                                                        project-width)
                                                project-width))
                       :attribute 'bonk-claude-dim-attribute))
      (insert-string point (bonk/claude-fit age 6 t))
      (insert-character point #\newline)
      (dolist (agent (getf session :subagents))
        (insert-string
         point
         (bonk/claude-fit
          (format nil "     └ ~A · ~A~@[ · last wrote ~A ago~]"
                  (getf agent :type) (bonk/claude-clean (getf agent :description))
                  (and (getf agent :quiet) (bonk/claude-age (getf agent :quiet))))
          (min width (+ 60 (length (getf agent :description)))))
         :attribute 'bonk-claude-dim-attribute)
        (insert-character point #\newline)))))

(defun bonk/claude-insert-definition (point definition width)
  (insert-string point (format nil "   ~A " (bonk/claude-fit (getf definition :name)
                                                             (max 10 (min 30 (- width 14))))))
  (insert-string point (getf definition :scope) :attribute 'bonk-claude-dim-attribute)
  (insert-character point #\newline))

(defun bonk/claude-header (rows)
  "The first line of the list: how many there are, how many wait, order and filter."
  (if (eq *bonk-claude-view* :definitions)
      (format nil " Claude · agent definitions · ~D~@[ · filter: ~A~]"
              (length rows) *bonk-claude-filter*)
      (let ((waiting (count "WAITING" rows :key #'bonk/claude-state :test #'string=)))
        (format nil " Claude · ~D session~:P~[~:;~:* · ~D WAITING~] · sort: ~(~A~) · ~A~@[ · filter: ~A~] · ~A"
                (length rows) waiting *bonk-claude-sort*
                (if *bonk-claude-all* "all" "active")
                *bonk-claude-filter*
                (bonk/claude-clock)))))

(defun bonk/claude-paint-list ()
  "Writes the list again.  The cursor stays on the same row (by its :key, not
by its line number); if the row is gone, on the nearest one."
  (let* ((buffer (bonk/claude-buffer))
         (window (bonk/claude-list-window))
         (width (if window (1- (window-width window)) 80))
         (old-row (bonk/claude-current-row))
         (old-line (line-number-at-point (buffer-point buffer)))
         (old-view (and window (line-number-at-point (window-view-point window))))
         (rows (bonk/claude-rows))
         (selectable '()))
    (bonk/claude-with-writable (buffer point)
      (insert-string point (bonk/claude-fit (bonk/claude-header rows)
                                            (min width (length (bonk/claude-header rows))))
                     :attribute 'bonk-claude-title-attribute)
      (insert-character point #\newline)
      (when *bonk-claude-error*
        (dolist (line (bonk/claude-wrap
                       (format nil "⚠ ~A~@[ (list from ~A ago)~]" *bonk-claude-error*
                               (and *bonk-claude-data-time*
                                    (bonk/claude-age (- (get-universal-time)
                                                        *bonk-claude-data-time*))))
                       (- width 2)))
          (bonk/claude-insert-line
           point (cons (format nil " ~A" line) 'bonk-claude-error-attribute))))
      ;; What the last action answered, exactly as the CLI said it.
      (when *bonk-claude-notice*
        (dolist (text (cdr *bonk-claude-notice*))
          (dolist (line (bonk/claude-wrap text (- width 2)))
            (bonk/claude-insert-line
             point (cons (format nil " ~A" line) (car *bonk-claude-notice*))))))
      (cond ((eq *bonk-claude-view* :definitions)
             (when (null rows)
               (bonk/claude-insert-line
                point (cons "   (no .md in .claude/agents/)" 'bonk-claude-dim-attribute)))
             (dolist (row rows)
               (push (cons (line-number-at-point point) row) selectable)
               (bonk/claude-insert-definition point row width)))
            (t
             (bonk/claude-insert-line
              point
              (cons (if (<= 60 width)
                        (let* ((rest (- width 26))
                               (name-width (max 12 (floor (* rest 45/100)))))
                          (format nil "   ~A ~A ~A ~A ~A" (bonk/claude-fit "STATE" 8)
                                  (bonk/claude-fit "NAME" name-width) "KIND"
                                  (bonk/claude-fit "PROJECT" (- rest name-width))
                                  "   AGE"))
                        (format nil "   ~A ~A ~A ~A" (bonk/claude-fit "STATE" 8)
                                (bonk/claude-fit "NAME" (max 8 (- width 24))) "KIND" "   AGE"))
                    'bonk-claude-dim-attribute))
             (when (null rows)
               (bonk/claude-insert-line
                point (cons (cond (*bonk-claude-filter* "   (no session passes the filter)")
                                  (*bonk-claude-error* "   (no data)")
                                  ((null *bonk-claude-data-time*) "   loading…")
                                  (t "   (no sessions)"))
                            'bonk-claude-dim-attribute)))
             (let ((terminals (bonk/claude-terminal-table)))
               (dolist (row rows)
                 (push (cons (line-number-at-point point) row) selectable)
                 (bonk/claude-insert-session point row width terminals))))))
    (setf selectable (nreverse selectable))
    (setf (buffer-value buffer 'bonk-claude-rows) selectable)
    ;; The cursor: to the same row; if it is gone, to the first one left at its
    ;; height or below; failing that, to the last one.
    (let* ((point (buffer-point buffer))
           (target (or (and old-row
                            (car (find (getf old-row :key) selectable
                                       :key (lambda (entry) (getf (cdr entry) :key))
                                       :test #'equal)))
                       (car (find-if (lambda (entry) (<= old-line (car entry))) selectable))
                       (car (first (last selectable)))
                       1)))
      (move-to-line point target)
      (line-start point)
      (when window
        (let ((view (window-view-point window)))
          (move-to-line view (max 1 (min (or old-view 1) (buffer-nlines buffer))))
          (line-start view))))))
