;;;; bonk-claude.lisp
;;;;
;;;; A control panel for Claude Code sessions, in the style of htop or
;;;; lazydocker: on the left the list of sessions (interactive and background),
;;;; on the right the latest output of the session under the cursor, at the
;;;; bottom the key bar.  It refreshes by itself while it is on screen.
;;;;
;;;; Load it from your init.lisp and bind `bonk-claude' to a key:
;;;;
;;;;   (load (merge-pathnames "bonk-claude.lisp" (lem-home)))
;;;;   (define-key *global-keymap* "C-c a" 'bonk-claude)
;;;;
;;;;   j k g G   move               /   filter         o   change the sort order
;;;;   a         active / all       r   refresh        i   hide or show the detail
;;;;   J K       page the detail    Tab sessions / agent definitions
;;;;   Enter     enter the session (or open the .md)   q   quit
;;;;   n         new background session (N: also asks model and permission mode)
;;;;   x         stop         d   remove from the list    R   respawn
;;;;   m         copy of the session with another model
;;;;
;;;; How it works: a timer fires every `*bonk-claude-interval*' ms and checks
;;;; whether the panel is in a window.  If it is, a background thread runs
;;;; `claude agents --json', reads the files it needs and returns a digested
;;;; list of sessions; the editor thread only paints it.  Each request carries
;;;; a number: an answer that arrives late is dropped.
;;;;
;;;; Entering (Enter) opens `claude attach <id>' in a Lem terminal, or jumps to
;;;; the Lem terminal the session already lives in.  Note: `claude attach' on a
;;;; stopped session wakes it up.
;;;; The actions that change something (n, x, d, R) run `claude --bg', `claude
;;;; stop', `claude rm' and `claude respawn' in a background thread and show
;;;; what the CLI answers, as is, under the header.  They only work on
;;;; background sessions; stop and remove ask first; `claude rm' is never
;;;; called with the forcing options.
;;;;
;;;; Lem internals it uses (the first things that can break on an update):
;;;; `lem/transient::show-transient' (to stay out of the way of the key popup),
;;;; `lem-vi-mode/core:mode-specific-keymaps' and, to enter a session, four of
;;;; the terminal: `lem-terminal/terminal-mode::call-with-new-terminal-buffer',
;;;; `::resize-terminal', `lem-terminal/terminal::terminal-viscus' and
;;;; `lem-terminal/ffi::terminal-pid'.
;;;; From Claude Code it depends on: the output of `claude agents --json' and
;;;; of `claude logs', and on two undocumented formats under ~/.claude/projects
;;;; (the .jsonl conversations and subagents/*.meta.json), read defensively.
;;;;
;;;; Written with Claude Code.  Licence: MIT (see LICENSE).

(in-package :lem-user)

;;; ---------------------------------------------------------------------------
;;; Settings
;;; ---------------------------------------------------------------------------
(defvar *bonk-claude-program* "claude"
  "The Claude Code executable.  Looked up in the PATH.")

(defvar *bonk-claude-interval* 3000
  "Milliseconds between refreshes.  `claude agents --json' takes about 50 ms.")

(defvar *bonk-claude-timeout* 5
  "Seconds each `claude' command is allowed to run.")

(defvar *bonk-claude-detail-delay* 120
  "Milliseconds the cursor must rest before the detail of the row is fetched.")

(defvar *bonk-claude-transcript-bytes* (* 512 1024)
  "Only this much of the end of a conversation file is read.")

(defvar *bonk-claude-action-timeout* 30
  "Seconds an action (new, stop, remove, respawn) is allowed to take.")

(defvar *bonk-claude-permission-modes*
  '("acceptEdits" "auto" "bypassPermissions" "manual" "dontAsk" "plan")
  "The values of `--permission-mode' that N offers (from `claude --help').")

(defvar *bonk-claude-show-subagents* t
  "If not NIL, the unfinished subagents of each live session are listed under it.
They come from an internal file of Claude Code (subagents/*.meta.json).")

(defvar *bonk-claude-projects-directory*
  (merge-pathnames ".claude/projects/" (user-homedir-pathname))
  "Where Claude Code keeps the conversations.")

;; Hiding folder names.  Paths show up in many places (the project column, the
;; detail, the screen of a session, what the CLI answers), and sometimes they
;; should not: a screenshot, a screen share.  Each pair replaces a piece of text
;; wherever the panel paints it; nothing on disk and no command is affected.
(defun bonk/claude-parse-masks (text)
  "TEXT like \"FROM=TO:FROM2=TO2\" as an alist ((FROM . TO) ...).  Pieces
without an `=' or with an empty FROM are skipped."
  (loop :for piece :in (uiop:split-string (or text "") :separator '(#\:))
        :for cut := (position #\= piece)
        :when (and cut (plusp cut))
          :collect (cons (subseq piece 0 cut) (subseq piece (1+ cut)))))

(defvar *bonk-claude-path-masks*
  (bonk/claude-parse-masks (uiop:getenv "LEM_CLAUDE_PATH_MASKS"))
  "An alist of (FROM . TO): every FROM in a text the panel shows is painted as
TO.  It starts from the environment variable LEM_CLAUDE_PATH_MASKS, written as
FROM=TO pairs separated by colons, for example
  LEM_CLAUDE_PATH_MASKS='/home/me/clients/acme=~/work:~/clients/acme=~/work'
Longer FROMs should come first.  It only changes what is displayed.")

(define-attribute bonk-claude-title-attribute
  (t :foreground :base0D :bold t))

(define-attribute bonk-claude-dim-attribute
  (t :foreground :base03))

(define-attribute bonk-claude-error-attribute
  (t :foreground :base08 :bold t))

(define-attribute bonk-claude-waiting-attribute
  (t :foreground :base08 :bold t :reverse t))

(define-attribute bonk-claude-busy-attribute
  (t :foreground :base0B :bold t))

(define-attribute bonk-claude-idle-attribute
  (t :foreground :base0D))

(define-attribute bonk-claude-user-attribute
  (t :foreground :base0A :bold t))

(define-attribute bonk-claude-key-attribute
  (t :foreground :base0A :bold t))

;;; ---------------------------------------------------------------------------
;;; State
;;; ---------------------------------------------------------------------------
(defvar *bonk-claude-buffer* nil "The buffer of the list (*claude*).")
(defvar *bonk-claude-detail-buffer* nil)
(defvar *bonk-claude-help-buffer* nil)

(defvar *bonk-claude-view* :sessions
  "What the list shows: :sessions or :definitions.")

(defvar *bonk-claude-sessions* '()
  "The sessions of the last good answer of `claude agents --json'.")

(defvar *bonk-claude-definitions* '()
  "The agent definitions found by the last refresh.")

(defvar *bonk-claude-error* nil
  "The text of the last error while fetching the list, or NIL if it went well.")

(defvar *bonk-claude-notice* nil
  "What the last action answered: (ATTRIBUTE . LINES), or NIL.  It is painted
under the header until the next action or a manual refresh with r.")

(defvar *bonk-claude-origin-project* nil
  "The project root of the buffer the panel was opened from: the directory
that n proposes for a new session.")

(defvar *bonk-claude-data-time* nil
  "When (universal time) the last good answer arrived.")

(defvar *bonk-claude-all* nil
  "If not NIL, finished sessions are requested too (--all).")

(defvar *bonk-claude-sort* :state
  "The order of the list: :state, :age, :name or :project.")

(defvar *bonk-claude-filter* nil
  "The filter text, or NIL.")

(defvar *bonk-claude-detail-on* t
  "If not NIL, the detail is open.")

(defvar *bonk-claude-generation* 0
  "Goes up with each request for the list; an answer of another generation is dropped.")

(defvar *bonk-claude-in-flight* nil
  "Universal time at which the request that has not come back yet left, or NIL.")

(defvar *bonk-claude-detail-generation* 0)

(defvar *bonk-claude-detail-key* nil
  "The row the detail belongs to (or was requested for).")

(defvar *bonk-claude-detail-plan* nil
  "The last thing painted in the detail: a plist with :header and :body.")

(defvar *bonk-claude-detail-offset* 0
  "How many lines the detail has been scrolled up from the end.")

(defvar *bonk-claude-timer* nil "The refresh timer.")
(defvar *bonk-claude-detail-timer* nil "The timer that waits for the cursor to rest.")

(defvar *bonk-claude-origin-directory* nil
  "The directory of the buffer the panel was opened from.")

(defvar *bonk-claude-previous-buffer* nil
  "The buffer `q' goes back to.")

;;; ---------------------------------------------------------------------------
;;; Text and time helpers (they touch no buffer: safe in any thread)
;;; ---------------------------------------------------------------------------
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

;;; ---------------------------------------------------------------------------
;;; Calling `claude' (background thread)
;;; ---------------------------------------------------------------------------
(defun bonk/claude-run (arguments &key directory with-errors (timeout *bonk-claude-timeout*))
  "Runs `claude ARGUMENTS' behind `timeout'.  Returns the output and the exit
code.  124 means the clock cut it and 127 that the program does not exist.
With DIRECTORY, it runs there; with WITH-ERRORS, standard error is mixed into
the output (to show why an action failed)."
  (multiple-value-bind (output error-output code)
      (uiop:run-program (list* "timeout" (princ-to-string timeout)
                               *bonk-claude-program* arguments)
                        :input nil
                        :output :string
                        :error-output (if with-errors :output nil)
                        :directory directory
                        :ignore-error-status t
                        :external-format '(:utf-8 :replacement #\?))
    (declare (ignore error-output))
    (values (or output "") code)))

(defun bonk/claude-number (value)
  (and (realp value) value))

(defun bonk/claude-string (value)
  (and (stringp value) value))

(defun bonk/claude-parse-session (object)
  "One entry of `claude agents --json' as a plist, or NIL if it is not an object.
No field is taken for granted: a missing one stays NIL."
  (when (hash-table-p object)
    (let* ((session-id (bonk/claude-string (gethash "sessionId" object)))
           (id (bonk/claude-string (gethash "id" object)))
           (pid (bonk/claude-number (gethash "pid" object)))
           (started (bonk/claude-number (gethash "startedAt" object))))
      (list :key (or session-id id (and pid (format nil "pid-~D" pid)) "?")
            :session-id session-id
            :id id
            :pid pid
            :cwd (bonk/claude-string (gethash "cwd" object))
            :kind (bonk/claude-string (gethash "kind" object))
            ;; startedAt is in Unix milliseconds.
            :started (and started (floor started 1000))
            :name (or (bonk/claude-string (gethash "name" object)) id "(no name)")
            :status (bonk/claude-string (gethash "status" object))
            :state (bonk/claude-string (gethash "state" object))
            :waiting-for (bonk/claude-string (gethash "waitingFor" object))))))

(defun bonk/claude-session-directory (session-id)
  "The <sessionId>/ directory of a session inside ~/.claude/projects, or NIL.
It is searched by id in every project folder, instead of rebuilding the
folder name from the cwd."
  (when (and session-id (every (lambda (c) (or (alphanumericp c) (char= c #\-))) session-id))
    (first (ignore-errors
            (directory (merge-pathnames (format nil "*/~A/" session-id)
                                        *bonk-claude-projects-directory*))))))

