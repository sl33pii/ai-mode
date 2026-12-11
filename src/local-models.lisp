;;;; local-models.lisp
;;;;
;;;; Which local models there are (background thread): the .gguf files in the
;;;; folders of `*bonk-ai-model-path*', with what `*bonk-ai-local-models*' says
;;;; about them, and the command that serves each one.  No buffer is touched.

(in-package :lem-user)

;;; A model is a plist:
;;;   :name     what the pickers and the list show
;;;   :id       the name the server serves it under; it tells which model a
;;;             running server has (/v1/models)
;;;   :file     the full path of the .gguf
;;;   :command  the command that serves it, still with {file} {port} {id}
;;;   :size     the size of the file in bytes, or NIL
;;;   :key      for the list of models: "model:<name>"

(defun bonk/ai-expand-home (path)
  "PATH (a string) with a leading ~ made into the home directory."
  (let ((home (string-right-trim "/" (uiop:native-namestring (user-homedir-pathname)))))
    (cond ((string= path "~") home)
          ((alexandria:starts-with-subseq "~/" path)
           (concatenate 'string home (subseq path 1)))
          (t path))))

(defun bonk/ai-model-directories ()
  "The folders of `*bonk-ai-model-path*' that exist, as pathnames."
  (loop :for entry :in *bonk-ai-model-path*
        :for directory := (ignore-errors
                           (uiop:directory-exists-p
                            (uiop:ensure-directory-pathname
                             (bonk/ai-expand-home (namestring entry)))))
        :when directory :collect directory))

(defun bonk/ai-gguf-files (directory)
  "The .gguf files directly in DIRECTORY, sorted by name."
  (sort (ignore-errors (uiop:directory-files directory "*.gguf"))
        #'string< :key #'file-namestring))

(defun bonk/ai-later-part-p (name)
  "Is NAME the second or a later part of a split model (…-00002-of-00003.gguf)?"
  (let ((of (search "-of-" name :from-end t)))
    (and of (<= 5 of)
         (let ((part (subseq name (- of 5) of)))
           (and (every #'digit-char-p part)
                (string/= part "00001"))))))

(defun bonk/ai-skip-file-p (name)
  "Is the .gguf called NAME something that is not offered on its own?"
  (or (some (lambda (prefix) (alexandria:starts-with-subseq prefix name))
            *bonk-ai-model-skip*)
      (alexandria:ends-with-subseq ".index.gguf" name)
      (bonk/ai-later-part-p name)))

(defun bonk/ai-file-id (name)
  "The id of a model file called NAME: the name without .gguf."
  (if (alexandria:ends-with-subseq ".gguf" name)
      (subseq name 0 (- (length name) 5))
      name))

(defun bonk/ai-make-model (file entry)
  "The model for FILE (a pathname), with what ENTRY (a plist of
`*bonk-ai-local-models*', or NIL) says about it."
  (let* ((id (or (getf entry :id) (bonk/ai-file-id (file-namestring file))))
         (name (or (getf entry :name) id)))
    (list :name name
          :id id
          :file (uiop:native-namestring file)
          :command (or (getf entry :command) *bonk-ai-llama-server-command*)
          :size (ignore-errors (with-open-file (in file :element-type '(unsigned-byte 8))
                                 (file-length in)))
          :key (format nil "model:~A" name))))

(defun bonk/ai-entry-file (entry directories)
  "Where the file of ENTRY is: its :file if that is an absolute path that
exists, or the first folder of DIRECTORIES that has it.  NIL if nowhere."
  (let ((file (getf entry :file)))
    (when (stringp file)
      (let ((expanded (bonk/ai-expand-home file)))
        (if (uiop:absolute-pathname-p expanded)
            (ignore-errors (uiop:file-exists-p expanded))
            (loop :for directory :in directories
                  :for candidate := (ignore-errors
                                     (uiop:file-exists-p (merge-pathnames file directory)))
                  :when candidate :return candidate))))))

(defun bonk/ai-find-local-models ()
  "The local models there are: first those of `*bonk-ai-local-models*' whose
file was found, in that order; then every other .gguf of the folders, in the
order of the folders.  Two with the same name: the first one wins."
  (let* ((directories (bonk/ai-model-directories))
         (models '())
         (claimed '()))                 ; the files an entry already took
    (dolist (entry *bonk-ai-local-models*)
      (alexandria:when-let ((file (bonk/ai-entry-file entry directories)))
        (push (uiop:native-namestring file) claimed)
        (push (bonk/ai-make-model file entry) models)))
    (dolist (directory directories)
      (dolist (file (bonk/ai-gguf-files directory))
        (unless (or (member (uiop:native-namestring file) claimed :test #'string=)
                    (bonk/ai-skip-file-p (file-namestring file)))
          (push (bonk/ai-make-model file nil) models))))
    (remove-duplicates (nreverse models)
                       :key (lambda (model) (getf model :name))
                       :test #'string= :from-end t)))

(defun bonk/ai-fill (template model)
  "TEMPLATE (a string) with {file}, {port} and {id} replaced for MODEL."
  (let ((text template))
    (loop :for (mark . value) :in (list (cons "{file}" (getf model :file))
                                        (cons "{port}" (princ-to-string *bonk-ai-local-port*))
                                        (cons "{id}" (getf model :id)))
          :do (loop :for hit := (search mark text)
                    :while hit
                    :do (setf text (concatenate 'string (subseq text 0 hit) value
                                                (subseq text (+ hit (length mark)))))))
    text))

(defun bonk/ai-server-command (model)
  "The command that serves MODEL, ready to run: a list of strings."
  (mapcar (lambda (part) (bonk/ai-fill (bonk/ai-expand-home part) model))
          (getf model :command)))

(defun bonk/ai-size-text (bytes)
  "BYTES as 1.2 GB or 640 MB."
  (cond ((null bytes) "?")
        ((<= (expt 1024 3) bytes) (format nil "~,1F GB" (/ bytes (expt 1024 3))))
        (t (format nil "~D MB" (round bytes (expt 1024 2))))))
