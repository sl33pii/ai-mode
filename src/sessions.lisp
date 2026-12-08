;;;; sessions.lisp
;;;;
;;;; Fetching the list (background thread): running `claude', reading what
;;;; `claude agents --json' answers, the subagents of each session, the process
;;;; each one hangs from, and the agent definitions (.claude/agents/*.md).

(in-package :lem-user)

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
