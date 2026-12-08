;;;; text.lisp
;;;;
;;;; Text, time and JSON helpers.  They touch no buffer: safe in any thread.

(in-package :lem-user)

(defun bonk/claude-unix-now ()
  (- (get-universal-time) 2208988800))

(defun bonk/claude-age (seconds)
  "SECONDS the way htop would write it: 42s, 12m, 1h02m, 3d."
  (let ((seconds (max 0 (floor seconds))))
    (cond ((< seconds 60) (format nil "~Ds" seconds))
          ((< seconds 3600) (format nil "~Dm" (floor seconds 60)))
          ((< seconds (* 100 3600))
           (format nil "~Dh~2,'0Dm" (floor seconds 3600) (floor (mod seconds 3600) 60)))
          (t (format nil "~Dd" (floor seconds 86400))))))

(defun bonk/claude-clock ()
  (multiple-value-bind (second minute hour) (get-decoded-time)
    (format nil "~2,'0D:~2,'0D:~2,'0D" hour minute second)))

(defun bonk/claude-fit (string width &optional right)
  "STRING with exactly WIDTH characters: cut with … or padded with spaces
(on the left if RIGHT is not NIL)."
  (let* ((string (or string ""))
         (width (max 0 width))
         (length (length string)))
    (cond ((zerop width) "")
          ((< width length)
           (concatenate 'string (subseq string 0 (1- width)) "…"))
          (right
           (concatenate 'string (make-string (- width length) :initial-element #\space)
                        string))
          (t
           (concatenate 'string string
                        (make-string (- width length) :initial-element #\space))))))

(defun bonk/claude-mask (string)
  "STRING with every FROM of `*bonk-claude-path-masks*' replaced by its TO."
  (dolist (mask *bonk-claude-path-masks* string)
    (let ((from (car mask)) (to (cdr mask)))
      (when (search from string)
        (setf string
              (with-output-to-string (out)
                (loop :with start := 0
                      :for hit := (search from string :start2 start)
                      :do (write-string string out :start start :end (or hit (length string)))
                      :while hit
                      :do (write-string to out)
                          (setf start (+ hit (length from))))))))))

(defun bonk/claude-short-path (path width)
  "PATH with ~ for the home directory and, if it does not fit in WIDTH, only its end."
  ;; Masked twice: as the full path and, after the home became ~, as that one.
  (let* ((path (bonk/claude-mask (string-right-trim "/" (or path ""))))
         (home (string-right-trim "/" (uiop:native-namestring (user-homedir-pathname))))
         (path (cond ((string= path home) "~")
                     ((alexandria:starts-with-subseq (format nil "~A/" home) path)
                      (format nil "~~~A" (subseq path (length home))))
                     (t path)))
         (path (bonk/claude-mask path)))
    (if (< width (length path))
        (concatenate 'string "…" (subseq path (- (length path) (max 0 (1- width)))))
        path)))

(defun bonk/claude-clean (string)
  "STRING on a single line: newlines and tabs become spaces and the other
control characters disappear."
  (remove-if (lambda (character) (< (char-code character) 32))
             (substitute #\space #\tab (substitute #\space #\newline string))))

(defun bonk/claude-wrap (text width)
  "Splits TEXT into lines of at most WIDTH columns.  Keeps the line breaks of
TEXT, breaks at spaces and splits the words that do not fit."
  (let ((width (max 10 width))
        (lines '()))
    (dolist (paragraph (uiop:split-string text :separator '(#\newline)))
      (let ((line ""))
        (dolist (word (uiop:split-string (substitute #\space #\tab paragraph)
                                         :separator '(#\space)))
          (loop :while (< width (length word))
                :do (unless (string= line "") (push line lines) (setf line ""))
                    (push (subseq word 0 width) lines)
                    (setf word (subseq word width)))
          (cond ((string= word ""))
                ((string= line "") (setf line word))
                ((<= (+ (length line) 1 (length word)) width)
                 (setf line (concatenate 'string line " " word)))
                (t (push line lines)
                   (setf line word))))
        (push line lines)))
    (nreverse lines)))

(defun bonk/claude-json-get (object &rest keys)
  "Walks down OBJECT (what yason returns: hash tables and lists) following
KEYS.  If something on the way is not a table, returns NIL instead of failing."
  (dolist (key keys object)
    (if (hash-table-p object)
        (setf object (gethash key object))
        (return nil))))

(defun bonk/claude-number (value)
  (and (realp value) value))

(defun bonk/claude-string (value)
  (and (stringp value) value))
