;;;; list.lisp
;;;;
;;;; Painting the list: the rows of the current view, filtered and sorted.

(in-package :lem-user)

(defun bonk/ai-local-row (chat)
  "The row of the chat session CHAT (local or Odysseus): a copy of what the
list and the detail show, so that the detail can be made in another thread."
  (let ((odysseus (eq (bonk/ai-chat-backend chat) :odysseus)))
  (list :key (format nil "local-~D" (bonk/ai-chat-id chat))
        :local t
        :odysseus odysseus
        :kind (if odysseus "odysseus" "local")
        :name (bonk/ai-chat-name chat)
        :model-name (bonk/ai-model-name chat)
        :started (bonk/ai-chat-started chat)
        :chat-status (bonk/ai-chat-status chat)
        :history (copy-list (bonk/ai-chat-history chat))
        :partial (and (bonk/ai-chat-partial chat) (copy-seq (bonk/ai-chat-partial chat)))
        :timings (bonk/ai-chat-timings chat)
        :problem (bonk/ai-chat-problem chat)
        :failed (bonk/ai-chat-failed chat)
        :buffer-name (buffer-name (bonk/ai-chat-buffer chat))
        :server (if odysseus
                    (format nil "Odysseus at ~A~@[ · ~A~]~@[ · conversation ~A~]"
                            (bonk/ai-odysseus-host)
                            (let ((endpoint (getf (bonk/ai-chat-model chat) :endpoint)))
                              (and (plusp (length endpoint)) (format nil "endpoint ~A" endpoint)))
                            (bonk/ai-chat-remote chat))
                    (let ((server *bonk-ai-server*))
                      (if (and server (string= (getf (bonk/ai-server-model server) :id)
                                               (getf (bonk/ai-chat-model chat) :id)))
                          (format nil "~A at ~A" (bonk/ai-server-summary) (bonk/ai-local-url))
                          (format nil "not running~@[ (~A has the port)~]"
                                  (bonk/ai-server-model-name server)))))
        :chat chat)))

(defun bonk/ai-local-rows ()
  "The rows of the chat sessions (local and Odysseus); the ended ones only with
a (all)."
  (loop :for chat :in *bonk-ai-chats*
        :when (and (bonk/ai-chat-live-p chat)
                   (or *bonk-ai-all* (not (eq (bonk/ai-chat-status chat) :stopped))))
          :collect (bonk/ai-local-row chat)))

(defun bonk/ai-model-rows ()
  "The rows of the local models found, each with :served if it is the one on
the port and :sessions, how many active sessions it has."
  (let ((server *bonk-ai-server*))
    (mapcar (lambda (model)
              (append (list :served (and server
                                         (string= (getf model :id)
                                                  (getf (bonk/ai-server-model server) :id))
                                         (bonk/ai-server-summary))
                            :sessions (length (bonk/ai-active-chats (getf model :id))))
                      model))
            *bonk-ai-local-models-found*)))

(defun bonk/ai-odysseus-model-rows ()
  "The rows of the models of Odysseus, each with :sessions, how many active
chats it has, and the host.  None if Odysseus has no address."
  (when (bonk/ai-odysseus-url)
    (let ((host (bonk/ai-odysseus-host)))
      (mapcar (lambda (model)
                (append (list :ody-model t
                              :host host
                              :sessions (count-if (lambda (chat) (bonk/ai-same-model-p model (bonk/ai-chat-model chat)))
                                                  (bonk/ai-active-chats nil :odysseus)))
                        model))
              *bonk-ai-odysseus-models*))))

