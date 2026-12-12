;;;; transcript.lisp
;;;;
;;;; The last messages of a conversation, for the detail (background thread).

(in-package :lem-user)

;;; --- the conversation (.jsonl) ------------------------------------------------
;;; The format is undocumented.  Rules: only the end of the file is read; a
;;; line is decoded only if it looks like a type of interest and is not huge;
;;; a line that cannot be understood is skipped; and only a few fields of each
;;; record are looked at, checking their type.
(defun bonk/ai-read-tail (file limit)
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

(defparameter *bonk-ai-record-marks*
  '("\"type\":\"user\"" "\"type\":\"assistant\"" "\"type\":\"ai-title\"")
  "A line of the .jsonl is decoded only if it contains one of these marks.")

(defun bonk/ai-tool-summary (block)
  "One line for a tool_use block: Tool(the most descriptive part of its input)."
  (let* ((input (bonk/ai-json-get block "input"))
         (hint (and (hash-table-p input)
                    (some (lambda (key) (bonk/ai-string (gethash key input)))
                          '("description" "command" "file_path" "pattern" "prompt" "url")))))
    (format nil "⏺ ~A~@[(~A)~]"
            (or (bonk/ai-string (bonk/ai-json-get block "name")) "tool")
            (and hint (bonk/ai-fit (bonk/ai-clean hint)
                                       (min 70 (length (bonk/ai-clean hint))))))))

(defun bonk/ai-record-messages (record)
  "The pieces shown of a user or assistant record: a list of (WHO . TEXT),
with WHO :user, :assistant or :tool."
  (let ((type (bonk/ai-json-get record "type"))
        (content (bonk/ai-json-get record "message" "content"))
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
                      (when (equal "text" (bonk/ai-json-get block "type"))
                        (alexandria:when-let
                            ((text (bonk/ai-string (bonk/ai-json-get block "text"))))
                          (user-text text)))))))
            ((equal type "assistant")
             (when (listp content)
               (dolist (block content)
                 (let ((block-type (bonk/ai-json-get block "type")))
                   (cond ((equal block-type "text")
                          (alexandria:when-let
                              ((text (bonk/ai-string (bonk/ai-json-get block "text"))))
                            (let ((text (string-trim '(#\space #\newline #\tab) text)))
                              (when (plusp (length text))
                                (push (cons :assistant text) result)))))
                         ((equal block-type "tool_use")
                          (push (cons :tool (bonk/ai-tool-summary block)) result)))))))))
    (nreverse result)))

(defun bonk/ai-transcript-read (session-id)
  "Reads the end of the conversation SESSION-ID.  Returns a plist with
:messages (a list of (WHO . TEXT), WHO :user, :assistant or :tool, newest
first), :model, :input-tokens and :title; or NIL if there is no file."
  (alexandria:when-let ((file (bonk/ai-transcript-file session-id)))
    (let ((messages '()) (model nil) (input-tokens nil) (title nil))
      (dolist (line (bonk/ai-read-tail file *bonk-ai-transcript-bytes*))
        (when (and (< (length line) 300000)
                   (some (lambda (mark) (search mark line)) *bonk-ai-record-marks*))
          (ignore-errors                ; a broken line is skipped
           (let* ((record (yason:parse line))
                  (type (bonk/ai-json-get record "type")))
             (when (hash-table-p record)
               (cond ((equal type "ai-title")
                      (setf title (or (bonk/ai-string (gethash "aiTitle" record)) title)))
                     ((member type '("user" "assistant") :test #'equal)
                      (when (equal type "assistant")
                        (alexandria:when-let
                            ((name (bonk/ai-string
                                    (bonk/ai-json-get record "message" "model"))))
                          (setf model name))
                        ;; What was sent in the last request: three fields of usage.
                        (let ((usage (bonk/ai-json-get record "message" "usage")))
                          (when (hash-table-p usage)
                            (let ((parts (mapcar (lambda (key)
                                                   (bonk/ai-number (gethash key usage)))
                                                 '("input_tokens"
                                                   "cache_read_input_tokens"
                                                   "cache_creation_input_tokens"))))
                              (when (every #'identity parts)
                                (setf input-tokens (reduce #'+ parts)))))))
                      (dolist (message (bonk/ai-record-messages record))
                        (push message messages)))))))))
      (list :messages messages :model model :input-tokens input-tokens :title title))))

(defun bonk/ai-transcript (session-id width)
  "Reads the end of the conversation SESSION-ID.  Returns a plist with :body
(lines for the detail), :model, :input-tokens and :title; or NIL if there is no file."
  (alexandria:when-let ((found (bonk/ai-transcript-read session-id)))
    (let ((messages (getf found :messages)))
      ;; MESSAGES goes from newest to oldest.  The last 40 are enough.
      (let ((body '()))
        (dolist (message (reverse (subseq messages 0 (min 40 (length messages)))))
          (destructuring-bind (who . text) message
            (let* ((text (if (< 2000 (length text))
                             (concatenate 'string (subseq text 0 2000) " […]")
                             text))
                   (prefix (ecase who (:user "you: ") (:assistant "claude: ") (:tool "")))
                   (lines (bonk/ai-wrap (bonk/ai-mask (concatenate 'string prefix text))
                                            width)))
              (ecase who
                (:user (push "" body)
                 (dolist (line lines) (push (cons line 'bonk-ai-user-attribute) body)))
                (:assistant (push "" body)
                 (dolist (line lines) (push line body)))
                (:tool
                 (dolist (line lines) (push (cons line 'bonk-ai-dim-attribute) body)))))))
        (list :body (nreverse body) :model (getf found :model)
              :input-tokens (getf found :input-tokens) :title (getf found :title))))))

(defun bonk/ai-transcript-context (messages count)
  "The last COUNT of MESSAGES (as `bonk/ai-transcript-read' gives them, newest
first) as one text, oldest first, each one cut at 2,000 characters: for sending
them as context.  Two values: the text and how many messages it has."
  (let ((chosen (reverse (subseq messages 0 (min count (length messages))))))
    (values
     (with-output-to-string (out)
       (dolist (message chosen)
         (destructuring-bind (who . text) message
           (let ((text (if (< 2000 (length text))
                           (concatenate 'string (subseq text 0 2000) " […]")
                           text)))
             (format out "~A~A~%~%" (ecase who (:user "user: ") (:assistant "claude: ") (:tool ""))
                     text)))))
     (length chosen))))
