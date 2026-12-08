;;;; windows.lisp
;;;;
;;;; The mode of the list, the three buffers (list, detail, key bar) and their
;;;; windows.  From here on everything runs in the editor thread.

(in-package :lem-user)

(defvar *bonk-claude-mode-keymap* (make-keymap :description "claude"))

(define-major-mode bonk-claude-mode ()
    (:name "Claude"
     :keymap *bonk-claude-mode-keymap*)
  (setf (buffer-read-only-p (current-buffer)) t)
  (setf (variable-value 'line-wrap :buffer (current-buffer)) nil)
  ;; The highlighted line is the selection bar.
  (setf (variable-value 'highlight-line :buffer (current-buffer)) t))

;; With vi-mode, the keys of a major mode only beat those of normal state if
;; the mode offers them here (the terminal extension does the same).
(defmethod lem-vi-mode/core:mode-specific-keymaps ((mode bonk-claude-mode))
  (list *bonk-claude-mode-keymap*))

(defun bonk/claude-live-buffer (buffer)
  (and buffer (not (deleted-buffer-p buffer)) buffer))

(defun bonk/claude-buffer ()
  (or (bonk/claude-live-buffer *bonk-claude-buffer*)
      (let ((buffer (make-buffer "*claude*" :enable-undo-p nil)))
        (change-buffer-mode buffer 'bonk-claude-mode)
        (setf *bonk-claude-buffer* buffer))))

(defun bonk/claude-side-buffer (place name)
  "The side buffer kept in PLACE (a symbol), created if missing."
  (or (bonk/claude-live-buffer (symbol-value place))
      (let ((buffer (make-buffer name :temporary t :enable-undo-p nil)))
        (setf (variable-value 'line-wrap :buffer buffer) nil)
        (setf (buffer-read-only-p buffer) t)
        (setf (symbol-value place) buffer))))

(defun bonk/claude-detail-buffer ()
  (bonk/claude-side-buffer '*bonk-claude-detail-buffer* "*claude-detail*"))

(defun bonk/claude-help-buffer ()
  (bonk/claude-side-buffer '*bonk-claude-help-buffer* "*claude-keys*"))

(defun bonk/claude-detail-window ()
  "The right side window, if it is the one of the detail."
  (let ((window (frame-rightside-window (current-frame))))
    (and window *bonk-claude-detail-buffer*
         (eq (window-buffer window) *bonk-claude-detail-buffer*)
         window)))

(defun bonk/claude-help-window ()
  "The bottom window, if it is the one of the key bar."
  (let ((window (frame-bottomside-window (current-frame))))
    (and window *bonk-claude-help-buffer*
         (eq (window-buffer window) *bonk-claude-help-buffer*)
         window)))

(defun bonk/claude-list-window ()
  "A window showing the list, or NIL."
  (alexandria:when-let ((buffer (bonk/claude-live-buffer *bonk-claude-buffer*)))
    (first (get-buffer-windows buffer))))

(defmacro bonk/claude-with-writable ((buffer point) &body body)
  "Runs BODY with BUFFER empty and writable, and POINT at its start."
  `(let ((,point (buffer-point ,buffer)))
     (with-buffer-read-only ,buffer nil
       (let ((*inhibit-read-only* t))
         (erase-buffer ,buffer)
         ,@body))))

(defun bonk/claude-insert-line (point line)
  "Inserts LINE (STRING or (STRING . ATTRIBUTE)) and a newline."
  (if (consp line)
      (insert-string point (car line) :attribute (cdr line))
      (insert-string point line))
  (insert-character point #\newline))

;;; --- the key bar ---------------------------------------------------------------
(defun bonk/claude-help-items ()
  "The keys of the bar, actions first: if they do not all fit, what is lost
is the end (moving)."
  (if (eq *bonk-claude-view* :definitions)
      '(("Enter" . "open the .md") ("/" . "filter") ("r" . "refresh") ("i" . "detail")
        ("Tab" . "sessions") ("q" . "quit") ("j/k" . "move") ("g/G" . "ends")
        ("J/K" . "page detail"))
      '(("Enter" . "enter") ("n" . "new") ("x" . "stop") ("d" . "remove")
        ("R" . "respawn") ("m" . "model") ("/" . "filter") ("o" . "sort") ("a" . "all")
        ("r" . "refresh") ("i" . "detail") ("Tab" . "agents") ("q" . "quit") ("j/k" . "move")
        ("g/G" . "ends") ("J/K" . "page detail"))))

(defun bonk/claude-help-lines (width)
  "Lays the keys out in lines of WIDTH columns, four at most.  Each line is a
list of (KEY . WHAT-IT-DOES)."
  (let ((lines '()) (line '()) (column 1))
    (dolist (item (bonk/claude-help-items))
      (let ((size (+ (length (car item)) 1 (length (cdr item)) 2)))
        (when (and line (< width (+ column size -2)))
          (push (nreverse line) lines)
          (setf line '() column 1))
        (push item line)
        (incf column size)))
    (when line (push (nreverse line) lines))
    (let ((lines (nreverse lines)))
      (subseq lines 0 (min 4 (length lines))))))

(defun bonk/claude-help-width ()
  "The width the bar will have: that of the screen minus the detail column."
  (max 20 (- (display-width)
             (if (bonk/claude-detail-window) (1+ (bonk/claude-detail-width)) 0)
             1)))

(defun bonk/claude-paint-help ()
  "Paints the bar: each key in colour and, next to it, what it does."
  (alexandria:when-let ((window (bonk/claude-help-window)))
    (let ((buffer (bonk/claude-help-buffer)))
      (bonk/claude-with-writable (buffer point)
        (loop :for (line . more) :on (bonk/claude-help-lines (bonk/claude-help-width))
              :do (insert-string point " ")
                  (dolist (item line)
                    (insert-string point (car item) :attribute 'bonk-claude-key-attribute)
                    (insert-string point (format nil " ~A  " (cdr item))))
                  (when more (insert-character point #\newline)))
        (buffer-start point))
      (move-point (window-view-point window) (buffer-start-point buffer)))))

;;; --- opening and closing the windows -------------------------------------------
(defun bonk/claude-detail-width ()
  (max 24 (floor (* (display-width) (if (<= 120 (display-width)) 50/100 46/100)))))

(defun bonk/claude-open-windows ()
  "Leaves the detail window and the bar open (and at the right size).
First the detail and then the bar: that way the bar always sits under the list
and the detail takes the full height, whatever order they are opened in."
  (let ((window (bonk/claude-detail-window))
        (width (bonk/claude-detail-width))
        (changed nil))
    ;; The detail, on the right.  If something else holds that column (another
    ;; side panel), it is taken: leaving its buffer would have closed it anyway.
    (cond ((not *bonk-claude-detail-on*)
           (when window
             (delete-rightside-window)
             (setf changed t)))
          ((or (null window) (/= width (window-width window)))
           ;; It is missing, or the screen changed size: it is opened again at
           ;; the right width (safer than moving the existing one).
           (when (frame-rightside-window (current-frame))
             (delete-rightside-window))
           ;; The bar is created again afterwards, with the new width.
           (when (bonk/claude-help-window)
             (delete-bottomside-window))
           (make-rightside-window (bonk/claude-detail-buffer) :width width)
           (setf *bonk-claude-detail-key* :stale
                 changed t)))
    ;; The bar, at the bottom.  The bottom window is also the one of the key
    ;; popup (C-x...): if the popup holds it right now, it is left alone; the bar
    ;; comes back with the next command or the next refresh.
    (let ((height (length (bonk/claude-help-lines (bonk/claude-help-width))))
          (bar (bonk/claude-help-window)))
      ;; If the detail changed or the bar needs another height, it is redone.
      (when (and bar (or changed (/= height (window-height bar))))
        (delete-bottomside-window)
        (setf changed t))
      (unless (frame-bottomside-window (current-frame))
        (make-bottomside-window (bonk/claude-help-buffer) :height height)
        (setf changed t)))
    (when changed
      (bonk/claude-paint-help)
      ;; Whole screen: otherwise ncurses keeps remains of the previous window.
      (redraw-display :force t))))

(defun bonk/claude-close-windows ()
  (when (bonk/claude-detail-window)
    (delete-rightside-window))
  (when (bonk/claude-help-window)
    (delete-bottomside-window)))
