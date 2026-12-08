;;;; state.lisp
;;;;
;;;; What the panel remembers between one command and the next: its buffers, what
;;;; the last refresh brought, how the list is filtered and sorted, the timers.

(in-package :lem-user)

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
