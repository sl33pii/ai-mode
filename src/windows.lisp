;;;; windows.lisp
;;;;
;;;; The mode of the list, the three buffers (list, detail, key bar) and their
;;;; windows.  From here on everything runs in the editor thread.

(in-package :lem-user)

(defvar *bonk-ai-mode-keymap* (make-keymap :description "ai"))

(define-major-mode bonk-ai-mode ()
    (:name "AI"
     :keymap *bonk-ai-mode-keymap*)
  (setf (buffer-read-only-p (current-buffer)) t)
  (setf (variable-value 'line-wrap :buffer (current-buffer)) nil)
  ;; The highlighted line is the selection bar.
  (setf (variable-value 'highlight-line :buffer (current-buffer)) t))

;; With vi-mode, the keys of a major mode only beat those of normal state if
;; the mode offers them here (the terminal extension does the same).
(defmethod lem-vi-mode/core:mode-specific-keymaps ((mode bonk-ai-mode))
  (list *bonk-ai-mode-keymap*))

(defun bonk/ai-live-buffer (buffer)
  (and buffer (not (deleted-buffer-p buffer)) buffer))

(defun bonk/ai-buffer ()
  (or (bonk/ai-live-buffer *bonk-ai-buffer*)
      (let ((buffer (make-buffer "*ai*" :enable-undo-p nil)))
        (change-buffer-mode buffer 'bonk-ai-mode)
        (setf *bonk-ai-buffer* buffer))))

(defun bonk/ai-side-buffer (place name)
  "The side buffer kept in PLACE (a symbol), created if missing."
  (or (bonk/ai-live-buffer (symbol-value place))
      (let ((buffer (make-buffer name :temporary t :enable-undo-p nil)))
        (setf (variable-value 'line-wrap :buffer buffer) nil)
        (setf (buffer-read-only-p buffer) t)
        (setf (symbol-value place) buffer))))

(defun bonk/ai-detail-buffer ()
  (bonk/ai-side-buffer '*bonk-ai-detail-buffer* "*ai-detail*"))

(defun bonk/ai-help-buffer ()
  (bonk/ai-side-buffer '*bonk-ai-help-buffer* "*ai-keys*"))

(defun bonk/ai-detail-window ()
  "The right side window, if it is the one of the detail."
  (let ((window (frame-rightside-window (current-frame))))
    (and window *bonk-ai-detail-buffer*
         (eq (window-buffer window) *bonk-ai-detail-buffer*)
         window)))

(defun bonk/ai-help-window ()
  "The bottom window, if it is the one of the key bar."
  (let ((window (frame-bottomside-window (current-frame))))
    (and window *bonk-ai-help-buffer*
         (eq (window-buffer window) *bonk-ai-help-buffer*)
         window)))

(defun bonk/ai-list-window ()
  "A window showing the list, or NIL."
  (alexandria:when-let ((buffer (bonk/ai-live-buffer *bonk-ai-buffer*)))
    (first (get-buffer-windows buffer))))

(defmacro bonk/ai-with-writable ((buffer point) &body body)
  "Runs BODY with BUFFER empty and writable, and POINT at its start."
  `(let ((,point (buffer-point ,buffer)))
     (with-buffer-read-only ,buffer nil
       (let ((*inhibit-read-only* t))
         (erase-buffer ,buffer)
         ,@body))))

(defun bonk/ai-insert-line (point line)
  "Inserts LINE (STRING or (STRING . ATTRIBUTE)) and a newline."
  (if (consp line)
      (insert-string point (car line) :attribute (cdr line))
      (insert-string point line))
  (insert-character point #\newline))

;;; --- the key bar ---------------------------------------------------------------
(defun bonk/ai-help-items ()
  "The keys of the bar, actions first: if they do not all fit, what is lost
is the end (moving)."
  (ecase *bonk-ai-view*
    (:definitions
     '(("Enter" . "open the .md") ("/" . "filter") ("r" . "refresh") ("i" . "detail")
       ("Tab" . "local models") ("q" . "quit") ("j/k" . "move") ("g/G" . "ends")
       ("J/K" . "page detail")))
    (:models
     '(("Enter" . "launch a chat") ("/" . "filter") ("r" . "look again") ("i" . "detail")
       ("Tab" . "sessions") ("q" . "quit") ("j/k" . "move") ("g/G" . "ends")
       ("J/K" . "page detail")))
    (:sessions
     (append
      '(("Enter" . "enter") ("n" . "new") ("x" . "stop") ("d" . "remove")
        ("R" . "respawn") ("m" . "model"))
      ;; Only with an Odysseus address: ask it about the Claude session.
      (and (bonk/ai-odysseus-url) '(("O" . "ask odysseus")))
      '(("/" . "filter") ("o" . "sort") ("a" . "all")
        ("r" . "refresh") ("i" . "detail") ("Tab" . "agents") ("q" . "quit") ("j/k" . "move")
        ("g/G" . "ends") ("J/K" . "page detail"))))))

(defun bonk/ai-help-lines (width)
  "Lays the keys out in lines of WIDTH columns, four at most.  Each line is a
list of (KEY . WHAT-IT-DOES)."
  (let ((lines '()) (line '()) (column 1))
    (dolist (item (bonk/ai-help-items))
      (let ((size (+ (length (car item)) 1 (length (cdr item)) 2)))
        (when (and line (< width (+ column size -2)))
          (push (nreverse line) lines)
          (setf line '() column 1))
        (push item line)
        (incf column size)))
    (when line (push (nreverse line) lines))
    (let ((lines (nreverse lines)))
      (subseq lines 0 (min 4 (length lines))))))

(defun bonk/ai-help-width ()
  "The width the bar will have: that of the screen minus the detail column."
  (max 20 (- (display-width)
             (if (bonk/ai-detail-window) (1+ (bonk/ai-detail-width)) 0)
             1)))

(defun bonk/ai-paint-help ()
  "Paints the bar: each key in colour and, next to it, what it does."
  (alexandria:when-let ((window (bonk/ai-help-window)))
    (let ((buffer (bonk/ai-help-buffer)))
      (bonk/ai-with-writable (buffer point)
        (loop :for (line . more) :on (bonk/ai-help-lines (bonk/ai-help-width))
              :do (insert-string point " ")
                  (dolist (item line)
                    (insert-string point (car item) :attribute 'bonk-ai-key-attribute)
                    (insert-string point (format nil " ~A  " (cdr item))))
                  (when more (insert-character point #\newline)))
        (buffer-start point))
      (move-point (window-view-point window) (buffer-start-point buffer)))))

;;; --- opening and closing the windows -------------------------------------------
(defun bonk/ai-detail-width ()
  (max 24 (floor (* (display-width) (if (<= 120 (display-width)) 50/100 46/100)))))

(defun bonk/ai-open-windows ()
  "Leaves the detail window and the bar open (and at the right size).
First the detail and then the bar: that way the bar always sits under the list
and the detail takes the full height, whatever order they are opened in."
  (let ((window (bonk/ai-detail-window))
        (width (bonk/ai-detail-width))
        (changed nil))
    ;; The detail, on the right.  If something else holds that column (another
    ;; side panel), it is taken: leaving its buffer would have closed it anyway.
    (cond ((not *bonk-ai-detail-on*)
           (when window
             (delete-rightside-window)
             (setf changed t)))
          ((or (null window) (/= width (window-width window)))
           ;; It is missing, or the screen changed size: it is opened again at
           ;; the right width (safer than moving the existing one).
           (when (frame-rightside-window (current-frame))
             (delete-rightside-window))
           ;; The bar is created again afterwards, with the new width.
           (when (bonk/ai-help-window)
             (delete-bottomside-window))
           (make-rightside-window (bonk/ai-detail-buffer) :width width)
           (setf *bonk-ai-detail-key* :stale
                 changed t)))
    ;; The bar, at the bottom.  The bottom window is also the one of the key
    ;; popup (C-x...): if the popup holds it right now, it is left alone; the bar
    ;; comes back with the next command or the next refresh.
    (let ((height (length (bonk/ai-help-lines (bonk/ai-help-width))))
          (bar (bonk/ai-help-window)))
      ;; If the detail changed or the bar needs another height, it is redone.
      (when (and bar (or changed (/= height (window-height bar))))
        (delete-bottomside-window)
        (setf changed t))
      (unless (frame-bottomside-window (current-frame))
        (make-bottomside-window (bonk/ai-help-buffer) :height height)
        (setf changed t)))
    (when changed
      (bonk/ai-paint-help)
      ;; Whole screen: otherwise ncurses keeps remains of the previous window.
      (redraw-display :force t))))

(defun bonk/ai-close-windows ()
  (when (bonk/ai-detail-window)
    (delete-rightside-window))
  (when (bonk/ai-help-window)
    (delete-bottomside-window)))
