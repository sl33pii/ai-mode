;;;; form.lisp
;;;;
;;;; A small form that takes the place of the list: one field per line, with the
;;;; cursor on one of them.  n uses it to start a session and m to copy one with
;;;; another model.
;;;;
;;;; A field is one of four kinds:
;;;;   :choice     a value from a fixed list, never typed: h and l go through
;;;;               the list, and one of them is always selected
;;;;   :text       a line of text; Enter asks for it
;;;;   :directory  a folder; Enter asks for it
;;;;   :button     Enter on it does what the form is for
;;;; In a :choice, the value NIL is painted as "default" and means "do not pass
;;;; the option": Claude Code then uses what your settings say.

(in-package :lem-user)

(defstruct (bonk-claude-field (:conc-name bonk/claude-field-))
  key            ; the name the form's caller looks the value up by
  label
  kind
  value
  choices        ; for a :choice, the values it goes through
  required)      ; if not NIL, the form does not start while it is empty

(defstruct (bonk-claude-form (:conc-name bonk/claude-form-))
  title
  note           ; a line under the title, or NIL
  fields
  (cursor 0)     ; the index of the field under the cursor
  on-start)      ; called with the form when it is sent

(defvar *bonk-claude-form* nil
  "The form on screen, or NIL.")

(defvar *bonk-claude-form-mode-keymap* (make-keymap :description "claude form"))

