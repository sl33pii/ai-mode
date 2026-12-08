;;;; init.lisp of the Lem that capture.sh runs.  It loads your own config if you
;;;; have one (theme, font, keys), makes sure the panel is loaded, and then runs
;;;; scene.lisp in a thread: the scene sends keys with `send-event' and saves
;;;; frames with weston-screenshooter.
(let ((own (merge-pathnames ".config/lem/init.lisp" (user-homedir-pathname))))
  (when (probe-file own)
    (load own)))
(in-package :lem-user)
(unless (fboundp 'bonk-claude)
  (load (uiop:getenv "SHOT_PANEL")))
(define-key *global-keymap* "C-c a" 'bonk-claude)

(defvar *shot-raw* (uiop:getenv "SHOT_RAW"))   ; where weston-screenshooter writes
(defvar *shot-out* (uiop:getenv "SHOT_OUT"))   ; where the named PNGs go
(defvar *shot-log* (uiop:getenv "SHOT_LOG"))

(defun shot-log (fmt &rest args)
  (with-open-file (o *shot-log* :direction :output :if-exists :append :if-does-not-exist :create)
    (apply #'format o fmt args)
    (terpri o)))

(defun k (spec)
  "Send the keys of SPEC (\"C-c a\", \"Return\") as if typed."
  (dolist (key (lem-core::parse-keyspec spec))
    (lem-core::send-event key)
    (sleep 0.05)))

(defun type-text (text)
  (loop :for c :across text :do (k (if (char= c #\space) "Space" (string c)))))

(defun ev (thunk)
  "Run THUNK on the editor thread."
  (lem-core::send-event thunk))

(defun shot (name)
  (sleep 0.3)
  (dolist (f (uiop:directory-files *shot-raw* "*.png")) (delete-file f))
  (uiop:run-program '("weston-screenshooter") :directory *shot-raw* :ignore-error-status t)
  (let ((f (first (uiop:directory-files *shot-raw* "*.png"))))
    (cond (f (uiop:copy-file f (merge-pathnames (format nil "~A.png" name) *shot-out*))
             (delete-file f)
             (shot-log "shot ~A" name))
          (t (shot-log "NO SHOT ~A" name)))))

(let ((script (uiop:getenv "SHOT_SCRIPT")))
  (when script
    (bt2:make-thread
     (lambda ()
       (sleep 4)
       (handler-case (load script) (error (e) (shot-log "ERROR ~A" e)))
       (shot-log "done ~A" script))
     :name "shot-driver")))
