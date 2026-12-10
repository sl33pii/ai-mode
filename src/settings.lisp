;;;; settings.lisp
;;;;
;;;; The variables you may want to change (set them after loading the panel), the
;;;; path masks and the colours.

(in-package :lem-user)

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

(defvar *bonk-claude-models* '("fable" "opus" "sonnet" "haiku")
  "The models n and m let you choose from: aliases or full model names, as
`--model' takes them.  n also offers \"default\", which passes no `--model'.")

(defvar *bonk-claude-default-model* nil
  "The model selected when the form of n or m opens: one of `*bonk-claude-models*',
or NIL for \"default\" (the model in your Claude Code settings; m, which has no
\"default\", then starts on the first model).")

(defvar *bonk-claude-permission-modes*
  '("acceptEdits" "auto" "bypassPermissions" "manual" "dontAsk" "plan")
  "The values of `--permission-mode' that n offers (from `claude --help').")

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
