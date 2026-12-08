;;;; terminals.lisp
;;;;
;;;; Sessions and Lem terminals: which sessions already live in one, and opening
;;;; one to enter a session.

(in-package :lem-user)

;;; There are two ways for a session to be "inside" Lem:
;;;  - this panel opened it with Enter: the buffer of that terminal carries the
;;;    key of the session (`bonk-claude-key').  The mark is needed because
;;;    `claude attach' is only a client: the session does not hang from it;
;;;  - `claude' was started by hand in a Lem terminal: the PID of the shell of
;;;    that terminal is among the ancestors of the session's PID.
;;; No file is read here: the ancestors already come with the session and the
;;; PID of a terminal is a field of its native structure.
(defun bonk/claude-terminal-live-p (buffer)
  "Is BUFFER a terminal whose process is still alive?"
  (alexandria:when-let ((terminal (lem-terminal/terminal-mode::buffer-terminal buffer)))
    (and (not (lem-terminal/terminal::terminal-dead terminal))
         (not (lem-terminal/terminal:process-exited-p terminal)))))

(defun bonk/claude-terminal-table ()
  "The live terminals of Lem: a list of (PID KEY . BUFFER), where KEY is the
session this panel opened in it, or NIL."
  (loop :for buffer :in (buffer-list)
        :when (ignore-errors (bonk/claude-terminal-live-p buffer))
          :collect (list* (ignore-errors
                           (lem-terminal/ffi::terminal-pid
                            (lem-terminal/terminal::terminal-viscus
                             (lem-terminal/terminal-mode::buffer-terminal buffer))))
                          (buffer-value buffer 'bonk-claude-key)
                          buffer)))

(defun bonk/claude-session-buffer (session &optional (terminals (bonk/claude-terminal-table)))
  "The Lem buffer SESSION lives in, or NIL."
  (let ((key (getf session :key))
        (ancestors (getf session :ancestors)))
    (cddr (or (find key terminals :key #'second :test #'equal)
              (find-if (lambda (entry)
                         (and (first entry) (member (first entry) ancestors)))
                       terminals)))))

;;; --- entering a session ----------------------------------------------------------
(defun bonk/claude-show-session-buffer (buffer)
  "Shows BUFFER (a terminal) in the place of the panel, or jumps to the window
that already shows it, and fits the terminal to the size of the window."
  ;; The windows of the panel go first, so that the terminal is measured with
  ;; the width it will really have.
  (bonk/claude-close-windows)
  (alexandria:if-let ((window (first (get-buffer-windows buffer))))
    (switch-to-window window)
    (switch-to-buffer buffer))
  (alexandria:when-let ((terminal (lem-terminal/terminal-mode::buffer-terminal buffer)))
    (lem-terminal/terminal-mode::resize-terminal terminal (current-window))))

(defun bonk/claude-open-terminal (name program argv key)
  "Opens PROGRAM with ARGV (a list of strings, the first one the program
itself) in a new Lem terminal called NAME, in the window of the panel.  KEY is
the key of the session, or NIL.  It is what Lem's
`create-terminal-with-command' does, except that that one opens the terminal
in another window (`pop-to-buffer') and here it replaces the panel."
  ;; An earlier terminal of this same session that has already ended (left with
  ;; C-z, for instance) is deleted so that they do not pile up.
  (when key
    (dolist (buffer (buffer-list))
      (when (and (equal key (buffer-value buffer 'bonk-claude-key))
                 (not (ignore-errors (bonk/claude-terminal-live-p buffer))))
        (delete-buffer buffer))))
  (lem-terminal/terminal-mode::call-with-new-terminal-buffer
   name
   (list :directory "" :program program :argv argv)
   (lambda (buffer)
     ;; So that `M-x terminal-restart' repeats the same command.
     (setf (buffer-value buffer 'lem-terminal/terminal-mode::terminal-command)
           (list program argv))
     ;; The mark by which the panel recognises this terminal.
     (setf (buffer-value buffer 'bonk-claude-key) key)
     (change-buffer-mode buffer 'lem-terminal/terminal-mode::terminal-mode)
     (bonk/claude-show-session-buffer buffer))))

(defun bonk/claude-attach (session)
  "Opens `claude attach <id>' in a Lem terminal."
  (bonk/claude-open-terminal (format nil "*claude: ~A*" (getf session :name))
                             *bonk-claude-program*
                             (list *bonk-claude-program* "attach" (getf session :id))
                             (getf session :key)))
