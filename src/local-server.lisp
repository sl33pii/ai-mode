;;;; local-server.lisp
;;;;
;;;; The local model server: one at a time, on `*bonk-ai-local-port*'.  It is
;;;; started when a session with a local model needs it and stopped when no
;;;; active session uses its model any more.  An idle session is still active:
;;;; only ending it (x, C-c C-q in the chat) or closing its buffer lets the
;;;; server go.  A server this Lem did not start is used if it serves the right
;;;; model, and never stopped.
;;;;
;;;; The state lives in the editor thread; everything that waits (curl, the
;;;; model loading, the process exiting) runs in another thread and comes back
;;;; with `send-event'.

(in-package :lem-user)

(defstruct (bonk-ai-server (:conc-name bonk/ai-server-))
  model              ; the model it serves (a plist of local-models.lisp)
  process            ; the process this Lem started, or NIL if it found it running
  (state :probing)   ; :probing (is the port free?), :starting, :up, :stopping
  (since (get-universal-time))
  (waiters '()))     ; functions of (OK REASON) to call once it is up or has failed

(defvar *bonk-ai-server* nil
  "The local server, or NIL.")

(defvar *bonk-ai-server-note* nil
  "What happened last to a local server, for the header of the list (a string), or NIL.")

(defvar *bonk-ai-after-stop* '()
  "Functions to call, in order, once the server being stopped is gone.")

(defun bonk/ai-local-url ()
  (format nil "http://~A:~D" *bonk-ai-local-host* *bonk-ai-local-port*))

;;; --- asking the port (background thread) ----------------------------------------
(defun bonk/ai-curl (arguments)
  "The output of curl ARGUMENTS, or \"\" if it could not run."
  (or (ignore-errors
       (uiop:run-program (list* *bonk-ai-curl* "-s" "--max-time" "2" arguments)
                         :output :string :ignore-error-status t))
      ""))

(defun bonk/ai-health ()
  "The HTTP status of /health as a string: \"200\" up, \"503\" loading,
\"000\" nothing listening."
  (string-trim '(#\space #\newline)
               (bonk/ai-curl (list "-o" "/dev/null" "-w" "%{http_code}"
                                   (format nil "~A/health" (bonk/ai-local-url))))))

(defun bonk/ai-served-id ()
  "The id of the model the server on the port serves (the first of
/v1/models), or NIL."
  (let* ((json (ignore-errors
                (yason:parse (bonk/ai-curl (list (format nil "~A/v1/models" (bonk/ai-local-url)))))))
         (data (bonk/ai-json-get json "data"))
         (entry (if (listp data) (first data) (and (plusp (length data)) (elt data 0)))))
    (bonk/ai-string (bonk/ai-json-get entry "id"))))

;;; --- processes (background thread) ----------------------------------------------
;;; A launcher may be a script that runs the real server as its child (through
;;; `env', `systemd-run --scope'…), so the whole tree is signalled: the
;;; descendants are collected first, while they are still attached to it.
(defun bonk/ai-descendants (pid)
  "The PIDs of every descendant of PID, from /proc."
  (let ((parents (make-hash-table)))
    (dolist (directory (ignore-errors (uiop:subdirectories "/proc/")))
      (let ((child (ignore-errors
                    (parse-integer (car (last (pathname-directory directory)))))))
        (when child
          (alexandria:when-let ((parent (bonk/ai-parent-pid child)))
            (push child (gethash parent parents))))))
    (loop :with result := '()
          :with pending := (list pid)
          :while pending
          :do (let ((children (gethash (pop pending) parents)))
                (setf result (append result children)
                      pending (append pending children)))
          :finally (return result))))

(defun bonk/ai-signal-tree (pid signal)
  "Sends SIGNAL (\"TERM\", \"KILL\") to PID and all its descendants."
  (let ((pids (cons pid (bonk/ai-descendants pid))))
    (ignore-errors
     (uiop:run-program (list* "kill" (format nil "-~A" signal) (mapcar #'princ-to-string pids))
                       :ignore-error-status t :error-output nil))))

(defun bonk/ai-end-process (process)
  "Ends PROCESS and its children: SIGTERM, and SIGKILL if it is still there
after 20 seconds.  Then waits (up to 30 s) until nothing answers on the port,
so the next server can take it and the memory is free."
  (let ((pid (ignore-errors (uiop:process-info-pid process))))
    (when pid
      (bonk/ai-signal-tree pid "TERM")
      (loop :repeat 40
            :while (ignore-errors (uiop:process-alive-p process))
            :do (sleep 0.5))
      (when (ignore-errors (uiop:process-alive-p process))
        (bonk/ai-signal-tree pid "KILL")))
    (ignore-errors (uiop:wait-process process))
    (loop :repeat 60
          :until (string= "000" (bonk/ai-health))
          :do (sleep 0.5))))

(defun bonk/ai-log-tail ()
  "The last line of the server log that says something, or NIL."
  (ignore-errors
   (let ((lines (remove "" (mapcar (lambda (line) (string-trim '(#\space #\return) line))
                                   (bonk/ai-read-tail *bonk-ai-server-log* 4096))
                        :test #'string=)))
     (car (last lines)))))

;;; --- the server (editor thread) -------------------------------------------------
(defun bonk/ai-server-alive-p (server)
  "Is the process of SERVER (one this Lem started) still running?"
  (let ((process (bonk/ai-server-process server)))
    (and process (ignore-errors (uiop:process-alive-p process)))))

(defun bonk/ai-server-answer (server ok &optional reason)
  "Calls the waiters of SERVER with OK and REASON, once each."
  (let ((waiters (reverse (bonk/ai-server-waiters server))))
    (setf (bonk/ai-server-waiters server) '())
    (dolist (waiter waiters)
      (handler-case (funcall waiter ok reason)
        (error (condition)
          (message "AI: ~A" condition))))))

(defun bonk/ai-server-model-name (&optional (server *bonk-ai-server*))
  (and server (getf (bonk/ai-server-model server) :name)))

(defun bonk/ai-with-server (model then)
  "Makes sure a server of MODEL answers on the port, starting one if needed,
and then calls THEN (in the editor thread) with T.  If it cannot, THEN gets NIL
and the reason, as a sentence.  A server of another model is replaced if this
Lem started it and no active session uses it; otherwise THEN gets NIL."
  (let* ((server *bonk-ai-server*)
         (id (getf model :id))
         (state (and server (bonk/ai-server-state server))))
    (cond
      ;; A server of ours that died on its own (a crash, a kill from outside).
      ((and server (bonk/ai-server-process server) (member state '(:starting :up))
            (not (bonk/ai-server-alive-p server)))
       (setf *bonk-ai-server* nil
             *bonk-ai-server-note* (format nil "the ~A server exited" (bonk/ai-server-model-name server)))
       (bonk/ai-server-answer server nil "the server exited")
       (bonk/ai-with-server model then))
      ((null server)
       (bonk/ai-probe-and-start model then))
      ((eq state :stopping)
       (setf *bonk-ai-after-stop*
             (append *bonk-ai-after-stop* (list (lambda () (bonk/ai-with-server model then))))))
      ((string= id (getf (bonk/ai-server-model server) :id))
       (if (eq state :up)
           (funcall then t nil)
           (push then (bonk/ai-server-waiters server))))
      ;; From here on, the server has another model.
      ((eq state :probing)
       (funcall then nil (format nil "the port is being checked for ~A; try again in a moment"
                                 (bonk/ai-server-model-name server))))
      ((bonk/ai-active-chats (getf (bonk/ai-server-model server) :id))
       (let ((count (length (bonk/ai-active-chats (getf (bonk/ai-server-model server) :id)))))
         (funcall then nil
                  (format nil "~A is in use by ~D active session~:P (one model at a time); end ~:[them~;it~] first (x)"
                          (bonk/ai-server-model-name server) count (= count 1)))))
      ((null (bonk/ai-server-process server))
       (funcall then nil
                (format nil "~A is taken by a server not started from Lem, serving ~A"
                        (bonk/ai-local-url) (bonk/ai-server-model-name server))))
      (t
       (setf *bonk-ai-after-stop*
             (append *bonk-ai-after-stop* (list (lambda () (bonk/ai-with-server model then)))))
       (bonk/ai-stop-server (format nil "replaced by ~A" (getf model :name)))))))

(defun bonk/ai-probe-and-start (model then)
  "No server is known: looks at the port first (in another thread).  Free: it
starts one.  A server of MODEL already there (a terminal, another Lem): it is
used, not owned.  Anything else there: THEN gets NIL."
  (let ((server (make-bonk-ai-server :model model :waiters (list then))))
    (setf *bonk-ai-server* server)
    (bonk/ai-local-changed)
    (call-background-job
     (lambda ()
       (let ((health (bonk/ai-health)))
         (list health (and (string/= health "000") (bonk/ai-served-id)))))
     (lambda (answer)
       (destructuring-bind (health served) answer
         ;; Dropped meanwhile (its last session ended): nothing to do.
         (when (eq server *bonk-ai-server*)
           (cond ((string= health "000")
                  (bonk/ai-launch server))
                 ((equal served (getf model :id))
                  (setf *bonk-ai-server-note* "found running, not started from Lem")
                  (if (string= health "200")
                      (progn (setf (bonk/ai-server-state server) :up)
                             (bonk/ai-server-answer server t)
                             (bonk/ai-local-changed))
                      (progn (setf (bonk/ai-server-state server) :starting)
                             (bonk/ai-watch server))))
                 (t
                  (setf *bonk-ai-server* nil)
                  (let ((reason (format nil "~A is taken by a server not started from Lem~@[, serving ~A~]"
                                        (bonk/ai-local-url) served)))
                    (setf *bonk-ai-server-note* reason)
                    (bonk/ai-server-answer server nil reason)
                    (bonk/ai-local-changed))))))))))

(defun bonk/ai-launch (server)
  "Runs the command of the model of SERVER, its output into `*bonk-ai-server-log*',
and waits for it to answer."
  (let ((command (bonk/ai-server-command (bonk/ai-server-model server))))
    (handler-case
        (progn
          (ensure-directories-exist *bonk-ai-server-log*)
          (with-open-file (log *bonk-ai-server-log* :direction :output
                                                    :if-exists :append :if-does-not-exist :create)
            (format log "~&--- ~A ~A: ~{~A~^ ~}~%" (bonk/ai-clock)
                    (getf (bonk/ai-server-model server) :name) command))
          (setf (bonk/ai-server-process server)
                (uiop:launch-program command :input nil
                                             :output *bonk-ai-server-log* :if-output-exists :append
                                             :error-output :output)
                (bonk/ai-server-state server) :starting
                (bonk/ai-server-since server) (get-universal-time)
                *bonk-ai-server-note* nil)
          (bonk/ai-local-changed)
          (bonk/ai-watch server))
      (error (condition)
        (setf *bonk-ai-server* nil)
        (let ((reason (format nil "could not run ~A: ~A" (first command)
                              (bonk/ai-clean (princ-to-string condition)))))
          (setf *bonk-ai-server-note* reason)
          (bonk/ai-server-answer server nil reason)
          (bonk/ai-local-changed))))))

(defun bonk/ai-watch (server)
  "Waits in another thread for SERVER to answer /health with 200, for its
process to exit, or for `*bonk-ai-server-start-timeout*' to pass."
  (let ((deadline (+ (get-universal-time) *bonk-ai-server-start-timeout*))
        (process (bonk/ai-server-process server)))
    (bt2:make-thread
     (lambda ()
       (let ((outcome
               (loop
                 (cond ((not (eq server *bonk-ai-server*)) (return :dropped))
                       ((eq (bonk/ai-server-state server) :stopping) (return :dropped))
                       ((string= "200" (bonk/ai-health)) (return :up))
                       ((and process (not (ignore-errors (uiop:process-alive-p process))))
                        (return :exited))
                       ((< deadline (get-universal-time)) (return :timeout)))
                 (sleep 1))))
         (send-event
          (lambda ()
            (when (and (eq server *bonk-ai-server*) (eq (bonk/ai-server-state server) :starting))
              (if (eq outcome :up)
                  (progn (setf (bonk/ai-server-state server) :up)
                         (bonk/ai-server-answer server t))
                  (let ((reason (format nil "the ~A server ~A~@[: ~A~]"
                                        (bonk/ai-server-model-name server)
                                        (if (eq outcome :exited)
                                            "exited while loading"
                                            (format nil "did not answer in ~D s"
                                                    *bonk-ai-server-start-timeout*))
                                        (and process (bonk/ai-log-tail)))))
                    (setf *bonk-ai-server-note* reason)
                    (if process
                        (bonk/ai-stop-server reason)
                        (progn (setf *bonk-ai-server* nil)
                               (bonk/ai-server-answer server nil reason)))))
              (bonk/ai-local-changed))))))
     :name "bonk-ai server watch")))

(defun bonk/ai-stop-server (&optional reason)
  "Stops the local server if this Lem started it, or forgets it if not.  The
waiting is done in another thread; `*bonk-ai-after-stop*' runs once it is gone."
  (let ((server *bonk-ai-server*))
    (flet ((after-stop ()
             (let ((thunks *bonk-ai-after-stop*))
               (setf *bonk-ai-after-stop* '())
               (dolist (thunk thunks)
                 (handler-case (funcall thunk)
                   (error (condition) (message "AI: ~A" condition)))))
             (bonk/ai-local-changed)))
      (cond ((null server) (after-stop))
            ((eq (bonk/ai-server-state server) :stopping))
            ((null (bonk/ai-server-process server))
             (setf *bonk-ai-server* nil)
             (bonk/ai-server-answer server nil (or reason "stopped"))
             (after-stop))
            (t
             (setf (bonk/ai-server-state server) :stopping
                   (bonk/ai-server-since server) (get-universal-time))
             (bonk/ai-server-answer server nil (or reason "the server was stopped"))
             (bonk/ai-local-changed)
             (let ((process (bonk/ai-server-process server))
                   (name (bonk/ai-server-model-name server)))
               (bt2:make-thread
                (lambda ()
                  (ignore-errors (bonk/ai-end-process process))
                  (send-event
                   (lambda ()
                     (when (eq server *bonk-ai-server*)
                       (setf *bonk-ai-server* nil))
                     (setf *bonk-ai-server-note*
                           (format nil "~A server stopped~@[ (~A)~]" name reason))
                     (after-stop))))
                :name "bonk-ai server stop")))))))

(defun bonk/ai-release-server ()
  "Stops the local server if no active session uses its model.  Called
whenever a session ends, closes or changes model."
  (let ((server *bonk-ai-server*))
    (when (and server
               (not (eq (bonk/ai-server-state server) :stopping))
               (null (bonk/ai-active-chats (getf (bonk/ai-server-model server) :id))))
      (bonk/ai-stop-server "no session uses it"))))

(defun bonk/ai-kill-server-now ()
  "On leaving Lem: SIGTERM to the server this Lem started, without waiting."
  (let ((server *bonk-ai-server*))
    (when (and server (bonk/ai-server-alive-p server))
      (ignore-errors
       (bonk/ai-signal-tree (uiop:process-info-pid (bonk/ai-server-process server)) "TERM")))))

(add-hook *exit-editor-hook* 'bonk/ai-kill-server-now)

(defun bonk/ai-server-summary ()
  "A few words on the local server for the header of the list, or NIL."
  (let ((server *bonk-ai-server*))
    (cond (server
           (format nil "~A ~A~:[~; (external)~]"
                   (bonk/ai-server-model-name server)
                   (ecase (bonk/ai-server-state server)
                     (:probing "checking the port")
                     (:starting (format nil "loading ~A"
                                        (bonk/ai-age (- (get-universal-time)
                                                        (bonk/ai-server-since server)))))
                     (:up "up")
                     (:stopping "stopping"))
                   ;; While probing there is no process yet: that is not "external".
                   (and (null (bonk/ai-server-process server))
                        (not (eq (bonk/ai-server-state server) :probing)))))
          (t nil))))

(defun bonk/ai-local-changed ()
  "Something local changed (a session, the server): if the list is on
screen, it is painted again, with the detail of the row under the cursor."
  (when (and (bonk/ai-list-window) (bonk/ai-live-buffer *bonk-ai-buffer*))
    (handler-case
        (progn
          (bonk/ai-paint-list)
          (bonk/ai-request-detail (equal (getf (bonk/ai-current-row) :key) *bonk-ai-detail-key*))
          (redraw-display))
      (error (condition)
        (message "AI: error while painting: ~A" condition)))))
