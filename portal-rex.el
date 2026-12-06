;;; portal-rex.el --- Connections to Rex servers -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;; Emacs as a client of Rex, the terminal multiplexer: a connection to a Rex
;; server, calls of its methods, its events, and a buffer for each of its
;; blocks, following the server, which shows its block's screen once a
;; window shows it (docs/rex.md).  Portal's own terminals need no Rex.
;;
;; The native module carries the messages: a WebSocket over the server's Unix
;; socket, read off Emacs's thread (docs/architecture.md).  It says hello and
;; writes each request; this file reads what the server answers.  Messages
;; wait in the module until Emacs takes them, announced by a "rex ID" record
;; on the notification pipe, and are handled strictly in the order they
;; arrived: a response runs its callback, an event runs
;; `portal-rex-event-functions'.
;;
;; JSON crosses as `json-parse-string' and `json-serialize' have it, with
;; objects as plists: arrays are vectors, and null and false are `:null' and
;; `:false'.  What a method takes and returns is in Rex's own reference,
;; https://www.superlogical.com/rex/docs/reference/api.

(require 'cl-lib)
(require 'seq)
(require 'portal-view)
(require 'portal-terminal)
(eval-when-compile (require 'ibuf-ext))

(declare-function portal--rex-open "portal-rex" (path name version))
(declare-function portal--rex-request "portal-rex" (id method payload))
(declare-function portal--rex-receive "portal-rex" (id))
(declare-function portal--rex-wait "portal-rex" (id milliseconds))
(declare-function portal--rex-close "portal-rex" (id))
(declare-function portal--rex-show "portal-rex" (id target session-id block-id))
(declare-function portal--rex-take "portal-rex" (target))
(declare-function portal--rex-hold-size "portal-rex" (target hold))
(declare-function portal--rex-resume "portal-rex" (id))
(declare-function portal--inspect "portal-view" (target))
(declare-function ibuffer-current-buffer "ibuffer" (&optional must-be-live))
(declare-function ibuffer-update "ibuffer" (arg &optional silent))
(declare-function ibuffer-push-filter "ibuf-ext" (filter-specification))

(defgroup portal-rex nil
  "Rex servers, whose terminals outlive Emacs."
  :group 'portal
  :prefix "portal-rex-")

(defcustom portal-rex-socket
  (if (eq system-type 'darwin)
      "~/Library/Application Support/rex/server.sock"
    (expand-file-name "rex/server.sock"
                      (or (getenv "XDG_RUNTIME_DIR") (format "/run/user/%d" (user-uid)))))
  "The Unix socket of this machine's Rex server.
`portal-rex-connect' connects to it unless given another.  The default
is where Rex keeps a user's own server: on macOS under
~/Library/Application Support/rex, where Rex's app starts it, and on
Linux in $XDG_RUNTIME_DIR/rex, where systemd's rex.socket listens and
starts the server at the first connection."
  :type 'file)

(defcustom portal-rex-executable "rex"
  "Rex CLI for moving a block between sessions.
An executable on `exec-path', or an absolute file name.  With the default
name, Portal also looks in Rex's installed server bundle on macOS.
Other commands use Portal's connection and need no CLI."
  :type 'string)

(defcustom portal-rex-timeout 5
  "How many seconds to wait for a Rex server's answer.
`portal-rex-connect' waits this long for the server to take the
connection, and `portal-rex-call' for its response, unless given a
timeout of its own.  Emacs does nothing else meanwhile."
  :type 'number)

(defvar portal-rex-event-functions nil
  "Abnormal hook run for each event a Rex server sends.
Each function is called with the connection the event arrived on and the
event, a plist such as

  (:type \"event\" :seq 7
   :payload (:type \"session_created\"
             :payload (:session (:session_id \"session:01a1…\" :label \"work\"))))

Events of one connection arrive in the order the server sent them, their
`:seq' rising by one, and every function sees one event before any sees
the next.  An event of one session is wrapped again, as a
\"session_event\" whose payload names the session and holds the event.

The events are those of the server, of its clients and of every session
and every block on it, shown or not: a block's terminal reports its
title, its size and what its program says it is doing as they change,
so with programs busy in several blocks there is an event every few
seconds, and a block being resized sends one per resize.  A function
here must be cheap.
The functions run from a process filter, or inside a `portal-rex-call'
that was waiting when the event arrived, in both cases with quitting
inhibited, so they must never prompt.  One that calls `portal-rex-call'
itself gets its answer; the events that arrive while it waits run once
it has returned.

Portal has followed the event by then: the connection's sessions have
the change, and the buffer of a closed block is gone.  The buffer of a
new block comes a moment later, once the server has said what the block
is called.")

(defvar portal-rex-sessions-changed-functions nil
  "Abnormal hook run when what Emacs holds of a Rex server's sessions changes.
Each function is called with the connection, after its sessions have
changed, been added, relabelled, moved or removed, after one of its
blocks' buffers has been made, renamed or killed, and after it has
attached, as on first connecting and on coming back from a loss, or
ended.  One change of the server's can run it several times, as when a
session's blocks are listed: a function here must be cheap, and should
leave the work to a timer.  It may run from a process filter, with
quitting inhibited, or while a buffer is being killed, so it must never
prompt.")

(define-error 'portal-rex-error "Rex error")

(cl-defstruct (portal-rex-connection (:constructor portal-rex--make-connection)
                                     (:copier nil))
  "A connection to a Rex server."
  (id nil :documentation "The native module's number for it, or nil once it has ended.")
  (socket nil :documentation "The server's Unix socket, an absolute file name.")
  (state 'connecting
         :documentation "`connecting', `attaching', `ready', `lost' or `closed'.
A connection that is lost connects again by itself, and is `attaching'
again once its server has taken it back.")
  (welcome nil :documentation "The server's welcome, with the `:api_revision' it speaks.")
  (sessions nil
            :documentation "The server's sessions, a vector of plists with `:session_id' and
`:label', in the server's order.  The server's events keep it current.")
  (blocks (make-hash-table :test #'equal)
          :documentation "Each block's buffer, by block ID.  A buffer killed by hand stays
here, dead, until its block closes: its block gets no second buffer.")
  (lists nil
         :documentation "The sessions whose blocks the server is being asked for, as
\(SESSION-ID AGAIN . CLOSED): whether to ask again once the answer
comes, and the IDs of the blocks closed since asking.")
  (calls nil :documentation "Requests without a response, newest first, as (NUMBER . FUNCTION).")
  (inbox nil :documentation "Messages received and not yet handled, oldest first.")
  (held nil :documentation "Events that arrived before the sessions did, newest first.")
  (handling nil :documentation "Whether an event's functions are running.")
  (resume nil :documentation "The timer that will finish what a non-local exit left, or nil.")
  (opening nil
           :documentation "While it opens without anyone waiting, (FUNCTION . TIMER): who to
tell once it is ready, or has failed, and the timer that gives up.")
  (dropped nil
           :documentation "Whether the module has said the connection was lost, and it is
not back: the loss is known before it is handled, behind earlier events.")
  (gone nil
        :documentation "While the connection comes back after a loss, the blocks it had
then, as (BLOCK-ID . NAME): those that are gone once the buffers match
the server again are named in one message.")
  (statuses (make-hash-table :test #'equal)
            :documentation "Each block's status records, by block ID, as (SEQ . RECORDS).
RECORDS are (ID RECORD TIME), the root's first: the record as the server
gave it, and when Emacs heard of it.  SEQ is that of the server's answer
they were last taken from, or nil: an event no later is in them.")
  (status-asked nil
                :documentation "The IDs of the blocks asked for their status since attaching,
or t once the server has said it has no such method.")
  (asked nil
         :documentation "What each listed block has been asked since attaching, as
\(METHOD . IDS) for each of a terminal's methods, such as \"process\": the
IDs of the blocks asked, or t once the server has said it has no such
method.")
  (reason nil :documentation "Why it ended, once it has, when anything said."))

(defvar portal-rex--connections nil
  "The connections that have not ended, oldest first.")

(defun portal-rex-connections ()
  "Return the connections to Rex servers that are ready, oldest first."
  (cl-remove-if-not #'portal-rex-live-p portal-rex--connections))

(defun portal-rex-live-p (connection)
  "Return non-nil if CONNECTION takes calls and delivers events."
  (and (portal-rex--ready-p connection) (portal-rex-connection-id connection)
       (not (portal-rex-connection-dropped connection))))

(defun portal-rex--ready-p (connection)
  "Return non-nil if CONNECTION's events run the hook.
That outlasts `portal-rex-live-p' by the events that had arrived when the
connection ended, which run before it is reported lost."
  (eq (portal-rex-connection-state connection) 'ready))

(defun portal-rex--named (connection)
  "Return CONNECTION's socket as people read it."
  (abbreviate-file-name (portal-rex-connection-socket connection)))

(defun portal-rex--connection (connection)
  "Return CONNECTION, or the one live connection for nil."
  (or connection
      (pcase (portal-rex-connections)
        ('nil (user-error "Not connected to a Rex server; use M-x portal-rex-connect"))
        (`(,only) only)
        (_ (error "Several Rex servers are connected; name the connection")))))

;;; Messages

(defun portal-rex--failure (code message)
  "Return a response that failed in Emacs with CODE and MESSAGE.
It has the shape of a server's error, with a code no server sends."
  (list :type "response" :error (list :code code :message message)))

(defun portal-rex--parse (text)
  "Return the message TEXT as a plist, or nil if it is not a JSON object."
  (let ((value (condition-case nil (json-parse-string text :object-type 'plist)
                 (error nil))))
    (and (consp value) (keywordp (car value)) value)))

(defun portal-rex--pump (connection)
  "Take what waits on CONNECTION from the native module, and handle it.
The end of the connection joins the queue behind its last messages, as
\(:type ended :reason REASON).

Quitting is inhibited from here down, as Emacs inhibits it in a process
filter, which is the other place this runs: a quit that cut in between
the module handing messages over and their handlers returning would lose
them.  It takes effect once this returns, in whoever waits."
  (let ((inhibit-quit t))
    (portal-rex--pump-1 connection)))

(defun portal-rex--pump-1 (connection)
  "Do `portal-rex--pump' for CONNECTION, with quitting inhibited."
  (when-let* ((id (portal-rex-connection-id connection)))
    (pcase-let ((`(,reason . ,texts) (portal--rex-receive id))
                (messages nil))
      ;; Once the module gives a reason, it has forgotten the connection.
      (when reason (setf (portal-rex-connection-id connection) nil))
      (while texts
        (if-let* ((message (portal-rex--parse (pop texts))))
            (progn
              (when (equal (plist-get message :type) "portal_lost")
                (setf (portal-rex-connection-dropped connection) t))
              (push message messages))
          ;; A server that sends anything else is not one to go on with:
          ;; what it sent after that is dropped with the connection.
          (when (portal-rex-connection-id connection)
            (setf (portal-rex-connection-id connection) nil)
            (ignore-errors (portal--rex-close id)))
          (setq reason "The server sent a message that is not JSON"
                texts nil)))
      (setf (portal-rex-connection-inbox connection)
            (nconc (portal-rex-connection-inbox connection)
                   (nreverse messages)
                   (and reason (list (list :type 'ended :reason reason)))))))
  (portal-rex--drain connection))

(defun portal-rex--next (connection)
  "Remove and return the next of CONNECTION's waiting messages to handle.
That is the oldest, except while an event's functions run: then it is
the oldest that is not an event, and the end or loss of the connection
stays where it is, behind the events before it, once it has failed the
requests still waiting, so that whoever waits for one returns."
  (let ((inbox (portal-rex-connection-inbox connection)))
    (if (not (portal-rex-connection-handling connection))
        (pop (portal-rex-connection-inbox connection))
      (when-let* ((message (cl-find-if-not (lambda (waiting)
                                             (equal (plist-get waiting :type) "event"))
                                           inbox)))
        (if (member (plist-get message :type) '(ended "portal_lost"))
            (ignore (portal-rex--fail-calls connection (plist-get message :reason)))
          (setf (portal-rex-connection-inbox connection) (delq message inbox))
          message)))))

(defun portal-rex--drain (connection)
  "Handle CONNECTION's waiting messages, oldest first.
Events run one at a time: every function of the hook sees one before any
sees the next.  So when one of those functions waits for the server, as
`portal-rex-call' does, or lets Emacs read its pipes, only what is not
an event is handled from in here, and the events that arrived meanwhile
keep their places until the function returns."
  (let (message finished)
    (unwind-protect
        (progn
          (while (setq message (portal-rex--next connection))
            (portal-rex--handle connection message))
          (setq finished t))
      (unless finished (portal-rex--resume-later connection)))))

(defun portal-rex--resume-later (connection)
  "Finish soon what a non-local exit left of CONNECTION's messages.
Quitting is inhibited while they are handled, but a hook function or a
callback can still leave another way, as when its error opens the
debugger and the debugger is left.  Nothing may ever ask for this
connection again: its messages, the end among them, are in Emacs already."
  (unless (portal-rex-connection-resume connection)
    (setf (portal-rex-connection-resume connection)
          (run-at-time 0 nil #'portal-rex--resume connection))))

(defun portal-rex--resume (connection)
  "Handle what was left of CONNECTION's messages, or of its failing requests."
  (setf (portal-rex-connection-resume connection) nil)
  (let ((inhibit-quit t))
    (when (memq (portal-rex-connection-state connection) '(lost closed))
      (portal-rex--fail-calls connection (portal-rex-connection-reason connection)))
    (unless (eq (portal-rex-connection-state connection) 'closed)
      (portal-rex--drain connection))))

(defun portal-rex--handle (connection message)
  "Handle MESSAGE, which arrived on CONNECTION."
  (pcase (plist-get message :type)
    ("welcome"
     (let ((lost (eq (portal-rex-connection-state connection) 'lost)))
       (setf (portal-rex-connection-welcome connection) message)
       (cond
        (lost (portal-rex--back connection))
        ;; Opening without anyone waiting, it attaches as soon as it is welcomed.
        ((and (portal-rex-connection-opening connection)
              (eq (portal-rex-connection-state connection) 'connecting))
         (portal-rex--attach connection)))))
    ;; The module's own message: the connection dropped, and it connects
    ;; again by itself.
    ("portal_lost" (portal-rex--lost connection (plist-get message :reason)))
    ("response"
     (let* ((id (plist-get message :id))
            (call (and (stringp id)
                       (assq (string-to-number id) (portal-rex-connection-calls connection)))))
       (when call
         (setf (portal-rex-connection-calls connection)
               (delq call (portal-rex-connection-calls connection)))
         (portal-rex--run (cdr call) message))))
    ("event"
     (if (not (portal-rex--ready-p connection))
         (push message (portal-rex-connection-held connection))
       (setf (portal-rex-connection-handling connection) t)
       (unwind-protect
           (progn
             ;; Portal follows the event first, so the hook's functions find
             ;; the sessions and the buffers as the event left them.
             (portal-rex--run #'portal-rex--follow connection message)
             (portal-rex--run #'run-hook-with-args 'portal-rex-event-functions
                              connection message))
         (setf (portal-rex-connection-handling connection) nil))))
    ('ended (portal-rex--ended connection (plist-get message :reason)))
    ;; Anything else is from a newer server.
    (_ nil)))

(defun portal-rex--run (function &rest arguments)
  "Call FUNCTION with ARGUMENTS, only reporting an error.
The messages after this one must still be handled."
  (with-demoted-errors "Portal Rex: %S"
    (apply function arguments)))

(defun portal-rex--sessions-changed (connection)
  "Run `portal-rex-sessions-changed-functions' for CONNECTION."
  (portal-rex--run #'run-hook-with-args 'portal-rex-sessions-changed-functions connection))

(defun portal-rex--end (connection reason &optional quiet)
  "End CONNECTION from this side, because of REASON, as one step.
A connection that has ended keeps the reason it had.  QUIET is as for
`portal-rex--ended'."
  (let ((inhibit-quit t))
    (when-let* ((id (portal-rex-connection-id connection)))
      (setf (portal-rex-connection-id connection) nil)
      (ignore-errors (portal--rex-close id)))
    (portal-rex--ended connection reason quiet)))

(defun portal-rex--fail-calls (connection reason)
  "Fail every request still waiting on CONNECTION, oldest first, with REASON.
One whose function exits non-locally leaves the rest to be failed soon."
  (let (finished)
    (unwind-protect
        (progn
          (while-let ((call (car (last (portal-rex-connection-calls connection)))))
            (setf (portal-rex-connection-calls connection)
                  (delq call (portal-rex-connection-calls connection)))
            (portal-rex--run (cdr call) (portal-rex--failure "portal_disconnected" reason)))
          (setq finished t))
      (unless finished (portal-rex--resume-later connection)))))

(defun portal-rex--ended (connection reason &optional quiet)
  "Note that CONNECTION has ended because of REASON, the first time only.
A connection that was ready is reported lost in the echo area, and one
that was lost is reported given up, unless QUIET.  Its blocks' buffers
are killed, which ends nothing on the server.  Every request still
waiting fails, oldest first."
  (unless (eq (portal-rex-connection-state connection) 'closed)
    (let ((ready (portal-rex--ready-p connection))
          (lost (eq (portal-rex-connection-state connection) 'lost))
          (inhibit-quit t))
      (setf (portal-rex-connection-id connection) nil
            (portal-rex-connection-state connection) 'closed
            (portal-rex-connection-gone connection) nil
            (portal-rex-connection-reason connection) reason
            (portal-rex-connection-inbox connection) nil
            (portal-rex-connection-held connection) nil
            portal-rex--connections (delq connection portal-rex--connections))
      (unless portal-rex--connections
        (remove-hook 'kill-emacs-hook #'portal-rex--disconnect-all)
        (remove-hook 'window-buffer-change-functions #'portal-rex--show-shown))
      (unless quiet
        (cond (ready (message "Lost the Rex server at %s: %s" (portal-rex--named connection) reason))
              ;; Said lost already: say that Emacs has stopped trying.
              (lost (message "Stopped connecting to the Rex server at %s: %s"
                             (portal-rex--named connection) reason))))
      (portal-rex--run #'portal-rex--forget-blocks connection)
      (portal-rex--sessions-changed connection)
      (portal-rex--fail-calls connection reason)
      (portal-rex--opened connection (portal-rex--cannot connection reason)))))

(defvar-local portal-rex--disconnected nil
  "Non-nil in a block's buffer while its server is lost, and Emacs connects again.")
(put 'portal-rex--disconnected 'permanent-local t)

(defun portal-rex--lost (connection reason)
  "Note that CONNECTION was lost because of REASON, and connects again by itself.
Unlike an end, a loss keeps the blocks' buffers and their screens: each
is marked disconnected, and typing in one goes nowhere.  Requests still
waiting fail, and new ones fail until the server is back.  Said once in
the echo area, however long the tries take."
  (unless (memq (portal-rex-connection-state connection) '(lost closed))
    (let ((ready (portal-rex--ready-p connection))
          (inhibit-quit t))
      (setf (portal-rex-connection-state connection) 'lost
            (portal-rex-connection-reason connection) reason
            (portal-rex-connection-lists connection) nil
            (portal-rex-connection-held connection) nil)
      ;; A loss while coming back keeps the blocks of the first.
      (unless (portal-rex-connection-gone connection)
        (setf (portal-rex-connection-gone connection)
              (or (mapcar (lambda (buffer)
                            (cons (buffer-local-value 'portal-rex-block-id buffer)
                                  (buffer-name buffer)))
                          (portal-rex-buffers connection))
                  (list nil))))
      (portal-rex--run #'portal-rex--mark connection t)
      (when ready
        (message "Lost the Rex server at %s: %s; connecting again"
                 (portal-rex--named connection) reason))
      (portal-rex--fail-calls connection reason))))

(defun portal-rex--back (connection)
  "Attach CONNECTION again, now that its server has taken it back.
Its sessions and buffers are then made to match the server, as on first
connecting, and the blocks it shows resume (`portal-rex--reconciled')."
  (setf (portal-rex-connection-dropped connection) nil)
  (portal-rex--run #'portal-rex--attach connection))

(defun portal-rex--reconciled (connection)
  "Finish CONNECTION's return: its buffers match the server again.
The blocks it shows resume, those a window shows get their views, and
one message says what went meanwhile."
  (let* ((before (delq nil (mapcar #'car (portal-rex-connection-gone connection))))
         (went (cl-remove-if (lambda (block-id)
                               (portal-rex-block-buffer connection block-id))
                             before))
         (names (sort (mapcar (lambda (block-id)
                                (cdr (assoc block-id (portal-rex-connection-gone connection))))
                              went)
                      #'string<)))
    (setf (portal-rex-connection-gone connection) nil)
    (portal-rex--mark connection nil)
    ;; Lost again meanwhile, it resumes when it is next back.
    (when-let* ((id (portal-rex-connection-id connection)))
      (ignore-errors (portal--rex-resume id)))
    (portal-rex--show-shown)
    (message "Back on the Rex server at %s%s" (portal-rex--named connection)
             (pcase (length went)
               (0 "")
               (1 (format "; its block %s went meanwhile" (car names)))
               (count (format "; %d of its blocks went meanwhile: %s" count
                              (string-join names ", ")))))))

(defun portal-rex--mark (connection disconnected)
  "Mark the buffers of CONNECTION's blocks DISCONNECTED, or not."
  (dolist (buffer (portal-rex-buffers connection))
    (with-current-buffer buffer
      (setq portal-rex--disconnected disconnected)
      (portal-rex--describe-block)
      (force-mode-line-update))))

(defun portal-rex--record (id &rest _)
  "Handle the record that messages wait on the native connection ID."
  (let* ((id (string-to-number id))
         (connection (cl-find id portal-rex--connections :key #'portal-rex-connection-id)))
    (if connection
        (portal-rex--pump connection)
      ;; A connection this file has forgotten, as after it was loaded again.
      (ignore-errors (portal--rex-close id)))))

(setf (alist-get "rex" portal-view-feature-record-handlers nil nil #'equal)
      #'portal-rex--record)

(defun portal-rex--await (connection done timeout)
  "Handle CONNECTION's messages until DONE returns non-nil, and return that.
Return nil if it has not after TIMEOUT seconds, or once the connection
has ended.  The wait blocks Emacs in short turns, and a quit gets through
between them, never while messages are taken and handled."
  (let ((deadline (+ (float-time) timeout)) result)
    (portal-rex--pump connection)
    (while (and (not (setq result (funcall done)))
                (portal-rex-connection-id connection)
                ;; A lost connection answers nothing until it is back.
                (not (portal-rex-connection-dropped connection))
                (< (float-time) deadline))
      (portal--rex-wait (portal-rex-connection-id connection)
                        (max 1 (min 50 (ceiling (* 1000 (- deadline (float-time)))))))
      (portal-rex--pump connection))
    result))

;;; Calls

(defun portal-rex--request (connection method payload function)
  "Ask CONNECTION's server to run METHOD with PAYLOAD; return the request's number.
FUNCTION is called with the response, a plist, once it arrives; if the
connection ends first, or is lost, with one whose `:error' says so."
  (unless (and (portal-rex-connection-id connection)
               (not (portal-rex-connection-dropped connection)))
    (signal 'portal-rex-error
            (list (format "%s: not connected to the Rex server at %s" method
                          (portal-rex--named connection))
                  (list :code "portal_disconnected"))))
  (let* ((json (if payload (json-serialize payload) "{}"))
         ;; Sending and noting who waits are one step.
         (inhibit-quit t)
         (number (portal--rex-request (portal-rex-connection-id connection) method json)))
    (push (cons number function) (portal-rex-connection-calls connection))
    number))

(defun portal-rex-call-async (connection method payload callback)
  "Ask CONNECTION's Rex server to run METHOD with PAYLOAD, and return at once.
CONNECTION is one that `portal-rex-connect' returned, or nil for the only
one.  METHOD is a string such as \"session.list\".  PAYLOAD is the
method's arguments as a plist that `json-serialize' takes, such as
\(:session_id \"session:01a1…\" :label \"api\"), or nil for none.

CALLBACK is called with RESULT and ERROR once the server answers: RESULT
is what the method returned, parsed as `json-parse-string' does with
objects as plists, and ERROR is nil.  When the call failed, RESULT is nil
and ERROR is the server's error, a plist with `:code', such as
\"method_not_found\", `:message' and `:status'; a connection that ends
first gives the code \"portal_disconnected\".  CALLBACK runs as the
functions of `portal-rex-event-functions' do, so it must never prompt."
  (portal-rex--request (portal-rex--connection connection) method payload
                       (lambda (response)
                         (funcall callback (plist-get response :payload)
                                  (plist-get response :error))))
  nil)

(defun portal-rex-call (connection method &optional payload timeout)
  "Ask CONNECTION's Rex server to run METHOD with PAYLOAD, and return its result.
The arguments and the result are as for `portal-rex-call-async', which
does not wait.  This waits for the answer, for at most TIMEOUT seconds,
by default `portal-rex-timeout', handling the events and responses that
arrive before it, in order; called from `portal-rex-event-functions',
it leaves those events until the function that called it returns.

A call the server refuses signals `portal-rex-error', with a sentence and
the server's error, a plist with `:code', `:message' and `:status'.  So
does a call with no answer in time, with the code \"portal_timeout\", and
one whose connection ended, with \"portal_disconnected\"."
  (let* ((connection (portal-rex--connection connection))
         (timeout (or timeout portal-rex-timeout))
         response number)
    ;; However the wait ends, a quit included, an answer that comes later
    ;; finds no one waiting.  The request is made inside that promise, with
    ;; quitting inhibited until its number is known.
    (unwind-protect
        (progn
          (let ((inhibit-quit t))
            (setq number (portal-rex--request connection method payload
                                              (lambda (message) (setq response message)))))
          (unless (portal-rex--await connection (lambda () response) timeout)
            (setq response (portal-rex--failure
                            "portal_timeout" (format "no answer within %s seconds" timeout)))))
      (when number
        (setf (portal-rex-connection-calls connection)
              (assq-delete-all number (portal-rex-connection-calls connection)))))
    (when-let* ((failure (plist-get response :error)))
      (signal 'portal-rex-error
              (list (format "%s: %s" method (plist-get failure :message)) failure)))
    (plist-get response :payload)))

;;; Sessions and blocks

;; While Emacs is connected to a server, each block on it has exactly one
;; buffer, and `switch-to-buffer' and Ibuffer are the list of them.  A
;; buffer knows its block by three variables; its session is one of them,
;; an attribute as a directory is, and its name carries both labels.
;;
;; The server's events say that a block has come or gone, never what one
;; is called: `block_created' carries only an ID, a label changed in a
;; window arrives as `session_view_changed', which follows almost any
;; change, and a detached block's new label sends nothing.  So each of
;; those events asks the session for all its blocks, `session.list_blocks',
;; and the buffers are made to match the answer.

(defvar-local portal-rex-block-connection nil
  "The connection to the Rex server of this buffer's block, or nil.
It is non-nil exactly in the buffer of a block.")

(defvar-local portal-rex-block-id nil
  "The ID of this buffer's block on its Rex server, or nil.
A block's ID never changes and is never reused.")

(defvar-local portal-rex-session-id nil
  "The ID of the session of this buffer's block, or nil.
`portal-rex-session-label' returns what the session is called now.")

(defvar-local portal-rex-block-directory nil
  "The directory of this buffer's block on its Rex server's machine, or nil.
It is the last directory the block's program reported, or, until one
does, that of its foreground process; nil until the server has said
either, shown or not.  On this machine's server it is also the buffer's
`default-directory', as a terminal's directory is.  A block on another
machine would keep its path here alone, leaving `default-directory' as
it is.")

(defvar-local portal-rex--block-label nil
  "The label of this buffer's block, as its server last gave it.")

(defvar-local portal-rex--show-failure nil
  "Why this block's screen could not be shown the last time, or nil.")

(defvar-local portal-rex--sized-by nil
  "Who sizes this block while another Rex client owns it, or nil.
It is (NAME COLUMNS ROWS): what that client calls itself, or nil while
the server has not said, and the grid it gives the block.  Nil while
Emacs sizes the block, or nobody does.")

(defvar-local portal-rex--in-use nil
  "Whether this block's view was in the pane in use at the last look.")

(defvar-local portal-rex--awaited nil
  "In a placeholder, the record of the block it stands for; nil elsewhere.
A placeholder stands for a block until Emacs connects to its server.")

;; A buffer is its block's whatever mode it is put in.
(dolist (variable '(portal-rex-block-connection portal-rex-block-id portal-rex-session-id
                    portal-rex-block-directory portal-rex--block-label portal-rex--show-failure))
  (put variable 'permanent-local t))

(defvar portal-rex--killing nil
  "Non-nil while Portal kills a block's buffer because its block or server went.")

(defvar portal-rex--made 0
  "How many blocks' buffers have been made: the order of the latest.")

(defun portal-rex-buffers (&optional connection session-id)
  "Return the buffers of the blocks on CONNECTION's Rex server.
Without CONNECTION, those of every connected server.  With SESSION-ID,
only the blocks of that session."
  (cl-loop for connection in (if connection (list connection) portal-rex--connections)
           nconc (cl-loop for buffer being the hash-values
                          of (portal-rex-connection-blocks connection)
                          when (and (buffer-live-p buffer)
                                    (or (null session-id)
                                        (equal (buffer-local-value 'portal-rex-session-id buffer)
                                               session-id)))
                          collect buffer)))

(defun portal-rex-block-buffer (connection block-id)
  "Return the buffer of the block BLOCK-ID on CONNECTION's server, or nil."
  (let ((buffer (gethash block-id (portal-rex-connection-blocks connection))))
    (and (buffer-live-p buffer) buffer)))

(defun portal-rex--session (connection session-id)
  "Return the session SESSION-ID as CONNECTION's sessions have it, or nil."
  (seq-find (lambda (session) (equal (plist-get session :session_id) session-id))
            (portal-rex-connection-sessions connection)))

(defun portal-rex--session-label (connection session-id)
  "Return what CONNECTION's server calls the session SESSION-ID, or nil."
  (plist-get (portal-rex--session connection session-id) :label))

(defun portal-rex-session-label (&optional buffer)
  "Return the label of the Rex session that BUFFER's block is in, or nil.
BUFFER defaults to the current buffer; one that is not a block's has none."
  (let ((buffer (or buffer (current-buffer))))
    (when-let* (((buffer-live-p buffer))
                (connection (buffer-local-value 'portal-rex-block-connection buffer)))
      (portal-rex--session-label connection
                                 (buffer-local-value 'portal-rex-session-id buffer)))))

(defun portal-rex--label-session (connection session-id label)
  "Call the session SESSION-ID LABEL in CONNECTION's sessions.
A session that is not among them joins them, last."
  (let ((sessions (append (portal-rex-connection-sessions connection) nil))
        (old (portal-rex--session connection session-id))
        (new (list :session_id session-id :label label)))
    (setf (portal-rex-connection-sessions connection)
          (vconcat (if old (cl-substitute new old sessions) (append sessions (list new)))))
    (portal-rex--sessions-changed connection)))

(defun portal-rex--drop-session (connection session-id)
  "Take the session SESSION-ID out of CONNECTION's sessions."
  (setf (portal-rex-connection-sessions connection)
        (vconcat (remq (portal-rex--session connection session-id)
                       (append (portal-rex-connection-sessions connection) nil))))
  (portal-rex--sessions-changed connection))

(defun portal-rex--move-session (connection session-id before)
  "Move the session SESSION-ID to before BEFORE in CONNECTION's sessions.
BEFORE is another session's ID; without it, the session goes last."
  (when-let* ((session (portal-rex--session connection session-id)))
    (let* ((others (remq session (append (portal-rex-connection-sessions connection) nil)))
           (place (or (cl-position (portal-rex--session connection before) others)
                      (length others))))
      (setf (portal-rex-connection-sessions connection)
            (vconcat (seq-take others place) (list session) (seq-drop others place)))
      (portal-rex--sessions-changed connection))))

(defun portal-rex--buffer-name (connection session-id label)
  "Return the name of the buffer of a block called LABEL.
The block is in the session SESSION-ID on CONNECTION's server.  Every
connection is to a server on this machine, so the name carries no host."
  (format "*rex: %s/%s*" (or (portal-rex--session-label connection session-id) session-id)
          label))

(defun portal-rex--describe-block ()
  "Make the current buffer's text say which block it is the buffer of.
While the buffer has its terminal view, its text is the view's placard
instead, which this leaves alone."
  (unless portal-view--target
    (with-silent-modifications
      (erase-buffer)
      (insert (format "Rex block %s, in session %s.\n%s on the server at %s\n\n%s\n"
                      portal-rex--block-label
                      (or (portal-rex-session-label) portal-rex-session-id)
                      portal-rex-block-id
                      (portal-rex--named portal-rex-block-connection)
                      (cond
                       (portal-rex--disconnected
                        "The server is lost: Emacs is connecting again by itself.")
                       (portal-rex--show-failure
                        (format "Its screen could not be shown: %s\nShowing the buffer again tries again."
                                portal-rex--show-failure))
                       (t "Its screen is shown here once a window shows this buffer.")))))))

(defun portal-rex--make-buffer (connection session-id block-id label)
  "Make and return the buffer of the block BLOCK-ID, called LABEL.
The block is in the session SESSION-ID on CONNECTION's server.  The
buffer is in `portal-terminal-mode', as the terminal view that will show
the block needs, and has no view."
  (let* ((placeholder (portal-rex--placeholder connection block-id))
         (buffer (or placeholder
                     (generate-new-buffer (portal-rex--buffer-name connection session-id label))))
         ready)
    (unwind-protect
        (with-current-buffer buffer
          ;; A placeholder becomes the block's buffer, so the windows, tabs
          ;; and window configurations that hold it hold the block.
          (when placeholder (setq portal-rex--awaited nil))
          (portal-terminal-mode)
          ;; Who sizes the block, after the terminal's own state.
          (setq mode-line-process (list "" mode-line-process
                                        '(portal-rex--sized-by (:eval (portal-rex--size-mark)))))
          (setq portal-rex-block-connection connection
                portal-rex-block-id block-id
                portal-rex-session-id session-id
                portal-rex--block-label label
                ;; A terminal from the start, before its view opens.
                portal-terminal--elsewhere (cl-incf portal-rex--made)
                ;; Not the directory of whichever buffer was current when
                ;; the server spoke.
                default-directory (expand-file-name "~/"))
          ;; Killing the buffer ends the block, asking first while it may
          ;; be busy.  The question comes after every other, so the block
          ;; ends only when the kill goes ahead.
          (add-hook 'kill-buffer-query-functions #'portal-rex--kill-query 100 t)
          (add-hook 'kill-buffer-hook #'portal-rex--buffer-killed nil t)
          ;; Its name is its block's, which renaming the terminal changes,
          ;; and closing the terminal ends the block.
          (setq portal-terminal--renamer #'portal-rex--renamer
                portal-terminal--closer #'portal-rex--close)
          (portal-rex--restorable)
          (when placeholder (portal-rex--keep-name))
          ;; What its program is doing, then whether the server is lost.
          (setq mode-line-process
                (append mode-line-process
                        '((portal-terminal--status (:eval (portal-rex--state-mark)))
                          (portal-rex--disconnected ":disconnected"))))
          ;; A block that waited waits no more once its buffer is gone.
          (add-hook 'kill-buffer-hook #'portal-rex--stop-waiting nil t)
          (portal-rex--describe-block)
          (puthash block-id buffer (portal-rex-connection-blocks connection))
          (setq ready t))
    ;; What its program said before it had a buffer.
    (portal-rex--update-status connection block-id)
      (unless ready
        (let ((portal-rex--killing t)) (kill-buffer buffer))))
    ;; A window that showed the placeholder shows the block's screen now.
    (when (and placeholder (display-graphic-p) (get-buffer-window buffer t))
      (run-at-time 0 nil #'portal-rex--show-shown))
    (portal-rex--sessions-changed connection)
    buffer))

(defun portal-rex--rename-buffer (buffer &optional label)
  "Name BUFFER after its session's label and its block's, which is now LABEL."
  (with-current-buffer buffer
    (when label (setq portal-rex--block-label label))
    (rename-buffer (portal-rex--buffer-name portal-rex-block-connection portal-rex-session-id
                                            portal-rex--block-label)
                   t)
    (portal-rex--describe-block)
    (portal-rex--sessions-changed portal-rex-block-connection)))

(defun portal-rex--untangle-names (connection session-id)
  "Give SESSION-ID's buffers on CONNECTION their plain names where they are free.
A buffer that Emacs named *rex: S/B*<2>, as another had the name then,
takes *rex: S/B* once no buffer has it, as when the other's block is
relabelled or closes.  A name given by hand stays."
  (dolist (buffer (portal-rex-buffers connection session-id))
    (with-current-buffer buffer
      (let ((plain (portal-rex--buffer-name connection session-id portal-rex--block-label)))
        (when (and (string-match-p (concat "\\`" (regexp-quote plain) "<[0-9]+>\\'") (buffer-name))
                   (not (get-buffer plain)))
          (rename-buffer plain))))))

(defun portal-rex--kill-buffer (connection block-id)
  "Forget CONNECTION's block BLOCK-ID, and kill its buffer if it has one.
The block has gone, or the connection has: nothing asks, whatever is on
`kill-buffer-query-functions', and nothing is said to the server."
  (let ((buffer (gethash block-id (portal-rex-connection-blocks connection))))
    (remhash block-id (portal-rex-connection-blocks connection))
    (remhash block-id (portal-rex-connection-statuses connection))
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (let ((portal-rex--killing t)
              (kill-buffer-query-functions nil))
          (kill-buffer buffer)))
      (portal-rex--sessions-changed connection))))

(defun portal-rex--forget-blocks (connection)
  "Kill every buffer of CONNECTION's blocks, which has ended."
  (setf (portal-rex-connection-lists connection) nil)
  (dolist (block-id (hash-table-keys (portal-rex-connection-blocks connection)))
    (portal-rex--kill-buffer connection block-id)))

(defun portal-rex--list-blocks (connection session-id)
  "Ask CONNECTION's server for the blocks of SESSION-ID, for `portal-rex--listed'.
One request for a session is out at a time.  Asked for again meanwhile,
the session is asked once more when that answer comes, as the answer may
be older than the change that asked."
  (when (portal-rex-live-p connection)
    (if-let* ((asked (assoc session-id (portal-rex-connection-lists connection))))
        (setcar (cdr asked) t)
      (portal-rex--request connection "session.list_blocks" (list :session_id session-id)
                           (lambda (response)
                             (portal-rex--listed connection session-id response)))
      (push (list session-id nil) (portal-rex-connection-lists connection)))))

(defun portal-rex--listed (connection session-id response)
  "Make CONNECTION's buffers of SESSION-ID match RESPONSE, its list of blocks.
A block without a buffer gets one, a buffer whose block is not listed is
killed, and one whose block has a new label is renamed.  A block that
closed while the server was asked gets none, though an answer from before
it closed lists it: an ID is never reused.  Neither does one whose buffer
was killed by hand."
  (let* ((asked (assoc session-id (portal-rex-connection-lists connection)))
         (failure (plist-get response :error))
         (payload (plist-get (plist-get response :payload) :blocks))
         ;; A server may say null for none.
         (blocks (and (vectorp payload) payload)))
    (setf (portal-rex-connection-lists connection)
          (delq asked (portal-rex-connection-lists connection)))
    ;; Without ASKED, the session was destroyed or the connection has ended.
    (when (and asked (portal-rex--ready-p connection))
      (cond
       ;; A session destroyed meanwhile says so in an event.
       ((equal (plist-get failure :code) "session_not_found"))
       (failure (message "Cannot list the blocks of Rex session %s: %s"
                         (or (portal-rex--session-label connection session-id) session-id)
                         (plist-get failure :message)))
       (t
        (let ((listed (seq-keep (lambda (block) (plist-get block :block_id)) blocks)))
          (dolist (buffer (portal-rex-buffers connection session-id))
            (let ((block-id (buffer-local-value 'portal-rex-block-id buffer)))
              (unless (member block-id listed)
                (portal-rex--kill-buffer connection block-id)))))
        (seq-doseq (block blocks)
          (let* ((block-id (plist-get block :block_id))
                 (label (plist-get block :label))
                 (buffer (and (stringp block-id)
                              (gethash block-id (portal-rex-connection-blocks connection)))))
            (cond
             ((not (and (stringp block-id) (stringp label))))
             ((member block-id (cddr asked)))
             ((null buffer) (portal-rex--make-buffer connection session-id block-id label))
             ((not (buffer-live-p buffer)))
             ((not (equal label (buffer-local-value 'portal-rex--block-label buffer)))
              (portal-rex--rename-buffer buffer label)))))
        (portal-rex--untangle-names connection session-id)
        (portal-rex--ask-statuses connection session-id)
        (portal-rex--ask-details connection session-id)
        ;; A placeholder whose block was not listed waits for nothing.
        (portal-rex--give-up connection (lambda (record)
                                          (equal (alist-get 'session record) session-id)))))
      (when (cadr asked)
        (portal-rex--list-blocks connection session-id))
      (portal-rex--check-opened connection)
      (portal-rex--settled connection))))

(defun portal-rex--settled (connection)
  "Finish CONNECTION's return once every session's blocks are listed."
  (when (and (portal-rex-connection-gone connection)
             (portal-rex-live-p connection)
             (null (portal-rex-connection-lists connection)))
    (portal-rex--reconciled connection)))

(defun portal-rex--follow (connection event)
  "Bring CONNECTION's sessions and its blocks' buffers up to date with EVENT.
An event of a session that the connection does not know is left alone:
`session_created' lists a new session's blocks."
  (let* ((payload (plist-get event :payload))
         (fields (plist-get payload :payload)))
    (pcase (plist-get payload :type)
      ("session_created"
       (when-let* ((session (plist-get fields :session))
                   (session-id (plist-get session :session_id)))
         (portal-rex--label-session connection session-id (or (plist-get session :label) ""))
         (portal-rex--list-blocks connection session-id)))
      ("session_destroyed"
       (let ((session-id (plist-get fields :session_id)))
         (dolist (buffer (portal-rex-buffers connection session-id))
           (portal-rex--kill-buffer connection
                                    (buffer-local-value 'portal-rex-block-id buffer)))
         (setf (portal-rex-connection-lists connection)
               (cl-delete session-id (portal-rex-connection-lists connection)
                          :key #'car :test #'equal))
         (portal-rex--drop-session connection session-id)
         ;; Its list may have been the last a return waited for.
         (portal-rex--settled connection)))
      ("session_moved"
       (portal-rex--move-session connection (plist-get fields :session_id)
                                 (plist-get fields :before_session_id)))
      ("session_event"
       (let* ((session-id (plist-get fields :session_id))
              (inner (plist-get fields :event))
              (changed (plist-get inner :payload)))
         (when (portal-rex--session connection session-id)
           (pcase (plist-get inner :type)
             ("session_label_changed"
              (when-let* ((label (plist-get changed :label)))
                (portal-rex--label-session connection session-id label)
                (mapc #'portal-rex--rename-buffer
                      (portal-rex-buffers connection session-id))))
             ((or "block_created" "session_view_changed")
              (portal-rex--list-blocks connection session-id))
             ("block_event"
              (portal-rex--status-event connection changed (plist-get event :seq))
              (portal-rex--details-event connection changed (plist-get event :seq)))
             ("block_closed"
              (when-let* ((block-id (plist-get changed :block_id)))
                ;; Transferring a window emits a close in its old session.
                ;; Don't kill the buffer that now belongs to the new one.
                (let ((buffer (portal-rex-block-buffer connection block-id)))
                  (when (or (null buffer)
                            (equal session-id (buffer-local-value 'portal-rex-session-id buffer)))
                    (portal-rex--kill-buffer connection block-id)))
                (when-let* ((asked (assoc session-id
                                          (portal-rex-connection-lists connection))))
                  (push block-id (cddr asked))))))))))))

(defun portal-rex--session-labels ()
  "Return the labels of every connected server's sessions, each once."
  (delete-dups
   (cl-loop for connection in (portal-rex-connections)
            append (mapcar (lambda (session) (plist-get session :label))
                           (portal-rex-connection-sessions connection)))))

(with-eval-after-load 'ibuf-ext
  (define-ibuffer-filter portal-rex-session
      "Limit current view to buffers of Rex blocks in the session labelled QUALIFIER."
    (:description "Rex session"
     :reader (let ((default (portal-rex-session-label (ibuffer-current-buffer))))
               (completing-read (format-prompt "Filter by Rex session" default)
                                (portal-rex--session-labels) nil nil nil nil default)))
    (equal (portal-rex-session-label buf) qualifier)))

;;; Showing a block

;; A buffer is made without its screen.  The first time a window shows it,
;; it gets a terminal view, a fed one: the native module attaches to the
;; block's session, claims the block, sizes it to the pane, paints the
;; screen the server describes and feeds it the block's output from then
;; on, and types into the block what the terminal encodes (docs/rex.md).
;; The bytes never cross Emacs.  The view, and the block's stream with it,
;; stay until the buffer goes, shown or not, so a buffer shown again is
;; current at once.

(defvar portal-rex--failed-shows nil
  "The buffers that failed to show their blocks while windows still show them.
They try again once no window shows them, and one does again.")

(defun portal-rex--show-shown (&optional _frame)
  "Give each block's buffer that a window shows its terminal view.
On `window-buffer-change-functions' while Emacs is connected to a server.
A buffer whose view could not open waits until a window shows it again."
  (dolist (window (window-list-1 nil 'nomini t))
    (let ((buffer (window-buffer window)))
      (when (and (buffer-local-value 'portal-rex-block-connection buffer)
                 (portal-rex-live-p (buffer-local-value 'portal-rex-block-connection buffer))
                 (not (buffer-local-value 'portal-rex--disconnected buffer))
                 (not (buffer-local-value 'portal-view--target buffer))
                 (not (memq buffer portal-rex--failed-shows))
                 (eq (portal-rex-block-buffer
                      (buffer-local-value 'portal-rex-block-connection buffer)
                      (buffer-local-value 'portal-rex-block-id buffer))
                     buffer))
        (portal-rex--show buffer window))))
  (setq portal-rex--failed-shows
        (cl-remove-if-not (lambda (buffer) (get-buffer-window buffer t)) portal-rex--failed-shows)))

(defun portal-rex--show (buffer window)
  "Open BUFFER's terminal view and show its block in it, in WINDOW's frame.
A failure is written in the buffer, not signalled: this runs from a
window change hook."
  (with-current-buffer buffer
    (let ((connection portal-rex-block-connection)
          target)
      (condition-case failure
          (progn
            (portal-terminal--connect)
            ;; It opens at the size of this frame's text, as any terminal does.
            (setq portal-terminal--points
                  (portal-terminal--text-size buffer (window-frame window)))
            (portal-view-placard "terminal" "This block's terminal has closed; the block runs on.")
            (setq target (portal-view-open 'terminal
                                           (append (list :fed t)
                                                   (portal-terminal--theme-options)
                                                   (list :opacity portal-terminal-opacity
                                                         :points portal-terminal--points))))
            (portal--rex-show (portal-rex-connection-id connection) target
                              portal-rex-session-id portal-rex-block-id)
            (setq portal-rex--show-failure nil)
            ;; Shown in the pane in use, Emacs takes the block at once.
            (portal-rex--claim-used)
            (add-hook 'window-state-change-functions #'portal-terminal--resize-shown 90))
        (error
         (when portal-view--target (portal-view-close))
         (push buffer portal-rex--failed-shows)
         (setq portal-rex--show-failure (error-message-string failure))
         (portal-rex--describe-block)
         (message "Cannot show Rex block %s: %s" portal-rex--block-label
                  portal-rex--show-failure))))))

(defun portal-rex--block-shown (target &rest _)
  "Note how showing TARGET's block went, from the native module's record.
A block whose screen could not be shown loses its view, and its buffer
says why; one whose stream ended keeps its last screen."
  (when-let* ((state (plist-get (portal--inspect target) :rex)))
    (pcase (plist-get state :state)
      ("failed"
       (setq portal-rex--show-failure (plist-get state :reason))
       (push (current-buffer) portal-rex--failed-shows)
       (portal-view-close)
       (portal-rex--describe-block)
       (message "Cannot show Rex block %s: %s" portal-rex--block-label portal-rex--show-failure))
      ("ended"
       ;; A block that closed takes its buffer with it, as its event says;
       ;; the end of its connection is said once, for the connection.
       (unless (equal (plist-get state :reason) "The connection to the server ended")
         (message "Rex block %s: %s" portal-rex--block-label (plist-get state :reason))))
      ("disconnected"
       (when (eq (plist-get state :typed) t)
         (message "Rex block %s is not connected: what you type goes nowhere until its server is back"
                  portal-rex--block-label))))))

(setf (alist-get "rex-block" portal-view-record-handlers nil nil #'equal)
      #'portal-rex--block-shown)

;; What the block's terminal reports, its title, directory, program and
;; exit, reaches its buffer as a terminal's does: the native module follows
;; the block's events and describes them as the terminal's, so
;; `portal-terminal-metadata' has them, and a directory from this machine
;; becomes `default-directory'.

(defun portal-rex--terminal-changed (state)
  "Note the block's directory and who sizes it, from STATE.
STATE is what its terminal described.  On
`portal-terminal--changed-functions', where a state without `:rex' is a
fact Emacs learned of the block itself, not its terminal's."
  (when (and portal-rex-block-connection (plist-member state :rex))
    (let* ((rex (plist-get state :rex))
           (directory (plist-get rex :directory))
           (name (plist-get rex :owner_name))
           (sized-by (and (equal (plist-get rex :owner) "other")
                          (list (and (stringp name) (not (string-empty-p name)) name)
                                (plist-get rex :columns) (plist-get rex :rows)))))
      (when (and (stringp directory) (not (string-empty-p directory)))
        (setq portal-rex-block-directory directory))
      (unless (equal sized-by portal-rex--sized-by)
        (setq portal-rex--sized-by sized-by)
        (force-mode-line-update)))))
(add-hook 'portal-terminal--changed-functions #'portal-rex--terminal-changed)

(defun portal-rex--view-closed ()
  "Forget what a block reported once its buffer's view has closed.
Nothing follows the block's exit and owner until the view opens again,
so they would only go stale.  Its directory, program and title stay,
which Emacs follows for every block.  On `portal-view-close-hook'."
  (when portal-rex-block-connection
    (setq portal-terminal--described-title nil
          portal-terminal--described-program nil
          portal-terminal--progress nil
          portal-terminal--exited nil
          portal-rex--sized-by nil
          portal-rex--in-use nil)))
(add-hook 'portal-view-close-hook #'portal-rex--view-closed)

;; A block's program, directory and title are known whether a window has
;; shown it or not: each listed block is asked for its processes, the
;; directory its program reported and its title once, as it is for its
;; status, and its `process_changed', `pwd_changed' and `title_changed'
;; events are followed from then on.
;; Only the foreground's label and working directory are taken.  The
;; directory is the shown block's: the last one reported from this
;; machine, and until one is, the foreground's.  A shown block's terminal
;; follows the same events, and whichever told last is kept.

(defvar-local portal-rex--program-seq nil
  "The seq of what this block's processes were last taken from, or nil.
A message older than it says nothing new.")

(defvar-local portal-rex--pwd-seq nil
  "The seq of what this block's reported directory was last taken from, or nil.")

(defvar-local portal-rex--title-seq nil
  "The seq of what this block's title was last taken from, or nil.")

(defvar-local portal-rex--reported-directory nil
  "The last directory this block's program reported from this machine, or nil.")

(defvar-local portal-rex--foreground-directory nil
  "The working directory of this block's foreground process, or nil.")

(defun portal-rex--ask-details (connection session-id)
  "Ask CONNECTION's server what SESSION-ID's blocks run, where, and their titles.
Each block with a buffer is asked for its processes, its reported
directory and its title, once each since attaching.  Nothing waits for
the answers."
  (portal-rex--ask-each connection session-id "process" #'portal-rex--take-process)
  (portal-rex--ask-each connection session-id "pwd" #'portal-rex--take-pwd)
  (portal-rex--ask-each connection session-id "title" #'portal-rex--take-title))

(defun portal-rex--ask-each (connection session-id method take)
  "Ask CONNECTION's server METHOD of each of SESSION-ID's blocks not asked it yet.
METHOD is a terminal's, such as \"process\".  TAKE is called with
CONNECTION, the block's ID, the answer's payload and its seq.  A server
without the method is not asked it again until Emacs attaches again,
and says nothing; any other failure leaves what it would have told
unknown."
  (let ((asked (or (assoc method (portal-rex-connection-asked connection))
                   (car (push (list method) (portal-rex-connection-asked connection))))))
    (unless (or (eq (cdr asked) t) (not (portal-rex-live-p connection)))
      (dolist (buffer (portal-rex-buffers connection session-id))
        (let ((block-id (buffer-local-value 'portal-rex-block-id buffer)))
          (unless (member block-id (cdr asked))
            (push block-id (cdr asked))
            (portal-rex--request
             connection (concat "com.superlogical.terminal." method)
             (list :session_id session-id :block_id block-id :args nil)
             (lambda (response)
               (let ((failure (plist-get response :error)))
                 (cond
                  ((equal (plist-get failure :code) "method_not_found")
                   (setcdr asked t))
                  (failure)
                  (t (funcall take connection block-id (plist-get response :payload)
                              (plist-get response :seq)))))))))))))

(defun portal-rex--details-event (connection fields seq)
  "Take what a block's event, with FIELDS, says it runs, where it is or its title.
The event came on CONNECTION with SEQ.  Any other event is ignored."
  (let ((block-id (plist-get fields :block_id))
        (payload (plist-get fields :payload)))
    (when (and (equal (plist-get fields :creator_name) "com.superlogical.terminal")
               (stringp block-id) (consp payload))
      (pcase (plist-get fields :name)
        ("process_changed" (portal-rex--take-process connection block-id payload seq))
        ("pwd_changed" (portal-rex--take-pwd connection block-id payload seq))
        ("title_changed" (portal-rex--take-title connection block-id payload seq))))))

(defun portal-rex--older-p (seq last)
  "Return non-nil if a message with SEQ is older than one with LAST."
  (and (integerp seq) (integerp last) (< seq last)))

(defun portal-rex--take-process (connection block-id process seq)
  "Give CONNECTION's block BLOCK-ID the program in the foreground of PROCESS.
PROCESS is a `process' reply or a `process_changed' event's payload,
which came with SEQ.  One older than what the processes were last taken
from is ignored.  The foreground's working directory is taken too; its
program is not once the block's program has exited."
  (when-let* ((buffer (portal-rex-block-buffer connection block-id)))
    (with-current-buffer buffer
      (unless (portal-rex--older-p seq portal-rex--program-seq)
        (when (integerp seq)
          (setq portal-rex--program-seq seq))
        (unless portal-terminal--exited
          (let ((program (portal-rex--program process)))
            (unless (equal program portal-terminal--program)
              (setq portal-terminal--program program)
              (force-mode-line-update)
              (run-hook-with-args 'portal-terminal--changed-functions
                                  (list :program program)))))
        (let ((cwd (plist-get (portal-rex--foreground process) :cwd)))
          (when (and (stringp cwd) (string-prefix-p "/" cwd))
            (setq portal-rex--foreground-directory cwd)
            (portal-rex--place)))))))

(defun portal-rex--take-pwd (connection block-id pwd seq)
  "Give CONNECTION's block BLOCK-ID the directory that PWD says was reported.
PWD is a `pwd' reply or a `pwd_changed' event's payload, which came with
SEQ.  One older than what the directory was last taken from is ignored,
and so is a directory reported from another machine."
  (when-let* ((buffer (portal-rex-block-buffer connection block-id)))
    (with-current-buffer buffer
      (let ((reported (plist-get pwd :pwd)))
        (unless (or (not (stringp reported))
                    (portal-rex--older-p seq portal-rex--pwd-seq))
          (when (integerp seq)
            (setq portal-rex--pwd-seq seq))
          (when-let* ((path (portal-rex--local-path reported)))
            (setq portal-rex--reported-directory path)
            (portal-rex--place)))))))

(defun portal-rex--take-title (connection block-id title seq)
  "Give CONNECTION's block BLOCK-ID the title TITLE says its program set.
TITLE is a `title' reply or a `title_changed' event's payload, which came
with SEQ.  One older than what the title was last taken from is ignored;
an empty title is none."
  (when-let* ((buffer (portal-rex-block-buffer connection block-id)))
    (with-current-buffer buffer
      (let ((text (plist-get title :title)))
        (unless (or (not (stringp text))
                    (portal-rex--older-p seq portal-rex--title-seq))
          (when (integerp seq)
            (setq portal-rex--title-seq seq))
          (setq text (and (not (string-empty-p text)) text))
          (unless (equal text portal-terminal--title)
            (setq portal-terminal--title text)
            (run-hook-with-args 'portal-terminal--changed-functions
                                (list :title text))))))))

(defun portal-rex--place ()
  "Give this block's buffer the directory its block is in, as far as known.
That is the last one its program reported, and until one is, its
foreground's.  It becomes the terminal's directory and the buffer's
`default-directory' only if it is an existing directory on this machine;
the block's project stays as it is."
  (when-let* ((path (or portal-rex--reported-directory portal-rex--foreground-directory)))
    (setq portal-rex-block-directory path)
    (when-let* ((directory (portal-terminal--local-directory path))
                ((not (equal directory portal-terminal--directory))))
      (setq portal-terminal--directory directory
            default-directory directory
            list-buffers-directory directory)
      (run-hook-with-args 'portal-terminal--changed-functions (list :directory directory)))))

(defun portal-rex--local-path (pwd)
  "Return PWD, a directory a block's program reported, as a path on this machine.
That is an absolute path as it is, or a file URL whose host is empty,
localhost or this machine's name, percent-decoded.  Nil for any other,
such as a URL from a shell reached by ssh."
  (let ((case-fold-search t))
    (cond
     ((string-prefix-p "/" pwd) pwd)
     ((string-match "\\`file://\\([^/]*\\)\\(/\\(?:.\\|\n\\)*\\)\\'" pwd)
      (let ((host (match-string 1 pwd))
            (path (match-string 2 pwd)))
        (when (portal-rex--this-host-p host)
          (let ((decoded (decode-coding-string
                          (replace-regexp-in-string
                           "%[[:xdigit:]][[:xdigit:]]"
                           (lambda (escape)
                             (unibyte-string (string-to-number (substring escape 1) 16)))
                           (encode-coding-string path 'utf-8 t) t t)
                          'utf-8)))
            (unless (string-search "\0" decoded)
              decoded))))))))

(defun portal-rex--this-host-p (host)
  "Return non-nil if HOST, from a file URL, names this machine.
It may be empty, localhost, or this machine's name, either with or
without \".local\"."
  (let ((bare (lambda (name) (string-remove-suffix ".local" (downcase name)))))
    (or (string-empty-p host)
        (string-equal-ignore-case host "localhost")
        (equal (funcall bare host) (funcall bare (system-name))))))

;;; Ending a block

;; Every block is a buffer, so killing a block's buffer ends the block
;; (`block.close'): at once while its shell is at its prompt, after a
;; question while it may be busy.  Nothing is tracked: the server is asked
;; at kill time, with two calls sent together and a short wait.  The kills
;; Portal makes because a block, a session or a server went bind
;; `portal-rex--killing' and ask nothing; quitting Emacs kills no buffer.

(defvar portal-rex--busy-timeout 0.25
  "How many seconds a kill waits for the server to say whether a block is busy.
A block that has not answered in time may be busy, so the kill asks.")

(defvar-local portal-rex--ending nil
  "Non-nil once the kill under way of this block's buffer is to end the block.")

(defun portal-rex--program (process)
  "Return the program in the foreground of PROCESS, a `process' reply, or nil.
That is Rex's own label for it: its script, else its argv0 without a
login shell's \"-\", else its name, as a file name without directory.
Root's login names no program: it stands in the foreground for a block
that is starting, or for a program the shell `exec'ed."
  (when-let* ((foreground (portal-rex--foreground process))
              (label (seq-find (lambda (value) (and (stringp value) (not (string-empty-p value))))
                               (list (plist-get foreground :script)
                                     (string-remove-prefix "-" (or (plist-get foreground :argv0) ""))
                                     (plist-get foreground :name)))))
    (file-name-nondirectory label)))

(defun portal-rex--foreground (process)
  "Return the process in the foreground of PROCESS, a `process' reply, or nil.
Nil too for root's login, which stands in the foreground for a block
that is starting, or for a program the shell `exec'ed."
  (let ((foreground (plist-get process :foreground)))
    (and (consp foreground)
         (not (and (equal (plist-get foreground :name) "login")
                   (eql (plist-get foreground :user_id) 0)))
         foreground)))

(defun portal-rex--idle-p (mode process)
  "Return non-nil if MODE and PROCESS say a block's shell waits at its prompt.
MODE is the block's terminal's `input_mode' reply, PROCESS its `process'
reply.  The foreground is the block's own shell: under login, as every
shell block is on macOS, login's direct child; otherwise the child itself,
a login shell.  And a line editor reads: raw input with signals.  A
shell with jobs in the background or stopped reads as idle; nothing in
either reply shows them."
  (let ((child (plist-get process :child))
        (foreground (plist-get process :foreground))
        (ancestors (plist-get process :ancestors)))
    (and (consp child) (consp foreground)
         (integerp (plist-get child :pid)) (integerp (plist-get foreground :pid))
         (eq (plist-get mode :echo) :false)
         (eq (plist-get mode :canonical) :false)
         (eq (plist-get mode :signals) t)
         (if (and (equal (plist-get child :name) "login")
                  (eql (plist-get child :user_id) 0))
             (and (/= (plist-get foreground :pid) (plist-get child :pid))
                  (vectorp ancestors) (= (length ancestors) 1)
                  (eql (plist-get (aref ancestors 0) :pid) (plist-get child :pid)))
           (and (= (plist-get foreground :pid) (plist-get child :pid))
                (string-prefix-p "-" (or (plist-get foreground :argv0) "")))))))

(defun portal-rex--block-state (connection session-id block-id)
  "Ask CONNECTION's server whether the block BLOCK-ID of SESSION-ID is busy.
Return a plist: `:state' is `idle', the shell at its prompt; `ended', its
program has exited; or `busy', anything else, an answer that did not come
within `portal-rex--busy-timeout' seconds or an error included.
`:program' names the program in the foreground, when known, and
`:reason' says why a block that may be idle counts as busy.  The two
calls go out together, `input_mode' first, so that a change between
them errs to busy."
  (let ((block (list :session_id session-id :block_id block-id :args nil))
        mode process failure numbers (answered 0))
    (unwind-protect
        (condition-case error
            (progn
              (let ((inhibit-quit t))
                (dolist (method '("input_mode" "process"))
                  (push (portal-rex--request
                         connection (concat "com.superlogical.terminal." method) block
                         (lambda (response)
                           (cl-incf answered)
                           (if-let* ((problem (plist-get response :error)))
                               (setq failure (or failure (plist-get problem :message)))
                             (if (equal method "process")
                                 (setq process (plist-get response :payload))
                               (setq mode (plist-get response :payload))))))
                        numbers)))
              (unless (portal-rex--await connection (lambda () (= answered 2))
                                         portal-rex--busy-timeout)
                (setq failure (or failure
                                  (format "no answer within %s seconds" portal-rex--busy-timeout)))))
          (portal-rex-error (setq failure (cadr error))))
      ;; An answer that comes later finds no one waiting.
      (dolist (number numbers)
        (setf (portal-rex-connection-calls connection)
              (assq-delete-all number (portal-rex-connection-calls connection)))))
    (let ((program (portal-rex--program process)))
      (cond
       (failure (list :state 'busy :program program :reason failure))
       ((not (memq (plist-get process :last_exit) '(nil :null)))
        (list :state 'ended :program program))
       ((portal-rex--idle-p mode process) (list :state 'idle :program program))
       (t (list :state 'busy :program program))))))

(defun portal-rex--kill-query ()
  "Decide whether killing this block's buffer goes ahead, and ends the block.
On `kill-buffer-query-functions' in a block's buffer, after every other
function there.  An idle block, or one whose program has ended, ends
without a question; one that may be busy asks first, naming its program.
`portal-terminal-confirm-kill' can make it always ask, or never.  A
buffer whose server is no longer connected only goes, as does one whose
server is lost while Emacs asks it, or asks the user."
  (setq portal-rex--ending nil)
  (let ((buffer (current-buffer))
        (connection portal-rex-block-connection))
    (cond
     ((or portal-rex--killing (not connection)
          (not (eq (portal-rex-block-buffer connection portal-rex-block-id) buffer))
          (not (portal-rex-live-p connection)))
      t)
     ((not portal-terminal-confirm-kill) (setq portal-rex--ending t))
     (t
      (let* ((name (format "%s/%s" (or (portal-rex-session-label) portal-rex-session-id)
                           portal-rex--block-label))
             (state (portal-rex--block-state connection portal-rex-session-id portal-rex-block-id))
             (program (plist-get state :program))
             (end (or (not (portal-rex-live-p connection))
                      (eq (plist-get state :state) 'ended)
                      (and (eq (plist-get state :state) 'idle)
                           (not (eq portal-terminal-confirm-kill 'always)))
                      ;; The server may have gone meanwhile, and the buffer
                      ;; with it.
                      (and (buffer-live-p buffer)
                           (y-or-n-p
                            (cond
                             ((eq (plist-get state :state) 'idle)
                              (format "End Rex block %s, %s at its prompt? " name
                                      (or program "its shell")))
                             (program (format "Rex block %s is running %s; end it? " name program))
                             ((plist-get state :reason)
                              (format "Rex block %s may be busy (%s); end it? " name
                                      (plist-get state :reason)))
                             (t (format "Rex block %s may be busy; end it? " name))))))))
        ;; A buffer that went while the server was asked, or the question
        ;; was, has gone with its server: there is nothing left to end.
        ;; One whose server was lost meanwhile can end nothing.
        (and end (buffer-live-p buffer) (portal-rex-live-p connection)
             (with-current-buffer buffer (setq portal-rex--ending t)))
        end)))))
(put 'portal-rex--kill-query 'permanent-local-hook t)

(defun portal-rex--buffer-killed ()
  "End this buffer's block, once its kill goes ahead, as the question decided.
On `kill-buffer-hook' in a block's buffer.  A kill that asked nothing,
as one that bound `kill-buffer-query-functions' to nil, leaves the block
running, and says so.  The dead buffer stays in its connection's blocks
until the block closes, so nothing makes the block another."
  (when (and portal-rex-block-connection (not portal-rex--killing)
             (eq (portal-rex-block-buffer portal-rex-block-connection portal-rex-block-id)
                 (current-buffer)))
    (if portal-rex--ending
        (portal-rex--end-block portal-rex-block-connection portal-rex-session-id
                               portal-rex-block-id portal-rex--block-label)
      (message "Killed only the buffer: block %s still runs on its Rex server, and gets a buffer again when Emacs next connects"
               portal-rex--block-label))))
(put 'portal-rex--buffer-killed 'permanent-local-hook t)

(defun portal-rex--end-block (connection session-id block-id label)
  "Ask CONNECTION's server to close the block BLOCK-ID of SESSION-ID, called LABEL.
It returns at once.  The `block_closed' that follows finds the buffer
gone already.  A block the server cannot close is reported, as still
running, and so is one whose connection ended before the server
answered; one that has closed already is not."
  (let ((report (lambda (why)
                  (message "Cannot end Rex block %s: %s; it still runs, and gets a buffer again when Emacs next connects"
                           label why))))
    (condition-case error
        (portal-rex--request
         connection "block.close" (list :session_id session-id :block_id block-id)
         (lambda (response)
           (when-let* ((failure (plist-get response :error)))
             (pcase (plist-get failure :code)
               ((or "not_found" "session_not_found"))
               ("portal_disconnected"
                (message "Rex block %s may still run: the connection ended before the server said it had closed it"
                         label))
               (_ (funcall report (plist-get failure :message)))))))
      (portal-rex-error (funcall report (cadr error))))))

(defun portal-rex--close ()
  "End this buffer's block by killing the buffer, for `portal-terminal-close'."
  (kill-buffer (current-buffer)))

;;; Who sizes a block

;; A block has one size, its owner's: the Rex client in use sizes it, as
;; tmux's attached client does, and the others draw it at that size.  The
;; native module claims a shown block with "request", so Emacs sizes it
;; only while no other client does, sends the size of its pane at every
;; change for when Emacs owns it, and takes it when a key is typed into
;; it.  Lisp takes it when Emacs starts to use it: when its view's pane
;; becomes the selected pane of the frame with the keyboard.  Leaving the
;; pane, hiding the view and Emacs losing the keyboard give nothing up:
;; the block stays Emacs's until another client is used.  Nor does a
;; buried block disown it: the server would pass it to the client that
;; claimed it last, used or not, and resize the block for nothing.

(defun portal-rex--in-use-p ()
  "Whether the current buffer's view is in the pane in use.
That is the selected pane, while its frame has the keyboard."
  (and portal-view--target
       (window-live-p portal-view--window)
       (eq portal-view--window (portal-view--selected-pane))
       (frame-focus-state (window-frame portal-view--window))))

(defun portal-rex--claim-used (&rest _)
  "Take each shown block whose view has come into the pane in use.
On the window selection and state hooks, `portal-view-moved-hook' and
`after-focus-change-function' while Emacs is connected to a server: a
block is taken when its view's pane becomes the one in use, the view
is taken there, or Emacs gets the keyboard back with it there, and
not again until it has left."
  (dolist (buffer (portal-view-buffers 'terminal))
    (with-current-buffer buffer
      (when portal-rex-block-connection
        ;; What its program finished is seen now.
        (when (portal-rex--in-use-p)
          (portal-rex--update-status portal-rex-block-connection portal-rex-block-id))
        ;; A view that has opened but shows no block yet takes nothing:
        ;; it is taken once it shows one, as `portal-rex--show' looks again.
        (setq portal-rex--in-use
              (and (portal-rex--in-use-p)
                   (or portal-rex--in-use
                       (condition-case nil
                           (portal--rex-take portal-view--target)
                         (error nil)))
                   t))))))

(defun portal-rex--size-mark ()
  "The mode line's mark for a block another Rex client sizes."
  (pcase-let ((`(,name ,columns ,rows) portal-rex--sized-by))
    (propertize (if name (format ":sized by %s" name) ":sized elsewhere")
                'help-echo
                (format "%s owns this block and sizes it%s.\nSelecting this pane takes it back."
                        (or name "Another Rex client")
                        (if (and (natnump columns) (natnump rows) (> columns 0) (> rows 0))
                            (format ", at %d×%d" columns rows)
                          "")))))

(defun portal-rex--hold-size ()
  "Hold back the block's size while the minibuffer shrinks its pane.
The block is the current buffer's.  On `portal-view-shrunk-hook' while
Emacs is connected to a server: the minibuffer covers the bottom of the
pane for a moment, and the block keeps its grid meanwhile, so its
program is not resized and redrawn twice.  Once the pane is no longer
shrunk, its grid goes to the block, unless it is the block's still."
  (when (and portal-rex-block-connection portal-view--target)
    (condition-case nil
        (portal--rex-hold-size portal-view--target (portal-view-shrunk-p))
      (error nil))))

(defun portal-rex--follow-use (install)
  "INSTALL the hooks that take blocks as Emacs uses them, or remove them."
  (dolist (hook '(window-selection-change-functions window-state-change-functions))
    (if install
        (add-hook hook #'portal-rex--claim-used 90)
      (remove-hook hook #'portal-rex--claim-used)))
  (if install
      (progn (add-hook 'portal-view-moved-hook #'portal-rex--claim-used)
             (add-hook 'portal-view-shrunk-hook #'portal-rex--hold-size)
             (add-function :after after-focus-change-function #'portal-rex--claim-used))
    (remove-hook 'portal-view-moved-hook #'portal-rex--claim-used)
    (remove-hook 'portal-view-shrunk-hook #'portal-rex--hold-size)
    (remove-function after-focus-change-function #'portal-rex--claim-used)))

;;; What a block's program is doing

;; A program in a block can say what it is doing (OSC 7501, Rex's Program
;; Status Protocol): working, with a line of text, blocked on a question
;; or a permission, done, or failed.  Claude Code does, unasked.  The
;; server keeps the latest report as the block's record, and the
;; program may keep child records beside its root one, as Claude Code
;; does for each subagent and background shell.  Each block is asked for
;; its records once it has a buffer, and again after a loss, as nothing
;; is replayed; its events keep them current from then on, for every
;; block, shown or not.  The server drops a record that has gone stale
;; itself: Portal applies no rule of its own.  `done' stays until the
;; program reports again, and so does the status: looking at a block
;; changes nothing it is.  Whether a report has been seen is Emacs's to
;; say, and it is only said: a finished block waits, seen or not, until
;; its program reports again or the block ends.

(defvar portal-rex-status-functions nil
  "Abnormal hook run whenever what a Rex block's program is doing changes.
Each function is called with the block's buffer, its old status and its
new one, each a plist as `portal-terminal-metadata' gives as `:status',
or nil.  It runs when a report becomes seen too, with `:seen' changed and
the rest as it was.  Changes arrive in the order they happened, and
every function sees one before any sees the next, wherever they came
from: one that calls `portal-rex-call' gets its answer, and the changes
meanwhile run once it has returned.  The functions run with quitting
inhibited, as those of `portal-rex-event-functions' do, so they must
never prompt.")

(defvar portal-rex--status-changes nil
  "The status changes not yet given to `portal-rex-status-functions', oldest first.
Each is (BUFFER OLD NEW).")

(defvar portal-rex--announcing nil
  "Non-nil while `portal-rex-status-functions' runs for a change.")

(defvar-local portal-rex--used-at 0
  "When this block's buffer was last in the pane in use, as `float-time' gives it.
A report that arrived after it is unseen.")
(put 'portal-rex--used-at 'permanent-local t)

(defconst portal-rex--states '(("blocked" . blocked) ("error" . error) ("done" . done)
                               ("working" . working))
  "The states of a record that make a status, most urgent first.")

(defun portal-rex--plain (text)
  "Return TEXT as plain text to show, or nil if there is none.
A program wrote it: control characters become spaces, and the marks that
override or isolate the direction of text are taken out."
  (when (stringp text)
    (let ((plain (string-trim
                  (replace-regexp-in-string
                   (rx (any (#x61c . #x61c) (#x200e . #x200f) (#x202a . #x202e)
                            (#x2066 . #x2069)))
                   ""
                   (replace-regexp-in-string (rx (any (0 . 31) (127 . 159))) " " text t t)
                   t t))))
      (and (not (string-empty-p plain)) plain))))

(defun portal-rex--record-id (record)
  "Return RECORD's ID, \"\" for the root."
  (let ((id (plist-get record :id)))
    (if (stringp id) id "")))

(defun portal-rex--same-report (old new)
  "Return non-nil if the records OLD and NEW are the same report.
A record heard of again, as after a loss, keeps when it arrived."
  (let ((stamp (plist-get new :updated_at)))
    (if (stringp stamp)
        (and (equal stamp (plist-get old :updated_at))
             (equal (plist-get old :state) (plist-get new :state)))
      (equal old new))))

(defun portal-rex--keep-record (records id record &optional before)
  "Return RECORDS with RECORD as the record ID, the root's first.
A record that is the same report as the one of ID in BEFORE, by default
RECORDS, keeps the time that one arrived."
  (let* ((old (assoc id records))
         (known (assoc id (or before records)))
         (time (if (and known (portal-rex--same-report (nth 1 known) record))
                   (nth 2 known)
                 (float-time)))
         (new (list id record time)))
    (cond
     (old (cl-substitute new old records :test #'eq))
     ((string-empty-p id) (cons new records))
     (t (append records (list new))))))

(defun portal-rex--drop-records (records ids)
  "Return RECORDS without those of IDS and their children.
A child's ID is its parent's, a slash and more; every record is the root's."
  (cl-remove-if (lambda (entry)
                  (seq-some (lambda (id)
                              (or (string-empty-p id)
                                  (equal (car entry) id)
                                  (string-prefix-p (concat id "/") (car entry))))
                            ids))
                records))

(defun portal-rex--status-event (connection fields seq)
  "Take what a block's event, with FIELDS, says of its program's status.
The event came on CONNECTION with SEQ.  Any other event is ignored.  One
that the server's last answer for the block already held is too."
  (let* ((name (plist-get fields :name))
         (block-id (plist-get fields :block_id))
         (payload (plist-get fields :payload))
         (statuses (portal-rex-connection-statuses connection))
         (entry (and (stringp block-id) (gethash block-id statuses))))
    (when (and (member name '("program_status_changed" "program_status_removed"))
               (equal (plist-get fields :creator_name) "com.superlogical.terminal")
               (stringp block-id) (consp payload)
               (not (and entry (car entry) (integerp seq) (<= seq (car entry)))))
      (unless entry
        (setq entry (list nil))
        (puthash block-id entry statuses))
      (if (equal name "program_status_changed")
          (let ((record (plist-get payload :record))
                (id (plist-get payload :id)))
            (when (consp record)
              (setcdr entry (portal-rex--keep-record (cdr entry)
                                                     (if (stringp id) id
                                                       (portal-rex--record-id record))
                                                     record))))
        (let ((ids (plist-get payload :ids)))
          (when (vectorp ids)
            (setcdr entry (portal-rex--drop-records (cdr entry)
                                                    (seq-filter #'stringp ids))))))
      (portal-rex--update-status connection block-id))))

(defun portal-rex--ask-statuses (connection session-id)
  "Ask CONNECTION's server for the status of SESSION-ID's blocks not asked yet.
Only the blocks with buffers are asked, once since attaching.  Nothing
waits for the answers."
  (let ((asked (portal-rex-connection-status-asked connection)))
    (unless (or (eq asked t) (not (portal-rex-live-p connection)))
      (dolist (buffer (portal-rex-buffers connection session-id))
        (let ((block-id (buffer-local-value 'portal-rex-block-id buffer)))
          (unless (member block-id asked)
            (push block-id asked)
            (portal-rex--request
             connection "com.superlogical.terminal.program_status"
             (list :session_id session-id :block_id block-id :args nil)
             (lambda (response) (portal-rex--status-answer connection block-id response))))))
      (setf (portal-rex-connection-status-asked connection) asked))))

(defun portal-rex--status-answer (connection block-id response)
  "Take the records of the block BLOCK-ID that RESPONSE gives, on CONNECTION.
A server without the method leaves every block without a status, saying
nothing, and is not asked again until Emacs attaches again.  Any other
failure leaves this block's records as they were."
  (let ((failure (plist-get response :error))
        (records (plist-get (plist-get response :payload) :records)))
    (cond
     ((equal (plist-get failure :code) "method_not_found")
      (setf (portal-rex-connection-status-asked connection) t))
     (failure)
     ((portal-rex-block-buffer connection block-id)
      (let* ((statuses (portal-rex-connection-statuses connection))
             (old (cdr (gethash block-id statuses)))
             (kept nil))
        (seq-doseq (record (if (vectorp records) records []))
          (when (consp record)
            (setq kept (portal-rex--keep-record kept (portal-rex--record-id record) record
                                                old))))
        (puthash block-id (cons (plist-get response :seq) kept) statuses)
        (portal-rex--update-status connection block-id))))))

(defun portal-rex--status (records used-at)
  "Return the status that RECORDS make, for a buffer last used at USED-AT.
That is the most urgent record's: `blocked', `error', `done' or
`working', with its kind, message, app and time, and whether it arrived
by USED-AT, so has been seen; `idle' and any other state count as
nothing.  Nil without one."
  (let (best rank)
    (pcase-dolist (`(,_id ,record ,time) records)
      (let* ((state (cdr (assoc (plist-get record :state) portal-rex--states)))
             (place (and state (cl-position state portal-rex--states :key #'cdr))))
        (when (and place (or (null rank) (< place rank)))
          (setq best (list state record time) rank place))))
    (when best
      (pcase-let ((`(,state ,record ,time) best))
        (list :state state
              :kind (portal-rex--plain (plist-get record :kind))
              :message (portal-rex--plain (plist-get record :msg))
              :app (portal-rex--plain (plist-get record :app))
              :time time
              :waiting (not (eq state 'working))
              :seen (<= time used-at))))))

(defun portal-rex--update-status (connection block-id)
  "Give the buffer of CONNECTION's block BLOCK-ID the status its records make.
A buffer in the pane in use has seen what it reports.  When the status
changes, `portal-rex-status-functions' runs."
  (when-let* ((buffer (portal-rex-block-buffer connection block-id)))
    (with-current-buffer buffer
      (when (portal-rex--in-use-p)
        (setq portal-rex--used-at (float-time)))
      (let ((old portal-terminal--status)
            (new (portal-rex--status
                  (cdr (gethash block-id (portal-rex-connection-statuses connection)))
                  portal-rex--used-at)))
        (unless (equal old new)
          (setq portal-terminal--status new)
          (force-mode-line-update)
          (portal-rex--announce buffer old new))))))

(defun portal-rex--announce (buffer old new)
  "Run `portal-rex-status-functions' for BUFFER's change from OLD to NEW, in turn.
A change made while the functions run for another, as when one of them
waits for the server, runs once they have all seen that one."
  (setq portal-rex--status-changes
        (nconc portal-rex--status-changes (list (list buffer old new))))
  (portal-rex--announce-waiting))

(defun portal-rex--announce-waiting ()
  "Run `portal-rex-status-functions' for each change waiting, oldest first.
Unless they are running already: then they get to these after."
  (unless portal-rex--announcing
    (let ((portal-rex--announcing t)
          (inhibit-quit t)
          finished)
      (unwind-protect
          (progn
            (while-let ((change (pop portal-rex--status-changes)))
              (when (buffer-live-p (car change))
                (apply #'portal-rex--run #'run-hook-with-args 'portal-rex-status-functions
                       change)))
            (setq finished t))
        ;; Left another way, as from the debugger: the rest run soon.
        (unless finished
          (run-at-time 0 nil #'portal-rex--announce-waiting))))))

;;; What the mode line says of it

;; A block's own buffer names its program's state in `mode-line-process',
;; as a terminal says :exited.  `portal-rex-status-mode' adds the standing
;; answer to "does anything need me" to `global-mode-string', as
;; `erc-track' does for channels: how many blocks wait, drawn afresh with
;; each mode line and redrawn everywhere when a block starts or stops
;; waiting.

(defface portal-rex-waiting '((t :inherit warning))
  "Face for what the mode line says of Rex blocks that wait for you."
  :group 'portal-rex)

(defconst portal-rex--state-names '((blocked . "blocked") (error . "failed") (done . "done")
                                    (working . "working"))
  "What the mode line calls each state of a block's status.")

(defun portal-rex--state-mark ()
  "The mode line's mark for what the current block's program is doing."
  (when-let* ((status portal-terminal--status)
              (name (cdr (assq (plist-get status :state) portal-rex--state-names))))
    (let ((message (plist-get status :message))
          (kind (plist-get status :kind)))
      (propertize (concat ":" name)
                  'face (and (plist-get status :waiting) 'portal-rex-waiting)
                  'help-echo (concat (or (plist-get status :app) "Its program")
                                     " is " name (and kind (format " (%s)" kind))
                                     (and message (concat ": " message)))))))

(defun portal-rex--looked-at ()
  "Return the buffer of the window the user has selected.
While Emacs draws a window's mode line, that window is selected, and the
user's is `old-selected-window', as `mode-line-window-selected-p' takes
it.  While the minibuffer is selected, it is the window it returns to."
  (let ((window (if (mode-line-window-selected-p) (selected-window) (old-selected-window))))
    (when (and (eq window (active-minibuffer-window)) (minibuffer-selected-window))
      (setq window (minibuffer-selected-window)))
    (and (window-live-p window) (window-buffer window))))

(defun portal-rex-waiting-buffers ()
  "Return the buffers of the Rex blocks that wait for you, longest waiting first.
A block waits while its program is blocked, done or failed, until it
reports again or the block ends, seen or not, as `portal-terminal-metadata'
says with `:waiting' in its `:status'.  The block in the selected window
is left out: you are looking at it."
  (let ((looked-at (portal-rex--looked-at)))
    (sort (cl-loop for buffer in (portal-rex-buffers)
                   for status = (buffer-local-value 'portal-terminal--status buffer)
                   when (and (plist-get status :waiting) (not (eq buffer looked-at)))
                   collect buffer)
          :key (lambda (buffer)
                 (plist-get (buffer-local-value 'portal-terminal--status buffer) :time)))))

(defvar portal-rex--waiting-map
  (let ((map (make-sparse-keymap)))
    (define-key map [mode-line mouse-1] #'portal-rex-next-waiting)
    (define-key map [header-line mouse-1] #'portal-rex-next-waiting)
    (define-key map [tab-bar mouse-1] #'portal-rex-next-waiting)
    map)
  "The keymap of the mode line's count of waiting blocks.")

(defun portal-rex--waiting-mark ()
  "The mode line's count of the Rex blocks that wait for you, or nil for none."
  (when-let* ((waiting (portal-rex-waiting-buffers)))
    ;; A space after, as `erc-track' leaves one, before what follows.
    (concat
     (propertize
      (format "Rex %d●" (length waiting))
      'face 'portal-rex-waiting
      'help-echo
      (concat "Rex blocks waiting for you:\n"
              (mapconcat (lambda (buffer)
                           (let ((status (buffer-local-value 'portal-terminal--status buffer)))
                             (concat (buffer-name buffer) "  "
                                     (cdr (assq (plist-get status :state)
                                                portal-rex--state-names))
                                     (when-let* ((message (plist-get status :message)))
                                       (concat ": " message)))))
                         waiting "\n")
              "\nmouse-1: go to each in turn, the one waiting longest first")
      'mouse-face 'mode-line-highlight
      'local-map portal-rex--waiting-map)
     " ")))

(defvar portal-rex--waiting-mode-line '(:eval (portal-rex--waiting-mark))
  "What `portal-rex-status-mode' adds to `global-mode-string'.")
(put 'portal-rex--waiting-mode-line 'risky-local-variable t)

(defun portal-rex--redraw-waiting (_buffer old new)
  "Redraw every mode line when a block starts or stops waiting, from OLD to NEW.
On `portal-rex-status-functions' while `portal-rex-status-mode' is on."
  (unless (eq (and (plist-get old :waiting) t) (and (plist-get new :waiting) t))
    (force-mode-line-update t)))

;;;###autoload
(define-minor-mode portal-rex-status-mode
  "Say in the mode line how many Rex blocks wait for you.
The count, as `Rex 2●', is part of `global-mode-string', which the
default mode line, doom-modeline and `tab-bar-format-global' show; with
none waiting, it says nothing.  A block waits while its program is
blocked on a question or a permission, done or failed, until its
program reports again or you end the block: looking at it does not
count it out.  The block in the selected window is not counted.
Hovering the count names the blocks, and clicking it runs
`portal-rex-next-waiting'.

Each block's own buffer names its program's state in its mode line
whether this mode is on or not."
  :global t
  :group 'portal-rex
  (let ((others (remq 'portal-rex--waiting-mode-line
                      (cond ((null global-mode-string) nil)
                            ((and (consp global-mode-string)
                                  (or (stringp (car global-mode-string))
                                      (consp (car global-mode-string))))
                             global-mode-string)
                            (t (list "" global-mode-string))))))
    (setq global-mode-string
          (if portal-rex-status-mode
              (append (or others '("")) '(portal-rex--waiting-mode-line))
            (unless (equal others '("")) others))))
  (if portal-rex-status-mode
      (add-hook 'portal-rex-status-functions #'portal-rex--redraw-waiting)
    (remove-hook 'portal-rex-status-functions #'portal-rex--redraw-waiting))
  (force-mode-line-update t))

(defun portal-rex--stop-waiting ()
  "Redraw every mode line if this block's buffer, being killed, waited.
On `kill-buffer-hook' in a block's buffer, while `portal-rex-status-mode'
is on: the count loses it."
  (when (and portal-rex-status-mode (plist-get portal-terminal--status :waiting))
    (force-mode-line-update t)))
(put 'portal-rex--stop-waiting 'permanent-local-hook t)

;;; Going to the next block that waits

;; As `erc-track-switch-buffer' goes to the channels with activity:
;; each run goes to the block that has waited longest after the one it
;; went to last, and when none is left, back to where the first run
;; began.  A block gone to still waits, seen, until its program reports
;; again or it ends; the next run passes over it all the same, as it
;; waited before the one gone to.

(defvar portal-rex--next-waiting nil
  "Where `portal-rex-next-waiting' began, and where it went last, or nil.
A plist: `:window' and `:buffer', the selected window and its buffer
before the first run; `:last', the block's buffer it went to last; and
`:time', that block's `:time' then.  A run continues from it while the
selected window shows `:last'.")

(defun portal-rex--next-after (time)
  "Return the buffer of the block that has waited longest since TIME.
With TIME nil, of every block that waits.  Nil if none does."
  (seq-find (lambda (buffer)
              (or (null time)
                  (> (plist-get (buffer-local-value 'portal-terminal--status buffer) :time)
                     time)))
            (portal-rex-waiting-buffers)))

;;;###autoload
(defun portal-rex-next-waiting ()
  "Go to the Rex block that has waited longest, with the keyboard in it.
Run again from there, go to the next, in the order they began to wait.
A block you go to is seen and still waits, until its program reports
again or you end it, so the next run passes over it: one round goes to
each block that waits once.  When no other block waits after it, go
back to the buffer and window you were in before the first run.

A block waits while its program is blocked, done or failed, as
`portal-rex-waiting-buffers' says.
Clicking the count `portal-rex-status-mode' shows runs this command."
  (interactive)
  (let* ((state portal-rex--next-waiting)
         (here (window-buffer (selected-window)))
         (going (and state (buffer-live-p (plist-get state :last))
                     (eq here (plist-get state :last))))
         (next (portal-rex--next-after (and going (plist-get state :time)))))
    (cond
     (next
      (setq portal-rex--next-waiting
            (list :window (if going (plist-get state :window) (selected-window))
                  :buffer (if going (plist-get state :buffer) here)
                  :last next
                  :time (plist-get (buffer-local-value 'portal-terminal--status next) :time)))
      (portal-terminal--visit next)
      ;; Selecting a buffer leaves the keyboard with Emacs.  A block that
      ;; cannot take it, as one with no view yet, is shown all the same.
      (with-current-buffer next
        (condition-case nil (portal-terminal-focus) (user-error nil))))
     ((and going (buffer-live-p (plist-get state :buffer)))
      (setq portal-rex--next-waiting nil)
      (let ((window (plist-get state :window))
            (buffer (plist-get state :buffer)))
        (when (window-live-p window)
          (select-window window))
        (unless (eq (window-buffer (selected-window)) buffer)
          (switch-to-buffer buffer nil t))
        ;; Those still waiting are ones this round has been to.
        (let ((left (length (portal-rex-waiting-buffers))))
          (message "%s; back to %s"
                   (pcase left
                     (0 "No other agent is waiting")
                     (1 "The one agent still waiting was gone to already")
                     (_ (format "The %d agents still waiting were gone to already" left)))
                   (buffer-name buffer)))))
     (t
      (setq portal-rex--next-waiting nil)
      (message "No agent is waiting")))))

;;; What the echo area says of it

;; The echo area says when a block starts to wait: the moment it asks,
;; finishes or fails.  The message is gone at the next key; `*Messages*'
;; keeps it.  A message is never shown over the minibuffer, nor more
;; often than once in a few seconds for a block: such a change is said
;; later, as the block is then, if it still waits.

(defcustom portal-rex-status-announce t
  "Whether the echo area says when a Rex block starts to wait for you.
A block waits when its program asks a question, needs a permission or
a credential, finishes or fails.  Nothing is said for a block in the
selected window, nor while the minibuffer is in use: that is said once
it closes, if the block still waits.  A block is announced at most once
every few seconds."
  :type 'boolean)

(defvar portal-rex--echo-interval 5
  "The fewest seconds between two announcements of one block.")

(defvar-local portal-rex--echoed-at nil
  "When this block was last announced, as `float-time' gives it, or nil.")

(defvar-local portal-rex--echo-timer nil
  "The timer that announces this block once it may be announced again, or nil.")

(defvar portal-rex--echo-after-minibuffer nil
  "The blocks' buffers to announce once the minibuffer closes.")

(defun portal-rex-echo-status (buffer old new)
  "Say in the echo area that BUFFER's block has started to wait.
On `portal-rex-status-functions', with BUFFER's OLD and NEW status, while
`portal-rex-status-announce' is non-nil.  A block that waited already is
announced again only when it waits for something else."
  (when (and portal-rex-status-announce
             (plist-get new :waiting)
             (not (and (plist-get old :waiting)
                       (cl-every (lambda (key) (equal (plist-get old key) (plist-get new key)))
                                 '(:state :kind :message)))))
    (portal-rex--echo buffer new)))

(add-hook 'portal-rex-status-functions #'portal-rex-echo-status)

(defun portal-rex--echo-text (buffer status)
  "Return the line announcing STATUS, BUFFER's, as wide as the frame allows."
  (let* ((message (plist-get status :message))
         (what (pcase (plist-get status :state)
                 ('done "is done")
                 ('error "failed")
                 (_ (pcase (plist-get status :kind)
                      ("question" (if message "asks" "asks a question"))
                      ("permission" "needs permission")
                      ("auth" "needs a credential")
                      (_ "is blocked"))))))
    (truncate-string-to-width
     (concat "portal: " (buffer-name buffer) " " what (and message (concat ": " message)))
     (max 1 (1- (frame-width))) nil nil "…")))

(defun portal-rex--echo (buffer &optional status)
  "Announce BUFFER's block, with STATUS, now, later, or not at all.
STATUS is the status a change gave it, by default its status now.  Not
at all unless STATUS waits and the block is not in the selected window;
later while the minibuffer is in use or the block was announced lately,
with the status it has then."
  (when (and portal-rex-status-announce (buffer-live-p buffer))
    (with-current-buffer buffer
      (let ((status (or status portal-terminal--status))
            (since (and portal-rex--echoed-at (- (float-time) portal-rex--echoed-at))))
        (cond
         ((not (plist-get status :waiting)))
         ((eq buffer (window-buffer (selected-window))))
         ((active-minibuffer-window)
          (unless portal-rex--echo-after-minibuffer
            (add-hook 'minibuffer-exit-hook #'portal-rex--echo-minibuffer-closing))
          (cl-pushnew buffer portal-rex--echo-after-minibuffer))
         ((and since (< since portal-rex--echo-interval))
          ;; What it is doing then is said, which replaces what is pending.
          (unless (timerp portal-rex--echo-timer)
            (setq portal-rex--echo-timer
                  (run-at-time (- portal-rex--echo-interval since) nil
                               #'portal-rex--echo-again buffer))))
         (t
          (setq portal-rex--echoed-at (float-time))
          (message "%s" (portal-rex--echo-text buffer status))))))))

(defun portal-rex--echo-again (buffer)
  "Announce BUFFER's block, as its timer does once it may be announced again."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (setq portal-rex--echo-timer nil))
    (portal-rex--echo buffer)))

(defun portal-rex--echo-minibuffer-closing ()
  "Announce the blocks held back by the minibuffer, once it has closed.
On `minibuffer-exit-hook', which runs before it closes."
  (remove-hook 'minibuffer-exit-hook #'portal-rex--echo-minibuffer-closing)
  (run-at-time 0 nil #'portal-rex--echo-held))

(defun portal-rex--echo-held ()
  "Announce the blocks the minibuffer held back, oldest first.
Those it still holds, as one closed of several, wait for the next to close."
  (let ((buffers (reverse portal-rex--echo-after-minibuffer)))
    (setq portal-rex--echo-after-minibuffer nil)
    (mapc #'portal-rex--echo buffers)))

;;; Connecting

(defun portal-rex--attached (connection response)
  "Make CONNECTION ready with RESPONSE, the server's answer to attaching.
The sessions it lists are as they were after the response's seq: the
events held meanwhile that came later follow, and the rest are in them.
Those that follow go to the front of the inbox, which is being drained,
so a handler that waits for the server finds them ahead of anything newer.
Each session is asked for its blocks, which makes their buffers."
  (if-let* ((failure (plist-get response :error)))
      ;; Lost again while attaching: the next welcome attaches again.
      (unless (eq (portal-rex-connection-state connection) 'lost)
        (portal-rex--end connection (format "The server sends no events: %s"
                                            (plist-get failure :message))))
    (let ((seq (or (plist-get response :seq) 0))
          (held (nreverse (portal-rex-connection-held connection)))
          (sessions (plist-get (plist-get response :payload) :sessions)))
      (setf (portal-rex-connection-held connection) nil
            (portal-rex-connection-sessions connection) (if (vectorp sessions) sessions [])
            (portal-rex-connection-state connection) 'ready
            ;; Nothing is replayed after a loss, and a new attachment counts
            ;; its events from 1: each block is asked again.
            (portal-rex-connection-status-asked connection) nil
            (portal-rex-connection-asked connection) nil
            (portal-rex-connection-inbox connection)
            (nconc (cl-delete-if-not (lambda (event) (> (or (plist-get event :seq) 0) seq))
                                     held)
                   (portal-rex-connection-inbox connection)))
      (maphash (lambda (_block-id entry) (setcar entry nil))
               (portal-rex-connection-statuses connection))
      (dolist (buffer (portal-rex-buffers connection))
        (with-current-buffer buffer
          (setq portal-rex--program-seq nil
                portal-rex--pwd-seq nil
                portal-rex--title-seq nil)))
      ;; Back after a loss: the blocks of sessions that went, as on a
      ;; server that restarted, go too.
      (dolist (buffer (portal-rex-buffers connection))
        (unless (portal-rex--session connection
                                     (buffer-local-value 'portal-rex-session-id buffer))
          (portal-rex--kill-buffer connection (buffer-local-value 'portal-rex-block-id buffer))))
      (seq-doseq (session (portal-rex-connection-sessions connection))
        (portal-rex--list-blocks connection (plist-get session :session_id)))
      (portal-rex--sessions-changed connection)
      ;; A placeholder of a session the server no longer has waits for nothing.
      (portal-rex--give-up connection (lambda (record)
                                        (not (portal-rex--session connection
                                                                  (alist-get 'session record)))))
      (portal-rex--check-opened connection)
      (portal-rex--settled connection))))

(defun portal-rex--attach (connection)
  "Ask CONNECTION's server, which has welcomed it, for every session's events.
The answer, to `portal-rex--attached', makes the connection ready."
  (setf (portal-rex-connection-state connection) 'attaching)
  ;; Every block's events, shown or not, for what its program says it is
  ;; doing.  Attaching to each session instead would join it as a client.
  (portal-rex--request connection "session.attach_all" '(:event_scope "all")
                       (lambda (response) (portal-rex--attached connection response))))

(defun portal-rex--disconnect-all ()
  "Disconnect from every Rex server, as Emacs exits."
  (dolist (connection (copy-sequence portal-rex--connections))
    (ignore-errors (portal-rex-disconnect connection))))

;;;###autoload
(defun portal-rex-connect (&optional socket)
  "Connect to the Rex server on the Unix socket SOCKET, and return the connection.
SOCKET defaults to `portal-rex-socket', this machine's server; with a prefix
argument, read it.  Emacs can be connected to several servers at once,
and connecting again to one returns the connection it has.

Each block on the server gets a buffer, named *rex: SESSION/BLOCK* from
the two labels, and from then on the buffers follow the server: one
comes with a new block, goes when its block closes or its session is
destroyed, and is renamed with either label.  `portal-rex-buffers'
returns them.  A buffer shows its block's screen, a terminal you can
type in, once a window shows the buffer, and keeps it up to date from
then on, shown or not.  Killing a buffer ends its block, asking first
while the block may be busy, as `portal-terminal-confirm-kill' says;
burying it keeps the block running.

Once connected, `portal-rex-call' and `portal-rex-call-async' call the
server's methods, and `portal-rex-event-functions' runs for each event
of the server and of its sessions.  The connection's
`portal-rex-connection-sessions' are the server's sessions, kept current."
  (interactive
   (list (and current-prefix-arg
              (read-file-name "Rex server socket: "
                              (file-name-directory (expand-file-name portal-rex-socket))
                              nil t))))
  (let* ((socket (expand-file-name (or socket portal-rex-socket)))
         (existing (cl-find socket portal-rex--connections
                            :key #'portal-rex-connection-socket :test #'equal)))
    (cond
     ((and existing (portal-rex-connection-opening existing))
      ;; It is opening without anyone waiting, as when restoring: wait now.
      (portal-rex--await existing (lambda () (not (portal-rex-connection-opening existing)))
                         portal-rex-timeout)
      (if (portal-rex-live-p existing)
          existing
        (user-error "%s" (portal-rex--cannot existing (portal-rex-connection-reason existing)))))
     (existing
      (when (called-interactively-p 'any)
        (message (if (portal-rex-live-p existing)
                     "Already connected to the Rex server at %s"
                   "The Rex server at %s is lost; Emacs is connecting again by itself")
                 (portal-rex--named existing)))
      existing)
     ((not (file-exists-p socket))
      (user-error "No Rex server is running: there is no socket at %s"
                  (abbreviate-file-name socket)))
     (t
      (portal-view--load)
      (let ((connection (portal-rex--open socket)))
        (when (called-interactively-p 'any)
          (let ((count (length (portal-rex-connection-sessions connection))))
            (message "Connected to the Rex server at %s, which has %d session%s"
                     (portal-rex--named connection) count (if (= count 1) "" "s"))))
        connection)))))

(defun portal-rex--new-connection (socket)
  "Start a connection to the Rex server on SOCKET, say hello, and return it.
Call this with quitting inhibited, so that Emacs knows every connection."
  (let ((connection (portal-rex--make-connection
                     :id (portal--rex-open socket "Portal" (or (portal-build-version) "0"))
                     :socket socket)))
    (setq portal-rex--connections (append portal-rex--connections (list connection)))
    ;; Late, so that whatever saves Emacs's arrangement as it exits, such
    ;; as a desktop saved from this hook, still finds the blocks' buffers.
    (add-hook 'kill-emacs-hook #'portal-rex--disconnect-all 90)
    (add-hook 'window-buffer-change-functions #'portal-rex--show-shown)
    (portal-rex--follow-use t)
    connection))

(defun portal-rex--cannot (connection reason)
  "Return the sentence that says CONNECTION could not be made because of REASON.
Without REASON, the server did not answer in time."
  (if reason
      (format "Cannot connect to the Rex server at %s: %s" (portal-rex--named connection) reason)
    (format "The Rex server at %s did not answer within %s seconds" (portal-rex--named connection)
            portal-rex-timeout)))

(defun portal-rex--open (socket)
  "Return a new, ready connection to the Rex server on SOCKET, or signal why not."
  (let (connection finished)
    ;; Whatever stops this, a quit included, leaves no half-made connection:
    ;; the connection is made inside that promise, with quitting inhibited
    ;; until Emacs knows it.
    (unwind-protect
        (progn
          (let ((inhibit-quit t))
            (setq connection (portal-rex--new-connection socket)))
          (when (and (portal-rex--await connection
                                        (lambda () (portal-rex-connection-welcome connection))
                                        portal-rex-timeout)
                     (portal-rex-connection-id connection))
            (portal-rex--attach connection)
            (when (portal-rex--await connection (lambda () (portal-rex-live-p connection))
                                     portal-rex-timeout)
              ;; The buffers, so that they are there when this returns.  A
              ;; server slow to list a session's blocks is still connected:
              ;; its buffers come when the answer does.
              (portal-rex--await connection
                                 (lambda () (null (portal-rex-connection-lists connection)))
                                 portal-rex-timeout)))
          (setq finished t))
      (when (and connection (not (and finished (portal-rex-live-p connection))))
        (portal-rex--end connection nil t)))
    (if (portal-rex-live-p connection)
        connection
      (user-error "%s" (portal-rex--cannot connection (portal-rex-connection-reason connection))))))

(defun portal-rex--open-soon (socket then)
  "Start connecting to the Rex server on SOCKET, and return without waiting.
THEN is called once: with the connection and nil once it is ready and
its blocks have their buffers, or once `portal-rex-timeout' seconds have
passed with it ready; otherwise with nil and a sentence saying why it
could not connect.  A connection Emacs has already is ready at once.
Meanwhile the server's messages arrive as they do between commands, so
Emacs waits for nothing."
  (let* ((socket (expand-file-name socket))
         (existing (cl-find socket portal-rex--connections
                            :key #'portal-rex-connection-socket :test #'equal)))
    (cond
     ((and existing (portal-rex-connection-opening existing))
      (let ((first (car (portal-rex-connection-opening existing))))
        (setcar (portal-rex-connection-opening existing)
                (lambda (connection failure)
                  (funcall first connection failure)
                  (funcall then connection failure)))))
     (existing (funcall then existing nil))
     ((not (file-exists-p socket))
      (funcall then nil (format "No Rex server is running: there is no socket at %s"
                                (abbreviate-file-name socket))))
     (t
      (let (connection)
        (condition-case failure
            (progn
              (portal-view--load)
              (let ((inhibit-quit t))
                (setq connection (portal-rex--new-connection socket))
                (setf (portal-rex-connection-opening connection)
                      (cons then (run-at-time portal-rex-timeout nil
                                              #'portal-rex--open-late connection)))))
          (error
           (if connection
               (portal-rex--end connection (error-message-string failure) t)
             (funcall then nil (format "Cannot connect to the Rex server at %s: %s"
                                       (abbreviate-file-name socket)
                                       (error-message-string failure)))))))))))

(defun portal-rex--open-late (connection)
  "Give up waiting for CONNECTION to open: `portal-rex-timeout' has passed.
A connection that is ready is opened, though some of its blocks may not
have their buffers yet; they come when the server's answers do."
  (if (portal-rex-live-p connection)
      (portal-rex--opened connection)
    (portal-rex--end connection nil t)))

(defun portal-rex--opened (connection &optional failure)
  "Tell whoever waits for CONNECTION to open that it has, or why not: FAILURE."
  (when-let* ((opening (portal-rex-connection-opening connection)))
    (setf (portal-rex-connection-opening connection) nil)
    (cancel-timer (cdr opening))
    (portal-rex--run (car opening) (and (not failure) connection) failure)))

(defun portal-rex--check-opened (connection)
  "Note that CONNECTION has opened, if it is ready and its blocks have buffers."
  (when (and (portal-rex-connection-opening connection)
             (portal-rex-live-p connection)
             (null (portal-rex-connection-lists connection)))
    (portal-rex--opened connection)))

(defun portal-rex--read-connection (&optional prompt)
  "Return the live connection the user means, reading it if there are several.
PROMPT reads it.  Without PROMPT, it is for disconnecting, which takes a
lost connection too."
  (let ((connections (if prompt (portal-rex-connections) portal-rex--connections)))
    (cond
     ((null connections)
      (user-error "Not connected to a Rex server; use M-x portal-rex-connect"))
     ((null (cdr connections)) (car connections))
     (t (let ((name (completing-read (or prompt "Disconnect from Rex server: ")
                                     (mapcar #'portal-rex--named connections) nil t)))
          (cl-find name connections :key #'portal-rex--named :test #'equal))))))

;;;###autoload
(defun portal-rex-disconnect (connection)
  "Disconnect from the Rex server of CONNECTION.
Interactively, from the one connected server, or one read from the
minibuffer.  Its blocks' buffers are killed.  The server and what runs
on it carry on; requests still waiting fail with the code
\"portal_disconnected\"."
  (interactive (list (portal-rex--read-connection)))
  (unless (eq (portal-rex-connection-state connection) 'closed)
    (portal-rex--end connection "Disconnected" t)
    (when (called-interactively-p 'any)
      (message "Disconnected from the Rex server at %s" (portal-rex--named connection)))))

;;; Restoring the arrangement

;; Rex keeps the programs; Emacs keeps the arrangement.  A block's buffer
;; has a record that names its block by the one identity that lasts, its
;; server and its ID, with the labels for people to read:
;;
;;   ((server . "~/Library/Application Support/rex/server.sock")
;;    (block . "block:01a1…") (session . "session:01a1…")
;;    (block-label . "api") (session-label . "work"))
;;
;; A bookmark holds it, and so does the desktop.  Restoring the desktop
;; makes a placeholder for each block, with the buffer's old name, at once
;; and without the server; then Emacs connects without waiting, and each
;; placeholder becomes its block's buffer.  It is the same buffer, so the
;; windows, the tab-bar's tabs and the window configurations that held it
;; hold the block.  The record is the block's identity, as a path is a
;; file's, and the buffer's name only a name: windows and tabs saved in
;; the desktop find the buffer by the name it was saved with, as they find
;; a file's, and lose a block relabelled meanwhile, as a file renamed.  A
;; placeholder whose server cannot be reached waits, saying why, until
;; Emacs connects to it.

(declare-function bookmark-prop-get "bookmark" (bookmark prop))
(defvar desktop-buffer-mode-handlers)
(defvar desktop-minor-mode-table)
(defvar desktop-save-buffer)

;;;###autoload
(defcustom portal-rex-connect-at-startup nil
  "Whether to connect to this machine's Rex server once Emacs has started.
The server is `portal-rex-socket'.  Emacs does not wait for it: a server
that is slow or stopped delays nothing, and Emacs says once why it could
not connect.  Restoring a desktop that holds Rex buffers connects to
their servers whatever this says."
  :type 'boolean)

(defvar portal-rex--unrestored nil
  "What could not be restored and is still to be said, newest first.
Each is (WHY . NAMES): the blocks NAMES, or without them WHY alone.")

(defvar portal-rex--report-timer nil
  "The timer that will say what could not be restored, or nil.")

(defvar portal-rex--restore-timer nil
  "The timer that will connect to the servers placeholders wait for, or nil.")

(defun portal-rex--block-record ()
  "Return the record of the current buffer's block, or nil if it has none.
A placeholder has the record of the block it stands for."
  (cond
   (portal-rex--awaited portal-rex--awaited)
   (portal-rex-block-connection
    `((server . ,(portal-rex--named portal-rex-block-connection))
      (block . ,portal-rex-block-id)
      (session . ,portal-rex-session-id)
      (block-label . ,portal-rex--block-label)
      (session-label . ,(portal-rex-session-label))))))

(defun portal-rex--record-p (record)
  "Return non-nil if RECORD is a Rex block's record."
  (and (consp record)
       (stringp (alist-get 'server record))
       (stringp (alist-get 'block record))))

(defun portal-rex--record-name (record)
  "Return RECORD's block as people read it, SESSION/BLOCK from the labels."
  (format "%s/%s" (or (alist-get 'session-label record) (alist-get 'session record))
          (or (alist-get 'block-label record) (alist-get 'block record))))

(defun portal-rex--record-socket (record)
  "Return the socket of RECORD's server, or nil when the server is a host's label."
  (let ((server (alist-get 'server record)))
    (and (file-name-absolute-p server) (expand-file-name server))))

(defun portal-rex--server-socket (server)
  "Return the socket of the Rex server called SERVER, or signal why there is none.
SERVER is as a record names it: a socket's file name, or the label of a
host in Rex's host list, which Portal cannot reach yet."
  (if (file-name-absolute-p server)
      (expand-file-name server)
    (user-error "Cannot reach the Rex host %s: Portal connects only to the Rex server on this machine" server)))

(defun portal-rex--restorable ()
  "Make bookmarks and the desktop keep the current buffer's block.
The buffer is a block's, or a placeholder."
  (setq-local bookmark-make-record-function #'portal-rex-bookmark-make-record)
  (setq-local desktop-save-buffer #'portal-rex--desktop-record))

;;;; Placeholders

(define-derived-mode portal-rex-placeholder-mode special-mode "Rex"
  "Major mode of a buffer that stands for a Rex block until Emacs connects.
Restoring a desktop makes one for each Rex block it held.  Once Emacs
connects to the block's server, the buffer becomes the block's, in the
windows that show it; a block that has closed takes its placeholder with
it.  \\[portal-rex-connect] connects to this machine's server.")

(defun portal-rex--make-placeholder (name record why)
  "Make and return a placeholder called NAME for RECORD's block.
WHY says what it waits for."
  (with-current-buffer (generate-new-buffer name)
    (portal-rex-placeholder-mode)
    (setq portal-rex--awaited record)
    (portal-rex--restorable)
    (portal-rex--placeholder-says why)
    (current-buffer)))

(defun portal-rex--placeholder-says (why)
  "Make the current placeholder say which block it stands for, and WHY it waits."
  (let ((inhibit-read-only t))
    (erase-buffer)
    (insert (format "Rex block %s, in session %s.\n%s on the server at %s\n\n%s\n%s\n"
                    (or (alist-get 'block-label portal-rex--awaited) "")
                    (or (alist-get 'session-label portal-rex--awaited)
                        (alist-get 'session portal-rex--awaited))
                    (alist-get 'block portal-rex--awaited)
                    (alist-get 'server portal-rex--awaited)
                    why
                    "Once Emacs connects to the server, this buffer becomes the block's.")))
  (set-buffer-modified-p nil)
  (goto-char (point-min)))

(defun portal-rex--placeholders (&optional socket)
  "Return the placeholders, or those of the Rex server on SOCKET."
  (cl-remove-if-not
   (lambda (buffer)
     (when-let* ((record (buffer-local-value 'portal-rex--awaited buffer)))
       (or (null socket) (equal (portal-rex--record-socket record) socket))))
   (buffer-list)))

(defun portal-rex--placeholder (connection block-id)
  "Return the placeholder of the block BLOCK-ID on CONNECTION's server, or nil."
  (seq-find (lambda (buffer)
              (equal (alist-get 'block (buffer-local-value 'portal-rex--awaited buffer)) block-id))
            (portal-rex--placeholders (portal-rex-connection-socket connection))))

(defun portal-rex--keep-name ()
  "Keep the current block's buffer's restored name, unless its labels moved.
The buffer has the name it was saved with, as a placeholder's or as the
desktop gave it, which is how saved windows and tabs find it, as they
find a file's buffer.  A block relabelled meanwhile takes its own name,
as a block's buffer always does; like a file renamed while Emacs was
not running, a saved window that has not shown it yet does not find it."
  (let ((plain (portal-rex--buffer-name portal-rex-block-connection portal-rex-session-id
                                        portal-rex--block-label)))
    (unless (string-match-p (concat "\\`" (regexp-quote plain) "\\(?:<[0-9]+>\\)?\\'")
                            (buffer-name))
      (rename-buffer plain t))))

(defun portal-rex--give-up (connection predicate)
  "Kill the placeholders of CONNECTION's server whose records satisfy PREDICATE.
They wait for blocks the server does not have, which have closed: once
closed, a block's ID is never used again.  What they stood for is said."
  (dolist (buffer (portal-rex--placeholders (portal-rex-connection-socket connection)))
    (let ((record (buffer-local-value 'portal-rex--awaited buffer)))
      (when (funcall predicate record)
        (portal-rex--note-unrestored
         (if (gethash (alist-get 'block record) (portal-rex-connection-blocks connection))
             "its buffer was killed; it gets one when Emacs next connects"
           "it has closed")
         (portal-rex--record-name record))
        (kill-buffer buffer)))))

(defun portal-rex--still-waiting (server why)
  "Make the placeholders of SERVER say WHY Emacs could not connect to it.
They wait on, and what could not be restored is said."
  (let ((waiting (seq-filter (lambda (buffer)
                               (equal (alist-get 'server (buffer-local-value 'portal-rex--awaited
                                                                             buffer))
                                      server))
                             (portal-rex--placeholders))))
    (dolist (buffer waiting)
      (with-current-buffer buffer (portal-rex--placeholder-says why)))
    (apply #'portal-rex--note-unrestored why
           (mapcar (lambda (buffer)
                     (portal-rex--record-name (buffer-local-value 'portal-rex--awaited buffer)))
                   waiting))))

(defun portal-rex--note-unrestored (why &rest names)
  "Note that the blocks NAMES could not be restored, because of WHY.
Without NAMES, WHY says what failed.  Everything noted before Emacs is
next idle is said at once, in one message."
  (if-let* ((noted (assoc why portal-rex--unrestored)))
      (setcdr noted (append (cdr noted) names))
    (push (cons why names) portal-rex--unrestored))
  (unless portal-rex--report-timer
    (setq portal-rex--report-timer (run-at-time 0 nil #'portal-rex--report-unrestored))))

(defun portal-rex--report-unrestored ()
  "Say, in one message, what could not be restored since it was last said."
  (when (timerp portal-rex--report-timer) (cancel-timer portal-rex--report-timer))
  (setq portal-rex--report-timer nil)
  (when portal-rex--unrestored
    (message "%s"
             (mapconcat (lambda (noted)
                          (if (cdr noted)
                              (format "Could not restore Rex %s %s: %s"
                                      (if (cddr noted) "blocks" "block")
                                      (string-join (cdr noted) ", ") (car noted))
                            (car noted)))
                        (reverse portal-rex--unrestored) "; "))
    (setq portal-rex--unrestored nil)))

;;;; Connecting to restore

(defun portal-rex--restore-soon ()
  "Connect, once Emacs is idle, to the servers placeholders wait for."
  (unless portal-rex--restore-timer
    (setq portal-rex--restore-timer (run-at-time 0 nil #'portal-rex--restore))))

(defun portal-rex--restore ()
  "Start connecting to each server that placeholders wait for, without waiting.
This Mac's server too, when `portal-rex-connect-at-startup' says so."
  (when (timerp portal-rex--restore-timer) (cancel-timer portal-rex--restore-timer))
  (setq portal-rex--restore-timer nil)
  (let (servers)
    (dolist (buffer (portal-rex--placeholders))
      (cl-pushnew (alist-get 'server (buffer-local-value 'portal-rex--awaited buffer)) servers
                  :test #'equal))
    (when portal-rex-connect-at-startup
      (cl-pushnew (abbreviate-file-name (expand-file-name portal-rex-socket)) servers
                  :test #'equal))
    (dolist (server (nreverse servers))
      (condition-case failure
          (portal-rex--open-soon
           (portal-rex--server-socket server)
           (lambda (connection why)
             (cond
              ((null connection) (portal-rex--still-waiting server why))
              ;; Connected, with blocks not listed in time: they come when
              ;; the server answers.
              ((seq-some (lambda (buffer)
                           (equal (alist-get 'server (buffer-local-value 'portal-rex--awaited
                                                                         buffer))
                                  server))
                         (portal-rex--placeholders))
               (portal-rex--still-waiting
                server (format "The Rex server at %s has not listed its blocks within %s seconds; each comes when it does"
                               server portal-rex-timeout))))))
        (user-error (portal-rex--still-waiting server (cadr failure)))))))

;; In the autoloads, so that the option alone is enough: Portal is not
;; loaded unless it is set.  A desktop's placeholders connect by themselves.
;;;###autoload
(progn
  (defun portal-rex-at-startup ()
    "Connect to this machine's Rex server, if the user asked for that.
The option is `portal-rex-connect-at-startup'.  On `emacs-startup-hook'.
Emacs does not wait for the server."
    (when (bound-and-true-p portal-rex-connect-at-startup)
      (require 'portal-rex)
      (portal-rex--restore-soon)))
  (add-hook 'emacs-startup-hook #'portal-rex-at-startup))

;;;; Bookmarks

(defun portal-rex-bookmark-make-record ()
  "Return a bookmark record for the current buffer's Rex block.
It names the block's server and ID, which last, and the labels, which
only show what it is.  `portal-rex-bookmark-jump' jumps to it."
  (let ((record (or (portal-rex--block-record) (user-error "Not the buffer of a Rex block"))))
    `(,(concat "rex: " (portal-rex--record-name record))
      ,@record
      (handler . portal-rex-bookmark-jump))))

;;;###autoload
(defun portal-rex-bookmark-jump (bookmark)
  "Make the buffer of BOOKMARK's Rex block current, connecting if need be.
The caller shows it, as `bookmark-jump' does.  A block that has closed,
a server that is not running and one on another machine each say so."
  (set-buffer (portal-rex--find-block
               (mapcar (lambda (key) (cons key (bookmark-prop-get bookmark key)))
                       '(server block session block-label session-label)))))
(put 'portal-rex-bookmark-jump 'bookmark-handler-type "Rex")

(defun portal-rex--find-block (record)
  "Return the buffer of RECORD's block, connecting to its server if need be.
Signal a `user-error' saying why there is none."
  (unless (portal-rex--record-p record)
    (user-error "Not a Rex block's record"))
  (let* ((connection (portal-rex-connect (portal-rex--server-socket (alist-get 'server record))))
         (block-id (alist-get 'block record)))
    (or (portal-rex-block-buffer connection block-id)
        (user-error (if (gethash block-id (portal-rex-connection-blocks connection))
                        "Rex block %s still runs, but its buffer was killed; it gets one when Emacs next connects"
                      "Rex block %s has closed: it is gone from the server at %s")
                    (portal-rex--record-name record) (portal-rex--named connection)))))

;;;; The desktop

(defvar desktop-delay-hook)
(defvar desktop-clear-preserve-buffers)

(defun portal-rex--desktop-named ()
  "Give the blocks' buffers the desktop renamed their own names back.
The desktop names each buffer it restores as it was saved; a block
relabelled since takes its labels' name again.  On `desktop-delay-hook',
which runs once the desktop has restored its buffers, or one buffer
lazily."
  (dolist (buffer (portal-rex-buffers))
    (with-current-buffer buffer (portal-rex--keep-name)))
  (dolist (connection portal-rex--connections)
    (seq-doseq (session (portal-rex-connection-sessions connection))
      (portal-rex--untangle-names connection (plist-get session :session_id)))))

(defun portal-rex--desktop-record (_directory)
  "Return what the desktop saves of the current buffer: its block's record.
The value of `desktop-save-buffer' in a block's buffer and a placeholder."
  (portal-rex--block-record))

;;;###autoload
(defun portal-rex-desktop-restore (_file name record)
  "Restore the buffer called NAME of RECORD's Rex block, from a desktop.
The block's buffer, when Emacs is connected to its server; otherwise a
placeholder that becomes the block's buffer once Emacs has connected,
which it starts doing once idle.  Restoring never waits for a server."
  (when (portal-rex--record-p record)
    (let* ((socket (portal-rex--record-socket record))
           (connection (and socket (cl-find socket (portal-rex-connections)
                                            :key #'portal-rex-connection-socket :test #'equal))))
      (cond
       ;; One kept through `desktop-clear', as by `desktop-revert', which
       ;; tries its server again.
       ((when-let* ((kept (seq-find (lambda (buffer)
                                      (equal (alist-get 'block (buffer-local-value
                                                                'portal-rex--awaited buffer))
                                             (alist-get 'block record)))
                                    (portal-rex--placeholders socket))))
          (portal-rex--restore-soon)
          kept))
       ((null connection)
        (portal-rex--restore-soon)
        (portal-rex--make-placeholder name record "Emacs has not connected to its server yet."))
       ((when-let* ((buffer (portal-rex-block-buffer connection (alist-get 'block record))))
          ;; The desktop renames it to NAME, as it was saved; then it takes
          ;; its own back if its labels moved.
          (add-hook 'desktop-delay-hook #'portal-rex--desktop-named)
          buffer))
       ;; Its session's blocks are still being listed.
       ((assoc (alist-get 'session record) (portal-rex-connection-lists connection))
        (portal-rex--make-placeholder name record "Emacs is asking its server for it."))
       (t (portal-rex--note-unrestored "it has closed" (portal-rex--record-name record))
          nil)))))

;;;###autoload
(with-eval-after-load 'desktop
  (dolist (mode '(portal-terminal-mode portal-rex-placeholder-mode))
    (add-to-list 'desktop-buffer-mode-handlers (cons mode #'portal-rex-desktop-restore))))

;; `desktop-revert' and `desktop-change-dir' kill every buffer first, which
;; would end blocks: their buffers, and placeholders, are kept, and the
;; desktop then finds them.
(with-eval-after-load 'desktop
  (add-to-list 'desktop-clear-preserve-buffers "\\*rex: .*"))

;; Portal's major modes turn it on: a placeholder needs no keyboard light.
(with-eval-after-load 'desktop
  (add-to-list 'desktop-minor-mode-table '(portal-input-mode nil)))

;;; Sessions and terminals from Emacs

;; The primitives of changing what a server has: sessions made, renamed and
;; destroyed, a program started in a terminal in a session, a block
;; relabelled through `portal-terminal-rename'.  Portal
;; decides nothing about what a session is for: which session a new
;; terminal joins is `portal-rex-session-function''s, the user's to set.
;; Each command changes the server and lets the buffers follow it as they
;; follow any client's change, waiting for the server's events so that the
;; change is there in Emacs when the command returns.

(defcustom portal-rex-session-function #'portal-rex-session-default
  "Function that returns the session a new Rex terminal starts in.
`portal-rex-new-terminal' calls it with the connection to the server,
in the buffer it was started from, and starts the terminal in the
session whose ID it returns.  It may create the session, with
`portal-rex-session-create', and may prompt.

The default, `portal-rex-session-default', takes the current buffer's
session when that buffer is a block's, and otherwise reads one.  The
Rex guide, docs/rex.md, has a function that gives each project a
session named after it."
  :type 'function)

(defun portal-rex--command-connection ()
  "Return the connection a command means.
That of the current buffer's block, else the only connection, else one
read from the minibuffer."
  (if (and portal-rex-block-connection (portal-rex-live-p portal-rex-block-connection))
      portal-rex-block-connection
    (portal-rex--read-connection "Rex server: ")))

(defun portal-rex--ask (connection what method &optional payload)
  "Return what METHOD with PAYLOAD gives on CONNECTION's server, for a command.
A call the server refuses is a `user-error' saying WHAT could not be
done, with the server's own words, such as at a limit of its."
  (condition-case failure
      (portal-rex-call connection method payload)
    (portal-rex-error
     (user-error "%s: %s" what (or (plist-get (nth 2 failure) :message) (cadr failure))))))

(defun portal-rex--session-name (connection session-id)
  "Return the session SESSION-ID of CONNECTION as a message names it."
  (or (portal-rex--session-label connection session-id) session-id))

(defun portal-rex-find-session (connection label)
  "Return the ID of the first of CONNECTION's sessions labelled LABEL, or nil.
The server lets sessions share a label, and keeps them in its own order."
  (plist-get (seq-find (lambda (session) (equal (plist-get session :label) label))
                       (portal-rex-connection-sessions (portal-rex--connection connection)))
             :session_id))

(defun portal-rex--session-choices (connection)
  "Return CONNECTION's sessions as completion choices, (NAME . SESSION-ID).
A session's name is its label.  Where names would be the same, as when
sessions share a label, each of them is followed by its session's ID,
until every name is one session's alone."
  (let* ((sessions (append (portal-rex-connection-sessions connection) nil))
         (choices (mapcar (lambda (session)
                            (list (plist-get session :label) (plist-get session :session_id)))
                          sessions))
         same)
    ;; A name followed by its ID ends unlike any other so followed, so one
    ;; round more settles a label that reads like another's name.
    (while (setq same (cl-remove-if-not
                       (lambda (choice)
                         (and (not (nth 2 choice))
                              (> (cl-count (car choice) choices :key #'car :test #'equal) 1)))
                       choices))
      (dolist (choice same)
        (setcar choice (format "%s (%s)" (car choice) (cadr choice)))
        (setcdr (cdr choice) (list t))))
    (mapcar (lambda (choice) (cons (car choice) (cadr choice))) choices)))

(defun portal-rex--read-session (connection prompt &optional except)
  "Read one of CONNECTION's sessions with PROMPT, and return its ID.
Omit EXCEPT.  The current buffer's session, if offered, is the default."
  (let* ((choices (or (cl-remove except (portal-rex--session-choices connection)
                                 :key #'cdr :test #'equal)
                      (user-error "The Rex server at %s has no %ssessions"
                                  (portal-rex--named connection) (if except "other " ""))))
         (default (and (eq portal-rex-block-connection connection)
                       (car (rassoc portal-rex-session-id choices))))
         (name (completing-read (format-prompt prompt default) choices nil t nil nil default)))
    (or (cdr (assoc name choices))
        (user-error "No Rex session is called %s" name))))

(defun portal-rex-session-default (connection)
  "Return the session a new terminal on CONNECTION's server starts in.
The current buffer's session when that buffer is a block's on that
server.  Otherwise one read from the minibuffer, completing over the
server's sessions: a name that none has creates a session with it."
  (if (and (eq portal-rex-block-connection connection) portal-rex-session-id)
      portal-rex-session-id
    (let* ((choices (portal-rex--session-choices connection))
           (name (string-trim (completing-read "Rex session for the terminal (a new name creates one): "
                                               choices))))
      (cond
       ((string-empty-p name) (user-error "Name a Rex session for the terminal"))
       ((cdr (assoc name choices)))
       ((portal-rex-find-session connection name))
       (t (portal-rex-session-create connection name))))))

;;;###autoload
(defun portal-rex-session-create (connection label)
  "Create a session called LABEL on CONNECTION's Rex server, and return its ID.
CONNECTION is nil for the only one.  An empty or nil LABEL lets the
server choose one, such as quiet-meadow.  The session starts empty; it
is among the connection's sessions when this returns.  The server lets
two sessions share a label."
  (interactive
   (list (portal-rex--command-connection)
         (read-string "New Rex session's label (empty for one the server chooses): ")))
  (let* ((connection (portal-rex--connection connection))
         (label (and label (string-trim label)))
         (id (plist-get (portal-rex--ask connection "Cannot create a Rex session" "session.create"
                                         (and label (not (string-empty-p label))
                                              (list :label label)))
                        :session_id)))
    (unless (stringp id)
      (user-error "Cannot create a Rex session: the server gave no session ID"))
    ;; Its event usually comes before the answer; if it has not, wait.
    (unless (portal-rex--await connection (lambda () (portal-rex--session connection id))
                               portal-rex-timeout)
      (portal-rex--label-session connection id (or label "")))
    (when (called-interactively-p 'any)
      (message "Created Rex session %s" (portal-rex--session-name connection id)))
    id))

;;;###autoload
(defun portal-rex-session-rename (connection session-id label)
  "Call the session SESSION-ID on CONNECTION's Rex server LABEL.
Interactively, read the session, by default the current buffer's, and
its new label.  The session's buffers are renamed as the server says it
has changed.  An empty LABEL gives back the label the server chose when
it made the session."
  (interactive
   (let* ((connection (portal-rex--command-connection))
          (session-id (portal-rex--read-session connection "Rename Rex session")))
     (list connection session-id
           (read-string (format "Rename Rex session %s to: "
                                (portal-rex--session-name connection session-id))
                        (portal-rex--session-label connection session-id)))))
  (let ((connection (portal-rex--connection connection)))
    (portal-rex--ask connection
                     (format "Cannot rename Rex session %s"
                             (portal-rex--session-name connection session-id))
                     "session.set_label" (list :session_id session-id :label (or label "")))
    ;; Its event usually comes before the answer, and the session has its
    ;; label by now; if it has not, or the server chose the label, ask.
    (unless (and label (not (string-empty-p (string-trim label)))
                 (equal (portal-rex--session-label connection session-id) (string-trim label)))
      (portal-rex--follow-session-label connection session-id))
    nil))

(defun portal-rex--follow-session-label (connection session-id)
  "Call the session SESSION-ID of CONNECTION what its server calls it now.
The event of a new label may come after the answer to the call that set
it, as a real server's sometimes does: this asks for the server's
sessions, and renames the session's buffers as the event will.  A server
that does not say changes nothing, and the event still comes."
  (when-let* ((listed (condition-case nil
                          (portal-rex-call connection "session.list")
                        (portal-rex-error nil)))
              (session (seq-find (lambda (known) (equal (plist-get known :session_id) session-id))
                                 (plist-get listed :sessions)))
              (label (plist-get session :label))
              ((stringp label))
              ((not (equal label (portal-rex--session-label connection session-id)))))
    (portal-rex--label-session connection session-id label)
    (mapc #'portal-rex--rename-buffer (portal-rex-buffers connection session-id))))

;;;###autoload
(defun portal-rex-session-destroy (connection session-id &optional confirm)
  "Destroy the session SESSION-ID on CONNECTION's Rex server, ending its blocks.
Every program in the session ends, as when a terminal window closes, and
its blocks' buffers are killed.  With CONFIRM, as interactively, ask
first, naming how many blocks will end.  Interactively, read the
session, by default the current buffer's.  Return non-nil if the session
was destroyed."
  (interactive
   (let ((connection (portal-rex--command-connection)))
     (list connection (portal-rex--read-session connection "Destroy Rex session") t)))
  (let* ((connection (portal-rex--connection connection))
         (name (portal-rex--session-name connection session-id)))
    (when (or (not confirm)
              (let ((count (length (plist-get (portal-rex--ask connection
                                                               (format "Cannot destroy Rex session %s" name)
                                                               "session.list_blocks"
                                                               (list :session_id session-id))
                                              :blocks))))
                (yes-or-no-p (format "Destroy Rex session %s%s? " name
                                     (pcase count
                                       (0 ", which has no blocks")
                                       (1 " and end its one block")
                                       (_ (format " and end its %d blocks" count)))))))
      (portal-rex--ask connection (format "Cannot destroy Rex session %s" name)
                       "session.destroy" (list :session_id session-id))
      ;; The server answers once the session has gone, and its events say so.
      (portal-rex--await connection (lambda () (not (portal-rex--session connection session-id)))
                         portal-rex-timeout)
      (when confirm (message "Destroyed Rex session %s" name))
      t)))

(defun portal-rex--blocks-listed (connection session-id)
  "Ask CONNECTION's server for SESSION-ID's blocks, and wait for the answer.
Its buffers then match what the server says, names included."
  (portal-rex--list-blocks connection session-id)
  (portal-rex--await connection
                     (lambda () (not (assoc session-id (portal-rex-connection-lists connection))))
                     portal-rex-timeout))

;;;###autoload
(defun portal-rex-start (connection session-id directory &optional program arguments label)
  "Start PROGRAM with ARGUMENTS in a new terminal in session SESSION-ID.
The session is one of CONNECTION's server, nil for the only one, and the
terminal starts in DIRECTORY.  Return its buffer, which no window shows
yet: this changes no window, and the caller shows the buffer where it
wants it, or leaves the program to run unseen.

Without PROGRAM, start the user's shell.  PROGRAM is a string and
ARGUMENTS a sequence of strings, which reach the program unchanged.  The
server runs PROGRAM through the user's login shell, so it is found on the
PATH that shell's startup files set, and reports a missing one inside the
terminal.  LABEL labels the block, and so names its buffer
*rex: SESSION/LABEL*; without it the server chooses a label.

The block has a window of its own in the session, a tab in Rex's app,
which does not become the session's active one.  The buffer is in
DIRECTORY and in its project, as a terminal started there is.  When the
server refuses, a `user-error' says so in the server's words.
`portal-rex-call' with \"session.new_window\" takes every option the
server has."
  (let* ((connection (portal-rex--connection connection))
         (directory (file-name-as-directory (expand-file-name directory)))
         (name (portal-rex--session-name connection session-id))
         (text (lambda (value) (and (stringp value) (not (string-search "\0" value)))))
         result block-id buffer)
    (when (file-remote-p directory)
      (user-error "Start a Rex terminal in a local directory, not %s" directory))
    (unless (and (or (null program) (and (funcall text program) (not (string-empty-p program))))
                 (sequencep arguments) (seq-every-p text arguments)
                 (or program (seq-empty-p arguments))
                 (or (null label) (funcall text label)))
      (user-error "A Rex terminal's program, arguments and label must be strings without NUL"))
    (setq result (portal-rex--ask
                  connection (format "Cannot start a terminal in Rex session %s" name)
                  "session.new_window"
                  (list :session_id session-id
                        :layout (list :block
                                      (append
                                       (list :flavor "com.superlogical.terminal.shell")
                                       (and label (not (string-empty-p label)) (list :label label))
                                       (list :options
                                             (append
                                              (list :cwd (directory-file-name directory))
                                              (and program
                                                   (list :command
                                                         (vconcat (list program) arguments)))))))
                        :focus :false))
          block-id (let ((ids (plist-get result :block_ids)))
                     (and (vectorp ids) (> (length ids) 0) (aref ids 0))))
    (unless (stringp block-id)
      (user-error "Started a terminal in Rex session %s, but the server gave no block ID" name))
    ;; Its buffer comes as any block's does, once the server has listed it.
    (unless (portal-rex-block-buffer connection block-id)
      (portal-rex--blocks-listed connection session-id))
    (setq buffer (or (portal-rex-block-buffer connection block-id)
                     (user-error "Started block %s in Rex session %s, but its buffer has not come"
                                 block-id name)))
    ;; It starts as a terminal started there does: in that directory, and
    ;; in its project, which the shell changing directory never changes.
    (with-current-buffer buffer
      (setq default-directory directory
            list-buffers-directory directory
            portal-terminal--directory directory
            portal-terminal--project (portal-project-root directory)))
    buffer))

;;;###autoload
(defun portal-rex-new-terminal (connection session-id &optional directory)
  "Start a shell in a new terminal in session SESSION-ID of CONNECTION's server.
The shell starts in DIRECTORY, by default `default-directory'.  Show the
terminal's buffer in the selected window, and return it.

Interactively, the server is the current buffer's block's, or the only
one, or one read, and the session is the one `portal-rex-session-function'
returns.  The block has a window of its own in the session, a tab in
Rex's app, which does not become the session's active one.
`portal-rex-start' starts a terminal without showing it, and a program
in one."
  (interactive
   (let ((connection (portal-rex--command-connection)))
     (list connection (funcall portal-rex-session-function connection))))
  (let ((buffer (portal-rex-start connection session-id (or directory default-directory))))
    (pop-to-buffer-same-window buffer)
    ;; A graphical Emacs opens the block's view as it shows the buffer.
    (when (display-graphic-p)
      (redisplay t)
      (when (buffer-local-value 'portal-view--target buffer)
        (with-current-buffer buffer (portal-terminal-focus))))
    buffer))

(defun portal-rex--this-block ()
  "Return the connection of the current buffer's Rex block, or signal why not."
  (cond
   ((not portal-rex-block-connection) (user-error "Not the buffer of a Rex block"))
   ((not (portal-rex-live-p portal-rex-block-connection))
    (user-error "The Rex server of this block is not connected"))
   (t portal-rex-block-connection)))

(defun portal-rex--cli ()
  "Find the configured Rex CLI, or explain how to set it."
  (or (executable-find portal-rex-executable)
      (and (eq system-type 'darwin) (equal portal-rex-executable "rex")
           ;; GUI Emacs need not inherit the path set up by a login shell.
           (seq-some (lambda (path) (executable-find (expand-file-name path)))
                     '("~/Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app/Contents/MacOS/rex"
                       "/Applications/Rex Server.app/Contents/MacOS/rex")))
      (user-error "Cannot find Rex CLI %s; set portal-rex-executable to its full path"
                  portal-rex-executable)))

(defun portal-rex--transfer-window (connection source window destination)
  "Transfer WINDOW from SOURCE to DESTINATION on CONNECTION's server.
Use the CLI: transfer_window needs revision 22, but the persistent event
and stream connection speaks revision 12.  Name the exact socket and IDs."
  (let ((default-directory (file-name-directory (portal-rex-connection-socket connection)))
        (program (portal-rex--cli)))
    (with-temp-buffer
      (let ((status (call-process program nil '(t t) nil
                                  "-S" (concat "unix://" (portal-rex-connection-socket connection))
                                  "--autostart=false" "api" "call" "session.transfer_window"
                                  (json-serialize (list :session_id source :window_id window
                                                        :to_session_id destination)))))
        (unless (eql status 0)
          (user-error "Cannot move Rex block: %s" (string-trim (buffer-string))))))))

;;;###autoload
(defun portal-rex-move-block (destination)
  "Move this buffer's Rex block to session DESTINATION on the same server.
Interactively, choose another existing session.  Rex transfers a window,
not a split: the block must have its own Rex window.  Its program keeps
running, and the same buffer shows it in the new session."
  (interactive (list (portal-rex--read-session (portal-rex--this-block) "Move block to Rex session"
                                              portal-rex-session-id)))
  (let* ((connection (portal-rex--this-block))
         (source portal-rex-session-id)
         (block portal-rex-block-id)
         (buffer (current-buffer)))
    (when (equal destination source) (user-error "Block is already in that session"))
    (unless (portal-rex--session connection destination) (user-error "Unknown destination session"))
    (let* ((blocks (plist-get (portal-rex--ask connection "Cannot locate the block" "session.list_blocks"
                                               (list :session_id source)) :blocks))
           (window-of (lambda (entry) (plist-get entry :window_id)))
           (entry (seq-find (lambda (entry) (equal block (plist-get entry :block_id))) blocks))
           (window (funcall window-of entry)))
      (unless (stringp window) (user-error "Block has no Rex window to move"))
      (unless (= 1 (cl-count window blocks :key window-of :test #'equal))
        (user-error "Block shares its Rex window; moving it would move other blocks"))
      (unless (buffer-live-p buffer) (user-error "Block closed before it could move"))
      (portal-rex--transfer-window connection source window destination)
      (unless (buffer-live-p buffer) (user-error "Moved the block, but its original buffer closed"))
      ;; Its old stream ends at the transfer.  Keep the buffer (including
      ;; its project and its windows), but attach its view through DESTINATION.
      (let ((pane (or portal-view--window (get-buffer-window (current-buffer) t)))
            (had-view portal-view--target))
        (setq portal-rex-session-id destination)
        (portal-view-close)
        (setq portal-rex--show-failure nil
              portal-rex--failed-shows (delq (current-buffer) portal-rex--failed-shows))
        (portal-rex--rename-buffer (current-buffer))
        (portal-rex--blocks-listed connection destination)
        (when (and (buffer-live-p buffer) (display-graphic-p) (or had-view (window-live-p pane))
                   (not (buffer-local-value 'portal-view--target buffer)))
          (portal-rex--show buffer (if (window-live-p pane) pane (selected-window))))))))

(defun portal-rex--renamer (&optional label)
  "Call this buffer's block LABEL on its server, for `portal-terminal-rename'.
The buffer's name follows, as it follows any change of the label.  An
empty LABEL gives the block a default label made from its ID.  Without
LABEL, return the block's label, to start from."
  (if (not label)
      portal-rex--block-label
    (let ((connection (portal-rex--this-block))
          (session-id portal-rex-session-id))
      (portal-rex--ask connection (format "Cannot rename Rex block %s" portal-rex--block-label)
                       "session.set_block_label"
                       (list :session_id session-id :block_id portal-rex-block-id :label label))
      ;; A block in a window is relabelled with an event, a detached one
      ;; without: either way, asking for the session's blocks renames it.
      (portal-rex--blocks-listed connection session-id)
      nil)))

(provide 'portal-rex)
;;; portal-rex.el ends here
