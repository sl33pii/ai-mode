;;;; settings.lisp
;;;;
;;;; The variables you may want to change (set them after loading the panel), the
;;;; path masks and the colours.

(in-package :lem-user)

(defvar *bonk-ai-claude-program* "claude"
  "The Claude Code executable.  Looked up in the PATH.")

(defvar *bonk-ai-interval* 3000
  "Milliseconds between refreshes.  `claude agents --json' takes about 50 ms.")

(defvar *bonk-ai-claude-timeout* 5
  "Seconds each `claude' command is allowed to run.")

(defvar *bonk-ai-detail-delay* 120
  "Milliseconds the cursor must rest before the detail of the row is fetched.")

(defvar *bonk-ai-transcript-bytes* (* 512 1024)
  "Only this much of the end of a conversation file is read.")

(defvar *bonk-ai-action-timeout* 30
  "Seconds an action (new, stop, remove, respawn) is allowed to take.")

(defvar *bonk-ai-claude-models* '("fable" "opus" "sonnet" "haiku")
  "The models n and m let you choose from: aliases or full model names, as
`--model' takes them.  n also offers \"default\", which passes no `--model'.")

(defvar *bonk-ai-default-model* nil
  "The model selected when the form of n or m opens: one of `*bonk-ai-claude-models*',
or NIL for \"default\" (the model in your Claude Code settings; m, which has no
\"default\", then starts on the first model).")

(defvar *bonk-ai-permission-modes*
  '("acceptEdits" "auto" "bypassPermissions" "manual" "dontAsk" "plan")
  "The values of `--permission-mode' that n offers (from `claude --help').")

(defvar *bonk-ai-show-subagents* t
  "If not NIL, the unfinished subagents of each live session are listed under it.
They come from an internal file of Claude Code (subagents/*.meta.json).")

(defvar *bonk-ai-claude-projects-directory*
  (merge-pathnames ".claude/projects/" (user-homedir-pathname))
  "Where Claude Code keeps the conversations.")

;; Hiding folder names.  Paths show up in many places (the project column, the
;; detail, the screen of a session, what the CLI answers), and sometimes they
;; should not: a screenshot, a screen share.  Each pair replaces a piece of text
;; wherever the panel paints it; nothing on disk and no command is affected.
(defun bonk/ai-parse-masks (text)
  "TEXT like \"FROM=TO:FROM2=TO2\" as an alist ((FROM . TO) ...).  Pieces
without an `=' or with an empty FROM are skipped."
  (loop :for piece :in (uiop:split-string (or text "") :separator '(#\:))
        :for cut := (position #\= piece)
        :when (and cut (plusp cut))
          :collect (cons (subseq piece 0 cut) (subseq piece (1+ cut)))))

(defvar *bonk-ai-path-masks*
  (bonk/ai-parse-masks (or (uiop:getenv "LEM_AI_PATH_MASKS")
                           ;; The name it had when the panel was claude-mode.
                           (uiop:getenv "LEM_CLAUDE_PATH_MASKS")))
  "An alist of (FROM . TO): every FROM in a text the panel shows is painted as
TO.  It starts from the environment variable LEM_AI_PATH_MASKS, written as
FROM=TO pairs separated by colons, for example
  LEM_AI_PATH_MASKS='/home/me/clients/acme=~/work:~/clients/acme=~/work'
Longer FROMs should come first.  It only changes what is displayed.")

;;; --- local models ------------------------------------------------------------
;;; A local model is a .gguf file in one of the folders of `*bonk-ai-model-path*'.
;;; Launching a session with one starts its server (llama-server, or the launcher
;;; given in `*bonk-ai-local-models*'); the server stops when no session uses
;;; the model any more.  Only one local server runs at a time, on one port.
(defun bonk/ai-split-path (text)
  "TEXT like \"DIR:DIR2\" as a list of strings, without the empty pieces."
  (remove "" (uiop:split-string (or text "") :separator '(#\:)) :test #'string=))

(defvar *bonk-ai-model-path*
  (or (bonk/ai-split-path (uiop:getenv "LEM_AI_MODEL_PATH"))
      (list "~/models/"))
  "The folders where local models (.gguf files) are looked for, as strings;
a leading ~ is your home directory.  It starts from the environment variable
LEM_AI_MODEL_PATH (folders separated by colons), or ~/models/.  Only the files
directly in each folder count, not those in subfolders.")

(defvar *bonk-ai-local-models* '()
  "Local models that need something other than plain llama-server, or a name of
their own.  A list of plists:
  (:file \"name.gguf\" :name \"Shown name\" :id \"served-name\"
   :command (\"program\" \"argument\" ...))
A model is offered only if its :file is in one of the folders of
`*bonk-ai-model-path*' (or, if :file is an absolute path, if it exists).  :id is
the name the server serves it under (llama-server's -a); :name defaults to :id,
:id to the file name without .gguf, and :command to `*bonk-ai-llama-server-command*'.
In :command, {file} becomes the full path of the file, {port} the port and {id}
the id.  The ones listed here come first in the pickers, in this order.")

(defvar *bonk-ai-llama-server-command*
  '("llama-server" "-m" "{file}" "--host" "127.0.0.1" "--port" "{port}" "-a" "{id}")
  "How a .gguf that is not in `*bonk-ai-local-models*' is served.")

(defvar *bonk-ai-model-skip* '("ggml-vocab-" "mmproj")
  "A .gguf whose name starts with one of these is not offered (vocabularies,
vision projectors).  Neither are the second and later parts of a split model,
nor an .index.gguf (the index of a split pack, which needs its own launcher),
unless `*bonk-ai-local-models*' lists them.")

(defvar *bonk-ai-default-local-model* nil
  "The :name of the local model `bonk-ai-chat' and `bonk-ai-ask' start a new
chat with, or NIL for the first one found.")

(defvar *bonk-ai-local-host* "127.0.0.1"
  "Where the local server listens.")

(defvar *bonk-ai-local-port* 8080
  "The port of the local server.  Every local model is served there, one at a time.")

(defvar *bonk-ai-server-start-timeout* 300
  "Seconds a local server may take to load its model before it is given up on.")

(defvar *bonk-ai-server-log*
  (merge-pathnames ".cache/lem/ai-server.log" (user-homedir-pathname))
  "Where the output of the local servers goes.")

(defvar *bonk-ai-curl* "curl"
  "The curl executable, which talks to the local server.")

(defvar *bonk-ai-chat-system-prompt* nil
  "A system message sent before every local conversation, or NIL for none.")

(defvar *bonk-ai-chat-temperature* nil
  "Sampling temperature of the local models, or NIL for the server's default.")

(defvar *bonk-ai-chat-max-tokens* 1024
  "The most tokens one answer of a local model may have.")

(defvar *bonk-ai-ask-max-chars* 12000
  "`bonk-ai-ask' asks before sending more text than this (about 3,000 tokens).")

;;; --- Odysseus ------------------------------------------------------------------
;;; An Odysseus instance (a self-hosted AI workspace, usually on another machine)
;;; is a third kind of session.  Nothing about it is on until it has an address:
;;; the environment variable, `bonk-ai-odysseus-setup' (which saves it in
;;; `*bonk-ai-odysseus-directory*'), or a setf of `*bonk-ai-odysseus-url*'.
(defun bonk/ai-odysseus-clean-url (text)
  "TEXT as an address, the way it is copied from the browser: spaces, what
comes after a # and the slashes at the end go; http:// is added if there is no
scheme.  NIL if nothing is left."
  (when (stringp text)
    (let* ((text (string-trim '(#\space #\tab #\newline #\return) text))
           (text (subseq text 0 (or (position #\# text) (length text))))
           (text (string-right-trim "/" text)))
      (cond ((string= text "") nil)
            ((search "://" text) text)
            (t (concatenate 'string "http://" text))))))

(defvar *bonk-ai-odysseus-directory*
  (merge-pathnames "lem/ai-mode/"
                   (uiop:ensure-directory-pathname
                    (or (uiop:getenv-absolute-directory "XDG_DATA_HOME")
                        (merge-pathnames ".local/share/" (user-homedir-pathname)))))
  "Where `bonk-ai-odysseus-setup' saves the address (odysseus-url) and the
token (odysseus-token).  Outside any repository on purpose.")

(defvar *bonk-ai-odysseus-url*
  (bonk/ai-odysseus-clean-url (uiop:getenv "LEM_AI_ODYSSEUS_URL"))
  "The address of the Odysseus instance, like http://192.168.1.50:7011, or NIL
to leave Odysseus off.  It starts from the environment variable
LEM_AI_ODYSSEUS_URL; without it, from what `bonk-ai-odysseus-setup' saved.  An
address copied from the browser (with /#/something at the end) is fine.")

(defvar *bonk-ai-odysseus-token-file*
  (merge-pathnames "odysseus-token" *bonk-ai-odysseus-directory*)
  "A file with the API token of the instance, if it needs one.  The
environment variable LEM_AI_ODYSSEUS_TOKEN (the token itself) wins over it.
The file must not be readable by other users.")

(defvar *bonk-ai-odysseus-timeout* 3
  "Seconds the instance has to answer a check (and to accept a connection).")

(defvar *bonk-ai-odysseus-default-model* nil
  "The model a new Odysseus chat starts with (`bonk-ai-ask', O in the panel):
the id of one of its models, or NIL for the first one it lists.")

(defvar *bonk-ai-odysseus-context-messages* 8
  "How many of the last messages of a Claude Code session O sends to Odysseus.")

(define-attribute bonk-ai-title-attribute
  (t :foreground :base0D :bold t))

(define-attribute bonk-ai-dim-attribute
  (t :foreground :base03))

(define-attribute bonk-ai-error-attribute
  (t :foreground :base08 :bold t))

(define-attribute bonk-ai-waiting-attribute
  (t :foreground :base08 :bold t :reverse t))

(define-attribute bonk-ai-busy-attribute
  (t :foreground :base0B :bold t))

(define-attribute bonk-ai-idle-attribute
  (t :foreground :base0D))

(define-attribute bonk-ai-user-attribute
  (t :foreground :base0A :bold t))

(define-attribute bonk-ai-key-attribute
  (t :foreground :base0A :bold t))
