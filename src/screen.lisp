;;;; screen.lisp
;;;;
;;;; The screen of a background session, for the detail (background thread).

(in-package :lem-user)

;;; --- `claude logs': a screen dump ---------------------------------------------
;;; `claude logs' does not print running text but what the interface sent to
;;; its terminal: letters mixed with commands that move the cursor and erase.
;;; To read it one has to do what a terminal would: keep a grid of characters
;;; and a cursor, and apply each command.  Only the commands seen in the output
;;; are understood (cursor, erase, save and restore the cursor); colours and
;;; everything else are ignored.
(defun bonk/claude-screen-lines (text)
  "The screen left after sending TEXT to a terminal, as a list of lines."
  (let ((rows (make-hash-table))
        (row 0) (column 0) (saved-row 0) (saved-column 0)
        (last-row 0)
        (index 0)
        (length (length text)))
    (labels ((clamp ()
               (setf row (max 0 (min row 2000))
                     column (max 0 (min column 1000))))
             (line (number)
               (or (gethash number rows)
                   (setf (gethash number rows)
                         (make-array 0 :element-type 'character
                                       :adjustable t :fill-pointer t))))
             (put (character)
               (clamp)
               (let ((line (line row)))
                 (loop :while (<= (fill-pointer line) column)
                       :do (vector-push-extend #\space line))
                 (setf (aref line column) character))
               (setf last-row (max last-row row))
               (incf column))
             (erase-in-line (mode)
               (let ((line (line row)))
                 (case mode
                   (0 (setf (fill-pointer line) (min (fill-pointer line) column)))
                   (1 (loop :for i :from 0 :to (min column (1- (fill-pointer line)))
                            :do (setf (aref line i) #\space)))
                   (2 (setf (fill-pointer line) 0)))))
             (erase-in-display (mode)
               (case mode
                 (0 (erase-in-line 0)
                  (loop :for number :being :the :hash-keys :of rows
                        :when (< row number) :do (setf (fill-pointer (line number)) 0)))
                 (1 (erase-in-line 1)
                  (loop :for number :being :the :hash-keys :of rows
                        :when (< number row) :do (setf (fill-pointer (line number)) 0)))
                 ((2 3) (clrhash rows))))
             (csi ()
               ;; ESC [ parameters final.  INDEX is past the bracket.
               (let ((start index))
                 (loop :while (and (< index length)
                                   (<= #x20 (char-code (char text index)) #x3f))
                       :do (incf index))
                 (when (< index length)
                   (let* ((final (char text index))
                          (parameters
                            (mapcar (lambda (piece) (ignore-errors (parse-integer piece)))
                                    (uiop:split-string (subseq text start index)
                                                       :separator '(#\;))))
                          (first (or (first parameters) 1))
                          (second (or (second parameters) 1)))
                     (incf index)
                     (case final
                       (#\A (decf row first))
                       (#\B (incf row first))
                       (#\C (incf column first))
                       (#\D (decf column first))
                       (#\E (incf row first) (setf column 0))
                       (#\F (decf row first) (setf column 0))
                       (#\G (setf column (1- first)))
                       (#\d (setf row (1- first)))
                       ((#\H #\f) (setf row (1- first) column (1- second)))
                       (#\J (clamp) (erase-in-display (or (first parameters) 0)))
                       (#\K (clamp) (erase-in-line (or (first parameters) 0))))
                     (clamp))))))
      (loop :while (< index length)
            :do (let ((character (char text index)))
                  (incf index)
                  (case character
                    (#\escape
                     (when (< index length)
                       (let ((next (char text index)))
                         (incf index)
                         (case next
                           (#\[ (csi))
                           (#\7 (setf saved-row row saved-column column))
                           (#\8 (setf row saved-row column saved-column))
                           ;; ESC ] text BEL: window title and the like.
                           (#\] (loop :while (and (< index length)
                                                  (char/= (char text index) (code-char 7))
                                                  (char/= (char text index) #\escape))
                                      :do (incf index))
                            (when (< index length) (incf index)))
                           ;; ESC ( B and family: they carry one more character.
                           ((#\( #\)) (when (< index length) (incf index)))))))
                    (#\return (setf column 0))
                    (#\newline (incf row) (clamp))
                    (#\backspace (setf column (max 0 (1- column))))
                    (#\tab (setf column (* 8 (1+ (floor column 8)))) (clamp))
                    (t (when (<= 32 (char-code character))
                         (put character))))))
      (loop :for number :from 0 :to last-row
            :collect (let ((line (gethash number rows)))
                       (if line (string-right-trim " " (coerce line 'string)) ""))))))

(defun bonk/claude-squeeze-rules (line)
  "LINE with its rules (─────) cut down to 20 characters: the screen of the
session is some 200 columns wide and its separators do not fit in the detail."
  (with-output-to-string (out)
    (let ((run 0) (previous nil))
      (loop :for character :across line
            :do (if (and (eql character previous)
                         (<= #x2500 (char-code character) #x257f))
                    (incf run)
                    (setf run 0))
                (setf previous character)
                (when (< run 20)
                  (write-char character out))))))

(defun bonk/claude-logs-body (id width)
  "What `claude logs ID' shows, ready for the detail, or NIL if there is nothing."
  (multiple-value-bind (output code) (bonk/claude-run (list "logs" id))
    (when (and (eql code 0)
               (find #\escape output))  ; without terminal codes it is an error message
      (let* ((lines (mapcar (lambda (line) (bonk/claude-mask (bonk/claude-squeeze-rules line)))
                            (bonk/claude-screen-lines output)))
             (result '())
             (blank t))
        ;; Drop repeated blank lines, and split each line at WIDTH.
        (dolist (line lines)
          (cond ((string= "" (string-trim " " line))
                 (unless blank (push "" result))
                 (setf blank t))
                (t
                 (setf blank nil)
                 (loop :for start :from 0 :below (length line) :by width
                       :do (push (subseq line start (min (length line) (+ start width)))
                                 result)))))
        (when (and result (string= "" (first result)))
          (pop result))
        (nreverse result)))))