(defun bonk/claude-transcript-file (session-id)
  "The .jsonl of the conversation SESSION-ID, or NIL."
  (when (and session-id (every (lambda (c) (or (alphanumericp c) (char= c #\-))) session-id))
    (first (ignore-errors
            (directory (merge-pathnames (format nil "*/~A.jsonl" session-id)
                                        *bonk-claude-projects-directory*))))))

(defun bonk/claude-subagents (session-id)
  "The unfinished subagents of SESSION-ID: each one a plist with :type,
:description, :model and :quiet (seconds since it last wrote).
A .meta.json that cannot be understood is skipped."
  (let ((directory (bonk/claude-session-directory session-id))
        (now (get-universal-time))
        (result '()))
    (when directory
      (dolist (meta (ignore-errors
                     (directory (merge-pathnames "subagents/*.meta.json" directory))))
        (ignore-errors
         (let ((object (yason:parse (uiop:read-file-string meta))))
           (when (and (hash-table-p object)
                      (not (eq t (gethash "finished" object))))
             (let* ((name (file-namestring meta))
                    ;; agent-<id>.meta.json -> agent-<id>.jsonl, which is where it writes.
                    (log (merge-pathnames
                          (format nil "~A.jsonl"
                                  (subseq name 0 (search ".meta.json" name)))
                          meta))
                    (written (ignore-errors (file-write-date log))))
               (push (list :type (or (bonk/claude-string (gethash "agentType" object)) "agent")
                           :description (or (bonk/claude-string (gethash "description" object)) "")
                           :model (bonk/claude-string (gethash "model" object))
                           :quiet (and written (- now written)))
                     result)))))))
    ;; The one that wrote most recently first; eight at most.
    (let ((sorted (sort result #'< :key (lambda (agent) (or (getf agent :quiet) most-positive-fixnum)))))
      (subseq sorted 0 (min 8 (length sorted))))))

;;; --- which process does a session hang from? --------------------------------
;;; To know whether an interactive session lives inside a Lem terminal, the PID
;;; of each terminal is compared with the ancestors of the session's PID.
;;; The ancestors are read from /proc here, in the background thread, and travel
;;; with the session (:ancestors); the editor thread only compares numbers.
(defun bonk/claude-parent-pid (pid)
  "The PID of the parent of PID according to /proc/PID/stat, or NIL."
  (ignore-errors
   (with-open-file (stream (format nil "/proc/~D/stat" pid) :external-format :latin-1)
     ;; "pid (name) state ppid ...": the name may contain spaces and
     ;; parentheses, so the count starts at the last ')'.
     (let* ((line (read-line stream))
            (close (position #\) line :from-end t))
            (fields (uiop:split-string (subseq line (+ close 2)) :separator " ")))
       (parse-integer (second fields))))))

(defun bonk/claude-ancestors (pid)
  "PID and its ancestors, from the nearest to the farthest (without 1)."
  (loop :repeat 32
        :while (and (integerp pid) (< 1 pid))
        :collect pid
        :do (setf pid (bonk/claude-parent-pid pid))))

(defun bonk/claude-fetch-sessions (all)
  "Asks the CLI for the list.  Returns (:sessions LIST) or (:error TEXT)."
  (handler-case
      (multiple-value-bind (output code)
          (bonk/claude-run (if all '("agents" "--json" "--all") '("agents" "--json")))
        (cond ((eql code 127)
               (list :error (format nil "cannot find `~A' in the PATH" *bonk-claude-program*)))
              ((eql code 124)
               (list :error (format nil "claude took more than ~D s" *bonk-claude-timeout*)))
              ((not (eql code 0))
               (list :error (format nil "claude exited with code ~A" code)))
              (t
               (let ((parsed (handler-case (yason:parse output)
                               (error () :bad))))
                 (if (not (listp parsed))
                     (list :error "unreadable JSON from `claude agents'")
                     (let ((sessions (remove nil (mapcar #'bonk/claude-parse-session parsed))))
                       (dolist (session sessions)
                         (when (getf session :pid)
                           (nconc session
                                  (list :ancestors
                                        (bonk/claude-ancestors (getf session :pid))))))
                       (when *bonk-claude-show-subagents*
                         (dolist (session sessions)
                           ;; Only for the live ones: a dead session can leave
                           ;; subagents that were never marked as finished.
                           (when (getf session :pid)
                             (nconc session
                                    (list :subagents
                                          (ignore-errors
                                           (bonk/claude-subagents
                                            (getf session :session-id))))))))
                       (list :sessions sessions)))))))
    (error (condition)
      (list :error (bonk/claude-clean (princ-to-string condition))))))

;;; --- agent definitions ------------------------------------------------------
(defun bonk/claude-agents-directories (origin)
  "The .claude/agents/ directories that apply: the one of the project of ORIGIN
(the first one found walking up from there) and the one in the home directory."
  (let* ((home (user-homedir-pathname))
         (home-agents (merge-pathnames ".claude/agents/" home))
         (project-agents
           (loop :for directory := (and origin (uiop:ensure-directory-pathname origin))
                   :then (uiop:pathname-parent-directory-pathname directory)
                 :while directory
                 :for candidate := (merge-pathnames ".claude/agents/" directory)
                 :when (and (uiop:directory-exists-p candidate)
                            (not (equal candidate home-agents)))
                   :do (return candidate)
                 :until (equal directory (uiop:pathname-parent-directory-pathname directory)))))
    (remove nil (list (and project-agents (cons "project" project-agents))
                      (and (uiop:directory-exists-p home-agents)
                           (cons "user" home-agents))))))

(defun bonk/claude-fetch-definitions (origin)
  "The .md files of the agent directories, as plists with :key (the file)."
  (ignore-errors
   (loop :for (scope . directory) :in (bonk/claude-agents-directories origin)
         :append (loop :for file :in (sort (uiop:directory-files directory "*.md")
                                           #'string< :key #'namestring)
                       :collect (list :key (uiop:native-namestring file)
                                      :name (pathname-name file)
                                      :scope scope
                                      :directory (uiop:native-namestring directory))))))

;;; ---------------------------------------------------------------------------
;;; The detail (background thread)
;;; ---------------------------------------------------------------------------
;;; A detail plan is a plist:
;;;   :header  fixed lines at the top, each a STRING or (STRING . ATTRIBUTE)
;;;   :body    lines that can be paged with J/K; the end is shown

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

;;; --- the conversation (.jsonl) ------------------------------------------------
;;; The format is undocumented.  Rules: only the end of the file is read; a
;;; line is decoded only if it looks like a type of interest and is not huge;
;;; a line that cannot be understood is skipped; and only a few fields of each
;;; record are looked at, checking their type.
(defun bonk/claude-read-tail (file limit)
  "The complete lines of the last LIMIT bytes of FILE."
  (with-open-file (in file :element-type '(unsigned-byte 8))
    (let* ((size (file-length in))
           (start (max 0 (- size limit)))
           (bytes (make-array (- size start) :element-type '(unsigned-byte 8))))
      (file-position in start)
      (let* ((end (read-sequence bytes in))
             (text (sb-ext:octets-to-string
                    bytes :end end
                    :external-format '(:utf-8 :replacement #\replacement_character)))
             (lines (uiop:split-string text :separator '(#\newline))))
        ;; If reading did not start at the beginning, the first line is partial.
        (if (plusp start) (rest lines) lines)))))

(defparameter *bonk-claude-record-marks*
  '("\"type\":\"user\"" "\"type\":\"assistant\"" "\"type\":\"ai-title\"")
  "A line of the .jsonl is decoded only if it contains one of these marks.")

(defun bonk/claude-tool-summary (block)
  "One line for a tool_use block: Tool(the most descriptive part of its input)."
  (let* ((input (bonk/claude-json-get block "input"))
         (hint (and (hash-table-p input)
                    (some (lambda (key) (bonk/claude-string (gethash key input)))
                          '("description" "command" "file_path" "pattern" "prompt" "url")))))
    (format nil "⏺ ~A~@[(~A)~]"
            (or (bonk/claude-string (bonk/claude-json-get block "name")) "tool")
            (and hint (bonk/claude-fit (bonk/claude-clean hint)
                                       (min 70 (length (bonk/claude-clean hint))))))))

(defun bonk/claude-record-messages (record)
  "The pieces shown of a user or assistant record: a list of (WHO . TEXT),
with WHO :user, :assistant or :tool."
  (let ((type (bonk/claude-json-get record "type"))
        (content (bonk/claude-json-get record "message" "content"))
        (result '()))
    (flet ((user-text (text)
             ;; What starts with "<" is put there by Claude Code (notices,
             ;; output of local commands); nobody typed it.
             (let ((text (string-trim '(#\space #\newline #\tab) text)))
               (when (and (plusp (length text)) (char/= #\< (char text 0)))
                 (push (cons :user text) result)))))
      (cond ((or (eq t (gethash "isMeta" record)) (eq t (gethash "isSidechain" record))))
            ((equal type "user")
             (cond ((stringp content) (user-text content))
                   ((listp content)
                    (dolist (block content)
                      (when (equal "text" (bonk/claude-json-get block "type"))
                        (alexandria:when-let
                            ((text (bonk/claude-string (bonk/claude-json-get block "text"))))
                          (user-text text)))))))
            ((equal type "assistant")
             (when (listp content)
               (dolist (block content)
                 (let ((block-type (bonk/claude-json-get block "type")))
                   (cond ((equal block-type "text")
                          (alexandria:when-let
                              ((text (bonk/claude-string (bonk/claude-json-get block "text"))))
                            (let ((text (string-trim '(#\space #\newline #\tab) text)))
                              (when (plusp (length text))
                                (push (cons :assistant text) result)))))
                         ((equal block-type "tool_use")
                          (push (cons :tool (bonk/claude-tool-summary block)) result)))))))))
    (nreverse result)))

(defun bonk/claude-transcript (session-id width)
  "Reads the end of the conversation SESSION-ID.  Returns a plist with :body
(lines for the detail), :model, :input-tokens and :title; or NIL if there is no file."
  (alexandria:when-let ((file (bonk/claude-transcript-file session-id)))
    (let ((messages '()) (model nil) (input-tokens nil) (title nil))
      (dolist (line (bonk/claude-read-tail file *bonk-claude-transcript-bytes*))
        (when (and (< (length line) 300000)
                   (some (lambda (mark) (search mark line)) *bonk-claude-record-marks*))
          (ignore-errors                ; a broken line is skipped
           (let* ((record (yason:parse line))
                  (type (bonk/claude-json-get record "type")))
             (when (hash-table-p record)
               (cond ((equal type "ai-title")
                      (setf title (or (bonk/claude-string (gethash "aiTitle" record)) title)))
                     ((member type '("user" "assistant") :test #'equal)
                      (when (equal type "assistant")
                        (alexandria:when-let
                            ((name (bonk/claude-string
                                    (bonk/claude-json-get record "message" "model"))))
                          (setf model name))
                        ;; What was sent in the last request: three fields of usage.
                        (let ((usage (bonk/claude-json-get record "message" "usage")))
                          (when (hash-table-p usage)
                            (let ((parts (mapcar (lambda (key)
                                                   (bonk/claude-number (gethash key usage)))
                                                 '("input_tokens"
                                                   "cache_read_input_tokens"
                                                   "cache_creation_input_tokens"))))
                              (when (every #'identity parts)
                                (setf input-tokens (reduce #'+ parts)))))))
                      (dolist (message (bonk/claude-record-messages record))
                        (push message messages)))))))))
      ;; MESSAGES goes from newest to oldest.  The last 40 are enough.
      (let ((body '()))
        (dolist (message (reverse (subseq messages 0 (min 40 (length messages)))))
          (destructuring-bind (who . text) message
            (let* ((text (if (< 2000 (length text))
                             (concatenate 'string (subseq text 0 2000) " […]")
                             text))
                   (prefix (ecase who (:user "you: ") (:assistant "claude: ") (:tool "")))
                   (lines (bonk/claude-wrap (bonk/claude-mask (concatenate 'string prefix text))
                                            width)))
              (ecase who
                (:user (push "" body)
                 (dolist (line lines) (push (cons line 'bonk-claude-user-attribute) body)))
                (:assistant (push "" body)
                 (dolist (line lines) (push line body)))
                (:tool
                 (dolist (line lines) (push (cons line 'bonk-claude-dim-attribute) body)))))))
        (list :body (nreverse body) :model model :input-tokens input-tokens :title title)))))

;;; --- the state of a session, in words -----------------------------------------
(defun bonk/claude-state (session)
  "Returns three values for SESSION: the word for its state, its attribute and
its rank in the order by state.  It only uses what the CLI says: `waiting' is
the one waiting for an answer.  An unknown value is shown as is."
  (let ((status (getf session :status))
        (state (getf session :state)))
    (cond ((equal status "waiting") (values "WAITING" 'bonk-claude-waiting-attribute 0))
          ;; Stopped: the CLI has said `stopped' at times, and at others it keeps
          ;; the previous `state' and only drops the `pid'.  No process: stopped.
          ((or (equal state "stopped")
               (and (null (getf session :pid))
                    (equal (getf session :kind) "background")))
           (values "stopped" 'bonk-claude-dim-attribute 4))
          ((equal status "busy") (values "working" 'bonk-claude-busy-attribute 1))
          ((equal state "done") (values "done" 'bonk-claude-dim-attribute 3))
          ((equal status "idle") (values "idle" 'bonk-claude-idle-attribute 2))
          (t (values (or status state "?") 'bonk-claude-dim-attribute 5)))))

(defun bonk/claude-kind (session)
  (let ((kind (getf session :kind)))
    (cond ((equal kind "interactive") "int")
          ((equal kind "background") "bg")
          (t (or kind "?")))))

(defun bonk/claude-wrap-header (width lines)
  "LINES (STRING, (STRING . ATTRIBUTE) or NIL) without the NILs and with the
lines that do not fit in WIDTH split in several, each piece with its attribute."
  (loop :for line :in lines
        :when line
          :append (let ((text (if (consp line) (car line) line)))
                    (mapcar (lambda (piece)
                              (if (consp line) (cons piece (cdr line)) piece))
                            (bonk/claude-wrap text width)))))

(defun bonk/claude-session-plan (session width)
  "The detail plan of SESSION for a window WIDTH columns wide."
  (multiple-value-bind (word attribute) (bonk/claude-state session)
    (let* ((background (equal (getf session :kind) "background"))
           (alive (getf session :pid))
           (transcript (ignore-errors
                        (bonk/claude-transcript (getf session :session-id) width)))
           (logs (and background alive (getf session :id)
                      (ignore-errors (bonk/claude-logs-body (getf session :id) width))))
           (body (or logs
                     (getf transcript :body)
                     (bonk/claude-wrap-header
                      width
                      (list (cons (if (getf session :session-id)
                                      "cannot find the conversation of this session"
                                      "the CLI does not give the conversation id")
                                  'bonk-claude-dim-attribute))))))
      (list
       :header
       (bonk/claude-wrap-header
        width
               (list
                (cons (bonk/claude-fit (getf session :name) (min width (length (getf session :name))))
                      'bonk-claude-title-attribute)
                (cons (format nil "~A~@[: ~A~]" word (getf session :waiting-for)) attribute)
                (format nil "~A~@[ · pid ~D~]~@[ · id ~A~]~@[ · open ~A~]"
                        (cond ((equal (getf session :kind) "interactive") "interactive")
                              (background "background")
                              (t (or (getf session :kind) "?")))
                        (getf session :pid)
                        (getf session :id)
                        (and (getf session :started)
                             (bonk/claude-age (- (bonk/claude-unix-now) (getf session :started)))))
                (bonk/claude-short-path (getf session :cwd) width)
                (and (or (getf transcript :model) (getf transcript :input-tokens))
                     (format nil "~@[~A~]~@[ · last request: ~D k input tokens~]"
                             (getf transcript :model)
                             (and (getf transcript :input-tokens)
                                  (round (getf transcript :input-tokens) 1000))))
                (and (getf transcript :title)
                     (bonk/claude-fit (format nil "title: ~A" (getf transcript :title))
                                      (min width (+ 7 (length (getf transcript :title))))))
                (cons (format nil "── ~A "
                              (if logs "screen (claude logs)" "conversation"))
                      'bonk-claude-dim-attribute)))
       :body body))))

(defun bonk/claude-definition-plan (definition width)
  "The detail plan of an agent definition: the beginning of the file."
  (let* ((file (getf definition :key))
         (lines (handler-case
                    (with-open-file (in file :external-format '(:utf-8 :replacement #\?))
                      (loop :repeat 300
                            :for line := (read-line in nil)
                            :while line
                            :append (or (bonk/claude-wrap (bonk/claude-clean line) width)
                                        (list ""))))
                  (error (condition)
                    (list (cons (bonk/claude-clean (princ-to-string condition))
                                'bonk-claude-error-attribute))))))
    (list :header (list (cons (getf definition :name) 'bonk-claude-title-attribute)
                        (bonk/claude-short-path file width)
                        (cons "── file " 'bonk-claude-dim-attribute))
          :body lines
          :top t)))                     ; a file is read from the top

(defun bonk/claude-safe-plan (row width)
  "The plan of ROW (session or definition); an error becomes a line of the plan."
  (handler-case
      (if (getf row :scope)
          (bonk/claude-definition-plan row width)
          (bonk/claude-session-plan row width))
    (error (condition)
      (list :header (list (cons (or (getf row :name) "") 'bonk-claude-title-attribute))
            :body (list (cons (format nil "no detail: ~A"
                                      (bonk/claude-clean (princ-to-string condition)))
                              'bonk-claude-error-attribute))))))

;;; ---------------------------------------------------------------------------
;;; Buffers and windows (editor thread)
;;; ---------------------------------------------------------------------------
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

;;; ---------------------------------------------------------------------------
;;; The sessions that already have a buffer in Lem (editor thread)
;;; ---------------------------------------------------------------------------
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

;;; ---------------------------------------------------------------------------
;;; Painting the list
;;; ---------------------------------------------------------------------------
(defun bonk/claude-rows ()
  "The rows of the current view, filtered and sorted."
  (let* ((definitions-p (eq *bonk-claude-view* :definitions))
         (rows (copy-list (if definitions-p *bonk-claude-definitions* *bonk-claude-sessions*)))
         (filter (and *bonk-claude-filter* (string-downcase *bonk-claude-filter*))))
    (when filter
      (setf rows
            (remove-if-not
             (lambda (row)
               (search filter
                       (string-downcase
                        (if definitions-p
                            (format nil "~A ~A" (getf row :name) (getf row :scope))
                            (format nil "~A ~A ~A ~A" (getf row :name) (getf row :cwd)
                                    (bonk/claude-state row) (bonk/claude-kind row))))))
             rows)))
    (if definitions-p
        rows
        (flet ((started (row) (or (getf row :started) 0))
               (rank (row) (nth-value 2 (bonk/claude-state row))))
          (ecase *bonk-claude-sort*
            ;; By state: the waiting ones first; within a state, the oldest.
            (:state (stable-sort (sort rows #'< :key #'started) #'< :key #'rank))
            (:age (sort rows #'> :key #'started))
            (:name (sort rows #'string-lessp :key (lambda (row) (getf row :name))))
            (:project (stable-sort (sort rows #'< :key #'started) #'string-lessp
                                    :key (lambda (row) (or (getf row :cwd) "")))))))))

(defun bonk/claude-selectable ()
  "The selectable rows of the buffer: a list of (LINE-NUMBER . ROW)."
  (alexandria:when-let ((buffer (bonk/claude-live-buffer *bonk-claude-buffer*)))
    (buffer-value buffer 'bonk-claude-rows)))

(defun bonk/claude-current-row ()
  "The row under the cursor of the list, or NIL."
  (alexandria:when-let ((buffer (bonk/claude-live-buffer *bonk-claude-buffer*)))
    (cdr (assoc (line-number-at-point (buffer-point buffer))
                (bonk/claude-selectable)))))

(defun bonk/claude-insert-session (point session width terminals)
  "One session row and, under it, its subagents.  TERMINALS is the table of
`bonk/claude-terminal-table': a session that already has a buffer in Lem gets
a `»' after its kind (Enter jumps to it)."
  (multiple-value-bind (word attribute) (bonk/claude-state session)
    (let* ((age (if (getf session :started)
                    (bonk/claude-age (- (bonk/claude-unix-now) (getf session :started)))
                    ""))
           (project-p (<= 60 width))    ; on narrow screens the project goes to the detail
           (rest (- width (if project-p 26 24)))
           (name-width (if project-p (max 12 (floor (* rest 45/100))) (max 8 rest)))
           (project-width (- rest name-width)))
      (insert-string point (if (getf session :pid)
                               (if (member word '("WAITING" "working") :test #'string=) " ● " " ○ ")
                               " ✕ ")
                     :attribute attribute)
      (insert-string point (bonk/claude-fit word 8) :attribute attribute)
      (insert-string point (format nil " ~A ~A " (bonk/claude-fit (getf session :name) name-width)
                                   (bonk/claude-fit
                                    (format nil "~A~:[~;»~]" (bonk/claude-kind session)
                                            (bonk/claude-session-buffer session terminals))
                                    4)))
      (when project-p
        (insert-string point (format nil "~A " (bonk/claude-fit
                                                (bonk/claude-short-path (getf session :cwd)
                                                                        project-width)
                                                project-width))
                       :attribute 'bonk-claude-dim-attribute))
      (insert-string point (bonk/claude-fit age 6 t))
      (insert-character point #\newline)
      (dolist (agent (getf session :subagents))
        (insert-string
         point
         (bonk/claude-fit
          (format nil "     └ ~A · ~A~@[ · last wrote ~A ago~]"
                  (getf agent :type) (bonk/claude-clean (getf agent :description))
                  (and (getf agent :quiet) (bonk/claude-age (getf agent :quiet))))
          (min width (+ 60 (length (getf agent :description)))))
         :attribute 'bonk-claude-dim-attribute)
        (insert-character point #\newline)))))

(defun bonk/claude-insert-definition (point definition width)
  (insert-string point (format nil "   ~A " (bonk/claude-fit (getf definition :name)
                                                             (max 10 (min 30 (- width 14))))))
  (insert-string point (getf definition :scope) :attribute 'bonk-claude-dim-attribute)
  (insert-character point #\newline))

(defun bonk/claude-header (rows)
  "The first line of the list: how many there are, how many wait, order and filter."
  (if (eq *bonk-claude-view* :definitions)
      (format nil " Claude · agent definitions · ~D~@[ · filter: ~A~]"
              (length rows) *bonk-claude-filter*)
      (let ((waiting (count "WAITING" rows :key #'bonk/claude-state :test #'string=)))
        (format nil " Claude · ~D session~:P~[~:;~:* · ~D WAITING~] · sort: ~(~A~) · ~A~@[ · filter: ~A~] · ~A"
                (length rows) waiting *bonk-claude-sort*
                (if *bonk-claude-all* "all" "active")
                *bonk-claude-filter*
                (bonk/claude-clock)))))

(defun bonk/claude-paint-list ()
  "Writes the list again.  The cursor stays on the same row (by its :key, not
by its line number); if the row is gone, on the nearest one."
  (let* ((buffer (bonk/claude-buffer))
         (window (bonk/claude-list-window))
         (width (if window (1- (window-width window)) 80))
         (old-row (bonk/claude-current-row))
         (old-line (line-number-at-point (buffer-point buffer)))
         (old-view (and window (line-number-at-point (window-view-point window))))
         (rows (bonk/claude-rows))
         (selectable '()))
    (bonk/claude-with-writable (buffer point)
      (insert-string point (bonk/claude-fit (bonk/claude-header rows)
                                            (min width (length (bonk/claude-header rows))))
                     :attribute 'bonk-claude-title-attribute)
      (insert-character point #\newline)
      (when *bonk-claude-error*
        (dolist (line (bonk/claude-wrap
                       (format nil "⚠ ~A~@[ (list from ~A ago)~]" *bonk-claude-error*
                               (and *bonk-claude-data-time*
                                    (bonk/claude-age (- (get-universal-time)
                                                        *bonk-claude-data-time*))))
                       (- width 2)))
          (bonk/claude-insert-line
           point (cons (format nil " ~A" line) 'bonk-claude-error-attribute))))
      ;; What the last action answered, exactly as the CLI said it.
      (when *bonk-claude-notice*
        (dolist (text (cdr *bonk-claude-notice*))
          (dolist (line (bonk/claude-wrap text (- width 2)))
            (bonk/claude-insert-line
             point (cons (format nil " ~A" line) (car *bonk-claude-notice*))))))
      (cond ((eq *bonk-claude-view* :definitions)
             (when (null rows)
               (bonk/claude-insert-line
                point (cons "   (no .md in .claude/agents/)" 'bonk-claude-dim-attribute)))
             (dolist (row rows)
               (push (cons (line-number-at-point point) row) selectable)
               (bonk/claude-insert-definition point row width)))
            (t
             (bonk/claude-insert-line
              point
              (cons (if (<= 60 width)
                        (let* ((rest (- width 26))
                               (name-width (max 12 (floor (* rest 45/100)))))
                          (format nil "   ~A ~A ~A ~A ~A" (bonk/claude-fit "STATE" 8)
                                  (bonk/claude-fit "NAME" name-width) "KIND"
                                  (bonk/claude-fit "PROJECT" (- rest name-width))
                                  "   AGE"))
                        (format nil "   ~A ~A ~A ~A" (bonk/claude-fit "STATE" 8)
                                (bonk/claude-fit "NAME" (max 8 (- width 24))) "KIND" "   AGE"))
                    'bonk-claude-dim-attribute))
             (when (null rows)
               (bonk/claude-insert-line
                point (cons (cond (*bonk-claude-filter* "   (no session passes the filter)")
                                  (*bonk-claude-error* "   (no data)")
                                  ((null *bonk-claude-data-time*) "   loading…")
                                  (t "   (no sessions)"))
                            'bonk-claude-dim-attribute)))
             (let ((terminals (bonk/claude-terminal-table)))
               (dolist (row rows)
                 (push (cons (line-number-at-point point) row) selectable)
                 (bonk/claude-insert-session point row width terminals))))))
    (setf selectable (nreverse selectable))
    (setf (buffer-value buffer 'bonk-claude-rows) selectable)
    ;; The cursor: to the same row; if it is gone, to the first one left at its
    ;; height or below; failing that, to the last one.
    (let* ((point (buffer-point buffer))
           (target (or (and old-row
                            (car (find (getf old-row :key) selectable
                                       :key (lambda (entry) (getf (cdr entry) :key))
                                       :test #'equal)))
                       (car (find-if (lambda (entry) (<= old-line (car entry))) selectable))
                       (car (first (last selectable)))
                       1)))
      (move-to-line point target)
      (line-start point)
      (when window
        (let ((view (window-view-point window)))
          (move-to-line view (max 1 (min (or old-view 1) (buffer-nlines buffer))))
          (line-start view))))))

;;; ---------------------------------------------------------------------------
;;; Painting the detail
;;; ---------------------------------------------------------------------------
(defun bonk/claude-paint-detail ()
  "Paints `*bonk-claude-detail-plan*': the fixed header and, under it, the
piece of the body that fits.  The end (the newest) is shown, scrolled up
`*bonk-claude-detail-offset*' lines; a file, from the top."
  (alexandria:when-let ((window (bonk/claude-detail-window)))
    (let* ((buffer (bonk/claude-detail-buffer))
           (plan *bonk-claude-detail-plan*)
           (header (getf plan :header))
           (body (getf plan :body))
           (room (max 1 (- (window-height window) (length header))))
           (most (max 0 (- (length body) room)))
           (offset (setf *bonk-claude-detail-offset*
                         (max 0 (min *bonk-claude-detail-offset* most))))
           (start (if (getf plan :top) offset (- most offset))))
      (bonk/claude-with-writable (buffer point)
        (dolist (line header)
          (bonk/claude-insert-line point line))
        (loop :for line :in (nthcdr start body)
              :repeat room
              :do (bonk/claude-insert-line point line))
        (buffer-start point))
      (move-point (window-view-point window) (buffer-start-point buffer)))))

(defun bonk/claude-request-detail (&optional keep-offset)
  "Fetches the detail of the row under the cursor.  The plan is made in another
thread and painted on return if no other was requested meanwhile.  With
KEEP-OFFSET (a refresh of the same row) what was scrolled with K is kept."
  (let ((row (bonk/claude-current-row))
        (window (bonk/claude-detail-window))
        (generation (incf *bonk-claude-detail-generation*)))
    (setf *bonk-claude-detail-key* (getf row :key))
    (cond ((null window))
          ((null row)
           (setf *bonk-claude-detail-plan* '()
                 *bonk-claude-detail-offset* 0)
           (bonk/claude-paint-detail))
          (t
           (let ((width (max 20 (- (window-width window) 1))))
             (call-background-job
              (lambda () (bonk/claude-safe-plan row width))
              (lambda (plan)
                (when (= generation *bonk-claude-detail-generation*)
                  (unless keep-offset
                    (setf *bonk-claude-detail-offset* 0))
                  ;; If nothing changed it is not repainted: no flicker.
                  (unless (and keep-offset (equal plan *bonk-claude-detail-plan*))
                    (setf *bonk-claude-detail-plan* plan)
                    (bonk/claude-paint-detail)
                    (redraw-display))))))))))

;;; ---------------------------------------------------------------------------
;;; Refresh, timers and hooks
;;; ---------------------------------------------------------------------------
(defun bonk/claude-refresh ()
  "Fetches the list in another thread and paints it on return."
  (let ((generation (incf *bonk-claude-generation*))
        (all *bonk-claude-all*)
        (origin *bonk-claude-origin-directory*))
    (setf *bonk-claude-in-flight* (get-universal-time))
    (call-background-job
     (lambda ()
       ;; Both functions catch their errors: this always returns something.
       (list :result (bonk/claude-fetch-sessions all)
             :definitions (bonk/claude-fetch-definitions origin)))
     (lambda (answer)
       ;; An old answer does not overwrite a newer one.
       (when (= generation *bonk-claude-generation*)
         (setf *bonk-claude-in-flight* nil)
         (let ((result (getf answer :result)))
           (cond ((getf result :error)
                  ;; The last good rows are kept; the header says so.
                  (setf *bonk-claude-error* (getf result :error)))
                 (t
                  (setf *bonk-claude-error* nil
                        *bonk-claude-sessions* (getf result :sessions)
                        *bonk-claude-data-time* (get-universal-time)))))
         (setf *bonk-claude-definitions* (getf answer :definitions))
         (when (bonk/claude-live-buffer *bonk-claude-buffer*)
           (handler-case
               (progn
                 (bonk/claude-paint-list)
                 ;; The detail of the same row is refreshed too (the screen
                 ;; of a background session changes by itself).
                 (let ((same (equal (getf (bonk/claude-current-row) :key)
                                    *bonk-claude-detail-key*)))
                   (bonk/claude-request-detail same))
                 (redraw-display))
             (error (condition)
               (message "Claude: error while painting: ~A" condition)))))))))

(defun bonk/claude-tick ()
  "What the timer runs.  With the panel off screen it does nothing; with a
request in flight, it waits (unless it has been lost for 20 s)."
  (handler-case
   (when (bonk/claude-list-window)
     ;; The windows are put back on the way (the bar, after a key popup).
     (when (and (eq (current-buffer) *bonk-claude-buffer*)
                (not (active-prompt-window)))
       (bonk/claude-open-windows))
     (when (or (null *bonk-claude-in-flight*)
               (< 20 (- (get-universal-time) *bonk-claude-in-flight*)))
       (bonk/claude-refresh)))
    (error (condition)
      (message "Claude: error while refreshing: ~A" condition))))

(defun bonk/claude-start-timer ()
  (unless *bonk-claude-timer*
    (setf *bonk-claude-timer*
          (start-timer (make-timer 'bonk/claude-tick :name "bonk-claude")
                       *bonk-claude-interval* :repeat t))))

(defun bonk/claude-stop-timer ()
  (when *bonk-claude-timer*
    (stop-timer *bonk-claude-timer*)
    (setf *bonk-claude-timer* nil)))

(defun bonk/claude-detail-fire ()
  "The cursor has rested `*bonk-claude-detail-delay*' ms: fetch the detail."
  (setf *bonk-claude-detail-timer* nil)
  (ignore-errors
   (when (eq (current-buffer) *bonk-claude-buffer*)
     (bonk/claude-request-detail))))

(defun bonk/claude-schedule-detail ()
  (when *bonk-claude-detail-timer*
    (stop-timer *bonk-claude-detail-timer*))
  (setf *bonk-claude-detail-timer*
        (start-timer (make-idle-timer 'bonk/claude-detail-fire :name "bonk-claude-detail")
                     *bonk-claude-detail-delay*)))

(defun bonk/claude-after-command ()
  "Hook of `*post-command-hook*'.  With the panel in the current buffer it keeps
its windows and makes the detail follow the cursor; outside it, it closes them."
  (when (bonk/claude-live-buffer *bonk-claude-buffer*)
    (handler-case
        (cond ((active-prompt-window))  ; M-x and the filter close nothing
              ;; The detail and the bar are not for entering: back to the list.
              ((or (eq (current-window) (bonk/claude-detail-window))
                   (eq (current-window) (bonk/claude-help-window)))
               (alexandria:if-let ((window (bonk/claude-list-window)))
                 (switch-to-window window)
                 (bonk/claude-close-windows)))
              ((eq (current-buffer) *bonk-claude-buffer*)
               (bonk/claude-open-windows)
               (unless (equal (getf (bonk/claude-current-row) :key) *bonk-claude-detail-key*)
                 (bonk/claude-schedule-detail)))
              (t
               (bonk/claude-close-windows)))
      (error (condition)
        (ignore-errors (bonk/claude-close-windows))
        (message "Claude: panel closed by an error: ~A" condition)))))

;; Negative weight: it runs after the hook of the key popup, which is the one
;; that releases the bottom window.
(add-hook *post-command-hook* 'bonk/claude-after-command -100)

;; The key popup (extensions/transient) uses the bottom window and assumes
;; that, if it exists, it is its own: it writes into whatever buffer is there.
;; Before the popup is shown, the bar gets out of the way.
(defmethod lem/transient::show-transient :before (keymap)
  (declare (ignore keymap))
  (when (bonk/claude-help-window)
    (delete-bottomside-window)))

;;; ---------------------------------------------------------------------------
;;; Commands
;;; ---------------------------------------------------------------------------
(define-command bonk-claude () ()
  "Opens the Claude Code sessions panel."
  (unless (eq (current-buffer) (bonk/claude-live-buffer *bonk-claude-buffer*))
    ;; Where we come from: for the definitions of the project, for the default
    ;; directory of a new session, and to go back with q.
    (setf *bonk-claude-origin-directory* (ignore-errors (buffer-directory (current-buffer)))
          ;; `bonk/project-root' is a helper of the author's own init.lisp;
          ;; without it, the root Lem finds is used.
          *bonk-claude-origin-project* (ignore-errors
                                        (namestring
                                         (if (fboundp 'bonk/project-root)
                                             (funcall 'bonk/project-root (buffer-directory))
                                             (lem-core/commands/project:find-root
                                              (buffer-directory)))))
          *bonk-claude-previous-buffer* (current-buffer)))
  (switch-to-buffer (bonk/claude-buffer))
  (bonk/claude-open-windows)
  (bonk/claude-paint-list)
  (bonk/claude-start-timer)
  (bonk/claude-refresh))

(define-command bonk-claude-quit () ()
  "Closes the panel and goes back to the previous buffer."
  (bonk/claude-stop-timer)
  (bonk/claude-close-windows)
  (let ((previous (bonk/claude-live-buffer *bonk-claude-previous-buffer*))
        (panel (bonk/claude-live-buffer *bonk-claude-buffer*)))
    (when (and previous (not (eq previous panel)))
      (switch-to-buffer previous))
    (when panel
      (bury-buffer panel))))

(defun bonk/claude-move (function)
  "Moves the cursor to the selectable row FUNCTION says; it receives the list
of selectable lines and the current line and returns the target line."
  (let* ((buffer (bonk/claude-buffer))
         (point (buffer-point buffer))
         (lines (mapcar #'car (bonk/claude-selectable)))
         (target (and lines (funcall function lines (line-number-at-point point)))))
    (when target
      (move-to-line point target)
      (line-start point))))

(define-command bonk-claude-next () ()
  "Next row."
  (bonk/claude-move (lambda (lines current)
                      (or (find-if (lambda (line) (< current line)) lines)
                          (first (last lines))))))

(define-command bonk-claude-previous () ()
  "Previous row."
  (bonk/claude-move (lambda (lines current)
                      (or (find-if (lambda (line) (< line current)) lines :from-end t)
                          (first lines)))))

(define-command bonk-claude-first () ()
  "First row."
  (bonk/claude-move (lambda (lines current) (declare (ignore current)) (first lines)))
  ;; All the way up, so that the header shows too.
  (alexandria:when-let ((window (bonk/claude-list-window)))
    (move-point (window-view-point window) (buffer-start-point (bonk/claude-buffer)))))

(define-command bonk-claude-last () ()
  "Last row."
  (bonk/claude-move (lambda (lines current) (declare (ignore current)) (first (last lines)))))

(define-command bonk-claude-refresh-now () ()
  "Refreshes the list now and clears the notice of the last action."
  (setf *bonk-claude-notice* nil)
  (bonk/claude-refresh)
  (message "Claude: refreshing…"))

(define-command bonk-claude-toggle-all () ()
  "Toggles between only the active sessions and all (finished ones too)."
  (setf *bonk-claude-all* (not *bonk-claude-all*))
  (bonk/claude-refresh))

(define-command bonk-claude-cycle-sort () ()
  "Changes the order: state, age (newest first), name, project."
  (let ((orders '(:state :age :name :project)))
    (setf *bonk-claude-sort*
          (or (second (member *bonk-claude-sort* orders)) (first orders))))
  (bonk/claude-paint-list))

(define-command bonk-claude-filter () ()
  "Filters the rows by text (name, project, state).  Empty clears the filter."
  (let ((text (prompt-for-string "Filter (empty clears it): ")))
    (setf *bonk-claude-filter* (and (plusp (length text)) text)))
  (bonk/claude-paint-list)
  (setf *bonk-claude-detail-key* :stale))

(define-command bonk-claude-toggle-detail () ()
  "Hides or shows the detail column."
  (setf *bonk-claude-detail-on* (not *bonk-claude-detail-on*))
  (bonk/claude-open-windows)
  (bonk/claude-paint-list)
  (setf *bonk-claude-detail-key* :stale))

(define-command bonk-claude-toggle-view () ()
  "Toggles between the sessions and the agent definitions."
  (setf *bonk-claude-view* (if (eq *bonk-claude-view* :sessions) :definitions :sessions)
        *bonk-claude-filter* nil)
  (bonk/claude-open-windows)             ; the bar may change height
  (bonk/claude-paint-help)
  (bonk/claude-paint-list)
  (bonk-claude-first)
  (setf *bonk-claude-detail-key* :stale))

(defun bonk/claude-scroll-detail (direction)
  "Moves the detail half a page: towards the oldest if DIRECTION is 1."
  (alexandria:when-let ((window (bonk/claude-detail-window)))
    (let ((half (max 1 (floor (window-height window) 2))))
      ;; In a file (read from the top) K goes up and J down; in a
      ;; conversation (the end is shown) K goes back in time.
      (incf *bonk-claude-detail-offset*
            (* half direction (if (getf *bonk-claude-detail-plan* :top) -1 1))))
    (bonk/claude-paint-detail)))

(define-command bonk-claude-detail-up () ()
  "Scrolls the detail up half a page."
  (bonk/claude-scroll-detail 1))

(define-command bonk-claude-detail-down () ()
  "Scrolls the detail down half a page."
  (bonk/claude-scroll-detail -1))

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

(define-command bonk-claude-enter () ()
  "In the definitions, opens the .md.  In the sessions, enters the session:
jumps to its Lem terminal if it already has one; if it is a background
session, opens `claude attach' in a new terminal; if it is interactive and
lives in a terminal outside Lem, says so and opens nothing (opening it here
would be a second copy of a live conversation)."
  (let* ((row (bonk/claude-current-row))
         (buffer (and row (not (getf row :scope)) (bonk/claude-session-buffer row))))
    (cond ((null row)
           (message "Claude: no row under the cursor"))
          ((getf row :scope)
           (find-file (getf row :key)))
          (buffer
           (bonk/claude-show-session-buffer buffer))
          ((and (equal (getf row :kind) "background") (getf row :id))
           (let ((stopped (null (getf row :pid))))
             (bonk/claude-attach row)
             (message "Claude: ~A~:[~; (it was stopped: attach wakes it up)~] · C-z detaches · run bonk-claude to come back"
                      (getf row :name) stopped)))
          ((equal (getf row :kind) "interactive")
           (message "Claude: ~A lives in a terminal outside Lem~@[ (pid ~D)~]: it cannot be entered from here"
                    (getf row :name) (getf row :pid)))
          (t
           (message "Claude: no way to enter a session of kind ~A" (getf row :kind))))))

;;; --- actions that change something ----------------------------------------------
;;; All of them take the same path: the editor thread asks what it needs and
;;; starts `claude ...' in a background thread; on return, whatever the CLI
;;; said is painted under the header (green if it exited with 0, red if not)
;;; and the list is refreshed.  The panel does not interpret the answer or
;;; retry with more options: if `claude rm' refuses, it shows why and stops.
(defun bonk/claude-output-lines (output successp)
  "The non-empty lines of OUTPUT, cleaned.  If the command went well
(SUCCESSP) the indented lines are dropped (the list of commands `claude --bg'
appends, which here are keys) and at most three remain; if it failed,
everything, up to eight."
  (let* ((raw (remove-if (lambda (line)
                           (or (string= "" (string-trim " " line))
                               (and successp (char= #\Space (char line 0)))))
                         (uiop:split-string output :separator '(#\newline))))
         (lines (mapcar (lambda (line)
                          (bonk/claude-mask (string-trim " " (bonk/claude-clean line))))
                        raw)))
    (subseq lines 0 (min (if successp 3 8) (length lines)))))

(defun bonk/claude-action (label arguments &key directory after)
  "Runs `claude ARGUMENTS' in a background thread (in DIRECTORY, if given) and
paints the result as a notice, headed by LABEL.  AFTER, if given, is called in
the editor thread with the exit code and the output."
  (setf *bonk-claude-notice*
        (cons 'bonk-claude-dim-attribute (list (format nil "~A…" label))))
  (bonk/claude-paint-list)
  (call-background-job
   (lambda ()
     (handler-case
         (multiple-value-bind (output code)
             (bonk/claude-run arguments :directory directory :with-errors t
                                        :timeout *bonk-claude-action-timeout*)
           (list code output))
       (error (condition)
         (list -1 (princ-to-string condition)))))
   (lambda (answer)
     (destructuring-bind (code output) answer
       (let ((lines (bonk/claude-output-lines output (eql code 0))))
         (setf *bonk-claude-notice*
               (cons (if (eql code 0) 'bonk-claude-busy-attribute 'bonk-claude-error-attribute)
                     (cons (format nil "~A: ~A" label
                                   (cond ((eql code 0) (if lines "done" "done (no answer)"))
                                         ((eql code 127)
                                          (format nil "cannot find `~A' in the PATH"
                                                  *bonk-claude-program*))
                                         ((eql code 124)
                                          (format nil "claude took more than ~D s"
                                                  *bonk-claude-action-timeout*))
                                         (t (format nil "claude exited with code ~A" code))))
                           lines))))
       (when (bonk/claude-live-buffer *bonk-claude-buffer*)
         (ignore-errors (bonk/claude-paint-list))
         (bonk/claude-refresh)
         (redraw-display))
       (when after
         (funcall after code output))))))

(defun bonk/claude-background-row (verb)
  "The row under the cursor if it is a background session with an id; if not,
says why VERB (a word for the action) does not apply there and returns NIL."
  (let ((row (bonk/claude-current-row)))
    (cond ((or (null row) (getf row :scope))
           (message "Claude: no session under the cursor")
           nil)
          ((not (and (equal (getf row :kind) "background") (getf row :id)))
           (message "Claude: ~A only works on background sessions; ~A is ~A"
                    verb (getf row :name)
                    (if (equal (getf row :kind) "interactive")
                        "interactive (close it in its own terminal)"
                        (or (getf row :kind) "of an unknown kind")))
           nil)
          (t row))))

(define-command bonk-claude-stop () ()
  "Stops the background session under the cursor (`claude stop').  Asks
first.  The conversation is kept: Enter or R open it again."
  (alexandria:when-let ((row (bonk/claude-background-row "stop")))
    (cond ((null (getf row :pid))
           (message "Claude: ~A is already stopped" (getf row :name)))
          ((prompt-for-y-or-n-p (format nil "Stop ~A (~A, ~A)?" (getf row :name)
                                        (getf row :id) (bonk/claude-state row)))
           (bonk/claude-action (format nil "stop ~A" (getf row :name))
                               (list "stop" (getf row :id)))))))

(define-command bonk-claude-remove () ()
  "Removes the background session under the cursor from the list (`claude rm').
Asks first.  It never passes --discard-unpushed or --force-remove-worktree:
if `claude rm' refuses, what it says is shown."
  (alexandria:when-let ((row (bonk/claude-background-row "remove")))
    (when (prompt-for-y-or-n-p
           (format nil "Remove ~A (~A, ~A) from the list~:[~;, stopping it~]?" (getf row :name)
                   (getf row :id) (bonk/claude-state row) (getf row :pid)))
      (bonk/claude-action (format nil "remove ~A" (getf row :name))
                          (list "rm" (getf row :id))))))

(define-command bonk-claude-respawn () ()
  "Respawns the background session under the cursor (`claude respawn').
Asks first only if the session is in the middle of something (working or waiting)."
  (alexandria:when-let ((row (bonk/claude-background-row "respawn")))
    (when (or (not (member (getf row :status) '("busy" "waiting") :test #'equal))
              (prompt-for-y-or-n-p
               (format nil "~A is in the middle of something (~A). Respawn it?" (getf row :name)
                       (bonk/claude-state row))))
      (bonk/claude-action (format nil "respawn ~A" (getf row :name))
                          (list "respawn" (getf row :id))))))

;; Changing the model.  The CLI does not change the model of a background
;; session from outside: each one keeps the options it was born with, and
;; `claude --bg --resume <session> --model M' answers that it "keeps its own
;; saved options" and starts a COPY (another id, the same conversation, the new
;; model), idle until you write to it.  That is what m does, and it says so
;; before doing it.  To change it in the same session: Enter and `/model' inside.
(define-command bonk-claude-model () ()
  "Opens a copy of the background session under the cursor with another model
(`claude --bg --resume <session> --model M').  The original is left alone."
  (alexandria:when-let ((row (bonk/claude-background-row "model change")))
    (if (null (getf row :session-id))
        (message "Claude: the CLI does not give the conversation id of ~A" (getf row :name))
        (let ((model (string-trim
                      " " (prompt-for-string
                           (format nil "New model for ~A (empty cancels): " (getf row :name))))))
          (cond ((string= model "")
                 (message "Claude: cancelled"))
                ((prompt-for-y-or-n-p
                  ;; Short: a question wider than the screen scrolls and loses
                  ;; its beginning.
                  (format nil "This opens a COPY of ~A with ~A (the original is unchanged). Go on?"
                          (getf row :name) model))
                 (bonk/claude-action
                  (format nil "copy of ~A with ~A" (getf row :name) model)
                  (list "--bg" "--resume" (getf row :session-id) "--model" model)
                  ;; From the directory of the session: `--resume' looks for the
                  ;; conversation in the project of the current directory.
                  :directory (getf row :cwd))))))))

(defun bonk/claude-offer-trust (directory)
  "After a \"Workspace not trusted\": offers to open `claude' in DIRECTORY, in a
Lem terminal, so that you accept the trust question there yourself."
  (when (and (eq (current-buffer) (bonk/claude-live-buffer *bonk-claude-buffer*))
             (not (active-prompt-window))
             (prompt-for-y-or-n-p
              (format nil "~A is not trusted. Open claude there so you can accept it?"
                      (bonk/claude-short-path directory 40))))
    ;; `sh -c' only for the cd: the directory and the program go as arguments
    ;; ($1 and $2), not pasted into the text of the command.
    (bonk/claude-open-terminal "*claude: trust*" "/bin/sh"
                               (list "sh" "-c" "cd \"$1\" && exec \"$2\"" "sh"
                                     directory *bonk-claude-program*)
                               nil)))

(defun bonk/claude-new (ask-more)
  "Asks directory and prompt (and, with ASK-MORE, model and permission mode)
and starts `claude --bg' there."
  (let* ((directory (uiop:native-namestring
                     (prompt-for-directory
                      "New session in: "
                      :directory (or *bonk-claude-origin-project*
                                     *bonk-claude-origin-directory*
                                     (namestring (user-homedir-pathname)))
                      :existing t)))
         (prompt (string-trim " " (prompt-for-string "Prompt (empty cancels): ")))
         (model (and ask-more
                     (string-trim " " (prompt-for-string "Model (empty: the one in your settings): "))))
         (mode (and ask-more
                    (string-trim
                     " "
                     (prompt-for-string
                      "Permission mode (empty: the one in your settings): "
                      :completion-function
                      (lambda (text)
                        (completion text *bonk-claude-permission-modes*)))))))
    (cond ((string= prompt "")
           (message "Claude: cancelled (empty prompt)"))
          ((and mode (string/= mode "")
                (not (member mode *bonk-claude-permission-modes* :test #'string=)))
           (message "Claude: \"~A\" is not a permission mode (~{~A~^, ~})"
                    mode *bonk-claude-permission-modes*))
          (t
           (bonk/claude-action
            (format nil "new session in ~A" (bonk/claude-short-path directory 40))
            (append (list "--bg")
                    (and model (string/= model "") (list "--model" model))
                    (and mode (string/= mode "") (list "--permission-mode" mode))
                    ;; `--' so that a prompt starting with a dash is not taken
                    ;; for an option.
                    (list "--" prompt))
            :directory directory
            :after (lambda (code output)
                     (when (and (not (eql code 0))
                                (search "not trusted" output :test #'char-equal))
                       (bonk/claude-offer-trust directory))))))))

(define-command bonk-claude-new () ()
  "New background session: asks the directory (by default, the project of the
buffer the panel was opened from) and the prompt."
  (bonk/claude-new nil))

(define-command bonk-claude-new-with-options () ()
  "Like n, and also asks the model and the permission mode."
  (bonk/claude-new t))

;; Inside a terminal everything typed goes to the program, except the commands
;; in this list: with this, the key bound to `bonk-claude' comes back to the
;; panel from a session.
(pushnew 'bonk-claude lem-terminal/terminal-mode::*bypass-commands*)

(let ((keymap *bonk-claude-mode-keymap*))
  (define-key keymap "j" 'bonk-claude-next)
  (define-key keymap "k" 'bonk-claude-previous)
  (define-key keymap "Down" 'bonk-claude-next)
  (define-key keymap "Up" 'bonk-claude-previous)
  (define-key keymap "g" 'bonk-claude-first)
  (define-key keymap "G" 'bonk-claude-last)
  (define-key keymap "/" 'bonk-claude-filter)
  (define-key keymap "o" 'bonk-claude-cycle-sort)
  (define-key keymap "a" 'bonk-claude-toggle-all)
  (define-key keymap "r" 'bonk-claude-refresh-now)
  (define-key keymap "i" 'bonk-claude-toggle-detail)
  (define-key keymap "J" 'bonk-claude-detail-down)
  (define-key keymap "K" 'bonk-claude-detail-up)
  (define-key keymap "Tab" 'bonk-claude-toggle-view)
  (define-key keymap "Return" 'bonk-claude-enter)
  (define-key keymap "n" 'bonk-claude-new)
  (define-key keymap "N" 'bonk-claude-new-with-options)
  (define-key keymap "x" 'bonk-claude-stop)
  (define-key keymap "d" 'bonk-claude-remove)
  (define-key keymap "R" 'bonk-claude-respawn)
  (define-key keymap "m" 'bonk-claude-model)
  (define-key keymap "q" 'bonk-claude-quit))