(defun bonk/ai-rows ()
  "The rows of the current view, filtered and sorted."
  (let* ((view *bonk-ai-view*)
         (rows (ecase view
                 (:definitions (copy-list *bonk-ai-definitions*))
                 (:models (append (bonk/ai-model-rows) (bonk/ai-odysseus-model-rows)))
                 (:sessions (append (copy-list *bonk-ai-claude-sessions*) (bonk/ai-local-rows)
                                    (bonk/ai-odysseus-rows)))))
         (filter (and *bonk-ai-filter* (string-downcase *bonk-ai-filter*))))
    (when filter
      (setf rows
            (remove-if-not
             (lambda (row)
               (search filter
                       (string-downcase
                        (ecase view
                          (:definitions (format nil "~A ~A" (getf row :name) (getf row :scope)))
                          (:models (format nil "~A ~A" (getf row :name)
                                           (or (getf row :file) (getf row :endpoint) "")))
                          (:sessions
                           (format nil "~A ~A ~A ~A ~A" (getf row :name) (getf row :cwd)
                                   (getf row :model-name)
                                   (bonk/ai-state row) (bonk/ai-kind row)))))))
             rows)))
    (if (member view '(:definitions :models))
        rows
        (flet ((started (row) (or (getf row :started) 0))
               (rank (row) (nth-value 2 (bonk/ai-state row))))
          (ecase *bonk-ai-sort*
            ;; By state: the waiting ones first; within a state, the oldest.
            (:state (stable-sort (sort rows #'< :key #'started) #'< :key #'rank))
            (:age (sort rows #'> :key #'started))
            (:name (sort rows #'string-lessp :key (lambda (row) (getf row :name))))
            (:project (stable-sort (sort rows #'< :key #'started) #'string-lessp
                                    :key (lambda (row) (or (getf row :cwd) "")))))))))

(defun bonk/ai-selectable ()
  "The selectable rows of the buffer: a list of (LINE-NUMBER . ROW)."
  (alexandria:when-let ((buffer (bonk/ai-live-buffer *bonk-ai-buffer*)))
    (buffer-value buffer 'bonk-ai-rows)))

(defun bonk/ai-current-row ()
  "The row under the cursor of the list, or NIL."
  (alexandria:when-let ((buffer (bonk/ai-live-buffer *bonk-ai-buffer*)))
    (cdr (assoc (line-number-at-point (buffer-point buffer))
                (bonk/ai-selectable)))))

(defun bonk/ai-insert-session (point session width terminals)
  "One session row and, under it, its subagents.  TERMINALS is the table of
`bonk/ai-terminal-table': a session that already has a buffer in Lem gets
a `»' after its kind (Enter jumps to it)."
  (multiple-value-bind (word attribute) (bonk/ai-state session)
    (let* ((age (if (getf session :started)
                    (bonk/ai-age (- (bonk/ai-unix-now) (getf session :started)))
                    ""))
           (project-p (<= 60 width))    ; on narrow screens the project goes to the detail
           (rest (- width (if project-p 26 24)))
           (name-width (if project-p (max 12 (floor (* rest 45/100))) (max 8 rest)))
           (project-width (- rest name-width)))
      (insert-string point (if (bonk/ai-alive-p session)
                               (if (member word '("WAITING" "working") :test #'string=) " ● " " ○ ")
                               " ✕ ")
                     :attribute attribute)
      (insert-string point (bonk/ai-fit word 8) :attribute attribute)
      (insert-string point (format nil " ~A ~A " (bonk/ai-fit (getf session :name) name-width)
                                   (bonk/ai-fit
                                    (format nil "~A~:[~;»~]" (bonk/ai-kind session)
                                            (and (not (getf session :local))
                                                 (not (getf session :remote))
                                                 (bonk/ai-session-buffer session terminals)))
                                    4)))
      (when project-p
        (insert-string point (format nil "~A " (bonk/ai-fit
                                                (if (or (getf session :local) (getf session :remote))
                                                    (format nil "~A · ~:[local~;odysseus~]"
                                                            (getf session :model-name)
                                                            (getf session :odysseus))
                                                    (bonk/ai-short-path (getf session :cwd)
                                                                        project-width))
                                                project-width))
                       :attribute 'bonk-ai-dim-attribute))
      (insert-string point (bonk/ai-fit age 6 t))
      (insert-character point #\newline)
      (dolist (agent (getf session :subagents))
        (insert-string
         point
         (bonk/ai-fit
          (format nil "     └ ~A · ~A~@[ · last wrote ~A ago~]"
                  (getf agent :type) (bonk/ai-clean (getf agent :description))
                  (and (getf agent :quiet) (bonk/ai-age (getf agent :quiet))))
          (min width (+ 60 (length (getf agent :description)))))
         :attribute 'bonk-ai-dim-attribute)
        (insert-character point #\newline)))))

(defun bonk/ai-insert-definition (point definition width)
  (insert-string point (format nil "   ~A " (bonk/ai-fit (getf definition :name)
                                                             (max 10 (min 30 (- width 14))))))
  (insert-string point (getf definition :scope) :attribute 'bonk-ai-dim-attribute)
  (insert-character point #\newline))

(defun bonk/ai-insert-odysseus-model (point model width)
  "One model of Odysseus: a dot if it has active chats, its name, the endpoint
of Odysseus that serves it and how many active chats it has."
  (let ((sessions (getf model :sessions)))
    (insert-string point (if (plusp sessions) " ● " "   ")
                   :attribute (if (plusp sessions) 'bonk-ai-busy-attribute 'bonk-ai-dim-attribute))
    (insert-string point (format nil "~A " (bonk/ai-fit (getf model :name) (max 10 (min 30 (- width 40))))))
    (insert-string point (format nil "~A~[~:;~:*  ~D session~:P~]"
                                 (bonk/ai-fit (getf model :endpoint) 16) sessions)
                   :attribute (if (plusp sessions) 'bonk-ai-busy-attribute 'bonk-ai-dim-attribute))
    (insert-character point #\newline)))

(defun bonk/ai-insert-model (point model width)
  "One local model: a dot if it is being served, its name, its size and, if
any, how many active sessions it has."
  (let ((served (getf model :served)))
    (insert-string point (if served " ● " "   ")
                   :attribute (if served 'bonk-ai-busy-attribute 'bonk-ai-dim-attribute))
    (insert-string point (format nil "~A " (bonk/ai-fit (getf model :name) (max 10 (min 30 (- width 40))))))
    (insert-string point (bonk/ai-fit (bonk/ai-size-text (getf model :size)) 8 t)
                   :attribute 'bonk-ai-dim-attribute)
    (insert-string point (format nil "  ~@[~A~]~:[~;  ~]~[~:;~:*~D session~:P~]"
                                 served (and served (plusp (getf model :sessions)))
                                 (getf model :sessions))
                   :attribute (if served 'bonk-ai-busy-attribute 'bonk-ai-dim-attribute))
    (insert-character point #\newline)))

(defun bonk/ai-header (rows)
  "The first line of the list: how many there are, how many wait, order and filter."
  (case *bonk-ai-view*
    (:definitions
     (format nil " AI · agent definitions · ~D~@[ · filter: ~A~]"
             (length rows) *bonk-ai-filter*))
    (:models
     (format nil " AI · local models · ~D~@[ · Odysseus: ~D~]~@[ · filter: ~A~] · in ~{~A~^:~}"
             (count-if-not (lambda (row) (getf row :ody-model)) rows)
             (and (bonk/ai-odysseus-url) (count-if (lambda (row) (getf row :ody-model)) rows))
             *bonk-ai-filter*
             (mapcar (lambda (path) (bonk/ai-short-path (namestring path) 200))
                     *bonk-ai-model-path*)))
    (t
     (let ((waiting (count "WAITING" rows :key #'bonk/ai-state :test #'string=)))
       (format nil " AI · ~D session~:P~[~:;~:* · ~D WAITING~]~@[ · local: ~A~] · sort: ~(~A~) · ~A~@[ · filter: ~A~] · ~A"
               (length rows) waiting (bonk/ai-server-summary) *bonk-ai-sort*
               (if *bonk-ai-all* "all" "active")
               *bonk-ai-filter*
               (bonk/ai-clock))))))

(defun bonk/ai-paint-list ()
  "Writes the list again.  The cursor stays on the same row (by its :key, not
by its line number); if the row is gone, on the nearest one."
  (let* ((buffer (bonk/ai-buffer))
         (window (bonk/ai-list-window))
         (width (if window (1- (window-width window)) 80))
         (old-row (bonk/ai-current-row))
         (old-line (line-number-at-point (buffer-point buffer)))
         (old-view (and window (line-number-at-point (window-view-point window))))
         (rows (bonk/ai-rows))
         (selectable '()))
    (bonk/ai-with-writable (buffer point)
      (insert-string point (bonk/ai-fit (bonk/ai-header rows)
                                            (min width (length (bonk/ai-header rows))))
                     :attribute 'bonk-ai-title-attribute)
      (insert-character point #\newline)
      (when *bonk-ai-error*
        (dolist (line (bonk/ai-wrap
                       (format nil "⚠ ~A~@[ (list from ~A ago)~]" *bonk-ai-error*
                               (and *bonk-ai-data-time*
                                    (bonk/ai-age (- (get-universal-time)
                                                        *bonk-ai-data-time*))))
                       (- width 2)))
          (bonk/ai-insert-line
           point (cons (format nil " ~A" line) 'bonk-ai-error-attribute))))
      ;; What the last action answered, exactly as the CLI said it.
      (when *bonk-ai-notice*
        (dolist (text (cdr *bonk-ai-notice*))
          (dolist (line (bonk/ai-wrap text (- width 2)))
            (bonk/ai-insert-line
             point (cons (format nil " ~A" line) (car *bonk-ai-notice*))))))
      (when (and *bonk-ai-server-note* (not (eq *bonk-ai-view* :definitions)))
        (dolist (line (bonk/ai-wrap (format nil "local: ~A" (bonk/ai-mask *bonk-ai-server-note*))
                                    (- width 2)))
          (bonk/ai-insert-line point (cons (format nil " ~A" line) 'bonk-ai-dim-attribute))))
      ;; Whether the Odysseus instance answers: only if it has an address.
      (when (and (bonk/ai-odysseus-url) (not (eq *bonk-ai-view* :definitions)))
        (multiple-value-bind (text attribute) (bonk/ai-odysseus-status-text)
          (dolist (line (bonk/ai-wrap text (- width 2)))
            (bonk/ai-insert-line point (cons (format nil " ~A" line) attribute)))))
      (cond ((eq *bonk-ai-view* :models)
             (let ((local (remove-if (lambda (row) (getf row :ody-model)) rows))
                   (odysseus (remove-if-not (lambda (row) (getf row :ody-model)) rows)))
               (when (null local)
                 (bonk/ai-insert-line
                  point (cons (format nil "   (no .gguf in ~{~A~^:~})"
                                      (mapcar (lambda (path) (bonk/ai-short-path (namestring path) 200))
                                              *bonk-ai-model-path*))
                              'bonk-ai-dim-attribute)))
               (dolist (row local)
                 (push (cons (line-number-at-point point) row) selectable)
                 (bonk/ai-insert-model point row width))
               ;; Those of Odysseus under their own title, with the host.
               (when (bonk/ai-odysseus-url)
                 (insert-character point #\newline)
                 (bonk/ai-insert-line
                  point (cons (format nil " Odysseus · ~A" (bonk/ai-odysseus-host)) 'bonk-ai-title-attribute))
                 (when (null odysseus)
                   (bonk/ai-insert-line
                    point (cons (format nil "   (~:[no model passes the filter~;~A~])"
                                        (null *bonk-ai-filter*)
                                        (if (eq :up (getf *bonk-ai-odysseus-status* :state))
                                            "it offers no chat model"
                                            "no models: it does not answer, or not yet"))
                                'bonk-ai-dim-attribute)))
                 (dolist (row odysseus)
                   (push (cons (line-number-at-point point) row) selectable)
                   (bonk/ai-insert-odysseus-model point row width)))))
            ((eq *bonk-ai-view* :definitions)
             (when (null rows)
               (bonk/ai-insert-line
                point (cons "   (no .md in .claude/agents/)" 'bonk-ai-dim-attribute)))
             (dolist (row rows)
               (push (cons (line-number-at-point point) row) selectable)
               (bonk/ai-insert-definition point row width)))
            (t
             (bonk/ai-insert-line
              point
              (cons (if (<= 60 width)
                        (let* ((rest (- width 26))
                               (name-width (max 12 (floor (* rest 45/100)))))
                          (format nil "   ~A ~A ~A ~A ~A" (bonk/ai-fit "STATE" 8)
                                  (bonk/ai-fit "NAME" name-width) "KIND"
                                  (bonk/ai-fit "PROJECT" (- rest name-width))
                                  "   AGE"))
                        (format nil "   ~A ~A ~A ~A" (bonk/ai-fit "STATE" 8)
                                (bonk/ai-fit "NAME" (max 8 (- width 24))) "KIND" "   AGE"))
                    'bonk-ai-dim-attribute))
             (when (null rows)
               (bonk/ai-insert-line
                point (cons (cond (*bonk-ai-filter* "   (no session passes the filter)")
                                  (*bonk-ai-error* "   (no data)")
                                  ((null *bonk-ai-data-time*) "   loading…")
                                  (t "   (no sessions)"))
                            'bonk-ai-dim-attribute)))
             (let ((terminals (bonk/ai-terminal-table)))
               (dolist (row rows)
                 (push (cons (line-number-at-point point) row) selectable)
                 (bonk/ai-insert-session point row width terminals))))))
    (setf selectable (nreverse selectable))
    (setf (buffer-value buffer 'bonk-ai-rows) selectable)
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
