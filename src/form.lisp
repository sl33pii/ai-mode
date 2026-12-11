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

(defstruct (bonk-ai-field (:conc-name bonk/ai-field-))
  key            ; the name the form's caller looks the value up by
  label
  kind
  value
  choices        ; for a :choice, the values it goes through
  required)      ; if not NIL, the form does not start while it is empty; a
                 ; function of the form says whether it is needed right now

(defstruct (bonk-ai-form (:conc-name bonk/ai-form-))
  title
  note           ; a line under the title, or NIL; or a function of the form
                 ; that returns one (it is called on every paint)
  fields
  (cursor 0)     ; the index of the field under the cursor
  on-start)      ; called with the form when it is sent

(defvar *bonk-ai-form* nil
  "The form on screen, or NIL.")

(defvar *bonk-ai-form-mode-keymap* (make-keymap :description "ai form"))

(define-major-mode bonk-ai-form-mode ()
    (:name "AI form"
     :keymap *bonk-ai-form-mode-keymap*)
  (setf (buffer-read-only-p (current-buffer)) t)
  (setf (variable-value 'line-wrap :buffer (current-buffer)) nil)
  (setf (variable-value 'highlight-line :buffer (current-buffer)) t))

(defmethod lem-vi-mode/core:mode-specific-keymaps ((mode bonk-ai-form-mode))
  (list *bonk-ai-form-mode-keymap*))

(defun bonk/ai-form-value (form key)
  "The value of the field KEY of FORM."
  (let ((field (find key (bonk/ai-form-fields form) :key #'bonk/ai-field-key)))
    (and field (bonk/ai-field-value field))))

(defun bonk/ai-form-field ()
  "The field under the cursor."
  (nth (bonk/ai-form-cursor *bonk-ai-form*)
       (bonk/ai-form-fields *bonk-ai-form*)))

;;; --- painting ----------------------------------------------------------------
(defparameter *bonk-ai-form-keys*
  '(("j/k" . "move") ("h/l" . "choose") ("Enter" . "edit") ("s" . "start") ("q" . "cancel"))
  "The keys painted at the bottom of the form.")

(defun bonk/ai-insert-choices (point field)
  "Every choice of FIELD on one line, the selected one between brackets."
  (dolist (choice (bonk/ai-field-choices field))
    (let ((name (or choice "default")))
      (if (equal choice (bonk/ai-field-value field))
          (insert-string point (format nil "[~A]" name) :attribute 'bonk-ai-key-attribute)
          (insert-string point (format nil " ~A " name) :attribute 'bonk-ai-dim-attribute))
      (insert-string point " "))))

(defun bonk/ai-insert-field (point field)
  "One line: the label of FIELD and its value.  A button is only its label."
  (let ((label (bonk/ai-field-label field))
        (value (bonk/ai-field-value field)))
    (if (eq (bonk/ai-field-kind field) :button)
        (insert-string point (format nil "   ▶ ~A" label) :attribute 'bonk-ai-title-attribute)
        (progn
          (insert-string point (format nil "   ~13A" label))
          (ecase (bonk/ai-field-kind field)
            (:choice (bonk/ai-insert-choices point field))
            (:directory (insert-string point (bonk/ai-short-path value 200)))
            (:text (if (string= value "")
                       (insert-string point "(empty: Enter to write it)"
                                      :attribute 'bonk-ai-dim-attribute)
                       (insert-string point (bonk/ai-clean value))))))))
  (insert-character point #\newline))

(defun bonk/ai-paint-form ()
  "Writes the form again and leaves the cursor on the line of its field."
  (let* ((form *bonk-ai-form*)
         (buffer (bonk/ai-form-buffer))
         (field-lines '()))
    (bonk/ai-with-writable (buffer point)
      (bonk/ai-insert-line point (cons (format nil " ~A" (bonk/ai-form-title form))
                                           'bonk-ai-title-attribute))
      (let ((note (bonk/ai-form-note form)))
        (when (functionp note)
          (setf note (funcall note form)))
        (when note
          (dolist (line (bonk/ai-wrap note 76))
            (bonk/ai-insert-line point (cons (format nil " ~A" line) 'bonk-ai-dim-attribute)))))
      (insert-character point #\newline)
      (dolist (field (bonk/ai-form-fields form))
        ;; The button stands a line apart from the fields.
        (when (eq (bonk/ai-field-kind field) :button)
          (insert-character point #\newline))
        (push (line-number-at-point point) field-lines)
        (bonk/ai-insert-field point field))
      (insert-character point #\newline)
      (insert-string point " ")
      (loop :for (key . what) :in *bonk-ai-form-keys*
            :do (insert-string point key :attribute 'bonk-ai-key-attribute)
                (insert-string point (format nil " ~A   " what))))
    (let ((point (buffer-point buffer)))
      (move-to-line point (nth (bonk/ai-form-cursor form) (reverse field-lines)))
      (line-start point))))

;;; --- opening and closing -------------------------------------------------------
(defun bonk/ai-form-buffer ()
  (let ((buffer (make-buffer "*ai: form*" :enable-undo-p nil)))
    (unless (eq (buffer-major-mode buffer) 'bonk-ai-form-mode)
      (change-buffer-mode buffer 'bonk-ai-form-mode))
    buffer))

(defun bonk/ai-open-form (form)
  "Shows FORM in place of the list.  The side windows of the panel close by
themselves, because the list is no longer the current buffer."
  (setf *bonk-ai-form* form)
  (switch-to-buffer (bonk/ai-form-buffer))
  (bonk/ai-paint-form))

(defun bonk/ai-close-form ()
  "Back to the list."
  (setf *bonk-ai-form* nil)
  (switch-to-buffer (bonk/ai-buffer))
  (bury-buffer (bonk/ai-form-buffer)))

;;; --- commands ------------------------------------------------------------------
(defun bonk/ai-form-move (step)
  "Moves the cursor STEP fields, stopping at the ends."
  (let ((form *bonk-ai-form*))
    (setf (bonk/ai-form-cursor form)
          (max 0 (min (1- (length (bonk/ai-form-fields form)))
                      (+ step (bonk/ai-form-cursor form)))))
    (bonk/ai-paint-form)))

(define-command bonk-ai-form-next () ()
  "Next field."
  (bonk/ai-form-move 1))

(define-command bonk-ai-form-previous () ()
  "Previous field."
  (bonk/ai-form-move -1))

(defun bonk/ai-form-choose (step)
  "Selects the choice STEP places away in the field under the cursor, going
round at the ends."
  (let ((field (bonk/ai-form-field)))
    (if (eq (bonk/ai-field-kind field) :choice)
        (let* ((choices (bonk/ai-field-choices field))
               (here (or (position (bonk/ai-field-value field) choices :test #'equal) 0)))
          (setf (bonk/ai-field-value field)
                (nth (mod (+ here step) (length choices)) choices))
          (bonk/ai-paint-form))
        (message "AI: h and l change the fields with choices"))))

(define-command bonk-ai-form-choose-next () ()
  "The next choice of the field under the cursor."
  (bonk/ai-form-choose 1))

(define-command bonk-ai-form-choose-previous () ()
  "The previous choice of the field under the cursor."
  (bonk/ai-form-choose -1))

(define-command bonk-ai-form-start () ()
  "Sends the form, unless a field it needs is empty: then the cursor goes there."
  (let* ((form *bonk-ai-form*)
         (missing (find-if (lambda (field)
                             (let ((required (bonk/ai-field-required field)))
                               (and required
                                    (or (not (functionp required)) (funcall required form))
                                    (string= "" (bonk/ai-field-value field)))))
                           (bonk/ai-form-fields form))))
    (cond (missing
           (setf (bonk/ai-form-cursor form)
                 (position missing (bonk/ai-form-fields form)))
           (bonk/ai-paint-form)
           (message "AI: the ~(~A~) is empty" (bonk/ai-field-label missing)))
          (t
           (bonk/ai-close-form)
           (funcall (bonk/ai-form-on-start form) form)))))

(define-command bonk-ai-form-cancel () ()
  "Closes the form without doing anything."
  (bonk/ai-close-form)
  (message "AI: cancelled"))

(define-command bonk-ai-form-edit () ()
  "Does what Enter means for the field under the cursor: asks for a text or a
folder (and then moves to the next field), goes to the next choice, or sends
the form."
  (let ((field (bonk/ai-form-field)))
    (flet ((set-and-move-on (value)
             (setf (bonk/ai-field-value field) value)
             (bonk/ai-form-move 1)))
      (ecase (bonk/ai-field-kind field)
        (:choice (bonk/ai-form-choose 1))
        (:button (bonk-ai-form-start))
        (:text
         (set-and-move-on
          (string-trim " " (prompt-for-string
                            (format nil "~A: " (bonk/ai-field-label field))
                            :initial-value (bonk/ai-field-value field)))))
        (:directory
         (set-and-move-on
          (uiop:native-namestring
           (prompt-for-directory (format nil "~A: " (bonk/ai-field-label field))
                                 :directory (bonk/ai-field-value field)
                                 :existing t))))))))
