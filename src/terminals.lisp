;;;; terminals.lisp
;;;;
;;;; Sessions and Lem terminals: which sessions already live in one, opening
;;;; one to enter a session, and keeping its screen in view.

(in-package :lem-user)

;;; There are two ways for a session to be "inside" Lem:
;;;  - this panel opened it with Enter: the buffer of that terminal carries the
;;;    key of the session (`bonk-ai-key').  The mark is needed because
;;;    `claude attach' is only a client: the session does not hang from it;
;;;  - `claude' was started by hand in a Lem terminal: the PID of the shell of
;;;    that terminal is among the ancestors of the session's PID.
;;; No file is read here: the ancestors already come with the session and the
;;; PID of a terminal is a field of its native structure.
(defun bonk/ai-terminal-live-p (buffer)
  "Is BUFFER a terminal whose process is still alive?"
  (alexandria:when-let ((terminal (lem-terminal/terminal-mode::buffer-terminal buffer)))
    (and (not (lem-terminal/terminal::terminal-dead terminal))
         (not (lem-terminal/terminal:process-exited-p terminal)))))

(defun bonk/ai-terminal-table ()
  "The live terminals of Lem: a list of (PID KEY . BUFFER), where KEY is the
session this panel opened in it, or NIL."
  (loop :for buffer :in (buffer-list)
        :when (ignore-errors (bonk/ai-terminal-live-p buffer))
          :collect (list* (ignore-errors
                           (lem-terminal/ffi::terminal-pid
                            (lem-terminal/terminal::terminal-viscus
                             (lem-terminal/terminal-mode::buffer-terminal buffer))))
                          (buffer-value buffer 'bonk-ai-key)
                          buffer)))

(defun bonk/ai-session-buffer (session &optional (terminals (bonk/ai-terminal-table)))
  "The Lem buffer SESSION lives in, or NIL."
  (let ((key (getf session :key))
        (ancestors (getf session :ancestors)))
    (cddr (or (find key terminals :key #'second :test #'equal)
              (find-if (lambda (entry)
                         (and (first entry) (member (first entry) ancestors)))
                       terminals)))))

;;; --- keeping the screen in view --------------------------------------------------
;;; The buffer of a Lem terminal holds only the rows of its screen and the
;;; terminal is as tall as its window, so the window must start on line 1.
;;; Lem does not keep it there.  When the window shrinks (the key popup of
;;; C-SPC, a bottom window), it is drawn once before the terminal is resized:
;;; the cursor on Claude Code's prompt falls below it and Lem scrolls down to
;;; show it.  When the window grows back nothing scrolls it up, and the prompt,
;;; always near the bottom, never makes Lem do it: the top rows stay hidden and
;;; the window ends in empty lines, a bit more after each popup.  Lem also keeps
;;; that view for the buffer when the panel takes its window, and Enter brought
;;; it back.  So the terminals the panel shows are put back on line 1 after
;;; each paint and on entering.
(defun bonk/ai-fit-terminal-view (buffer)
  "Puts each window showing BUFFER back on line 1 if the whole buffer fits in
it.  A window shorter than the buffer (the terminal is still bigger, or the
history is shown above the screen) is left to Lem."
  (dolist (window (lem-terminal/terminal:buffer-windows buffer))
    (let ((view (window-view-point window)))
      (when (and (not (start-buffer-p view))
                 (<= (buffer-nlines buffer) (window-height-without-modeline window)))
        (buffer-start view)))))

;; After each paint of a terminal the panel showed.  It runs in the editor
;; thread (the render timer of the terminal) and only moves window points.
(defmethod lem-terminal/terminal:render :after ((terminal lem-terminal/terminal::terminal))
  (let ((buffer (lem-terminal/terminal::terminal-buffer terminal)))
    (when (buffer-value buffer 'bonk-ai-fit-view)
      (bonk/ai-fit-terminal-view buffer))))

;;; --- entering a session ----------------------------------------------------------
(defun bonk/ai-show-session-buffer (buffer)
  "Shows BUFFER (a terminal) in the place of the panel, or jumps to the window
that already shows it, fits the terminal to the size of the window and shows
its screen from the first row."
  ;; The windows of the panel go first, so that the terminal is measured with
  ;; the width it will really have.
  (bonk/ai-close-windows)
  (alexandria:if-let ((window (first (get-buffer-windows buffer))))
    (switch-to-window window)
    (switch-to-buffer buffer))
  (alexandria:when-let ((terminal (lem-terminal/terminal-mode::buffer-terminal buffer)))
    (setf (buffer-value buffer 'bonk-ai-fit-view) t)
    (lem-terminal/terminal-mode::resize-terminal terminal (current-window))
    ;; Now too: an idle session draws nothing, so no paint would fix the view
    ;; Lem kept for the buffer.
    (bonk/ai-fit-terminal-view buffer)))

(defun bonk/ai-open-terminal (name program argv key)
  "Opens PROGRAM with ARGV (a list of strings, the first one the program
itself) in a new Lem terminal called NAME, in the window of the panel.  KEY is
the key of the session, or NIL.  It is what Lem's
`create-terminal-with-command' does, except that that one opens the terminal
in another window (`pop-to-buffer') and here it replaces the panel."
  ;; An earlier terminal of this same session that has already ended (left with
  ;; C-z, for instance) is deleted so that they do not pile up.
  (when key
    (dolist (buffer (buffer-list))
      (when (and (equal key (buffer-value buffer 'bonk-ai-key))
                 (not (ignore-errors (bonk/ai-terminal-live-p buffer))))
        (delete-buffer buffer))))
  (lem-terminal/terminal-mode::call-with-new-terminal-buffer
   name
   (list :directory "" :program program :argv argv)
   (lambda (buffer)
     ;; So that `M-x terminal-restart' repeats the same command.
     (setf (buffer-value buffer 'lem-terminal/terminal-mode::terminal-command)
           (list program argv))
     ;; The mark by which the panel recognises this terminal.
     (setf (buffer-value buffer 'bonk-ai-key) key)
     (change-buffer-mode buffer 'lem-terminal/terminal-mode::terminal-mode)
     (bonk/ai-show-session-buffer buffer))))

(defun bonk/ai-attach (session)
  "Opens `claude attach <id>' in a Lem terminal."
  (bonk/ai-open-terminal (format nil "*claude: ~A*" (getf session :name))
                             *bonk-ai-claude-program*
                             (list *bonk-ai-claude-program* "attach" (getf session :id))
                             (getf session :key)))
