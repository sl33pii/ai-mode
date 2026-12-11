;;;; state.lisp
;;;;
;;;; What the panel remembers between one command and the next: its buffers, what
;;;; the last refresh brought, how the list is filtered and sorted, the timers.

(in-package :lem-user)

(defvar *bonk-ai-buffer* nil "The buffer of the list (*ai*).")
(defvar *bonk-ai-detail-buffer* nil)
(defvar *bonk-ai-help-buffer* nil)

(defvar *bonk-ai-view* :sessions
  "What the list shows: :sessions, :definitions or :models.")

(defvar *bonk-ai-claude-sessions* '()
  "The sessions of the last good answer of `claude agents --json'.")

(defvar *bonk-ai-local-models-found* '()
  "The local models found by the last refresh (local-models.lisp).")

(defvar *bonk-ai-models-fetched* nil
  "T once the local models have been looked for at least once.")

(defvar *bonk-ai-definitions* '()
  "The agent definitions found by the last refresh.")

(defvar *bonk-ai-error* nil
  "The text of the last error while fetching the list, or NIL if it went well.")

(defvar *bonk-ai-notice* nil
  "What the last action answered: (ATTRIBUTE . LINES), or NIL.  It is painted
under the header until the next action or a manual refresh with r.")

(defvar *bonk-ai-origin-project* nil
  "The project root of the buffer the panel was opened from: the directory
that n proposes for a new session.")

(defvar *bonk-ai-data-time* nil
  "When (universal time) the last good answer arrived.")

(defvar *bonk-ai-all* nil
  "If not NIL, finished sessions are requested too (--all).")

(defvar *bonk-ai-sort* :state
  "The order of the list: :state, :age, :name or :project.")

(defvar *bonk-ai-filter* nil
  "The filter text, or NIL.")

(defvar *bonk-ai-detail-on* t
  "If not NIL, the detail is open.")

(defvar *bonk-ai-generation* 0
  "Goes up with each request for the list; an answer of another generation is dropped.")

(defvar *bonk-ai-in-flight* nil
  "Universal time at which the request that has not come back yet left, or NIL.")

(defvar *bonk-ai-detail-generation* 0)

(defvar *bonk-ai-detail-key* nil
  "The row the detail belongs to (or was requested for).")

(defvar *bonk-ai-detail-plan* nil
  "The last thing painted in the detail: a plist with :header and :body.")

(defvar *bonk-ai-detail-offset* 0
  "How many lines the detail has been scrolled up from the end.")

(defvar *bonk-ai-timer* nil "The refresh timer.")
(defvar *bonk-ai-detail-timer* nil "The timer that waits for the cursor to rest.")

(defvar *bonk-ai-origin-directory* nil
  "The directory of the buffer the panel was opened from.")

(defvar *bonk-ai-previous-buffer* nil
  "The buffer `q' goes back to.")