(define-major-mode bonk-claude-form-mode ()
    (:name "Claude form"
     :keymap *bonk-claude-form-mode-keymap*)
  (setf (buffer-read-only-p (current-buffer)) t)
  (setf (variable-value 'line-wrap :buffer (current-buffer)) nil)
  (setf (variable-value 'highlight-line :buffer (current-buffer)) t))

(defmethod lem-vi-mode/core:mode-specific-keymaps ((mode bonk-claude-form-mode))
  (list *bonk-claude-form-mode-keymap*))

(defun bonk/claude-form-value (form key)
  "The value of the field KEY of FORM."
  (let ((field (find key (bonk/claude-form-fields form) :key #'bonk/claude-field-key)))
    (and field (bonk/claude-field-value field))))

(defun bonk/claude-form-field ()
  "The field under the cursor."
  (nth (bonk/claude-form-cursor *bonk-claude-form*)
       (bonk/claude-form-fields *bonk-claude-form*)))

;;; --- painting ----------------------------------------------------------------
(defparameter *bonk-claude-form-keys*
  '(("j/k" . "move") ("h/l" . "choose") ("Enter" . "edit") ("s" . "start") ("q" . "cancel"))
  "The keys painted at the bottom of the form.")

(defun bonk/claude-insert-choices (point field)
  "Every choice of FIELD on one line, the selected one between brackets."
  (dolist (choice (bonk/claude-field-choices field))
    (let ((name (or choice "default")))
      (if (equal choice (bonk/claude-field-value field))
          (insert-string point (format nil "[~A]" name) :attribute 'bonk-claude-key-attribute)
          (insert-string point (format nil " ~A " name) :attribute 'bonk-claude-dim-attribute))
      (insert-string point " "))))

(defun bonk/claude-insert-field (point field)
  "One line: the label of FIELD and its value.  A button is only its label."
  (let ((label (bonk/claude-field-label field))
        (value (bonk/claude-field-value field)))
    (if (eq (bonk/claude-field-kind field) :button)
        (insert-string point (format nil "   ▶ ~A" label) :attribute 'bonk-claude-title-attribute)
        (progn
          (insert-string point (format nil "   ~13A" label))
          (ecase (bonk/claude-field-kind field)
            (:choice (bonk/claude-insert-choices point field))
            (:directory (insert-string point (bonk/claude-short-path value 200)))
            (:text (if (string= value "")
                       (insert-string point "(empty: Enter to write it)"
                                      :attribute 'bonk-claude-dim-attribute)
                       (insert-string point (bonk/claude-clean value))))))))
  (insert-character point #\newline))

(defun bonk/claude-paint-form ()
  "Writes the form again and leaves the cursor on the line of its field."
  (let* ((form *bonk-claude-form*)
         (buffer (bonk/claude-form-buffer))
         (field-lines '()))
    (bonk/claude-with-writable (buffer point)
      (bonk/claude-insert-line point (cons (format nil " ~A" (bonk/claude-form-title form))
                                           'bonk-claude-title-attribute))
      (when (bonk/claude-form-note form)
        (bonk/claude-insert-line point (cons (format nil " ~A" (bonk/claude-form-note form))
                                             'bonk-claude-dim-attribute)))
      (insert-character point #\newline)
      (dolist (field (bonk/claude-form-fields form))
        ;; The button stands a line apart from the fields.
        (when (eq (bonk/claude-field-kind field) :button)
          (insert-character point #\newline))
        (push (line-number-at-point point) field-lines)
        (bonk/claude-insert-field point field))
      (insert-character point #\newline)
      (insert-string point " ")
      (loop :for (key . what) :in *bonk-claude-form-keys*
            :do (insert-string point key :attribute 'bonk-claude-key-attribute)
                (insert-string point (format nil " ~A   " what))))
    (let ((point (buffer-point buffer)))
      (move-to-line point (nth (bonk/claude-form-cursor form) (reverse field-lines)))
      (line-start point))))

;;; --- opening and closing -------------------------------------------------------
(defun bonk/claude-form-buffer ()
  (let ((buffer (make-buffer "*claude: form*" :enable-undo-p nil)))
    (unless (eq (buffer-major-mode buffer) 'bonk-claude-form-mode)
      (change-buffer-mode buffer 'bonk-claude-form-mode))
    buffer))

(defun bonk/claude-open-form (form)
  "Shows FORM in place of the list.  The side windows of the panel close by
themselves, because the list is no longer the current buffer."
  (setf *bonk-claude-form* form)
  (switch-to-buffer (bonk/claude-form-buffer))
  (bonk/claude-paint-form))

(defun bonk/claude-close-form ()
  "Back to the list."
  (setf *bonk-claude-form* nil)
  (switch-to-buffer (bonk/claude-buffer))
  (bury-buffer (bonk/claude-form-buffer)))

;;; --- commands ------------------------------------------------------------------
(defun bonk/claude-form-move (step)
  "Moves the cursor STEP fields, stopping at the ends."
  (let ((form *bonk-claude-form*))
    (setf (bonk/claude-form-cursor form)
          (max 0 (min (1- (length (bonk/claude-form-fields form)))
                      (+ step (bonk/claude-form-cursor form)))))
    (bonk/claude-paint-form)))

(define-command bonk-claude-form-next () ()
  "Next field."
  (bonk/claude-form-move 1))

(define-command bonk-claude-form-previous () ()
  "Previous field."
  (bonk/claude-form-move -1))

(defun bonk/claude-form-choose (step)
  "Selects the choice STEP places away in the field under the cursor, going
round at the ends."
  (let ((field (bonk/claude-form-field)))
    (if (eq (bonk/claude-field-kind field) :choice)
        (let* ((choices (bonk/claude-field-choices field))
               (here (or (position (bonk/claude-field-value field) choices :test #'equal) 0)))
          (setf (bonk/claude-field-value field)
                (nth (mod (+ here step) (length choices)) choices))
          (bonk/claude-paint-form))
        (message "Claude: h and l change the fields with choices"))))

(define-command bonk-claude-form-choose-next () ()
  "The next choice of the field under the cursor."
  (bonk/claude-form-choose 1))

(define-command bonk-claude-form-choose-previous () ()
  "The previous choice of the field under the cursor."
  (bonk/claude-form-choose -1))

(define-command bonk-claude-form-start () ()
  "Sends the form, unless a field it needs is empty: then the cursor goes there."
  (let* ((form *bonk-claude-form*)
         (missing (find-if (lambda (field)
                             (and (bonk/claude-field-required field)
                                  (string= "" (bonk/claude-field-value field))))
                           (bonk/claude-form-fields form))))
    (cond (missing
           (setf (bonk/claude-form-cursor form)
                 (position missing (bonk/claude-form-fields form)))
           (bonk/claude-paint-form)
           (message "Claude: the ~(~A~) is empty" (bonk/claude-field-label missing)))
          (t
           (bonk/claude-close-form)
           (funcall (bonk/claude-form-on-start form) form)))))

(define-command bonk-claude-form-cancel () ()
  "Closes the form without doing anything."
  (bonk/claude-close-form)
  (message "Claude: cancelled"))

(define-command bonk-claude-form-edit () ()
  "Does what Enter means for the field under the cursor: asks for a text or a
folder (and then moves to the next field), goes to the next choice, or sends
the form."
  (let ((field (bonk/claude-form-field)))
    (flet ((set-and-move-on (value)
             (setf (bonk/claude-field-value field) value)
             (bonk/claude-form-move 1)))
      (ecase (bonk/claude-field-kind field)
        (:choice (bonk/claude-form-choose 1))
        (:button (bonk-claude-form-start))
        (:text
         (set-and-move-on
          (string-trim " " (prompt-for-string
                            (format nil "~A: " (bonk/claude-field-label field))
                            :initial-value (bonk/claude-field-value field)))))
        (:directory
         (set-and-move-on
          (uiop:native-namestring
           (prompt-for-directory (format nil "~A: " (bonk/claude-field-label field))
                                 :directory (bonk/claude-field-value field)
                                 :existing t))))))))
