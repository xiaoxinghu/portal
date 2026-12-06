;;; portal-rex-tests.el --- Rex connections against the fake server -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;; Runs portal-rex.el on the real native module, whose message sockets need
;; no window, against test/fake-rex-server.py on sockets of its own: never
;; the user's Rex server.  PORTAL_TEST_BUILD names the build directory.
;; Batch Emacs runs no main run loop on macOS, and these tests connect no
;; record pipe, so the module's "rex ID" record never comes: they take
;; messages by waiting, as `portal-rex-call' does.  On Linux the module's
;; timers still fire while Emacs itself waits, as in `sleep-for': a lost
;; connection can come back under a test that does.
;; test/portal-rex-gui-tests.el covers the record, and
;; test/portal-rex-tests.c the core's own rules.  The real-server tier,
;; test/rex-server-gui.sh, runs the parity checks against a real server.

(require 'ert)
(require 'portal-fake-rex
         (expand-file-name "portal-fake-rex.el" (file-name-directory load-file-name)))

(let ((build (getenv "PORTAL_TEST_BUILD")))
  (unless build (error "Set PORTAL_TEST_BUILD to the build directory"))
  (module-load (expand-file-name (if (eq system-type 'darwin)
                                     "portal.bundle/Contents/MacOS/portal.dylib"
                                   "portal.so")
                                 build)))

(require 'portal-rex)
(require 'portal-rex-parity
         (expand-file-name "portal-rex-parity.el" (file-name-directory load-file-name)))

(defmacro portal-rex-tests--with (servers &rest body)
  "Run BODY with each symbol in SERVERS bound to a new fake Rex server.
Connections that BODY leaves are closed, and none may remain.  The echo
area announces no block's status unless BODY says so."
  (declare (indent 1))
  `(portal-fake-rex-with ,servers
     (let ((portal-rex-timeout 2)
           (portal-rex-event-functions nil)
           (portal-rex-status-announce nil))
       (should-not portal-rex--connections)
       (cl-letf (((symbol-function 'portal-view--load) #'ignore))
         (unwind-protect (progn ,@body)
           (mapc #'portal-rex-disconnect (copy-sequence portal-rex--connections))))
       (should-not portal-rex--connections)
       ;; No block's buffer outlives its connection.
       (should-not (cl-remove-if-not
                    (lambda (buffer) (buffer-local-value 'portal-rex-block-id buffer))
                    (buffer-list)))
       (should-not (memq #'portal-rex--disconnect-all kill-emacs-hook)))))

(defun portal-rex-tests--connect (server)
  "Connect to the fake SERVER and return the connection."
  (portal-rex-connect (portal-fake-rex-socket server)))

(defun portal-rex-tests--until (connection done)
  "Handle CONNECTION's messages until DONE returns non-nil; fail after 2 seconds."
  (should (portal-rex--await connection done 2)))

(defmacro portal-rex-tests--messages (&rest body)
  "Run BODY and return what it added to *Messages*."
  (declare (indent 0))
  `(let ((start (with-current-buffer (messages-buffer) (point-max)))
         (inhibit-message t))
     ,@body
     (with-current-buffer (messages-buffer)
       (buffer-substring-no-properties start (point-max)))))

(defun portal-rex-tests--failure (form)
  "Return the error plist of the `portal-rex-error' that calling FORM signals."
  (let ((data (should-error (funcall form) :type 'portal-rex-error)))
    (nth 2 data)))

(defun portal-rex-tests--event (name)
  "Return the fake's event NAME, as a command's argument."
  (list :type "session_created"
        :payload (list :session (list :session_id (concat "session:" name) :label name))))

(defun portal-rex-tests--labels (events)
  "Return the session labels of the session_created EVENTS, in order."
  (mapcar (lambda (event)
            (plist-get (plist-get (plist-get (plist-get event :payload) :payload) :session)
                       :label))
          events))

(ert-deftest portal-rex-connect-says-hello-and-attaches ()
  (portal-rex-tests--with (server)
    (portal-fake-rex-command server :sessions [(:session_id "session:a" :label "work")
                                               (:session_id "session:b" :label "çé 🚀")])
    (let ((connection (portal-rex-tests--connect server)))
      ;; One API revision, as both the oldest and the newest Portal speaks.
      (let ((hello (plist-get (portal-fake-rex-take server :hello) :hello)))
        (should (equal (plist-get hello :api_revision) 12))
        (should (equal (plist-get hello :api_min_revision) 12))
        (should (equal (plist-get (plist-get hello :client) :name) "Portal"))
        (should (stringp (plist-get (plist-get hello :client) :version))))
      (should (equal (portal-fake-rex-request server "session.attach_all")
                     '(:type "request" :id "1" :method "session.attach_all"
                       :payload (:event_scope "all"))))
      (should (portal-rex-live-p connection))
      (should (equal (portal-rex-connections) (list connection)))
      (should (equal (plist-get (portal-rex-connection-welcome connection) :api_revision) 12))
      (should (equal (portal-rex-connection-sessions connection)
                     [(:session_id "session:a" :label "work")
                      (:session_id "session:b" :label "çé 🚀")]))
      ;; Connecting again to the same server makes no second connection.
      (should (eq (portal-rex-tests--connect server) connection))
      (should (eq (portal-rex-connect (concat (portal-fake-rex-directory server) "/./s"))
                  connection))
      (portal-rex-disconnect connection)
      (should (equal (plist-get (portal-fake-rex-take server :disconnected) :code) 1000))
      (should-not (portal-rex-live-p connection))
      (should-not (portal-rex-connections))
      ;; Disconnecting twice is nothing.
      (portal-rex-disconnect connection))))

(ert-deftest portal-rex-a-block-whose-view-cannot-open-says-why ()
  ;; A window shows the buffer; graphical Emacs opens its terminal view
  ;; there (test/portal-rex-gui-tests.el).  Here no view can open.
  (portal-rex-tests--with (server)
    (portal-rex-tests--connect server)
    (save-window-excursion
      (let (opened)
        (cl-letf (((symbol-function 'portal--open)
                   (lambda (kind options)
                     (push (cons kind options) opened)
                     (error "No views here"))))
          (switch-to-buffer "*rex: fake/shell*")
          (with-current-buffer (get-buffer-create "*rex-tests-plain*")
            (switch-to-buffer-other-window (current-buffer)))
          (let ((said (portal-rex-tests--messages (portal-rex--show-shown))))
            (should (equal said "Cannot show Rex block shell: No views here\n")))
          ;; One fed terminal was asked for, for the block's buffer alone.
          (should (equal (mapcar #'car opened) '("terminal")))
          (should (eq (plist-get (cdar opened) :fed) t))
          (with-current-buffer "*rex: fake/shell*"
            (should-not portal-view--target)
            (should (string-search "Its screen could not be shown: No views here" (buffer-string)))
            (should (string-search "Showing the buffer again tries again." (buffer-string))))
          ;; Not again while a window still shows it.
          (portal-rex--show-shown)
          (should (= (length opened) 1))
          ;; Shown again later, it tries again.
          (set-window-buffer (get-buffer-window "*rex: fake/shell*") "*rex-tests-plain*")
          (portal-rex--show-shown)
          (set-window-buffer (selected-window) "*rex: fake/shell*")
          (ignore (portal-rex-tests--messages (portal-rex--show-shown)))
          (should (= (length opened) 2))))
      (kill-buffer "*rex-tests-plain*"))))

(ert-deftest portal-rex-fake-matches-a-real-server ()
  ;; The same checks run against a real server in the real-server tier.
  (portal-rex-tests--with (server)
    (portal-fake-rex-command server :screen '(:block:fake-1 "\e[H\e[2J$ fake screen, long enough"))
    (let ((connection (portal-rex-tests--connect server)))
      (portal-rex-parity-check connection)
      (portal-rex-parity-check-block connection "session:fake-1" "block:fake-1")
      (portal-rex-parity-check-owners connection (portal-fake-rex-socket server)
                                      "session:fake-1" "block:fake-1")
      (portal-rex-tests--idle server "block:fake-1")
      (portal-rex-parity-check-kill connection "session:fake-1" "block:fake-1"))))

(ert-deftest portal-rex-call-returns-the-result ()
  (portal-rex-tests--with (server)
    (let ((connection (portal-rex-tests--connect server)))
      (should (equal (portal-rex-call connection "session.list")
                     '(:sessions [(:session_id "session:fake-1" :label "fake")])))
      ;; nil names the one connection.
      (should (equal (plist-get (portal-rex-call nil "server.version") :rex_version)
                     "0.0.0-fake"))
      ;; Arguments reach the server as JSON, and every JSON value comes back.
      (portal-fake-rex-command server :result "session.set_label"
                               :payload '(:revision 42 :none :null :off :false :on t
                                          :empty [] :object nil :ratio 1.5
                                          :list [1 "two" (:three 3)]))
      (should (equal (portal-rex-call connection "session.set_label"
                                      '(:session_id "session:a" :label "naïve \"api\" 🚀"))
                     '(:revision 42 :none :null :off :false :on t :empty [] :object nil
                       :ratio 1.5 :list [1 "two" (:three 3)])))
      (should (equal (plist-get (portal-fake-rex-request server "session.set_label") :payload)
                     '(:session_id "session:a" :label "naïve \"api\" 🚀"))))))

(ert-deftest portal-rex-call-signals-the-servers-error ()
  (portal-rex-tests--with (server)
    (let ((connection (portal-rex-tests--connect server))
          (portal-rex-timeout 30)
          (started (float-time)))
      ;; A method the server lacks is an error from the server, not a wait.
      (should (equal (portal-rex-tests--failure
                      (lambda () (portal-rex-call connection "no.such_method")))
                     '(:code "method_not_found"
                       :message "netapi: no handler for method \"no.such_method\""
                       :status 404)))
      (should (equal (portal-rex-tests--failure
                      (lambda () (portal-rex-call connection "session.attach_all"
                                                  '(:event_scope "bogus"))))
                     '(:code "bad_request"
                       :message "session.attach_all request: event_scope must be \"all\" or \"session\""
                       :status 400)))
      (should (< (- (float-time) started) 5))
      (should (equal (cadr (should-error (portal-rex-call connection "no.such_method")
                                         :type 'portal-rex-error))
                     "no.such_method: netapi: no handler for method \"no.such_method\""))
      ;; The connection is as good as before.
      (should (portal-rex-call connection "session.list")))))

(ert-deftest portal-rex-call-async-answers-in-order ()
  (portal-rex-tests--with (server)
    (let ((connection (portal-rex-tests--connect server)) answers)
      (dolist (method '("session.list" "no.such_method" "server.version"))
        (should-not (portal-rex-call-async connection method nil
                                           (lambda (result failure)
                                             (push (list method result failure) answers)))))
      (should-not answers)
      (portal-rex-tests--until connection (lambda () (= (length answers) 3)))
      (pcase-let ((`((,first ,sessions nil) (,second nil ,failure) (,third ,version nil))
                   (reverse answers)))
        (should (equal (list first second third)
                       '("session.list" "no.such_method" "server.version")))
        (should (plist-get sessions :sessions))
        (should (equal (plist-get failure :code) "method_not_found"))
        (should (plist-get version :rex_version)))
      ;; A callback that fails stops nothing after it.
      (let (reached)
        (portal-rex-call-async connection "session.list" nil (lambda (&rest _) (error "Boom")))
        (portal-rex-call-async connection "session.list" nil (lambda (&rest _) (setq reached t)))
        (let ((inhibit-message t))
          (portal-rex-tests--until connection (lambda () reached)))))))

(ert-deftest portal-rex-call-gives-up-after-its-timeout ()
  (portal-rex-tests--with (server)
    (let ((connection (portal-rex-tests--connect server))
          (started (float-time))
          late)
      (portal-fake-rex-command server :silent "session.view")
      (should (equal (portal-rex-tests--failure
                      (lambda () (portal-rex-call connection "session.view" nil 0.2)))
                     '(:code "portal_timeout" :message "no answer within 0.2 seconds")))
      (should (< 0.15 (- (float-time) started) 1.5))
      ;; An answer that comes after the caller gave up reaches no one, and
      ;; later calls get their own.
      (portal-fake-rex-command server :hold "session.list_blocks")
      (should-error (portal-rex-call connection "session.list_blocks" nil 0.1)
                    :type 'portal-rex-error)
      (portal-rex-call-async connection "session.list" nil (lambda (&rest _) (setq late t)))
      (portal-fake-rex-command server :release "session.list_blocks")
      (portal-rex-tests--until connection (lambda () late))
      (should (portal-rex-call connection "session.list"))
      (should-not (portal-rex-connection-calls connection))
      ;; A quit while it waits leaves no one waiting either.
      (cl-letf (((symbol-function 'portal--rex-wait) (lambda (&rest _) (signal 'quit nil))))
        (should (eq (condition-case nil (portal-rex-call connection "session.view")
                      (quit 'quit))
                    'quit)))
      (should-not (portal-rex-connection-calls connection))
      (should (portal-rex-call connection "session.list")))))

(ert-deftest portal-rex-events-reach-the-hook-in-order ()
  (portal-rex-tests--with (server)
    (let* ((connection (portal-rex-tests--connect server))
           seen
           (portal-rex-event-functions
            (list (lambda (from event) (push (cons from event) seen)))))
      (dolist (name '("one" "two" "three"))
        (portal-fake-rex-command server :event (portal-rex-tests--event name)))
      (portal-rex-tests--until connection (lambda () (= (length seen) 3)))
      (let ((events (mapcar #'cdr (reverse seen))))
        (should (equal (mapcar #'car seen) (list connection connection connection)))
        (should (equal (mapcar (lambda (event) (plist-get event :seq)) events) '(1 2 3)))
        (should (equal (portal-rex-tests--labels events) '("one" "two" "three")))
        (should (equal (car events)
                       '(:type "event" :seq 1
                         :payload (:type "session_created"
                                   :payload (:session (:session_id "session:one"
                                                       :label "one")))))))
      ;; Events that arrive while a call waits run before its answer, and
      ;; the call's response says how far the server had got.
      (setq seen nil)
      (portal-fake-rex-command server :hold "session.list")
      (portal-fake-rex-command server :after "session.list"
                               :then [(:event (:type "four" :payload nil))
                                      (:event (:type "five" :payload nil))
                                      (:release "session.list")])
      (let ((order nil))
        (setq portal-rex-event-functions
              (list (lambda (_from event)
                      (push (plist-get (plist-get event :payload) :type) order))))
        (should (portal-rex-call connection "session.list"))
        (push "answered" order)
        (should (equal (reverse order) '("four" "five" "answered"))))
      ;; A hook function that fails loses its event and no other.
      (let (after)
        (setq portal-rex-event-functions
              (list (lambda (_from event)
                      (if (equal (plist-get (plist-get event :payload) :type) "bad")
                          (error "Boom")
                        (setq after t)))))
        (portal-fake-rex-command server :event '(:type "bad"))
        (portal-fake-rex-command server :event '(:type "good"))
        (let ((inhibit-message t))
          (portal-rex-tests--until connection (lambda () after)))))))

(ert-deftest portal-rex-connect-orders-events-around-the-sessions ()
  ;; The sessions a connection starts with are as they were at the seq of the
  ;; server's answer.  An event up to that seq is in them already; a later
  ;; one counts even when it arrived before the answer.
  (portal-rex-tests--with (server)
    (let* (seen
           (portal-rex-event-functions (list (lambda (_from event) (push event seen)))))
      (portal-fake-rex-command server :hold "session.attach_all")
      (portal-fake-rex-command server :after "session.attach_all"
                               :then (vector (list :event (portal-rex-tests--event "before"))
                                             '(:stamp "session.attach_all")
                                             (list :event (portal-rex-tests--event "between"))
                                             '(:release "session.attach_all")))
      (let ((connection (portal-rex-tests--connect server)))
        (should (equal (portal-rex-tests--labels (reverse seen)) '("between")))
        (portal-fake-rex-command server :event (portal-rex-tests--event "after"))
        (portal-rex-tests--until connection (lambda () (= (length seen) 2)))
        (should (equal (portal-rex-tests--labels (reverse seen)) '("between" "after")))
        (should (equal (mapcar (lambda (event) (plist-get event :seq)) (reverse seen))
                       '(2 3)))))))

(ert-deftest portal-rex-connect-keeps-order-when-a-handler-calls ()
  ;; A handler of the first event that overtook the sessions calls the server
  ;; and waits; an event arrives meanwhile.  The second overtaking event
  ;; still comes before it.
  (portal-rex-tests--with (server)
    (let* (seen
           (portal-rex-event-functions
            (list (lambda (from event)
                    (push (plist-get (plist-get event :payload) :type) seen)
                    (when (equal (car seen) "first")
                      (should (portal-rex-call from "session.list")))))))
      (portal-fake-rex-command server :hold "session.attach_all")
      (portal-fake-rex-command server :after "session.attach_all"
                               :then [(:event (:type "first")) (:event (:type "second"))
                                      (:release "session.attach_all")])
      (portal-fake-rex-command server :hold "session.list")
      (portal-fake-rex-command server :after "session.list"
                               :then [(:event (:type "third")) (:release "session.list")])
      (let ((connection (portal-rex-tests--connect server)))
        (portal-rex-tests--until connection (lambda () (= (length seen) 3)))
        (should (equal (reverse seen) '("first" "second" "third")))))))

(ert-deftest portal-rex-every-hook-function-sees-events-in-order ()
  ;; The first function waits for the server while it handles an event, and
  ;; the next events arrive before the answer.  The second function still
  ;; sees the first event first, and the waiting call gets its answer.
  (portal-rex-tests--with (server)
    (let* ((connection (portal-rex-tests--connect server))
           first second answered
           (type (lambda (event) (plist-get (plist-get event :payload) :type)))
           (portal-rex-event-functions
            (list (lambda (from event)
                    (push (funcall type event) first)
                    (when (equal (car first) "one")
                      (portal-rex-call-async from "server.version" nil
                                             (lambda (&rest _) (push "version" first)))
                      (setq answered (portal-rex-call from "session.list"))
                      (push "returned" first)))
                  (lambda (_from event) (push (funcall type event) second)))))
      (portal-fake-rex-command server :hold "session.list")
      (portal-fake-rex-command server :after "session.list"
                               :then [(:event (:type "two")) (:event (:type "three"))
                                      (:release "session.list")])
      (portal-fake-rex-command server :event '(:type "one"))
      (portal-rex-tests--until connection (lambda () (= (length second) 3)))
      (should (plist-get answered :sessions))
      ;; Answers reach a function that waits; events wait for it to return.
      (should (equal (reverse first) '("one" "version" "returned" "two" "three")))
      (should (equal (reverse second) '("one" "two" "three")))
      ;; A function that fails leaves the next event to run as usual.
      (setq portal-rex-event-functions
            (list (lambda (_from event)
                    (push (funcall type event) first)
                    (when (equal (car first) "bad") (error "Boom")))))
      (portal-fake-rex-command server :event '(:type "bad"))
      (portal-fake-rex-command server :event '(:type "good"))
      (let ((inhibit-message t))
        (portal-rex-tests--until connection (lambda () (equal (car first) "good"))))
      (should-not (portal-rex-connection-handling connection)))))

(ert-deftest portal-rex-events-before-the-end-run-after-a-waiting-function ()
  ;; A hook function waits for the server, more events arrive, and the
  ;; connection ends.  The function's call returns, the events that had
  ;; arrived still run, in order, and only then is the connection lost.
  (dolist (case '((:silent [(:event (:type "two")) (:event (:type "three")) (:drop t)]
                   "portal_disconnected" "The connection to the server was lost" lost)
                  ;; The same when the server answers first, then closes.
                  (:result [(:event (:type "two")) (:event (:type "three")) (:close 1000)]
                   answered "The server closed the connection (1000)" lost)
                  ;; And when it ends the connection for good.
                  (:result [(:event (:type "two")) (:event (:type "three"))
                            (:close 1002 :reason "protocol error")]
                   answered "The server closed the connection (1002: protocol error)" closed)))
    (portal-rex-tests--with (server)
      (let* ((connection (portal-rex-tests--connect server))
             seen outcome live
             (portal-rex-event-functions
              (list (lambda (from event)
                      (push (plist-get (plist-get event :payload) :type) seen)
                      (when (equal (car seen) "one")
                        (setq outcome (condition-case failure
                                          (and (portal-rex-call from "session.view") 'answered)
                                        (portal-rex-error (plist-get (nth 2 failure) :code)))
                              live (portal-rex-live-p from))
                        (push "returned" seen))))))
        (portal-fake-rex-command server (nth 0 case) "session.view" :payload '(:ok t))
        (portal-fake-rex-command server :after "session.view" :then (nth 1 case))
        (portal-fake-rex-command server :event '(:type "one"))
        (should (equal (portal-rex-tests--messages
                         (portal-rex-tests--until
                          connection
                          (lambda () (eq (portal-rex-connection-state connection) (nth 4 case)))))
                       (format "Lost the Rex server at %s: %s%s\n"
                               (abbreviate-file-name (portal-fake-rex-socket server))
                               (nth 3 case)
                               (if (eq (nth 4 case) 'lost) "; connecting again" ""))))
        (should (equal outcome (nth 2 case)))
        (should (equal (reverse seen) '("one" "returned" "two" "three")))
        ;; Once its call has failed, the function sees that the connection is gone.
        (when (stringp outcome) (should-not live))
        (should-not (portal-rex-connection-calls connection))))))

(ert-deftest portal-rex-quit-in-a-hook-function-strands-nothing ()
  ;; Events and the connection's end are in Emacs when a hook function
  ;; leaves non-locally, here by signalling quit itself, as leaving the
  ;; debugger would.  That goes on up; the rest is handled as soon as Emacs
  ;; is idle, though nothing will ask for this connection again.
  (portal-rex-tests--with (server)
    (let* ((connection (portal-rex-tests--connect server))
           seen answers
           (portal-rex-event-functions
            (list (lambda (_from event)
                    (push (plist-get (plist-get event :payload) :type) seen)
                    (when (equal (car seen) "one") (signal 'quit nil))))))
      (portal-fake-rex-command server :silent "session.view")
      (dolist (tag '(first second))
        (portal-rex-call-async connection "session.view" nil
                               (lambda (_result failure)
                                 (push (list tag (plist-get failure :code)) answers)
                                 (when (eq tag 'first) (signal 'quit nil)))))
      (portal-fake-rex-request server "session.view")
      (portal-fake-rex-request server "session.view")
      (dolist (name '("one" "two" "three"))
        (portal-fake-rex-command server :event (list :type name)))
      ;; The module tries the server again 200 ms after it sees the drop,
      ;; and on Linux its timer fires while batch Emacs sleeps below: a
      ;; welcome then would attach the connection again before the checks.
      (portal-fake-rex-command server :welcome :false)
      (portal-fake-rex-command server :drop t)
      (portal-fake-rex-take server :disconnected)
      (sleep-for 0.2)
      (should (eq (condition-case nil (progn (portal-rex--pump connection) nil) (quit 'quit))
                  'quit))
      (should (equal seen '("one")))
      (let ((said (portal-rex-tests--messages
                    (let ((deadline (+ (float-time) 2)))
                      (while (and (< (length answers) 2) (< (float-time) deadline))
                        ;; The first request's function quits too, out of the timer.
                        (condition-case nil (accept-process-output nil 0.05) (quit nil)))))))
        (should (equal said
                       (format "Lost the Rex server at %s: The connection to the server was lost; connecting again\n"
                               (abbreviate-file-name (portal-fake-rex-socket server))))))
      (should (equal (reverse seen) '("one" "two" "three")))
      (should (equal (reverse answers)
                     '((first "portal_disconnected") (second "portal_disconnected"))))
      (should (eq (portal-rex-connection-state connection) 'lost))
      (should-not (portal-rex-connection-resume connection)))))

(ert-deftest portal-rex-quit-while-a-call-waits-loses-no-message ()
  ;; The user quits a waiting call just as messages come out of the module.
  ;; The call quits, and what had arrived is handled all the same.
  (portal-rex-tests--with (server)
    (let* ((connection (portal-rex-tests--connect server))
           seen
           (portal-rex-event-functions
            (list (lambda (_from event)
                    (push (plist-get (plist-get event :payload) :type) seen))))
           (parse (symbol-function 'portal-rex--parse))
           (quits 0))
      ;; What connecting asks of each block is answered first, so that the
      ;; only call left to wait is the one quit.
      (portal-rex-tests--settle connection)
      (portal-fake-rex-command server :hold "session.list")
      (portal-fake-rex-command server :after "session.list"
                               :then [(:event (:type "one")) (:event (:type "two"))
                                      (:release "session.list")])
      (cl-letf (((symbol-function 'portal-rex--parse)
                 (lambda (text)
                   ;; As C-g does, at the worst moment: the messages are out
                   ;; of the module and not yet in the connection's queue.
                   (when (= (cl-incf quits) 1) (setq quit-flag t))
                   (funcall parse text))))
        (should (eq (condition-case nil (progn (portal-rex-call connection "session.list") nil)
                      (quit 'quit))
                    'quit)))
      (should-not (portal-rex-connection-calls connection))
      (portal-rex-tests--until connection (lambda () (= (length seen) 2)))
      (should (equal (reverse seen) '("one" "two")))
      (should (portal-rex-call connection "session.list")))))

(defun portal-rex-tests--quitting (native function)
  "Call FUNCTION with a quit arriving inside the module's function NATIVE.
Return `quit' if FUNCTION quit, and what it returned otherwise.  The quit
arrives as C-g does, by `quit-flag', the first time NATIVE is called."
  (let ((original (symbol-function native))
        (arrived nil))
    (cl-letf (((symbol-function native)
               (lambda (&rest arguments)
                 (unless arrived (setq arrived t quit-flag t))
                 (apply original arguments))))
      (condition-case nil (funcall function) (quit 'quit)))))

(ert-deftest portal-rex-quit-at-any-step-leaves-nothing-half-done ()
  ;; A quit that arrives while a connection is made, a request sent or a
  ;; connection closed waits for that step, and what the step began is undone
  ;; or finished: no connection half made, no request with no one waiting,
  ;; no connection half closed.
  (portal-rex-tests--with (server)
    (let ((socket (portal-fake-rex-socket server)))
      (should (eq (portal-rex-tests--quitting 'portal--rex-open
                                              (lambda () (portal-rex-connect socket)))
                  'quit))
      ;; The server may never have seen that one: it was closed as it dialed.
      (should-not portal-rex--connections)
      (let ((connection (portal-rex-connect socket)))
        (portal-rex-tests--settle connection)
        (portal-fake-rex-command server :silent "session.view")
        (should (eq (portal-rex-tests--quitting
                     'portal--rex-request
                     (lambda () (portal-rex-call connection "session.view")))
                    'quit))
        (should (portal-fake-rex-request server "session.view"))
        (should-not (portal-rex-connection-calls connection))
        (should (portal-rex-call connection "session.list"))
        (should (eq (portal-rex-tests--quitting
                     'portal--rex-close (lambda () (portal-rex-disconnect connection)))
                    'quit))
        (should (eq (portal-rex-connection-state connection) 'closed))
        (should-not portal-rex--connections)
        (should (portal-fake-rex-take
                 server (lambda (report) (equal (plist-get report :code) 1000))))))))

(ert-deftest portal-rex-lost-connection-is-reported-once ()
  (portal-rex-tests--with (server)
    (let ((connection (portal-rex-tests--connect server))
          (name (abbreviate-file-name (portal-fake-rex-socket server)))
          answers)
      (portal-fake-rex-command server :silent "session.view")
      (dolist (tag '(first second))
        (portal-rex-call-async connection "session.view" nil
                               (lambda (result failure) (push (list tag result failure) answers))))
      (portal-fake-rex-command server :drop t)
      (should (equal (portal-rex-tests--messages
                       (portal-rex-tests--until
                        connection (lambda () (eq (portal-rex-connection-state connection) 'lost)))
                       ;; Handling it again, as a late record would, says nothing more.
                       (portal-rex--pump connection))
                     (format "Lost the Rex server at %s: The connection to the server was lost; connecting again\n"
                             name)))
      ;; Every waiting request fails, oldest first.
      (should (equal (reverse answers)
                     '((first nil (:code "portal_disconnected"
                                   :message "The connection to the server was lost"))
                       (second nil (:code "portal_disconnected"
                                    :message "The connection to the server was lost")))))
      (should-not (portal-rex-live-p connection))
      (should-not (portal-rex-connections))
      (should (equal (portal-rex-connection-reason connection)
                     "The connection to the server was lost"))
      ;; Emacs is usable: calls say there is no connection, and a new one works.
      (should (equal (plist-get (portal-rex-tests--failure
                                 (lambda () (portal-rex-call connection "session.list")))
                                :code)
                     "portal_disconnected"))
      (should-error (portal-rex-call nil "session.list") :type 'user-error)
      ;; Connecting again to it gives the connection that is coming back.
      (should (eq (portal-rex-tests--connect server) connection))
      ;; Disconnecting ends it for good, and then a new one works.
      (portal-rex-disconnect connection)
      (should (eq (portal-rex-connection-state connection) 'closed))
      (let ((again (portal-rex-tests--connect server)))
        (should-not (eq again connection))
        (should (portal-rex-call again "session.list"))
        ;; A server that ends the connection for good gives its reason.
        (portal-fake-rex-command server :close 1002 :reason "protocol error")
        (portal-fake-rex-take server :disconnected)
        (should (equal (portal-rex-tests--messages
                         (portal-rex-tests--until
                          again (lambda () (not (portal-rex-connection-id again)))))
                       (format "Lost the Rex server at %s: The server closed the connection (1002: protocol error)\n"
                               name)))
        ;; The server's goodbye is answered before the line goes.
        (should (equal (plist-get (portal-fake-rex-take server :disconnected) :code) 1002))))))

(ert-deftest portal-rex-waiting-call-ends-with-its-connection ()
  (portal-rex-tests--with (server)
    (let ((connection (portal-rex-tests--connect server))
          (portal-rex-timeout 30)
          (started (float-time)))
      (portal-fake-rex-command server :silent "session.view")
      (portal-fake-rex-command server :after "session.view" :then [(:drop t)])
      (let ((inhibit-message t))
        (should (equal (portal-rex-tests--failure
                        (lambda () (portal-rex-call connection "session.view")))
                       '(:code "portal_disconnected"
                         :message "The connection to the server was lost"))))
      (should (< (- (float-time) started) 5)))))

(ert-deftest portal-rex-connect-says-why-it-cannot ()
  (portal-rex-tests--with (server)
    (let* ((socket (portal-fake-rex-socket server))
           (name (abbreviate-file-name socket))
           (portal-rex-timeout 0.3)
           (try (lambda (expected)
                  (should (equal (cadr (should-error (portal-rex-connect socket)
                                                     :type 'user-error))
                                 (format expected name)))
                  (should-not portal-rex--connections))))
      ;; No server: no socket, or a socket nothing listens on.
      (let ((missing (expand-file-name "none" (portal-fake-rex-directory server))))
        (should (equal (cadr (should-error (portal-rex-connect missing) :type 'user-error))
                       (format "No Rex server is running: there is no socket at %s"
                               (abbreviate-file-name missing)))))
      (let ((stale (expand-file-name "stale" (portal-fake-rex-directory server))))
        (delete-process (make-network-process :name "stale" :server t :family 'local
                                              :service stale :noquery t))
        (should (file-exists-p stale))
        (should (equal (cadr (should-error (portal-rex-connect stale) :type 'user-error))
                       (format "Cannot connect to the Rex server at %s: Nothing is listening on that socket"
                               (abbreviate-file-name stale)))))
      ;; A server that is not Rex's.
      (portal-fake-rex-command server :upgrade "refuse")
      (funcall try "Cannot connect to the Rex server at %s: The server refused the connection: HTTP/1.1 400 Bad Request")
      (portal-fake-rex-command server :upgrade "no-protocol")
      (funcall try "Cannot connect to the Rex server at %s: The server does not speak rex.control.v1")
      (portal-fake-rex-command server :upgrade "bad-accept")
      (funcall try "Cannot connect to the Rex server at %s: The server's answer is not a WebSocket's")
      ;; A server that says nothing, to the upgrade or to the hello.
      (portal-fake-rex-command server :upgrade "silent")
      (funcall try "The Rex server at %s did not answer within 0.3 seconds")
      (portal-fake-rex-command server :upgrade "ok")
      (portal-fake-rex-command server :welcome :false)
      (funcall try "The Rex server at %s did not answer within 0.3 seconds")
      (portal-fake-rex-command server :welcome t)
      ;; A server that sends no events.
      (portal-fake-rex-command server :error "session.attach_all" :code "not_supported"
                               :message "no events here" :status 400)
      (funcall try "Cannot connect to the Rex server at %s: The server sends no events: no events here")
      ;; A quit while it waits leaves no connection, here or on the server.
      (portal-fake-rex-command server :welcome :false)
      (cl-letf (((symbol-function 'portal--rex-wait) (lambda (&rest _) (signal 'quit nil))))
        (should (eq (condition-case nil (portal-rex-connect socket) (quit 'quit)) 'quit)))
      (should-not portal-rex--connections)
      (should (portal-fake-rex-take server :disconnected))
      (portal-fake-rex-command server :welcome t)
      ;; A path no socket address holds.
      (let ((long (expand-file-name (make-string 120 ?a) (portal-fake-rex-directory server))))
        (write-region "" nil long nil 'silent)
        ;; As long as the system's socket address allows.
        (should (string-prefix-p (format "A socket's path is at most %d bytes"
                                         (if (eq system-type 'darwin) 103 107))
                                 (cadr (should-error (portal-rex-connect long)))))
        (should-not portal-rex--connections))
      ;; And then one that works.
      (portal-fake-rex-command server :result "session.attach_all" :payload '(:sessions []))
      (should (portal-rex-live-p (portal-rex-connect socket))))))

(ert-deftest portal-rex-messages-cross-the-socket-whole ()
  (portal-rex-tests--with (server)
    (let* ((connection (portal-rex-tests--connect server))
           (long (concat (make-string 70000 ?x) "é🚀")))
      ;; Frames with 16-bit and 64-bit lengths, each way.
      (dolist (text (list (make-string 200 ?y) long))
        (portal-fake-rex-command server :result "echo" :payload (list :text text))
        (should (equal (portal-rex-call connection "echo" (list :text text)) (list :text text)))
        (should (equal (plist-get (portal-fake-rex-request server "echo") :payload)
                       (list :text text))))
      ;; A message in fragments, which may split a character, is one message.
      (portal-fake-rex-command server :fragment 7)
      (should (equal (portal-rex-call connection "echo") (list :text long)))
      (portal-fake-rex-command server :fragment 0)
      ;; A ping is answered, and is no message.
      (portal-fake-rex-command server :ping t)
      (should (portal-rex-call connection "session.list"))
      (should (equal (plist-get (portal-fake-rex-take server :pong) :pong) 1))
      ;; A message of a kind a newer server might send is ignored.
      (portal-fake-rex-command server :send "{\"type\":\"novelty\",\"x\":1}")
      (should (portal-rex-call connection "session.list"))
      (should (portal-rex-live-p connection)))))

(ert-deftest portal-rex-server-that-breaks-the-protocol-is-lost ()
  (dolist (case '((:send "this is not JSON" "The server sent a message that is not JSON")
                  (:send "[1,2]" "The server sent a message that is not JSON")
                  (:binary "bytes" "The server sent a message that is not text")))
    (portal-rex-tests--with (server)
      (let ((connection (portal-rex-tests--connect server)))
        (portal-fake-rex-command server (nth 0 case) (nth 1 case))
        (should (equal (portal-rex-tests--messages
                         (portal-rex-tests--until
                          connection (lambda () (not (portal-rex-connection-id connection)))))
                       (format "Lost the Rex server at %s: %s\n"
                               (abbreviate-file-name (portal-fake-rex-socket server))
                               (nth 2 case))))
        (should (equal (portal-rex-connection-state connection) 'closed))
        (should (portal-fake-rex-take server :disconnected))))))

(ert-deftest portal-rex-two-servers-side-by-side ()
  (portal-rex-tests--with (left right)
    (portal-fake-rex-command left :sessions [(:session_id "session:l" :label "left")])
    (portal-fake-rex-command right :sessions [(:session_id "session:r" :label "right")])
    (let* (seen
           (portal-rex-event-functions (list (lambda (from event) (push (cons from event) seen))))
           (first (portal-rex-tests--connect left))
           (second (portal-rex-tests--connect right))
           (label (lambda (connection)
                    (plist-get (aref (plist-get (portal-rex-call connection "session.list")
                                                :sessions)
                                     0)
                               :label))))
      (should-not (eq first second))
      (should (equal (portal-rex-connections) (list first second)))
      (should (equal (funcall label first) "left"))
      (should (equal (funcall label second) "right"))
      ;; With two connected, a call has to say which.
      (should-error (portal-rex-call nil "session.list"))
      ;; Each numbers its own requests, and answers its own callers.
      (let (answers)
        (dolist (connection (list first second first))
          (portal-rex-call-async connection "session.list" nil
                                 (lambda (result _failure)
                                   (push (plist-get (aref (plist-get result :sessions) 0) :label)
                                         answers))))
        (portal-rex-tests--until first (lambda () (= (length answers) 2)))
        (portal-rex-tests--until second (lambda () (= (length answers) 3)))
        (should (equal (sort answers #'string<) '("left" "left" "right"))))
      ;; An event reaches the hook with the connection it came on.
      (portal-fake-rex-command right :event (portal-rex-tests--event "from-right"))
      (portal-fake-rex-command left :event (portal-rex-tests--event "from-left"))
      (portal-rex-tests--until first (lambda () (assq first seen)))
      (portal-rex-tests--until second (lambda () (assq second seen)))
      (should (equal (portal-rex-tests--labels (list (cdr (assq first seen)))) '("from-left")))
      (should (equal (portal-rex-tests--labels (list (cdr (assq second seen)))) '("from-right")))
      ;; One going leaves the other.
      (portal-fake-rex-command left :drop t)
      (let ((inhibit-message t))
        (portal-rex-tests--until first (lambda () (eq (portal-rex-connection-state first) 'lost))))
      (should (equal (portal-rex-connections) (list second)))
      (should (equal (funcall label second) "right"))
      (should (equal (plist-get (portal-rex-call nil "server.version") :rex_version)
                     "0.0.0-fake")))))

;;; Blocks' buffers

(defun portal-rex-tests--block (name &optional label placement)
  "Return the block NAME as the fake lists it, called LABEL, by default NAME."
  (list :block_id (concat "block:" name) :label (or label name)
        :placement (or placement "placed")))

(defun portal-rex-tests--blocks (server session &rest blocks)
  "Make the fake SERVER list BLOCKS as the blocks of SESSION from now on."
  (portal-fake-rex-command server :blocks (list (intern (concat ":session:" session))
                                                (vconcat blocks))))

(defun portal-rex-tests--session-event (server session type &rest fields)
  "Make the fake SERVER send the event TYPE of SESSION, with FIELDS."
  (portal-fake-rex-command
   server :event (list :type "session_event"
                       :payload (list :session_id (concat "session:" session)
                                      :event (list :type type :payload fields)))))

(defun portal-rex-tests--settle (connection)
  "Handle what CONNECTION's server has sent, and the lists of blocks that asks for.
The status asks those lists make are answered too: the server answers in
order."
  (portal-rex-call connection "server.version")
  (portal-rex-tests--until connection
                           (lambda () (null (portal-rex-connection-lists connection))))
  (portal-rex-call connection "server.version"))

(defun portal-rex-tests--names (&optional connection session)
  "Return the names of the blocks' buffers of CONNECTION and SESSION, sorted."
  (sort (mapcar #'buffer-name
                (portal-rex-buffers connection (and session (concat "session:" session))))
        #'string<))

(defun portal-rex-tests--asked (server connection &optional statuses)
  "Return the methods that CONNECTION has asked the fake SERVER for, in order.
Each is returned once: a later call returns those asked for since.  The
asks a list of blocks makes of each block are left out: those for its
status unless STATUSES, those for its processes and its reported
directory and its title unless STATUSES is `programs'.  A kill's ask
for processes comes straight after its ask for the input mode, and
stays."
  ;; Requests are answered in order, and reports written in order.
  (portal-rex-call connection "server.version")
  (portal-fake-rex-command server :fragment 0)
  (let* ((requests (cl-remove-if-not (lambda (report) (plist-member report :request))
                                     (portal-fake-rex-reports server)))
         (methods (mapcar (lambda (report) (plist-get (plist-get report :request) :method))
                          requests))
         (before (cons nil methods)))
    (setf (portal-fake-rex-reports server)
          (cl-set-difference (portal-fake-rex-reports server) requests))
    (cl-remove-if (lambda (method)
                    (let ((previous (pop before)))
                      (or (equal method "server.version")
                          (and (not statuses)
                               (equal method "com.superlogical.terminal.program_status"))
                          (and (not (eq statuses 'programs))
                               (or (equal method "com.superlogical.terminal.pwd")
                                   (equal method "com.superlogical.terminal.title")
                                   (and (equal method "com.superlogical.terminal.process")
                                        (not (equal previous
                                                    "com.superlogical.terminal.input_mode"))))))))
                  methods)))

(defun portal-rex-tests--shell (pid &optional depth)
  "Return a process reply for a zsh block under login, its shell PID.
DEPTH programs run under the shell, the last in the foreground: each a
list (NAME ARGV0 . MORE), MORE more of the process's fields."
  (let* ((login (list :pid (1- pid) :user_id 0 :user "root" :name "login" :path "/usr/bin/login"))
         (shell (list :pid pid :user_id 501 :name "zsh" :path "/bin/zsh" :argv0 "-zsh"
                      :cwd "/Users/someone"))
         (chain (cons shell (cl-loop for (name argv0 . more) in depth
                                     for number from (1+ pid)
                                     collect (append (list :pid number :user_id 501 :name name
                                                           :argv0 argv0)
                                                     more)))))
    (list :child login :foreground (car (last chain))
          :ancestors (vconcat (cdr (reverse chain)) (list login))
          :home "/Users/someone" :last_exit :null)))

(defconst portal-rex-tests--raw '(:echo :false :canonical :false :signals t)
  "The input mode of a line editor at a prompt.")

(defconst portal-rex-tests--cooked '(:echo t :canonical t :signals t)
  "The input mode of a shell running a program, or its own code.")

(defun portal-rex-tests--terminal (server block mode process)
  "Make the fake SERVER's BLOCK answer `input_mode' with MODE, `process' with PROCESS."
  (portal-fake-rex-command server :terminal block :input_mode mode :process process))

(defun portal-rex-tests--idle (server block)
  "Make the fake SERVER say that BLOCK's zsh waits at its prompt."
  (portal-rex-tests--terminal server block portal-rex-tests--raw (portal-rex-tests--shell 40)))

(defun portal-rex-tests--sleeping (server block)
  "Make the fake SERVER say that BLOCK's shell runs sleep."
  (portal-rex-tests--terminal server block portal-rex-tests--cooked
                              (portal-rex-tests--shell 40 '(("sleep" "sleep")))))

(defmacro portal-rex-tests--asking (answers &rest body)
  "Run BODY with `y-or-n-p' giving ANSWERS, in turn, and return its prompts.
With no answer left, a question fails the test."
  (declare (indent 1))
  `(let ((answers ,answers) asked)
     (cl-letf (((symbol-function 'y-or-n-p)
                (lambda (prompt)
                  (push prompt asked)
                  (if answers (pop answers) (ert-fail (list "Asked once too often" prompt))))))
       ,@body)
     (nreverse asked)))

(defconst portal-rex-tests--asks
  '("com.superlogical.terminal.input_mode" "com.superlogical.terminal.process")
  "What a kill asks the server, in order.")

(ert-deftest portal-rex-a-blocks-size-is-held-while-the-minibuffer-shrinks-its-pane ()
  (let ((held nil))
    (with-temp-buffer
      (cl-letf (((symbol-function 'portal--rex-hold-size)
                 (lambda (target hold) (push (list target hold) held))))
        (setq-local portal-view--target "terminal:1"
                    portal-rex-block-connection 7)
        (setq-local portal-view--shrunk '(frame 100 [0 0 10 10]))
        (portal-rex--hold-size)
        (setq-local portal-view--shrunk nil)
        (portal-rex--hold-size)
        ;; A buffer that shows no block holds nothing.
        (setq-local portal-rex-block-connection nil)
        (portal-rex--hold-size)
        (should (equal (reverse held) '(("terminal:1" t) ("terminal:1" nil))))
        ;; A view that shows no block yet refuses, which is no error here.
        (setq-local portal-rex-block-connection 7)
        (cl-letf (((symbol-function 'portal--rex-hold-size)
                   (lambda (_target _hold) (error "No block is shown in terminal:1"))))
          (portal-rex--hold-size))))))

(ert-deftest portal-rex-connect-makes-a-buffer-for-every-block ()
  (portal-rex-tests--with (server)
    (portal-fake-rex-command server :sessions [(:session_id "session:a" :label "work")
                                               (:session_id "session:b" :label "play")
                                               (:session_id "session:c" :label "empty")])
    ;; Detached blocks, and one placed in a way a newer server invented, are
    ;; blocks like any other.
    (portal-rex-tests--blocks server "a" (portal-rex-tests--block "1" "api")
                              (portal-rex-tests--block "2" "logs" "detached")
                              (portal-rex-tests--block "3" "odd" "somewhere-new"))
    (portal-rex-tests--blocks server "b" (portal-rex-tests--block "4" "shell")
                              (portal-rex-tests--block "5" "shell"))
    (let ((connection (portal-rex-tests--connect server)))
      ;; They are there when connecting returns, named from both labels and
      ;; made unique as Emacs does.
      (should (equal (portal-rex-tests--names)
                     '("*rex: play/shell*" "*rex: play/shell*<2>" "*rex: work/api*"
                       "*rex: work/logs*" "*rex: work/odd*")))
      (should (equal (portal-rex-tests--names connection "a")
                     '("*rex: work/api*" "*rex: work/logs*" "*rex: work/odd*")))
      (should-not (portal-rex-buffers connection "session:c"))
      (should (equal (sort (portal-rex-tests--asked server connection) #'string<)
                     '("session.attach_all" "session.list_blocks" "session.list_blocks"
                       "session.list_blocks")))
      ;; Each knows its connection, its block and its session.
      (dolist (block '(("1" "session:a" "*rex: work/api*") ("2" "session:a" "*rex: work/logs*")
                       ("4" "session:b" "*rex: play/shell*")
                       ("5" "session:b" "*rex: play/shell*<2>")))
        (let ((buffer (portal-rex-block-buffer connection (concat "block:" (car block)))))
          (should (equal (buffer-name buffer) (nth 2 block)))
          (with-current-buffer buffer
            (should (eq portal-rex-block-connection connection))
            (should (equal portal-rex-block-id (concat "block:" (car block))))
            (should (equal portal-rex-session-id (nth 1 block))))))
      (should-not (portal-rex-block-buffer connection "block:none"))
      (with-current-buffer "*rex: work/api*"
        (should (equal (portal-rex-session-label) "work"))
        ;; It says which block it is, and that its screen comes when shown.
        (should (string-match-p "\\`Rex block api, in session work\\.\nblock:1 on the server at "
                                (buffer-string)))
        (should (string-search "once a window shows this buffer" (buffer-string)))
        ;; Killing it ends its block, after the server says whether it is busy.
        (should (memq #'portal-rex--kill-query kill-buffer-query-functions))
        (should (eq portal-terminal--closer #'portal-rex--close))
        (should buffer-read-only)
        (should-not (buffer-modified-p))
        (should (equal default-directory (expand-file-name "~/"))))
      (should-not (portal-rex-session-label (get-buffer-create "*scratch*"))))))

(ert-deftest portal-rex-buffer-is-a-terminal-before-its-view-opens ()
  ;; The mode is the one a terminal view lives in, and Portal's terminal
  ;; commands take the buffer for a terminal whose details are not known
  ;; yet: its view, and with it the block's details, come once a window
  ;; shows it.
  (portal-rex-tests--with (server)
    (let* ((connection (portal-rex-tests--connect server))
           (buffer (portal-rex-block-buffer connection "block:fake-1")))
      (should (equal (buffer-name buffer) "*rex: fake/shell*"))
      (with-current-buffer buffer
        (should (eq major-mode 'portal-terminal-mode))
        (should-not portal-view--target)
        (should (equal (portal-terminal-metadata)
                       '(:name "*rex: fake/shell*" :project nil :directory nil :title nil
                         :program nil :progress nil :exited nil :quick nil :status nil)))
        (should (memq buffer (portal-terminal-buffers)))
        (should-not (memq buffer (portal-terminal-buffers default-directory)))
        (should-not (memq buffer (portal-view-buffers)))
        (should-not portal-rex-block-directory)
        ;; No window shows it, so it has no view to focus.
        (should-error (portal-terminal-focus) :type 'user-error)
        (should-error (portal-input-focus) :type 'user-error)
        ;; It can belong to a project, and to none.
        (let ((root (file-name-as-directory (make-temp-file "rex-project" t))))
          (unwind-protect
              (progn
                (make-directory (expand-file-name ".git" root))
                (let ((inhibit-message t)) (portal-terminal-set-project root))
                (should (equal (plist-get (portal-terminal-metadata) :project)
                               (file-truename root)))
                (should (memq buffer (portal-terminal-buffers root)))
                (let ((inhibit-message t)) (portal-terminal-set-project nil))
                (should-not (plist-get (portal-terminal-metadata) :project)))
            (delete-directory root t)))
        ;; Its candidate has no directory yet, and no program to annotate.
        (should (string-prefix-p "*rex: fake/shell*  -"
                                 (substring-no-properties
                                  (caar (portal-terminal--candidates (list buffer))))))
        (should-not (portal-terminal--annotation buffer))
        ;; Its own question is the block's, not a local terminal's.
        (should (portal-terminal--kill-query))
        ;; Closing the terminal ends the block, asking first as killing the
        ;; buffer does: the fake says nothing of its program, so it may be
        ;; busy.  Kept, it stays.
        (should (equal (portal-rex-tests--asking '(nil) (portal-terminal-close))
                       '("Rex block fake/shell may be busy; end it? ")))
        (should (buffer-live-p buffer))
        ;; Another mode leaves it the block's buffer, but not a terminal.
        (fundamental-mode)
        (should (equal portal-rex-block-id "block:fake-1"))
        (should (eq portal-rex-block-connection connection))
        (should-not (portal-terminal-metadata))
        (should-not (memq buffer (portal-terminal-buffers))))
      (portal-rex-disconnect connection)
      (should-not (buffer-live-p buffer)))))

(ert-deftest portal-rex-buffer-takes-its-blocks-details-as-a-terminals ()
  ;; The native module describes the block's details as a terminal's; the
  ;; graphical suite drives them from the fake server's events.  Here the
  ;; description is given.
  (portal-rex-tests--with (server)
    (let* ((connection (portal-rex-tests--connect server))
           (buffer (portal-rex-block-buffer connection "block:fake-1"))
           (directory (file-name-as-directory (file-truename (make-temp-file "rex-block" t))))
           (state (list :title "vim notes" :pwd (directory-file-name directory)
                        :program "vim" :exited nil
                        :rex (list :state "live" :directory (directory-file-name directory)))))
      (unwind-protect
          (with-current-buffer buffer
            (setq portal-view--target "terminal:99")
            (cl-letf (((symbol-function 'portal--inspect) (lambda (_target) state)))
              (portal-terminal--changed "terminal:99"))
            (should (equal (portal-terminal-metadata)
                           (list :name "*rex: fake/shell*" :project nil :directory directory
                                 :title "vim notes" :program "vim" :progress nil
                                 :exited nil :quick nil :status nil)))
            ;; A directory of this Mac becomes the buffer's, and the block's.
            (should (equal default-directory directory))
            (should (equal portal-rex-block-directory (directory-file-name directory)))
            (should (equal (portal-terminal--annotation buffer)
                           (propertize "  vim" 'face 'completions-annotations)))
            ;; Once its view closes, what it reported goes stale, but for
            ;; its directory, program and title, which Emacs follows itself.
            (setq portal-view--target nil)
            (run-hooks 'portal-view-close-hook)
            (should (equal (portal-terminal-metadata)
                           (list :name "*rex: fake/shell*" :project nil :directory directory
                                 :title "vim notes" :program "vim" :progress nil :exited nil
                                 :quick nil :status nil))))
        (delete-directory directory t)))))

;;; What a block runs, before a window shows it

(defun portal-rex-tests--claude (pid)
  "Return a process reply for a block whose zsh, its PID, runs Claude Code.
Claude Code runs as its version's file, under the name it was started by."
  (portal-rex-tests--shell
   pid '(("2.1.332" "claude" :path "/Users/someone/.local/share/claude/versions/2.1.332"))))

(defun portal-rex-tests--program (buffer)
  "Return BUFFER's program, as its metadata gives it.
BUFFER is a buffer or its name."
  (plist-get (portal-terminal-metadata (get-buffer buffer)) :program))

(defun portal-rex-tests--runs (server block &rest foreground)
  "Make the fake SERVER's BLOCK say that FOREGROUND is in its foreground now.
FOREGROUND is the process's fields, nil for none."
  (portal-fake-rex-command server :block_event block :name "process_changed"
                           :payload (list :generation 1 :foreground (or foreground :null))))

(ert-deftest portal-rex-a-blocks-program-is-known-before-it-is-shown ()
  (portal-rex-tests--with (server)
    (portal-fake-rex-command server :sessions [(:session_id "session:a" :label "work")])
    (portal-rex-tests--blocks server "a" (portal-rex-tests--block "1" "agent")
                              (portal-rex-tests--block "2" "shell")
                              (portal-rex-tests--block "3" "starting"))
    (portal-fake-rex-command server :terminal "block:1" :process (portal-rex-tests--claude 40))
    (portal-fake-rex-command server :terminal "block:2" :process (portal-rex-tests--shell 50))
    ;; A block that is starting has root's login in the foreground.
    (let ((login '(:pid 59 :user_id 0 :user "root" :name "login" :path "/usr/bin/login")))
      (portal-fake-rex-command server :terminal "block:3"
                               :process (list :child login :foreground login :last_exit :null)))
    (let* ((connection (portal-rex-tests--connect server))
           (agent (portal-rex-block-buffer connection "block:1"))
           (shell (portal-rex-block-buffer connection "block:2"))
           (starting (portal-rex-block-buffer connection "block:3")))
      (portal-rex-tests--settle connection)
      ;; No window has shown them, and each says what it runs.
      (should-not (cl-some (lambda (buffer) (buffer-local-value 'portal-view--target buffer))
                           (list agent shell starting)))
      (should (equal (portal-rex-tests--program agent) "claude"))
      (should (equal (portal-rex-tests--program shell) "zsh"))
      (should-not (portal-rex-tests--program starting))
      ;; The picker's annotation says it.
      (should (equal (portal-terminal--annotation agent)
                     (propertize "  claude" 'face 'completions-annotations)))
      ;; Each block once, as it is asked its status.
      (should (equal (portal-rex-tests--asked server connection 'programs)
                     '("session.attach_all" "session.list_blocks"
                       "com.superlogical.terminal.program_status"
                       "com.superlogical.terminal.program_status"
                       "com.superlogical.terminal.program_status"
                       "com.superlogical.terminal.process" "com.superlogical.terminal.process"
                       "com.superlogical.terminal.process"
                       "com.superlogical.terminal.pwd" "com.superlogical.terminal.pwd"
                       "com.superlogical.terminal.pwd"
                       "com.superlogical.terminal.title" "com.superlogical.terminal.title"
                       "com.superlogical.terminal.title")))
      ;; A block made later is asked once it has a buffer.
      (portal-fake-rex-command server :terminal "block:4"
                               :process (portal-rex-tests--shell 70 '(("vim" "vim"))))
      (portal-rex-tests--blocks server "a" (portal-rex-tests--block "1" "agent")
                                (portal-rex-tests--block "2" "shell")
                                (portal-rex-tests--block "3" "starting")
                                (portal-rex-tests--block "4" "notes"))
      (portal-rex-tests--session-event server "a" "block_created" :block_id "block:4")
      (portal-rex-tests--settle connection)
      (should (equal (portal-rex-tests--program "*rex: work/notes*") "vim"))
      (should (equal (portal-rex-tests--asked server connection 'programs)
                     '("session.list_blocks" "com.superlogical.terminal.program_status"
                       "com.superlogical.terminal.process" "com.superlogical.terminal.pwd"
                       "com.superlogical.terminal.title"))))))

(ert-deftest portal-rex-a-blocks-program-follows-its-events ()
  (portal-rex-tests--with (server)
    (portal-fake-rex-command server :terminal "block:fake-1" :process (portal-rex-tests--shell 40))
    ;; The answer is held back while the block starts vim: it says zsh,
    ;; and comes after the event that overtook it.
    (portal-fake-rex-command server :hold "com.superlogical.terminal.process")
    (let* ((connection (portal-rex-tests--connect server))
           (buffer (portal-rex-block-buffer connection "block:fake-1"))
           changed
           (portal-terminal--changed-functions
            (list (lambda (state) (push (list (buffer-name) state) changed)))))
      (portal-fake-rex-request server "com.superlogical.terminal.process")
      (portal-rex-tests--runs server "block:fake-1" :pid 41 :user_id 501 :name "vim" :argv0 "vim")
      (portal-rex-tests--settle connection)
      (should (equal (portal-rex-tests--program buffer) "vim"))
      (portal-fake-rex-command server :release "com.superlogical.terminal.process")
      (portal-rex-tests--settle connection)
      (should (equal (portal-rex-tests--program buffer) "vim"))
      ;; What lists terminals hears of each change, once.
      (should (equal changed `((,(buffer-name buffer) (:program "vim")))))
      ;; Back at the prompt; a script, by its own name; nothing.
      (portal-rex-tests--runs server "block:fake-1" :pid 40 :user_id 501 :name "zsh" :argv0 "-zsh")
      (portal-rex-tests--settle connection)
      (should (equal (portal-rex-tests--program buffer) "zsh"))
      (portal-rex-tests--runs server "block:fake-1" :pid 42 :user_id 501 :name "python3.13"
                              :argv0 "python3" :script "/usr/local/bin/build-site")
      (portal-rex-tests--settle connection)
      (should (equal (portal-rex-tests--program buffer) "build-site"))
      (portal-rex-tests--runs server "block:fake-1")
      (portal-rex-tests--settle connection)
      (should-not (portal-rex-tests--program buffer))
      ;; Another creator's event, and one of a block Emacs has no buffer
      ;; for, change nothing.
      (setq changed nil)
      (portal-fake-rex-command server :event
                               '(:type "session_event"
                                 :payload (:session_id "session:fake-1"
                                           :event (:type "block_event"
                                                   :payload (:block_id "block:fake-1"
                                                             :creator_name "com.example.other"
                                                             :name "process_changed"
                                                             :payload (:foreground (:name "x")))))))
      (portal-rex-tests--runs server "block:none" :pid 9 :user_id 501 :name "vim")
      (portal-rex-tests--settle connection)
      (should-not (portal-rex-tests--program buffer))
      (should-not changed))))

(ert-deftest portal-rex-a-blocks-program-when-the-server-cannot-say ()
  (portal-rex-tests--with (server)
    (portal-fake-rex-command server :sessions [(:session_id "session:a" :label "work")])
    (portal-rex-tests--blocks server "a" (portal-rex-tests--block "1" "api")
                              (portal-rex-tests--block "2" "shell"))
    (portal-fake-rex-command server :terminal "block:1" :process (portal-rex-tests--shell 40))
    (portal-fake-rex-command server :terminal "block:2" :process (portal-rex-tests--shell 50))
    ;; One block's ask fails: the other has its program, and the first
    ;; follows its events from then on.  Nothing is said.
    (portal-fake-rex-command server :after "com.superlogical.terminal.process"
                             :then [(:error "com.superlogical.terminal.process"
                                            :code "internal" :message "busy" :status 500)])
    (let (connection)
      (should (equal (portal-rex-tests--messages
                       (setq connection (portal-rex-tests--connect server))
                       (portal-rex-tests--settle connection))
                     ""))
      (should (equal (mapcar #'portal-rex-tests--program '("*rex: work/api*" "*rex: work/shell*"))
                     '("zsh" nil)))
      (portal-rex-tests--runs server "block:2" :pid 50 :user_id 501 :name "zsh" :argv0 "-zsh")
      (portal-rex-tests--settle connection)
      (should (equal (portal-rex-tests--program "*rex: work/shell*") "zsh"))
      (portal-rex-disconnect connection))
    ;; A server without the method: no block has a program, nothing is
    ;; said, and a block made later is not asked.
    (portal-fake-rex-command server :error "com.superlogical.terminal.process"
                             :code "method_not_found"
                             :message "method not found: \"process\"" :status 404)
    (let (connection)
      (should (equal (portal-rex-tests--messages
                       (setq connection (portal-rex-tests--connect server))
                       (portal-rex-tests--settle connection))
                     ""))
      (should-not (cl-some #'portal-rex-tests--program (portal-rex-buffers connection)))
      (portal-rex-tests--asked server connection)
      (portal-rex-tests--blocks server "a" (portal-rex-tests--block "1" "api")
                                (portal-rex-tests--block "3" "later"))
      (portal-rex-tests--session-event server "a" "block_created" :block_id "block:3")
      (portal-rex-tests--settle connection)
      (should (get-buffer "*rex: work/later*"))
      (should (equal (portal-rex-tests--asked server connection 'programs)
                     '("session.list_blocks" "com.superlogical.terminal.program_status"
                       "com.superlogical.terminal.pwd" "com.superlogical.terminal.title"))))))

(ert-deftest portal-rex-a-shown-blocks-program-is-the-last-told ()
  ;; The native module describes a shown block's program from the same
  ;; events; the graphical suite drives it.  Here the description is given.
  (portal-rex-tests--with (server)
    (portal-fake-rex-command server :terminal "block:fake-1"
                             :process (portal-rex-tests--shell 40 '(("vim" "vim"))))
    (let* ((connection (portal-rex-tests--connect server))
           (buffer (portal-rex-block-buffer connection "block:fake-1"))
           (state (list :title "" :program "" :exited nil :rex (list :state "attaching"))))
      (portal-rex-tests--settle connection)
      (with-current-buffer buffer
        (setq portal-view--target "terminal:99")
        (cl-letf (((symbol-function 'portal--inspect) (lambda (_target) state)))
          (unwind-protect
              (progn
                ;; Before it has asked, the terminal knows no program: what
                ;; Emacs knew stays.
                (portal-terminal--changed "terminal:99")
                (should (equal (portal-rex-tests--program buffer) "vim"))
                ;; The terminal hears vim end; Emacs's event comes after.
                (setq state (plist-put state :program "zsh"))
                (portal-terminal--changed "terminal:99")
                (should (equal (portal-rex-tests--program buffer) "zsh"))
                ;; Emacs hears of a program before the terminal does, and a
                ;; description that says what it said before keeps it.
                (portal-rex-tests--runs server "block:fake-1"
                                        :pid 43 :user_id 501 :name "less" :argv0 "less")
                (portal-rex-tests--settle connection)
                (should (equal (portal-rex-tests--program buffer) "less"))
                (setq state (plist-put state :title "notes"))
                (portal-terminal--changed "terminal:99")
                (should (equal (portal-rex-tests--program buffer) "less"))
                (setq state (plist-put state :program "less"))
                (portal-terminal--changed "terminal:99")
                (should (equal (portal-rex-tests--program buffer) "less"))
                ;; A block kept open after its program ended runs nothing,
                ;; whatever comes later.
                (setq state (plist-put (plist-put state :program "") :exited t))
                (portal-terminal--changed "terminal:99")
                (should-not (portal-rex-tests--program buffer))
                (portal-rex-tests--runs server "block:fake-1"
                                        :pid 40 :user_id 501 :name "zsh" :argv0 "-zsh")
                (portal-rex-tests--settle connection)
                (should-not (portal-rex-tests--program buffer)))
            (setq portal-view--target nil)))))))

;;; A block's title, before a window shows it

(defun portal-rex-tests--title (buffer)
  "Return BUFFER's title, as its metadata gives it.  BUFFER is a buffer or its name."
  (plist-get (portal-terminal-metadata (get-buffer buffer)) :title))

(defun portal-rex-tests--titles (server block title)
  "Make the fake SERVER's BLOCK say that its program set TITLE."
  (portal-fake-rex-command server :block_event block :name "title_changed"
                           :payload (list :title title :owner (list :pid 40 :name "claude"))))

(ert-deftest portal-rex-a-blocks-title-is-known-before-it-is-shown ()
  (portal-rex-tests--with (server)
    (portal-fake-rex-command server :sessions [(:session_id "session:a" :label "work")])
    (portal-rex-tests--blocks server "a" (portal-rex-tests--block "1" "shell")
                              (portal-rex-tests--block "2" "fidelity")
                              (portal-rex-tests--block "3" "Block 0123abcd")
                              (portal-rex-tests--block "4" "shell"))
    (portal-fake-rex-command server :terminal "block:1" :title "Portal terminal auto-title hook")
    (portal-fake-rex-command server :terminal "block:2" :title "π - workspace")
    (portal-fake-rex-command server :terminal "block:3" :title "Fix\nthe build")
    (portal-fake-rex-command server :terminal "block:4" :title "")
    (let* ((connection (portal-rex-tests--connect server))
           (buffers (mapcar (lambda (name) (portal-rex-block-buffer connection
                                                                   (concat "block:" name)))
                            '("1" "2" "3" "4"))))
      (portal-rex-tests--settle connection)
      (should-not (cl-some (lambda (buffer) (buffer-local-value 'portal-view--target buffer))
                           buffers))
      ;; Each block's title, no window having shown it; an empty one is none.
      (should (equal (mapcar #'portal-rex-tests--title buffers)
                     '("Portal terminal auto-title hook" "π - workspace" "Fix\nthe build" nil)))
      ;; Its row shows a block's title while the block has the label Rex
      ;; gives by default, on one line, and a name given otherwise.
      (should (equal (mapcar #'portal-terminal-sidebar--label buffers)
                     '("Portal terminal auto-title hook" "fidelity" "Fix the build" "shell")))
      ;; Buffers keep their names: a title names nothing.
      (should (equal (mapcar #'buffer-name buffers)
                     '("*rex: work/shell*" "*rex: work/fidelity*"
                       "*rex: work/Block 0123abcd*" "*rex: work/shell*<2>")))
      ;; Even a name that differs from the default only in case wins.
      (portal-rex-tests--blocks server "a" (portal-rex-tests--block "1" "Shell")
                                (portal-rex-tests--block "2" "fidelity")
                                (portal-rex-tests--block "3" "Block 0123abcd")
                                (portal-rex-tests--block "4" "shell"))
      (portal-rex-tests--session-event server "a" "session_view_changed")
      (portal-rex-tests--settle connection)
      (let ((case-fold-search t))
        (should (equal (portal-terminal-sidebar--label (car buffers)) "Shell"))))))

(ert-deftest portal-rex-a-blocks-title-follows-its-events ()
  (portal-rex-tests--with (server)
    (portal-fake-rex-command server :terminal "block:fake-1" :title "first")
    ;; The answer is held back while the title changes: it says the first,
    ;; and comes after the event that overtook it.
    (portal-fake-rex-command server :hold "com.superlogical.terminal.title")
    (let* ((connection (portal-rex-tests--connect server))
           (buffer (portal-rex-block-buffer connection "block:fake-1"))
           changed
           (portal-terminal--changed-functions
            (list (lambda (state) (when (plist-member state :title) (push state changed))))))
      (portal-fake-rex-request server "com.superlogical.terminal.title")
      (portal-rex-tests--titles server "block:fake-1" "second")
      (portal-rex-tests--settle connection)
      (should (equal (portal-rex-tests--title buffer) "second"))
      (portal-fake-rex-command server :release "com.superlogical.terminal.title")
      (portal-rex-tests--settle connection)
      (should (equal (portal-rex-tests--title buffer) "second"))
      ;; Cleared, there is none; what lists terminals hears of each change once.
      (portal-rex-tests--titles server "block:fake-1" "second")
      (portal-rex-tests--titles server "block:fake-1" "")
      (portal-rex-tests--settle connection)
      (should-not (portal-rex-tests--title buffer))
      (should (equal (nreverse changed) '((:title "second") (:title nil))))
      ;; Shown, then hidden again: the terminal describes the same title,
      ;; and closing the view keeps what Emacs follows.
      (portal-rex-tests--titles server "block:fake-1" "third")
      (portal-rex-tests--settle connection)
      (with-current-buffer buffer
        (setq portal-view--target "terminal:99")
        (let ((state (list :title "" :program "" :exited nil :rex (list :state "attaching"))))
          (cl-letf (((symbol-function 'portal--inspect) (lambda (_target) state)))
            (unwind-protect
                (progn
                  ;; Before it has asked, the terminal knows no title.
                  (portal-terminal--changed "terminal:99")
                  (should (equal (portal-rex-tests--title buffer) "third"))
                  (setq state (plist-put state :title "third"))
                  (portal-terminal--changed "terminal:99")
                  (should (equal (portal-rex-tests--title buffer) "third")))
              (setq portal-view--target nil))))
        (portal-rex--view-closed))
      (should (equal (portal-rex-tests--title buffer) "third"))
      (portal-rex-tests--titles server "block:fake-1" "fourth")
      (portal-rex-tests--settle connection)
      (should (equal (portal-rex-tests--title buffer) "fourth")))))

;;; Where a block is, before a window shows it

(defmacro portal-rex-tests--with-directories (names &rest body)
  "Run BODY with each symbol in NAMES bound to a new directory, true name.
Each name is NAME's own with a space and an accent in it, so that a file
URL must be decoded.  The directories are deleted afterwards."
  (declare (indent 1))
  `(let ,(mapcar (lambda (name)
                   `(,name (directory-file-name
                            (file-truename (make-temp-file ,(format "rex %s é" name) t)))))
                 names)
     (unwind-protect (progn ,@body)
       ,@(mapcar (lambda (name) `(delete-directory ,name t)) names))))

(defun portal-rex-tests--url (path &optional host)
  "Return PATH as a file URL from HOST, by default this machine's name, encoded."
  (concat "file://" (or host (system-name))
          (replace-regexp-in-string
           "[ é]" (lambda (character) (if (equal character " ") "%20" "%C3%A9")) path t t)))

(defun portal-rex-tests--shell-in (pid directory &optional depth)
  "Return a process reply for a zsh block, its shell PID, in DIRECTORY.
DEPTH is as `portal-rex-tests--shell' takes it; each program runs there too."
  (let ((process (portal-rex-tests--shell pid depth)))
    (plist-put process :foreground
               (plist-put (copy-sequence (plist-get process :foreground)) :cwd directory))))

(defun portal-rex-tests--directory (buffer)
  "Return BUFFER's directory, as its metadata gives it.
BUFFER is a buffer or its name."
  (plist-get (portal-terminal-metadata (get-buffer buffer)) :directory))

(defun portal-rex-tests--reports (server block pwd)
  "Make the fake SERVER's BLOCK say that its program reported PWD."
  (portal-fake-rex-command server :block_event block :name "pwd_changed"
                           :payload (list :pwd pwd :owner (list :pid 40 :name "zsh"))))

(ert-deftest portal-rex-a-blocks-directory-is-known-before-it-is-shown ()
  (portal-rex-tests--with-directories (project elsewhere)
    (make-directory (expand-file-name ".git" project))
    (portal-rex-tests--with (server)
      (portal-fake-rex-command server :sessions [(:session_id "session:a" :label "work")])
      (portal-rex-tests--blocks server "a" (portal-rex-tests--block "1" "shell")
                                (portal-rex-tests--block "2" "reported")
                                (portal-rex-tests--block "3" "remote")
                                (portal-rex-tests--block "4" "gone")
                                (portal-rex-tests--block "5" "starting"))
      ;; A shell in its project; one whose shell reported a directory, which
      ;; wins over its process's; one that reported a directory from
      ;; another machine, and is where its process is; one in a directory
      ;; that is gone; one starting, with root's login in the foreground.
      (portal-fake-rex-command server :terminal "block:1"
                               :process (portal-rex-tests--shell-in 40 project))
      (portal-fake-rex-command server :terminal "block:2"
                               :process (portal-rex-tests--shell-in 50 project)
                               :pwd (portal-rex-tests--url elsewhere "localhost"))
      (portal-fake-rex-command server :terminal "block:3"
                               :process (portal-rex-tests--shell-in 60 project)
                               :pwd (portal-rex-tests--url elsewhere "build.example.com"))
      (portal-fake-rex-command server :terminal "block:4"
                               :process (portal-rex-tests--shell-in 70 "/nowhere/at/all"))
      (let ((login '(:pid 79 :user_id 0 :user "root" :name "login" :path "/usr/bin/login"
                     :cwd "/")))
        (portal-fake-rex-command server :terminal "block:5"
                                 :process (list :child login :foreground login
                                                :last_exit :null)))
      (let* ((connection (portal-rex-tests--connect server))
             (buffers (mapcar (lambda (name) (portal-rex-block-buffer connection
                                                                     (concat "block:" name)))
                              '("1" "2" "3" "4" "5"))))
        (portal-rex-tests--settle connection)
        (should-not (cl-some (lambda (buffer) (buffer-local-value 'portal-view--target buffer))
                             buffers))
        ;; Straight after connecting, no window having shown any of them,
        ;; each is where it is, as far as this machine can tell.
        (should (equal (mapcar #'portal-rex-tests--directory buffers)
                       (list (file-name-as-directory project)
                             (file-name-as-directory elsewhere)
                             (file-name-as-directory project)
                             nil nil)))
        (should (equal (mapcar (lambda (buffer)
                                 (buffer-local-value 'portal-rex-block-directory buffer))
                               buffers)
                       (list project elsewhere project "/nowhere/at/all" nil)))
        (should (equal (mapcar (apply-partially #'buffer-local-value 'default-directory)
                               buffers)
                       (list (file-name-as-directory project)
                             (file-name-as-directory elsewhere)
                             (file-name-as-directory project)
                             (expand-file-name "~/") (expand-file-name "~/"))))
        ;; A directory gives no block a project: its project is the one it
        ;; was started in from Emacs, or given, as a terminal's is.
        (should-not (cl-some (lambda (buffer)
                               (plist-get (portal-terminal-metadata buffer) :project))
                             buffers))
        (should-not (portal-terminal-buffers project))
        ;; Each block was asked once, beside its processes.
        (should (equal (portal-rex-tests--asked server connection 'programs)
                       (append '("session.attach_all" "session.list_blocks")
                               (make-list 5 "com.superlogical.terminal.program_status")
                               (make-list 5 "com.superlogical.terminal.process")
                               (make-list 5 "com.superlogical.terminal.pwd")
                               (make-list 5 "com.superlogical.terminal.title"))))))))

(ert-deftest portal-rex-a-blocks-directory-follows-its-events ()
  (portal-rex-tests--with-directories (first second third)
    (portal-rex-tests--with (server)
      (portal-fake-rex-command server :terminal "block:fake-1"
                               :process (portal-rex-tests--shell-in 40 first)
                               :pwd (portal-rex-tests--url first))
      ;; The answer is held back while the shell moves: it says the first
      ;; directory, and comes after the event that overtook it.
      (portal-fake-rex-command server :hold "com.superlogical.terminal.pwd")
      (let* ((connection (portal-rex-tests--connect server))
             (buffer (portal-rex-block-buffer connection "block:fake-1"))
             changed
             (portal-terminal--changed-functions
              (list (lambda (state) (push (list (buffer-name) state) changed)))))
        (portal-fake-rex-request server "com.superlogical.terminal.pwd")
        (portal-rex-tests--settle connection)
        ;; Until the shell's report comes, its process's directory.
        (should (equal (portal-rex-tests--directory buffer) (file-name-as-directory first)))
        (portal-rex-tests--reports server "block:fake-1" (portal-rex-tests--url second))
        (portal-rex-tests--settle connection)
        (should (equal (portal-rex-tests--directory buffer) (file-name-as-directory second)))
        (portal-fake-rex-command server :release "com.superlogical.terminal.pwd")
        (portal-rex-tests--settle connection)
        (should (equal (portal-rex-tests--directory buffer) (file-name-as-directory second)))
        (should (equal (buffer-local-value 'default-directory buffer)
                       (file-name-as-directory second)))
        ;; What lists terminals hears of each change, once.
        (should (equal (nreverse changed)
                       `((,(buffer-name buffer) (:program "zsh"))
                         (,(buffer-name buffer) (:directory ,(file-name-as-directory first)))
                         (,(buffer-name buffer) (:directory ,(file-name-as-directory second))))))
        ;; A program running elsewhere does not move a block whose shell
        ;; reports; a report from another machine is not taken.
        (setq changed nil)
        (portal-rex-tests--runs server "block:fake-1" :pid 41 :user_id 501 :name "vim"
                                :argv0 "vim" :cwd third)
        (portal-rex-tests--reports server "block:fake-1"
                                   (portal-rex-tests--url third "build.example.com"))
        (portal-rex-tests--settle connection)
        (should (equal (portal-rex-tests--directory buffer) (file-name-as-directory second)))
        (should (equal changed `((,(buffer-name buffer) (:program "vim")))))
        ;; A plain path is taken as it is.
        (portal-rex-tests--reports server "block:fake-1" third)
        (portal-rex-tests--settle connection)
        (should (equal (portal-rex-tests--directory buffer) (file-name-as-directory third)))
        ;; A project assigned stays wherever the block goes.
        (with-current-buffer buffer
          (make-directory (expand-file-name ".git" first))
          (let ((inhibit-message t)) (portal-terminal-set-project first))
          (portal-rex-tests--reports server "block:fake-1" second)
          (portal-rex-tests--settle connection)
          (should (equal (portal-terminal-metadata)
                         (list :name (buffer-name) :project (file-name-as-directory first)
                               :directory (file-name-as-directory second) :title nil
                               :program "vim" :progress nil :exited nil :quick nil
                               :status nil))))))))

(ert-deftest portal-rex-a-blocks-directory-follows-its-process-until-reported ()
  (portal-rex-tests--with-directories (first second)
    (portal-rex-tests--with (server)
      (portal-fake-rex-command server :terminal "block:fake-1"
                               :process (portal-rex-tests--shell-in 40 first))
      (let* ((connection (portal-rex-tests--connect server))
             (buffer (portal-rex-block-buffer connection "block:fake-1")))
        (portal-rex-tests--settle connection)
        (should (equal (portal-rex-tests--directory buffer) (file-name-as-directory first)))
        ;; A plain cd sends only its process, in its new directory.
        (portal-rex-tests--runs server "block:fake-1" :pid 40 :user_id 501 :name "zsh"
                                :argv0 "-zsh" :cwd second)
        (portal-rex-tests--settle connection)
        (should (equal (portal-rex-tests--directory buffer) (file-name-as-directory second)))
        ;; Nothing in the foreground, or root's login, leaves it there.
        (portal-rex-tests--runs server "block:fake-1")
        (portal-rex-tests--runs server "block:fake-1" :pid 39 :user_id 0 :name "login"
                                :cwd "/")
        (portal-rex-tests--settle connection)
        (should (equal (portal-rex-tests--directory buffer) (file-name-as-directory second)))))))

(ert-deftest portal-rex-a-blocks-directory-when-the-server-cannot-say ()
  (portal-rex-tests--with-directories (first)
    (portal-rex-tests--with (server)
      ;; A server without the method: each block is where its process is,
      ;; nothing is said, and a block made later is not asked.
      (portal-fake-rex-command server :sessions [(:session_id "session:a" :label "work")])
      (portal-rex-tests--blocks server "a" (portal-rex-tests--block "1" "shell"))
      (portal-fake-rex-command server :terminal "block:1"
                               :process (portal-rex-tests--shell-in 40 first)
                               :pwd (portal-rex-tests--url "/tmp"))
      (portal-fake-rex-command server :error "com.superlogical.terminal.pwd"
                               :code "method_not_found"
                               :message "method not found: \"pwd\"" :status 404)
      (let (connection)
        (should (equal (portal-rex-tests--messages
                         (setq connection (portal-rex-tests--connect server))
                         (portal-rex-tests--settle connection))
                       ""))
        (should (equal (portal-rex-tests--directory "*rex: work/shell*")
                       (file-name-as-directory first)))
        (portal-rex-tests--asked server connection)
        (portal-rex-tests--blocks server "a" (portal-rex-tests--block "1" "shell")
                                  (portal-rex-tests--block "2" "later"))
        (portal-rex-tests--session-event server "a" "block_created" :block_id "block:2")
        (portal-rex-tests--settle connection)
        (should (get-buffer "*rex: work/later*"))
        (should (equal (portal-rex-tests--asked server connection 'programs)
                       '("session.list_blocks" "com.superlogical.terminal.program_status"
                         "com.superlogical.terminal.process"
                         "com.superlogical.terminal.title")))))))

(ert-deftest portal-rex-buffers-follow-blocks ()
  (portal-rex-tests--with (server)
    (portal-fake-rex-command server :sessions [(:session_id "session:a" :label "work")])
    (portal-rex-tests--blocks server "a" (portal-rex-tests--block "1" "api"))
    (let* ((connection (portal-rex-tests--connect server))
           (first (portal-rex-block-buffer connection "block:1"))
           (refuse (lambda () (not portal-rex-block-id)))
           second)
      (should (equal (portal-rex-tests--asked server connection)
                     '("session.attach_all" "session.list_blocks")))
      ;; A block made elsewhere gets a buffer.  Its event has only its ID, so
      ;; the session is asked for its blocks.
      (portal-rex-tests--blocks server "a" (portal-rex-tests--block "1" "api")
                                (portal-rex-tests--block "2" "shell" "detached"))
      (portal-rex-tests--session-event server "a" "block_created" :block_id "block:2")
      (portal-rex-tests--until connection
                               (lambda () (portal-rex-block-buffer connection "block:2")))
      (setq second (portal-rex-block-buffer connection "block:2"))
      (should (equal (portal-rex-tests--names) '("*rex: work/api*" "*rex: work/shell*")))
      (with-current-buffer second
        (should (eq portal-rex-block-connection connection))
        (should (equal portal-rex-block-id "block:2"))
        (should (equal portal-rex-session-id "session:a")))
      ;; A new label arrives as a change of the session's view.  The buffer
      ;; is renamed, and is the same buffer.
      (portal-rex-tests--blocks server "a" (portal-rex-tests--block "1" "server")
                                (portal-rex-tests--block "2" "shell" "detached"))
      (portal-rex-tests--session-event server "a" "session_view_changed" :revision 2)
      (portal-rex-tests--until connection
                               (lambda () (equal (buffer-name first) "*rex: work/server*")))
      (should (eq (portal-rex-block-buffer connection "block:1") first))
      (should (string-match-p "\\`Rex block server, in session work\\."
                              (with-current-buffer first (buffer-string))))
      (with-current-buffer first
        (should (eq portal-rex-block-connection connection))
        (should (equal portal-rex-block-id "block:1"))
        (should (equal portal-rex-session-id "session:a")))
      (should (equal (buffer-name second) "*rex: work/shell*"))
      ;; A name another buffer has is made unique.
      (portal-rex-tests--blocks server "a" (portal-rex-tests--block "1" "shell")
                                (portal-rex-tests--block "2" "shell" "detached"))
      (portal-rex-tests--session-event server "a" "session_view_changed" :revision 3)
      (portal-rex-tests--until connection
                               (lambda () (equal (buffer-name first) "*rex: work/shell*<2>")))
      ;; A view that changes without a label changing renames nothing.
      (portal-rex-tests--session-event server "a" "session_view_changed" :revision 4)
      (portal-rex-tests--settle connection)
      (should (equal (portal-rex-tests--names) '("*rex: work/shell*" "*rex: work/shell*<2>")))
      ;; Events that are not about blocks or labels ask the server nothing.
      (portal-rex-tests--asked server connection)
      (portal-rex-tests--session-event server "a" "window_created" :window_id "window:1")
      (portal-rex-tests--session-event server "a" "client_connected" :client_id "client:1")
      (portal-fake-rex-command server :event '(:type "tailscale_status_changed"))
      (should-not (portal-rex-tests--asked server connection))
      ;; A closed block's buffer is killed.  Nothing asks, whatever would,
      ;; and the server is told nothing.
      (let ((kill-buffer-query-functions (list refuse)))
        (should-not (kill-buffer second))
        (portal-rex-tests--session-event server "a" "block_closed" :block_id "block:2")
        (portal-rex-tests--until connection (lambda () (not (buffer-live-p second)))))
      (should (equal (portal-rex-tests--names) '("*rex: work/shell*<2>")))
      (should-not (portal-rex-block-buffer connection "block:2"))
      (should-not (portal-rex-tests--asked server connection))
      ;; A block that the server no longer lists has closed, whether or not
      ;; its event came.
      (portal-rex-tests--blocks server "a")
      (portal-rex-tests--session-event server "a" "session_view_changed" :revision 5)
      (portal-rex-tests--until connection (lambda () (not (buffer-live-p first))))
      (should-not (portal-rex-buffers))
      ;; Events for blocks and sessions it never heard of harm nothing.
      (portal-rex-tests--session-event server "a" "block_closed" :block_id "block:nine")
      (portal-rex-tests--session-event server "zz" "block_created" :block_id "block:ten")
      (portal-rex-tests--session-event server "zz" "session_label_changed" :label "new")
      (portal-fake-rex-command server :event '(:type "session_destroyed"
                                               :payload (:session_id "session:zz")))
      (portal-rex-tests--settle connection)
      (should-not (portal-rex-buffers))
      (should (equal (portal-rex-connection-sessions connection)
                     [(:session_id "session:a" :label "work")])))))

(ert-deftest portal-rex-buffers-and-sessions-follow-sessions ()
  (portal-rex-tests--with (server)
    (portal-fake-rex-command server :sessions [(:session_id "session:a" :label "work")])
    (portal-rex-tests--blocks server "a" (portal-rex-tests--block "1" "api")
                              (portal-rex-tests--block "2" "shell"))
    (let* ((connection (portal-rex-tests--connect server))
           (api (portal-rex-block-buffer connection "block:1"))
           seen
           (portal-rex-event-functions
            (list (lambda (from event)
                    ;; The hook finds the sessions as the event left them.
                    (push (list (plist-get (plist-get event :payload) :type)
                                (mapcar (lambda (session) (plist-get session :label))
                                        (portal-rex-connection-sessions from)))
                          seen)))))
      ;; A new session joins the connection's sessions, and its blocks get
      ;; buffers, though no event names them.
      (portal-fake-rex-command server :sessions [(:session_id "session:a" :label "work")
                                                 (:session_id "session:b" :label "play")])
      (portal-rex-tests--blocks server "b" (portal-rex-tests--block "3" "shell"))
      (portal-fake-rex-command server :event '(:type "session_created"
                                               :payload (:session (:session_id "session:b"
                                                                   :label "play"))))
      (portal-rex-tests--until connection
                               (lambda () (portal-rex-block-buffer connection "block:3")))
      (should (equal (portal-rex-connection-sessions connection)
                     [(:session_id "session:a" :label "work")
                      (:session_id "session:b" :label "play")]))
      (should (equal (portal-rex-tests--names connection "b") '("*rex: play/shell*")))
      (with-current-buffer "*rex: play/shell*"
        (should (equal portal-rex-session-id "session:b")))
      ;; A renamed session renames its buffers, and no other's.
      (portal-rex-tests--session-event server "a" "session_label_changed" :label "play")
      (portal-rex-tests--until connection
                               (lambda () (equal (buffer-name api) "*rex: play/api*")))
      (should (equal (portal-rex-connection-sessions connection)
                     [(:session_id "session:a" :label "play")
                      (:session_id "session:b" :label "play")]))
      (should (equal (portal-rex-tests--names connection "a")
                     '("*rex: play/api*" "*rex: play/shell*<2>")))
      (should (equal (portal-rex-tests--names connection "b") '("*rex: play/shell*")))
      (with-current-buffer api
        (should (equal (portal-rex-session-label) "play"))
        (should (string-match-p "\\`Rex block api, in session play\\." (buffer-string)))
        (should (equal portal-rex-session-id "session:a")))
      ;; A moved session moves in the connection's sessions.
      (portal-fake-rex-command server :event '(:type "session_moved"
                                               :payload (:session_id "session:b"
                                                         :before_session_id "session:a")))
      (portal-rex-tests--settle connection)
      (should (equal (mapcar (lambda (session) (plist-get session :session_id))
                             (portal-rex-connection-sessions connection))
                     '("session:b" "session:a")))
      (portal-fake-rex-command server :event '(:type "session_moved"
                                               :payload (:session_id "session:b")))
      (portal-rex-tests--settle connection)
      (should (equal (mapcar (lambda (session) (plist-get session :session_id))
                             (portal-rex-connection-sessions connection))
                     '("session:a" "session:b")))
      ;; A destroyed session takes its buffers with it, and asks nothing.
      (portal-rex-tests--asked server connection)
      (portal-fake-rex-command server :event '(:type "session_destroyed"
                                               :payload (:session_id "session:a")))
      (portal-rex-tests--until connection (lambda () (not (buffer-live-p api))))
      (should (equal (portal-rex-tests--names) '("*rex: play/shell*")))
      (should (equal (portal-rex-connection-sessions connection)
                     [(:session_id "session:b" :label "play")]))
      (should-not (portal-rex-tests--asked server connection))
      (should (equal (reverse seen)
                     '(("session_created" ("work" "play")) ("session_event" ("play" "play"))
                       ("session_moved" ("play" "play")) ("session_moved" ("play" "play"))
                       ("session_destroyed" ("play"))))))))

(ert-deftest portal-rex-answers-that-are-late-make-no-buffer-for-what-has-gone ()
  (portal-rex-tests--with (server)
    (portal-fake-rex-command server :sessions [(:session_id "session:a" :label "work")
                                               (:session_id "session:b" :label "play")])
    (portal-rex-tests--blocks server "a" (portal-rex-tests--block "1" "api"))
    (portal-rex-tests--blocks server "b" (portal-rex-tests--block "9" "shell"))
    (let ((connection (portal-rex-tests--connect server)))
      (portal-rex-tests--asked server connection)
      ;; A block made and closed while the server is asked: the answer, from
      ;; before it closed, lists it, and it gets no buffer.
      (portal-fake-rex-command server :hold "session.list_blocks")
      (portal-rex-tests--blocks server "a" (portal-rex-tests--block "1" "api")
                                (portal-rex-tests--block "2" "gone")
                                (portal-rex-tests--block "3" "stays"))
      (portal-rex-tests--session-event server "a" "block_created" :block_id "block:2")
      (portal-rex-call connection "server.version")
      (portal-rex-tests--blocks server "a" (portal-rex-tests--block "1" "api")
                                (portal-rex-tests--block "3" "stays"))
      (portal-rex-tests--session-event server "a" "block_closed" :block_id "block:2")
      (portal-rex-call connection "server.version")
      (portal-fake-rex-command server :release "session.list_blocks")
      (portal-rex-tests--settle connection)
      (should (equal (portal-rex-tests--names connection "a")
                     '("*rex: work/api*" "*rex: work/stays*")))
      ;; No second answer put that right: the server was asked once.
      (should (equal (portal-rex-tests--asked server connection) '("session.list_blocks")))
      ;; A label that changes while the server is asked is the one that
      ;; stays, and one question is out for a session at a time: however
      ;; many changes there were, it is asked once more when the answer comes.
      (portal-fake-rex-command server :hold "session.list_blocks")
      (portal-rex-tests--blocks server "a" (portal-rex-tests--block "1" "second")
                                (portal-rex-tests--block "3" "stays"))
      (portal-rex-tests--session-event server "a" "session_view_changed" :revision 2)
      (portal-rex-call connection "server.version")
      (dolist (label '("third" "fourth" "fifth"))
        (portal-rex-tests--blocks server "a" (portal-rex-tests--block "1" label)
                                  (portal-rex-tests--block "3" "stays"))
        (portal-rex-tests--session-event server "a" "session_view_changed" :revision 3))
      (portal-rex-call connection "server.version")
      (portal-fake-rex-command server :release "session.list_blocks")
      (portal-rex-tests--settle connection)
      (should (equal (portal-rex-tests--names connection "a")
                     '("*rex: work/fifth*" "*rex: work/stays*")))
      (should (equal (portal-rex-tests--asked server connection)
                     '("session.list_blocks" "session.list_blocks")))
      ;; A session destroyed while the server is asked: the answer makes
      ;; nothing, and neither does one that says the session is not there.
      (portal-fake-rex-command server :hold "session.list_blocks")
      (portal-rex-tests--blocks server "b" (portal-rex-tests--block "9" "shell")
                                (portal-rex-tests--block "8" "late"))
      (portal-rex-tests--session-event server "b" "block_created" :block_id "block:8")
      (portal-rex-call connection "server.version")
      (portal-fake-rex-command server :sessions [(:session_id "session:a" :label "work")])
      (portal-fake-rex-command server :event '(:type "session_destroyed"
                                               :payload (:session_id "session:b")))
      (portal-rex-call connection "server.version")
      (portal-fake-rex-command server :release "session.list_blocks")
      (portal-rex-tests--settle connection)
      (should (equal (portal-rex-tests--names)
                     '("*rex: work/fifth*" "*rex: work/stays*")))
      (portal-fake-rex-command server :sessions [(:session_id "session:a" :label "work")
                                                 (:session_id "session:c" :label "brief")])
      (portal-fake-rex-command server :event '(:type "session_created"
                                               :payload (:session (:session_id "session:c"
                                                                   :label "brief"))))
      (portal-fake-rex-command server :sessions [(:session_id "session:a" :label "work")])
      (should-not (string-search "Cannot list"
                                 (portal-rex-tests--messages
                                   (portal-rex-tests--settle connection))))
      ;; Any other failure is said, and the connection carries on.
      (portal-fake-rex-command server :error "session.list_blocks" :code "internal"
                               :message "out of sorts" :status 500)
      (portal-rex-tests--session-event server "a" "session_view_changed" :revision 4)
      (should (equal (portal-rex-tests--messages (portal-rex-tests--settle connection))
                     "Cannot list the blocks of Rex session work: out of sorts\n"))
      (should (portal-rex-live-p connection))
      (should (equal (portal-rex-tests--names)
                     '("*rex: work/fifth*" "*rex: work/stays*"))))))

(ert-deftest portal-rex-disconnecting-kills-the-buffers-and-ends-nothing ()
  (portal-rex-tests--with (left right)
    (portal-fake-rex-command left :sessions [(:session_id "session:l" :label "left")])
    (portal-rex-tests--blocks left "l" (portal-rex-tests--block "1" "one")
                              (portal-rex-tests--block "2" "two"))
    (portal-fake-rex-command right :sessions [(:session_id "session:r" :label "right")])
    (portal-rex-tests--blocks right "r" (portal-rex-tests--block "1" "one"))
    (let* ((first (portal-rex-tests--connect left))
           (second (portal-rex-tests--connect right))
           (refuse (lambda () (not portal-rex-block-id)))
           ;; What a list asks of each block is left out: a kill asks the
           ;; input mode first.
           (requests (lambda (server)
                       (cl-remove-if
                        (lambda (method)
                          (member method '("com.superlogical.terminal.program_status"
                                           "com.superlogical.terminal.process"
                                           "com.superlogical.terminal.pwd"
                                           "com.superlogical.terminal.title")))
                        (mapcar (lambda (report)
                                  (plist-get (plist-get report :request) :method))
                                (cl-remove-if-not
                                 (lambda (report) (plist-member report :request))
                                 (portal-fake-rex-reports server)))))))
      ;; Two servers may both have a block:1.
      (should (equal (portal-rex-tests--names first) '("*rex: left/one*" "*rex: left/two*")))
      (should (equal (portal-rex-tests--names second) '("*rex: right/one*")))
      (should-not (eq (portal-rex-block-buffer first "block:1")
                      (portal-rex-block-buffer second "block:1")))
      ;; Disconnecting kills that connection's buffers, without asking, and
      ;; asks the server for nothing.
      (let ((kill-buffer-query-functions (list refuse)))
        (portal-rex-disconnect first))
      (should-not (portal-rex-buffers first))
      (should (equal (portal-rex-tests--names) '("*rex: right/one*")))
      (portal-fake-rex-take left :disconnected)
      (should (equal (funcall requests left) '("session.attach_all" "session.list_blocks")))
      ;; Losing the connection keeps them, marked, until it ends.
      (portal-fake-rex-command right :drop t)
      (let ((inhibit-message t)
            (kill-buffer-query-functions (list refuse)))
        (portal-rex-tests--until second
                                 (lambda () (eq (portal-rex-connection-state second) 'lost)))
        (should (equal (portal-rex-tests--names) '("*rex: right/one*")))
        (with-current-buffer "*rex: right/one*"
          (should portal-rex--disconnected)
          (should (member '(portal-rex--disconnected ":disconnected") mode-line-process))
          (should (string-match-p "connecting again by itself" (buffer-string))))
        (portal-rex-disconnect second))
      (should-not (portal-rex-buffers))
      (should-not (get-buffer "*rex: right/one*"))
      (portal-fake-rex-take right :disconnected)
      (should (equal (funcall requests right) '("session.attach_all" "session.list_blocks")))
      ;; Connecting again makes them again.
      (let ((again (portal-rex-tests--connect left)))
        (should (equal (portal-rex-tests--names again)
                       '("*rex: left/one*" "*rex: left/two*")))))))

(ert-deftest portal-rex-killing-a-buffer-asking-nothing-leaves-its-block ()
  (portal-rex-tests--with (server)
    (portal-fake-rex-command server :sessions [(:session_id "session:a" :label "work")])
    (portal-rex-tests--blocks server "a" (portal-rex-tests--block "1" "api")
                              (portal-rex-tests--block "2" "logs"))
    (let* ((connection (portal-rex-tests--connect server))
           (buffer (portal-rex-block-buffer connection "block:1")))
      (portal-rex-tests--asked server connection)
      ;; A kill that runs no question, as when a caller binds the questions
      ;; away, cannot know the block is idle: it only kills the buffer, and
      ;; says so.
      (should (equal (portal-rex-tests--messages
                       (with-current-buffer buffer
                         (let ((kill-buffer-query-functions nil))
                           (should (kill-buffer buffer)))))
                     "Killed only the buffer: block api still runs on its Rex server, and gets a buffer again when Emacs next connects\n"))
      (should-not (portal-rex-block-buffer connection "block:1"))
      (should-not (portal-rex-tests--asked server connection))
      ;; The block gets no second buffer while Emacs stays connected.
      (portal-rex-tests--session-event server "a" "session_view_changed" :revision 2)
      (portal-rex-tests--settle connection)
      (should (equal (portal-rex-tests--names) '("*rex: work/logs*")))
      ;; Its closing later is nothing.
      (portal-rex-tests--blocks server "a" (portal-rex-tests--block "2" "logs"))
      (portal-rex-tests--session-event server "a" "block_closed" :block_id "block:1")
      (portal-rex-tests--settle connection)
      (should (equal (portal-rex-tests--names) '("*rex: work/logs*")))
      ;; Portal's own kills say nothing.
      (should (equal (portal-rex-tests--messages
                       (portal-rex-tests--session-event server "a" "block_closed"
                                                        :block_id "block:2")
                       (portal-rex-tests--settle connection))
                     ""))
      (should-not (portal-rex-buffers))
      ;; The next connection has a buffer for every block again.
      (portal-rex-tests--blocks server "a" (portal-rex-tests--block "1" "api"))
      (portal-rex-disconnect connection)
      (should (equal (portal-rex-tests--names (portal-rex-tests--connect server))
                     '("*rex: work/api*"))))))

;;; Ending a block by killing its buffer

(ert-deftest portal-rex-idle-is-a-shell-at-its-prompt ()
  ;; The cases the idle spike tried (portal/rex-block-idle-detection.md in
  ;; the notes): only a block's own shell, reading with its line editor,
  ;; is idle.
  (let ((login (lambda (&rest depth) (portal-rex-tests--shell 40 depth)))
        (alone (lambda (name argv0)
                 (let ((child (list :pid 7 :user_id 501 :name name :argv0 argv0)))
                   (list :child child :foreground child :last_exit :null))))
        (raw portal-rex-tests--raw)
        (cooked portal-rex-tests--cooked)
        (pager '(:echo :false :canonical :false :signals t))
        (editor '(:echo :false :canonical :false :signals :false)))
    (dolist (case `((t ,raw ,(funcall login))
                    ;; A shell with jobs, which neither reply shows.
                    (t ,raw ,(funcall login))
                    ;; A login shell started with no login above it.
                    (t ,raw ,(funcall alone "zsh" "-zsh"))
                    ;; A program, or the shell busy with its own code.
                    (nil ,cooked ,(funcall login '("sleep" "sleep")))
                    (nil ,cooked ,(funcall login))
                    (nil ,editor ,(funcall login '("vim" "vim")))
                    (nil ,pager ,(funcall login '("git" "git") '("less" "less")))
                    ;; A nested shell and a subshell, deeper than the shell.
                    (nil ,raw ,(funcall login '("zsh" "/bin/zsh")))
                    (nil ,cooked ,(funcall login '("zsh" "-zsh")))
                    ;; A program the shell exec'd: login in the foreground.
                    (nil ,cooked ,(let ((reply (funcall login)))
                                    (plist-put (plist-put reply :foreground (plist-get reply :child))
                                               :ancestors nil)))
                    ;; A block started with a command, and a shell not a login one.
                    (nil ,editor ,(funcall alone "nvim" "nvim"))
                    (nil ,raw ,(funcall alone "zsh" "zsh"))
                    ;; A block starting, or between programs: no foreground.
                    (nil ,raw (:child (:pid 3 :user_id 0 :name "login") :foreground :null
                               :last_exit :null))
                    (nil ,raw (:child :null :foreground :null :last_exit :null))
                    ;; Replies without what the test needs.
                    (nil nil ,(funcall login))
                    (nil ,raw nil)))
      (should (eq (and (portal-rex--idle-p (nth 1 case) (nth 2 case)) t) (car case)))))
  ;; A program is named as Rex labels it.
  (should (equal (portal-rex--program (portal-rex-tests--shell 40)) "zsh"))
  (should (equal (portal-rex--program (portal-rex-tests--shell 40 '(("vim" "/usr/bin/vim"))))
                 "vim"))
  (should (equal (portal-rex--program (portal-rex-tests--shell
                                       40 '(("node" "node" :script "/work/agent.js"))))
                 "agent.js"))
  ;; Root's login, in the foreground while a block starts or for a program
  ;; the shell exec'd, names nothing.
  (should-not (portal-rex--program '(:foreground (:pid 1 :user_id 0 :name "login"))))
  (should (equal (portal-rex--program '(:foreground (:pid 1 :user_id 501 :name "login"))) "login"))
  (should-not (portal-rex--program '(:foreground :null))))

(ert-deftest portal-rex-killing-an-idle-blocks-buffer-ends-it ()
  (portal-rex-tests--with (server)
    (portal-fake-rex-command server :sessions [(:session_id "session:a" :label "work")])
    (portal-rex-tests--blocks server "a"
                              (append (portal-rex-tests--block "1" "api") '(:window_id "window:1"))
                              (portal-rex-tests--block "2" "logs")
                              (portal-rex-tests--block "3" "done"))
    (let* ((connection (portal-rex-tests--connect server))
           (api (portal-rex-block-buffer connection "block:1"))
           (done (portal-rex-block-buffer connection "block:3"))
           (blocks (portal-rex-connection-blocks connection)))
      (portal-rex-tests--idle server "block:1")
      (portal-rex-tests--asked server connection)
      ;; At its prompt, it ends at once: no question, and nothing said.
      (should (equal (portal-rex-tests--messages
                       (should-not (portal-rex-tests--asking nil (should (kill-buffer api)))))
                     ""))
      (should-not (buffer-live-p api))
      (should (equal (portal-rex-tests--request server "block.close")
                     '(:session_id "session:a" :block_id "block:1")))
      ;; Its block_closed, and the change to the session's windows, find
      ;; nothing to do.
      (portal-rex-tests--until connection (lambda () (not (gethash "block:1" blocks))))
      (portal-rex-tests--settle connection)
      (should (equal (portal-rex-tests--names) '("*rex: work/done*" "*rex: work/logs*")))
      (should (equal (portal-rex-tests--asked server connection)
                     (append portal-rex-tests--asks '("session.list_blocks"))))
      ;; A block whose program has exited ends without a question too, the
      ;; option set to always ask included.
      (portal-rex-tests--terminal server "block:3" portal-rex-tests--cooked
                                  '(:child :null :foreground :null :last_exit (:exit_code 0)))
      (let ((portal-terminal-confirm-kill 'always))
        (should-not (portal-rex-tests--asking nil (should (kill-buffer done)))))
      (should (equal (portal-rex-tests--request server "block.close")
                     '(:session_id "session:a" :block_id "block:3")))
      (portal-rex-tests--until connection (lambda () (not (gethash "block:3" blocks))))
      (should (equal (portal-rex-tests--names) '("*rex: work/logs*"))))))

(ert-deftest portal-rex-killing-a-busy-blocks-buffer-asks-first ()
  (portal-rex-tests--with (server)
    (portal-fake-rex-command server :sessions [(:session_id "session:a" :label "work")])
    (portal-rex-tests--blocks server "a" (portal-rex-tests--block "1" "api")
                              (portal-rex-tests--block "2" "agent"))
    (let* ((connection (portal-rex-tests--connect server))
           (api (portal-rex-block-buffer connection "block:1"))
           (agent (portal-rex-block-buffer connection "block:2")))
      (portal-rex-tests--sleeping server "block:1")
      (portal-rex-tests--terminal server "block:2" '(:echo :false :canonical :false :signals :false)
                                  (portal-rex-tests--shell
                                   40 '(("node" "node" :script "/work/agent.js"))))
      (portal-rex-tests--asked server connection)
      ;; Asked, naming the block and its program; no keeps both.
      (should (equal (portal-rex-tests--asking '(nil) (should-not (kill-buffer api)))
                     '("Rex block work/api is running sleep; end it? ")))
      (should (buffer-live-p api))
      (should (equal (portal-rex-tests--asked server connection) portal-rex-tests--asks))
      ;; Yes ends it.
      (should (equal (portal-rex-tests--asking '(t) (should (kill-buffer api)))
                     '("Rex block work/api is running sleep; end it? ")))
      (should-not (buffer-live-p api))
      (should (equal (portal-rex-tests--asked server connection)
                     (append portal-rex-tests--asks '("block.close"))))
      ;; An agent is named by its script.
      (should (equal (portal-rex-tests--asking '(nil) (kill-buffer agent))
                     '("Rex block work/agent is running agent.js; end it? ")))
      (should (buffer-live-p agent)))))

(ert-deftest portal-rex-killing-asks-when-the-server-cannot-say ()
  (portal-rex-tests--with (server)
    (portal-fake-rex-command server :sessions [(:session_id "session:a" :label "work")])
    (portal-rex-tests--blocks server "a" (portal-rex-tests--block "1" "api"))
    (let* ((connection (portal-rex-tests--connect server))
           (api (portal-rex-block-buffer connection "block:1"))
           (portal-rex--busy-timeout 0.2))
      (portal-rex-tests--idle server "block:1")
      (portal-rex-tests--asked server connection)
      ;; No answer in time: it may be busy, so it asks, saying why, after
      ;; waiting no longer than the timeout.
      (portal-fake-rex-command server :silent "com.superlogical.terminal.process")
      (let ((start (float-time)))
        (should (equal (portal-rex-tests--asking '(nil) (should-not (kill-buffer api)))
                       '("Rex block work/api may be busy (no answer within 0.2 seconds); end it? ")))
        (should (< (- (float-time) start) 1)))
      (should (buffer-live-p api))
      ;; The answer that comes too late is forgotten.
      (should-not (portal-rex-connection-calls connection))
      (should (equal (portal-rex-tests--asked server connection) portal-rex-tests--asks))
      ;; An error: the same, in the server's words.
      (portal-fake-rex-command server :result "com.superlogical.terminal.process"
                               :payload (portal-rex-tests--shell 40))
      (portal-fake-rex-command server :error "com.superlogical.terminal.input_mode"
                               :code "method_not_found" :message "no handler for input_mode"
                               :status 404)
      (should (equal (portal-rex-tests--asking '(nil) (should-not (kill-buffer api)))
                     '("Rex block work/api is running zsh; end it? ")))
      ;; Named, when the process is known; otherwise by the error.
      (portal-fake-rex-command server :error "com.superlogical.terminal.process"
                               :code "not_found" :message "block is gone" :status 404)
      (should (equal (portal-rex-tests--asking '(nil) (should-not (kill-buffer api)))
                     '("Rex block work/api may be busy (no handler for input_mode); end it? ")))
      (should (buffer-live-p api))
      (should (equal (portal-rex-tests--asked server connection)
                     (append portal-rex-tests--asks portal-rex-tests--asks)))
      ;; Yes ends it all the same.
      (portal-rex-tests--asking '(t) (should (kill-buffer api)))
      (should (equal (portal-rex-tests--request server "block.close")
                     '(:session_id "session:a" :block_id "block:1"))))))

(ert-deftest portal-rex-killing-follows-the-option ()
  (portal-rex-tests--with (server)
    (portal-fake-rex-command server :sessions [(:session_id "session:a" :label "work")])
    (portal-rex-tests--blocks server "a" (portal-rex-tests--block "1" "idle")
                              (portal-rex-tests--block "2" "busy"))
    (let* ((connection (portal-rex-tests--connect server))
           (idle (portal-rex-block-buffer connection "block:1"))
           (busy (portal-rex-block-buffer connection "block:2")))
      (portal-rex-tests--idle server "block:1")
      (portal-rex-tests--sleeping server "block:2")
      (portal-rex-tests--asked server connection)
      ;; always: an idle block asks too.
      (let ((portal-terminal-confirm-kill 'always))
        (should (equal (portal-rex-tests--asking '(nil) (should-not (kill-buffer idle)))
                       '("End Rex block work/idle, zsh at its prompt? ")))
        (should (equal (portal-rex-tests--asking '(nil) (should-not (kill-buffer busy)))
                       '("Rex block work/busy is running sleep; end it? "))))
      (should (equal (portal-rex-tests--asked server connection)
                     (append portal-rex-tests--asks portal-rex-tests--asks)))
      ;; nil: nothing asks, and the server is not asked whether it is busy.
      (let ((portal-terminal-confirm-kill nil))
        (should-not (portal-rex-tests--asking nil (should (kill-buffer busy)))))
      (should (equal (portal-rex-tests--asked server connection) '("block.close")))
      (should-not (buffer-live-p busy)))))

(ert-deftest portal-rex-killing-ends-nothing-once-the-server-goes ()
  (portal-rex-tests--with (server)
    (portal-fake-rex-command server :sessions [(:session_id "session:a" :label "work")])
    (portal-rex-tests--blocks server "a" (portal-rex-tests--block "1" "api"))
    ;; The server goes while Emacs waits for it to say whether the block is
    ;; busy: the kill returns, asking nothing, and only the buffer goes.
    (let* ((connection (portal-rex-tests--connect server))
           (api (portal-rex-block-buffer connection "block:1"))
           (portal-rex--busy-timeout 2)
           (start (float-time)))
      ;; Wait for the listing's own `process' query to finish before arming
      ;; :hold/:after on the same method for the kill below.
      (portal-rex-tests--settle connection)
      (portal-fake-rex-command server :hold "com.superlogical.terminal.process")
      (portal-fake-rex-command server :after "com.superlogical.terminal.process"
                               :then [(:drop t)])
      (should (string-match-p
               "\\`Lost the Rex server at .*; connecting again\nKilled only the buffer: block api still runs.*\n\\'"
               (portal-rex-tests--messages
                 (should-not (portal-rex-tests--asking nil (should (kill-buffer api)))))))
      (should (< (- (float-time) start) 1.5))
      (should-not (buffer-live-p api))
      (should-not (portal-rex-live-p connection))
      (portal-rex-disconnect connection))
    ;; It goes while the question waits for an answer: yes ends nothing,
    ;; as there is no buffer left and no server to tell.
    (portal-fake-rex-command server :release "com.superlogical.terminal.process")
    (portal-fake-rex-take server :disconnected)
    (let* ((connection (portal-rex-tests--connect server))
           (api (portal-rex-block-buffer connection "block:1")))
      (portal-rex-tests--sleeping server "block:1")
      (cl-letf (((symbol-function 'y-or-n-p)
                 (lambda (_prompt)
                   (portal-fake-rex-command server :drop t)
                   (let ((inhibit-message t))
                     (portal-rex-tests--until
                      connection (lambda () (not (portal-rex-live-p connection)))))
                   t)))
        (let ((inhibit-message t))
          (should (kill-buffer api))))
      (should-not (buffer-live-p api))
      (portal-rex-disconnect connection)
      (portal-fake-rex-take server :disconnected)
      (should-not (cl-find-if (lambda (report)
                                (equal (plist-get (plist-get report :request) :method) "block.close"))
                              (portal-fake-rex-reports server))))
    ;; A server that takes the end and never answers costs no wait.
    (portal-fake-rex-command server :silent "block.close")
    (let* ((connection (portal-rex-tests--connect server))
           (api (portal-rex-block-buffer connection "block:1"))
           (start (float-time)))
      (portal-rex-tests--idle server "block:1")
      (should (kill-buffer api))
      (should (< (- (float-time) start) 1))
      (should (equal (portal-rex-tests--request server "block.close")
                     '(:session_id "session:a" :block_id "block:1")))
      ;; Disconnecting before it answers leaves the end in doubt, and says so.
      (should (equal (portal-rex-tests--messages (portal-rex-disconnect connection))
                     "Rex block api may still run: the connection ended before the server said it had closed it\n")))
    ;; One that refuses it says so, and the block keeps running.  (The
    ;; silent close above closed the block, as a server that never answers
    ;; might.)
    (portal-rex-tests--blocks server "a" (portal-rex-tests--block "1" "api"))
    (portal-fake-rex-command server :error "block.close" :code "conflict"
                             :message "the block is busy placing" :status 409)
    (let* ((connection (portal-rex-tests--connect server))
           (api (portal-rex-block-buffer connection "block:1")))
      (should api)
      (should (equal (portal-rex-tests--messages
                       (should (kill-buffer api))
                       (portal-rex-tests--settle connection))
                     "Cannot end Rex block api: the block is busy placing; it still runs, and gets a buffer again when Emacs next connects\n")))))

(ert-deftest portal-rex-kills-the-server-makes-end-nothing ()
  ;; The buffers Portal kills because a block, a session or a server went
  ;; ask nothing and end nothing, whatever the option says.
  (portal-rex-tests--with (server)
    (portal-fake-rex-command server :sessions [(:session_id "session:a" :label "work")
                                               (:session_id "session:b" :label "play")])
    (portal-rex-tests--blocks server "a" (portal-rex-tests--block "1" "closed")
                              (portal-rex-tests--block "2" "unlisted")
                              (portal-rex-tests--block "3" "kept"))
    (portal-rex-tests--blocks server "b" (portal-rex-tests--block "4" "destroyed"))
    (dolist (block '("block:1" "block:2" "block:3" "block:4"))
      (portal-rex-tests--sleeping server block))
    (let ((portal-terminal-confirm-kill 'always)
          (connection (portal-rex-tests--connect server)))
      (portal-rex-tests--asked server connection)
      (should-not
       (portal-rex-tests--asking nil
         (portal-rex-tests--session-event server "a" "block_closed" :block_id "block:1")
         (portal-rex-tests--blocks server "a" (portal-rex-tests--block "3" "kept"))
         (portal-rex-tests--session-event server "a" "session_view_changed" :revision 2)
         (portal-fake-rex-command server :event '(:type "session_destroyed"
                                                  :payload (:session_id "session:b")))
         (portal-rex-tests--settle connection)
         (should (equal (portal-rex-tests--names) '("*rex: work/kept*")))
         (portal-rex-disconnect connection)
         (should-not (portal-rex-buffers))
         ;; A connection the server ends for good too.
         (setq connection (portal-rex-tests--connect server))
         (portal-fake-rex-command server :close 1002 :reason "protocol error")
         (let ((inhibit-message t))
           (portal-rex-tests--until connection
                                    (lambda () (not (portal-rex-connection-id connection)))))
         (should-not (portal-rex-buffers))))
      ;; A kill would ask the input mode, which a list never does.
      (should-not (cl-intersection '("block.close" "com.superlogical.terminal.input_mode")
                                   (mapcar (lambda (report)
                                             (plist-get (plist-get report :request) :method))
                                           (portal-fake-rex-reports server))
                                   :test #'equal)))))

(ert-deftest portal-rex-every-way-of-killing-asks-the-same ()
  (require 'ibuf-ext)
  (require 'portal-terminal-embark)
  (portal-rex-tests--with (server)
    (portal-fake-rex-command server :sessions [(:session_id "session:a" :label "work")])
    (portal-rex-tests--blocks server "a" (portal-rex-tests--block "1" "one")
                              (portal-rex-tests--block "2" "two")
                              (portal-rex-tests--block "3" "three")
                              (portal-rex-tests--block "4" "four"))
    (let* ((connection (portal-rex-tests--connect server))
           (buffers (mapcar (lambda (n) (portal-rex-block-buffer connection (format "block:%d" n)))
                            '(1 2 3 4)))
           (ask (lambda (name) (format "Rex block work/%s is running sleep; end it? " name)))
           ;; The blocks it was asked to close since last asked, sorted.
           (closed (lambda ()
                     (portal-rex-tests--settle connection)
                     (let (ids)
                       (while (cl-find-if (lambda (report)
                                            (equal (plist-get (plist-get report :request) :method)
                                                   "block.close"))
                                          (progn (portal-fake-rex-command server :fragment 0)
                                                 (portal-fake-rex-reports server)))
                         (push (plist-get (plist-get (portal-fake-rex-request server "block.close")
                                                     :payload)
                                          :block_id)
                               ids))
                       (sort ids #'string<)))))
      (dolist (block '("block:1" "block:2" "block:3" "block:4"))
        (portal-rex-tests--sleeping server block))
      ;; Each command asks, naming its block, and no keeps it.
      (save-window-excursion
        (switch-to-buffer (nth 0 buffers))
        (should (equal (portal-rex-tests--asking '(nil) (portal-terminal-close))
                       (list (funcall ask "one"))))
        (should (equal (portal-rex-tests--asking '(nil) (portal-terminal-kill-pane))
                       (list (funcall ask "one"))))
        (should (equal (portal-rex-tests--asking '(nil)
                         (portal-terminal-embark-kill (buffer-name (nth 0 buffers))))
                       (list (funcall ask "one")))))
      (should (cl-every #'buffer-live-p buffers))
      (should-not (funcall closed))
      ;; Several at once, as Ibuffer kills its marked buffers, ask about
      ;; each busy one by name; an idle one ends without a question.
      (portal-rex-tests--idle server "block:4")
      (save-window-excursion
        (ibuffer nil "*portal-rex-ibuffer*")
        (unwind-protect
            (let ((ibuffer-expert t))
              (ibuffer-mark-on-buffer (lambda (buffer) (memq buffer (cdr buffers))) ?D)
              (should (equal (portal-rex-tests--asking '(t nil)
                               (ibuffer-do-kill-on-deletion-marks))
                             (list (funcall ask "two") (funcall ask "three")))))
          (kill-buffer "*portal-rex-ibuffer*")))
      (should (equal (mapcar #'buffer-live-p buffers) '(t nil t nil)))
      (should (equal (funcall closed) '("block:2" "block:4")))
      ;; Closing every terminal: those with views, which a graphical Emacs
      ;; opens as windows show them, the same way.
      (portal-rex-tests--idle server "block:3")
      (cl-letf (((symbol-function 'portal-view-buffers)
                 (lambda (&optional _kind) (list (nth 0 buffers) (nth 2 buffers)))))
        (should (equal (portal-rex-tests--asking '(t) (portal-terminal-close-all))
                       (list (funcall ask "one")))))
      (should-not (cl-some #'buffer-live-p buffers))
      (should (equal (funcall closed) '("block:1" "block:3"))))))

(ert-deftest portal-rex-connect-does-not-wait-for-ever-for-the-blocks ()
  (portal-rex-tests--with (server)
    (portal-fake-rex-command server :hold "session.list_blocks")
    (let* ((portal-rex-timeout 0.3)
           (connection (portal-rex-tests--connect server)))
      ;; A server that is slow to list its blocks is connected all the same,
      ;; and the buffers come when its answer does.
      (should (portal-rex-live-p connection))
      (should-not (portal-rex-buffers))
      (portal-fake-rex-command server :release "session.list_blocks")
      (portal-rex-tests--settle connection)
      (should (equal (portal-rex-tests--names) '("*rex: fake/shell*")))
      (portal-rex-disconnect connection))
    ;; A quit while connecting waits for the blocks leaves no connection, and
    ;; no buffer.
    (portal-fake-rex-command server :hold "session.list_blocks")
    (let ((wait (symbol-function 'portal--rex-wait))
          (portal-rex-timeout 30))
      (cl-letf (((symbol-function 'portal--rex-wait)
                 (lambda (&rest arguments)
                   (when (cl-some #'portal-rex-connection-lists portal-rex--connections)
                     (setq quit-flag t))
                   (apply wait arguments))))
        (should (eq (condition-case nil (portal-rex-tests--connect server) (quit 'quit))
                    'quit))))
    (should-not portal-rex--connections)
    (should-not (portal-rex-buffers))))

(ert-deftest portal-rex-ibuffer-filters-by-session ()
  (require 'ibuf-ext)
  (portal-rex-tests--with (server)
    (portal-fake-rex-command server :sessions [(:session_id "session:a" :label "work")
                                               (:session_id "session:b" :label "play")])
    (portal-rex-tests--blocks server "a" (portal-rex-tests--block "1" "api")
                              (portal-rex-tests--block "2" "logs"))
    (portal-rex-tests--blocks server "b" (portal-rex-tests--block "3" "shell"))
    (let ((connection (portal-rex-tests--connect server))
          (listed (lambda (filter)
                    (save-window-excursion
                      (ibuffer nil "*portal-rex-ibuffer*" (list filter))
                      (unwind-protect
                          (let (names)
                            (ibuffer-map-lines-nomodify
                             (lambda (buffer _mark) (push (buffer-name buffer) names)))
                            (sort names #'string<))
                        (kill-buffer "*portal-rex-ibuffer*"))))))
      (should (equal (funcall listed '(portal-rex-session . "work"))
                     '("*rex: work/api*" "*rex: work/logs*")))
      (should (equal (funcall listed '(portal-rex-session . "play")) '("*rex: play/shell*")))
      (should-not (funcall listed '(portal-rex-session . "none")))
      ;; The filter goes by what the session is called now.
      (portal-rex-tests--session-event server "b" "session_label_changed" :label "work")
      (portal-rex-tests--settle connection)
      (should (equal (funcall listed '(portal-rex-session . "work"))
                     '("*rex: work/api*" "*rex: work/logs*" "*rex: work/shell*")))
      ;; The command reads a label, completing over the servers' sessions.
      (should (commandp 'ibuffer-filter-by-portal-rex-session))
      (should (equal (portal-rex--session-labels) '("work"))))))

;;; Sessions and terminals from Emacs

(defmacro portal-rex-tests--answering (answers &rest body)
  "Run BODY with the minibuffer giving ANSWERS, in turn, and return what it asked.
Each answer goes to the next `read-string', `completing-read' or
`yes-or-no-p'.  The value is a list of (PROMPT CHOICES START) for each
question, in order, CHOICES being the names a completion offered and
START the text a `read-string' starts with.  As in the minibuffer, an
empty answer to `read-string' gives its default."
  (declare (indent 1))
  `(let ((answers ,answers) asked)
     (cl-letf (((symbol-function 'read-string)
                (lambda (prompt &optional initial _history default &rest _)
                  (push (list prompt nil initial) asked)
                  (let ((answer (pop answers)))
                    (if (and (equal answer "") default) default answer))))
               ((symbol-function 'completing-read)
                (lambda (prompt collection &optional _predicate _require _initial _history default
                                &rest _)
                  (push (list prompt (all-completions "" collection) default) asked)
                  (pop answers)))
               ((symbol-function 'yes-or-no-p)
                (lambda (prompt) (push (list prompt nil nil) asked) (pop answers))))
       ,@body)
     (nreverse asked)))

(defun portal-rex-tests--session-ids (connection)
  "Return the IDs of CONNECTION's sessions, in order."
  (mapcar (lambda (session) (plist-get session :session_id))
          (portal-rex-connection-sessions connection)))

(defun portal-rex-tests--request (server method)
  "Return the payload of the last request for METHOD that SERVER had.
It and those before it are taken: a later call finds only newer ones."
  ;; The server reports in order, so once it has finished a command, every
  ;; request made before has been reported.
  (portal-fake-rex-command server :fragment 0)
  (let* ((asked (lambda (report) (equal (plist-get (plist-get report :request) :method) method)))
         (last (plist-get (portal-fake-rex-request server method) :payload)))
    (while (cl-find-if asked (portal-fake-rex-reports server))
      (setq last (plist-get (portal-fake-rex-request server method) :payload)))
    last))

(ert-deftest portal-rex-fake-changes-sessions-as-a-real-server ()
  ;; The same checks run against a real server in the real-server tier.
  (portal-rex-tests--with (server)
    (portal-rex-parity-check-sessions (portal-rex-tests--connect server)
                                      temporary-file-directory)))

(ert-deftest portal-rex-fake-sends-a-changes-events-either-side-of-its-answer ()
  ;; The suite runs once each way; this proves the two ways differ.
  (dolist (order '("before" "after"))
    (let ((portal-fake-rex-events order))
      (portal-rex-tests--with (server)
        (let ((connection (portal-rex-tests--connect server)) seen)
          (add-hook 'portal-rex-event-functions
                    (lambda (_connection event)
                      (push (plist-get (plist-get (plist-get (plist-get event :payload) :payload)
                                                  :event)
                                       :type)
                            seen)))
          (portal-rex-call-async connection "session.set_label"
                                 '(:session_id "session:fake-1" :label "renamed")
                                 (lambda (&rest _) (push 'answer seen)))
          (portal-rex-tests--until connection (lambda () (= (length seen) 3)))
          (should (equal (reverse seen)
                         (if (equal order "before")
                             '("session_label_changed" "session_view_changed" answer)
                           '(answer "session_label_changed" "session_view_changed")))))))))

(ert-deftest portal-rex-session-create-makes-a-session ()
  (portal-rex-tests--with (server)
    (let* ((connection (portal-rex-tests--connect server))
           (made (portal-rex-session-create nil "work")))
      ;; Asked with the label, and known when it returns.
      (should (equal (portal-rex-tests--request server "session.create") '(:label "work")))
      (should (equal (portal-rex--session-label connection made) "work"))
      (should (equal (portal-rex-find-session connection "work") made))
      (should-not (portal-rex-buffers connection made))
      ;; Without a label, the server chooses one.
      (let ((chosen (portal-rex-session-create connection "  ")))
        (should (equal (portal-rex-tests--request server "session.create") nil))
        (should (string-prefix-p "fake-meadow-" (portal-rex--session-label connection chosen))))
      ;; Interactively, it reads the label and says what it made.
      (let (id)
        (should (equal (mapcar #'car (portal-rex-tests--answering '("play")
                                       (should (equal (portal-rex-tests--messages
                                                        (setq id (call-interactively
                                                                  #'portal-rex-session-create)))
                                                      "Created Rex session play\n"))))
                       '("New Rex session's label (empty for one the server chooses): ")))
        (should (equal (portal-rex--session-label connection id) "play")))
      ;; A refusal is the server's, in its own words.
      (portal-fake-rex-command server :error "session.create" :code "conflict"
                               :message "too many sessions" :status 409)
      (should (equal (cadr (should-error (portal-rex-session-create connection "more")
                                         :type 'user-error))
                     "Cannot create a Rex session: too many sessions"))
      (should (= (length (portal-rex-connection-sessions connection)) 4))
      ;; A session whose event is late is known all the same.
      (portal-fake-rex-command server :result "session.create"
                               :payload '(:session_id "session:quiet"))
      (let ((portal-rex-timeout 0.2))
        (should (equal (portal-rex-session-create connection "quiet") "session:quiet")))
      (should (equal (portal-rex--session-label connection "session:quiet") "quiet")))))

(ert-deftest portal-rex-session-rename-renames-its-buffers ()
  (portal-rex-tests--with (server)
    (portal-fake-rex-command server :sessions [(:session_id "session:a" :label "work")
                                               (:session_id "session:b" :label "play")])
    (portal-rex-tests--blocks server "a" (portal-rex-tests--block "1" "api"))
    (portal-rex-tests--blocks server "b" (portal-rex-tests--block "2" "shell"))
    (let ((connection (portal-rex-tests--connect server)))
      (portal-rex-session-rename connection "session:a" "server")
      (should (equal (portal-rex-tests--request server "session.set_label")
                     '(:session_id "session:a" :label "server")))
      ;; Its event came before the answer or after: renamed when it returns.
      (should (equal (portal-rex-tests--names) '("*rex: play/shell*" "*rex: server/api*")))
      ;; Interactively, from a block's buffer: its session is the default,
      ;; and its label the text to edit.
      (with-current-buffer "*rex: play/shell*"
        (should (equal (portal-rex-tests--answering '("play" "games")
                         (call-interactively #'portal-rex-session-rename))
                       '(("Rename Rex session (default play): " ("server" "play") "play")
                         ("Rename Rex session play to: " nil "play")))))
      (should (equal (portal-rex-tests--names) '("*rex: games/shell*" "*rex: server/api*")))
      ;; Elsewhere, there is no default.
      (with-temp-buffer
        (should (equal (portal-rex-tests--answering '("server" "work")
                         (call-interactively #'portal-rex-session-rename))
                       '(("Rename Rex session: " ("server" "games") nil)
                         ("Rename Rex session server to: " nil "server")))))
      (should (equal (portal-rex-tests--names) '("*rex: games/shell*" "*rex: work/api*")))
      ;; An emptied label is sent empty, which the server takes as asking
      ;; for the label it chose.
      (with-current-buffer "*rex: games/shell*"
        (portal-rex-tests--answering '("games" "")
          (call-interactively #'portal-rex-session-rename)))
      (should (equal (portal-rex-tests--request server "session.set_label")
                     '(:session_id "session:b" :label "")))
      ;; A label the server refuses.
      (should (equal (cadr (should-error (portal-rex-session-rename connection "session:a"
                                                                    (make-string 129 ?x))
                                         :type 'user-error))
                     "Cannot rename Rex session work: session.set_label: label must be at most 128 characters without control characters"))
      ;; A label whose event is late, as a real server's sometimes is, is
      ;; the session's all the same when the command returns: Emacs asks
      ;; what the server calls it.  Here the event never comes.
      (portal-fake-rex-command server :sessions [(:session_id "session:a" :label "late")
                                                 (:session_id "session:b" :label "games")])
      (portal-fake-rex-command server :result "session.set_label" :payload '(:revision 9))
      (portal-rex-session-rename connection "session:a" " late ")
      (should (equal (portal-rex--session-label connection "session:a") "late"))
      (should (equal (portal-rex-tests--names) '("*rex: games/shell*" "*rex: late/api*"))))))

(ert-deftest portal-rex-session-destroy-asks-naming-the-blocks ()
  (portal-rex-tests--with (server)
    (portal-fake-rex-command server :sessions [(:session_id "session:a" :label "work")
                                               (:session_id "session:b" :label "play")
                                               (:session_id "session:c" :label "empty")])
    (portal-rex-tests--blocks server "a" (portal-rex-tests--block "1" "api")
                              (portal-rex-tests--block "2" "logs"))
    (portal-rex-tests--blocks server "b" (portal-rex-tests--block "3" "shell"))
    (let ((connection (portal-rex-tests--connect server)))
      (portal-rex-tests--asked server connection)
      (with-current-buffer "*rex: work/api*"
        ;; Answered no, nothing ends: the server was only asked how many
        ;; blocks the session has.
        (should (equal (portal-rex-tests--answering '("work" nil)
                         (should-not (call-interactively #'portal-rex-session-destroy)))
                       '(("Destroy Rex session (default work): " ("work" "play" "empty") "work")
                         ("Destroy Rex session work and end its 2 blocks? " nil nil))))
        (should (equal (portal-rex-tests--asked server connection) '("session.list_blocks")))
        (should (equal (portal-rex-tests--names connection "a")
                       '("*rex: work/api*" "*rex: work/logs*")))
        ;; Answered yes, it ends, and its buffers with it, when it returns.
        (let ((buffer (current-buffer)))
          (should (equal (portal-rex-tests--messages
                           (should (equal (portal-rex-tests--answering '("work" t)
                                            (should (call-interactively
                                                     #'portal-rex-session-destroy)))
                                          '(("Destroy Rex session (default work): "
                                             ("work" "play" "empty") "work")
                                            ("Destroy Rex session work and end its 2 blocks? "
                                             nil nil)))))
                         "Destroyed Rex session work\n"))
          (should-not (buffer-live-p buffer))))
      (should (equal (portal-rex-tests--request server "session.destroy") '(:session_id "session:a")))
      (should (equal (portal-rex-tests--names) '("*rex: play/shell*")))
      (should (equal (portal-rex-tests--session-ids connection) '("session:b" "session:c")))
      ;; One block, and none, are said as such.
      (should (equal (car (cadr (portal-rex-tests--answering '("play" nil)
                                  (call-interactively #'portal-rex-session-destroy))))
                     "Destroy Rex session play and end its one block? "))
      (should (equal (car (cadr (portal-rex-tests--answering '("empty" nil)
                                  (call-interactively #'portal-rex-session-destroy))))
                     "Destroy Rex session empty, which has no blocks? "))
      ;; From Lisp, without CONFIRM, nothing asks.
      (should (equal (portal-rex-tests--answering nil
                       (should (portal-rex-session-destroy connection "session:c")))
                     nil))
      (should (equal (portal-rex-tests--session-ids connection) '("session:b"))))))

(ert-deftest portal-rex-new-terminal-starts-a-shell-in-a-session ()
  (portal-rex-tests--with (server)
    (portal-fake-rex-command server :sessions [(:session_id "session:a" :label "work")])
    (portal-rex-tests--blocks server "a")
    (let* ((connection (portal-rex-tests--connect server))
           (directory (file-name-as-directory (make-temp-file "rex-cwd" t))))
      (unwind-protect
          (save-window-excursion
            (let ((buffer (let ((default-directory directory))
                            (portal-rex-new-terminal connection "session:a"))))
              ;; One window of one shell, in the directory, not made active.
              (should (equal (portal-rex-tests--request server "session.new_window")
                             `(:session_id "session:a"
                               :layout (:block (:flavor "com.superlogical.terminal.shell"
                                                :options (:cwd ,(directory-file-name directory))))
                               :focus :false)))
              ;; Its buffer, as the server listed it, shown and returned.
              (should (eq (window-buffer (selected-window)) buffer))
              (should (equal (buffer-name buffer) "*rex: work/shell*"))
              (with-current-buffer buffer
                (should (eq portal-rex-block-connection connection))
                (should (equal portal-rex-session-id "session:a"))
                (should (string-prefix-p "block:made-" portal-rex-block-id))
                (should (equal default-directory directory))
                ;; It is a terminal in that directory, and in no project,
                ;; as the directory is in none.
                (should (equal (plist-get (portal-terminal-metadata) :directory) directory))
                (should-not (plist-get (portal-terminal-metadata) :project))
                ;; A second from there joins its session, by default.
                (let ((second (call-interactively #'portal-rex-new-terminal)))
                  (should (equal (buffer-local-value 'portal-rex-session-id second) "session:a"))
                  (should (equal (buffer-local-value 'default-directory second) directory))
                  (should (eq (window-buffer (selected-window)) second)))))
            (should (equal (portal-rex-tests--names) '("*rex: work/shell*" "*rex: work/shell*<2>")))
            ;; At a limit, the server's own message, and no buffer.
            (portal-fake-rex-command server :error "session.new_window" :code "conflict"
                                     :message "session has too many windows" :status 409)
            (should (equal (cadr (should-error (portal-rex-new-terminal connection "session:a")
                                               :type 'user-error))
                           "Cannot start a terminal in Rex session work: session has too many windows"))
            (should (= (length (portal-rex-buffers)) 2))
            ;; A remote directory is refused before the server is asked.
            (should-error (portal-rex-new-terminal connection "session:a" "/ssh:elsewhere:/tmp/")
                          :type 'user-error)
            ;; A session the server does not have.
            (portal-fake-rex-command server :result "session.new_window" :payload nil)
            (should (string-prefix-p "Started a terminal in Rex session session:none, but"
                                     (cadr (should-error
                                            (portal-rex-new-terminal connection "session:none")
                                            :type 'user-error)))))
        (delete-directory directory t)))))

(ert-deftest portal-rex-start-starts-a-program-shown-in-no-window ()
  (portal-rex-tests--with (server)
    (portal-fake-rex-command server :sessions [(:session_id "session:a" :label "work")])
    (portal-rex-tests--blocks server "a")
    (let* ((connection (portal-rex-tests--connect server))
           (directory (file-name-as-directory (make-temp-file "rex-cwd" t))))
      (unwind-protect
          (save-window-excursion
            (delete-other-windows)
            (let* ((shown (window-buffer (selected-window)))
                   (buffer (portal-rex-start connection "session:a" directory
                                             "tail" '("-f" "a b.log") "logs")))
              ;; One window of one block: the program and its arguments as
              ;; they are, in the directory, labelled, not made active.
              (should (equal (portal-rex-tests--request server "session.new_window")
                             `(:session_id "session:a"
                               :layout (:block (:flavor "com.superlogical.terminal.shell"
                                                :label "logs"
                                                :options (:cwd ,(directory-file-name directory)
                                                          :command ["tail" "-f" "a b.log"])))
                               :focus :false)))
              ;; Its buffer has come and is returned, and no window shows it.
              (should (equal (buffer-name buffer) "*rex: work/logs*"))
              (should (eq buffer (portal-rex-block-buffer
                                  connection (buffer-local-value 'portal-rex-block-id buffer))))
              (should-not (get-buffer-window buffer t))
              (should (one-window-p))
              (should (eq (window-buffer (selected-window)) shown))
              ;; It is a terminal in that directory, as one shown there is.
              (should (equal (plist-get (portal-terminal-metadata buffer) :directory) directory))
              (should (equal (buffer-local-value 'default-directory buffer) directory)))
            ;; Without a program, a shell, with the label the server chooses.
            (let ((buffer (portal-rex-start connection "session:a" directory)))
              (should (equal (portal-rex-tests--request server "session.new_window")
                             `(:session_id "session:a"
                               :layout (:block (:flavor "com.superlogical.terminal.shell"
                                                :options (:cwd ,(directory-file-name directory))))
                               :focus :false)))
              (should (equal (buffer-name buffer) "*rex: work/shell*")))
            ;; What cannot be a program, an argument or a label is refused
            ;; before the server is asked, and so are arguments for no program.
            (dolist (call `((,directory "") (,directory "tail" ("a\0b")) (,directory "tail" (7))
                            (,directory nil ("-f")) (,directory "tail" nil "a\0b")
                            ("/ssh:elsewhere:/tmp/" "tail")))
              (should-error (apply #'portal-rex-start connection "session:a" call)
                            :type 'user-error))
            (should (= (length (portal-rex-buffers)) 2))
            ;; The server's refusal, in its words, and no buffer.
            (portal-fake-rex-command server :error "session.new_window" :code "conflict"
                                     :message "session has too many windows" :status 409)
            (should (equal (cadr (should-error (portal-rex-start connection "session:a" directory "tail")
                                               :type 'user-error))
                           "Cannot start a terminal in Rex session work: session has too many windows"))
            (should (= (length (portal-rex-buffers)) 2)))
        (delete-directory directory t)))))

(ert-deftest portal-rex-transfer-finds-the-mac-app-without-a-shell-path ()
  (skip-unless (eq system-type 'darwin))
  (let* ((home (make-temp-file "portal-rex-home" t))
         (process-environment (copy-sequence process-environment))
         (exec-path nil)
         (portal-rex-executable "rex")
         (connection (portal-rex--make-connection :socket (expand-file-name "s" home)))
         (cli (expand-file-name (concat "Library/Application Support/com.superlogical.rex/"
                                        "RexServer/Versions/Current/Rex Server.app/Contents/MacOS/rex")
                                home)))
    (unwind-protect
        (progn
          (setenv "HOME" home)
          (make-directory (file-name-directory cli) t)
          (write-region "#!/bin/sh\nprintf '%s' \"$6\" > invoked\n" nil cli nil 'silent)
          (set-file-modes cli #o700)
          (portal-rex--transfer-window connection "a" "w" "b")
          (should (equal (with-temp-buffer
                           (insert-file-contents (expand-file-name "invoked" home))
                           (buffer-string))
                         "session.transfer_window"))
          ;; An explicit override is authoritative, even when it is broken.
          (let ((portal-rex-executable "missing-custom-rex"))
            (should-error (portal-rex--transfer-window connection "a" "w" "b") :type 'user-error)))
      (delete-directory home t))))

(ert-deftest portal-rex-move-block-refusals-keep-the-buffer ()
  (portal-rex-tests--with (server)
    (portal-fake-rex-command server :sessions [(:session_id "session:a" :label "work")
                                               (:session_id "session:b" :label "work")])
    (portal-rex-tests--blocks server "a" (portal-rex-tests--block "1" "shell" "detached"))
    (let ((connection (portal-rex-tests--connect server)))
      (with-current-buffer (portal-rex-block-buffer connection "block:1")
        (should-error (portal-rex-move-block "session:a") :type 'user-error)
        (should-error (portal-rex-move-block "session:unknown") :type 'user-error)
        (should (equal (portal-rex-tests--answering '("work (session:b)")
                         (should (equal (cadr (should-error (call-interactively #'portal-rex-move-block)
                                                            :type 'user-error))
                                        "Block has no Rex window to move")))
                       '(("Move block to Rex session: " ("work (session:b)") nil))))
        (portal-rex-tests--blocks server "a" '(:block_id "block:1" :label "shell" :window_id "window:w"))
        (let ((portal-rex-executable "portal-test-nonexistent-rex"))
          (should-error (portal-rex-move-block "session:b") :type 'user-error))
        (should (equal portal-rex-session-id "session:a"))
        (should (eq (current-buffer) (portal-rex-block-buffer connection "block:1")))))))

(ert-deftest portal-rex-session-default-in-each-case ()
  (portal-rex-tests--with (server other)
    (portal-fake-rex-command server :sessions [(:session_id "session:a" :label "work")
                                               (:session_id "session:b" :label "play")
                                               (:session_id "session:c" :label "play")])
    (portal-rex-tests--blocks server "b" (portal-rex-tests--block "1" "shell"))
    (let ((connection (portal-rex-tests--connect server))
          (prompt "Rex session for the terminal (a new name creates one): "))
      ;; In a block's buffer, its session, without a question.
      (with-current-buffer "*rex: play/shell*"
        (should-not (portal-rex-tests--answering nil
                      (should (equal (portal-rex-session-default connection) "session:b")))))
      (with-temp-buffer
        ;; Elsewhere, a question, completing over the sessions, a label
        ;; that two share told apart by their IDs.
        (should (equal (portal-rex-tests--answering '("work")
                         (should (equal (portal-rex-session-default connection) "session:a")))
                       `((,prompt ("work" "play (session:b)" "play (session:c)") nil))))
        (should (equal (portal-rex-tests--answering '("play (session:c)")
                         (should (equal (portal-rex-session-default connection) "session:c")))
                       `((,prompt ("work" "play (session:b)" "play (session:c)") nil))))
        ;; A label that reads like another's name is told apart too.
        (portal-fake-rex-command server :event '(:type "session_created"
                                                 :payload (:session (:session_id "session:d"
                                                                     :label "play (session:b)"))))
        (portal-rex-tests--settle connection)
        (let ((choices (portal-rex--session-choices connection)))
          (should (equal (mapcar #'car choices)
                         '("work" "play (session:b)" "play (session:c)" "play (session:b) (session:d)")))
          (should (equal (mapcar #'cdr choices)
                         '("session:a" "session:b" "session:c" "session:d"))))
        (portal-fake-rex-command server :event '(:type "session_destroyed"
                                                 :payload (:session_id "session:d")))
        (portal-rex-tests--settle connection)
        ;; A shared label typed as it is takes the first.
        (portal-rex-tests--answering '("play")
          (should (equal (portal-rex-session-default connection) "session:b")))
        ;; A new name makes a session of it.
        (let ((made (portal-rex-tests--answering '(" docs ")
                      (portal-rex-session-default connection))))
          (should (equal (length made) 1)))
        (should (equal (portal-rex--session-label connection (car (last (portal-rex-tests--session-ids connection))))
                       "docs"))
        (should (equal (portal-rex-tests--request server "session.create") '(:label "docs")))
        ;; No name is refused.
        (portal-rex-tests--answering '("")
          (should-error (portal-rex-session-default connection) :type 'user-error)))
      ;; With two servers, a command takes the current buffer's, and asks
      ;; elsewhere.
      (let ((second (portal-rex-tests--connect other)))
        (with-current-buffer "*rex: play/shell*"
          (should-not (portal-rex-tests--answering nil
                        (should (eq (portal-rex--command-connection) connection)))))
        (with-temp-buffer
          (should (equal (portal-rex-tests--answering (list (portal-rex--named second))
                           (should (eq (portal-rex--command-connection) second)))
                         `(("Rex server: " ,(mapcar #'portal-rex--named (list connection second))
                            nil)))))
        (portal-rex-disconnect second))
      ;; With none, a command says to connect.
      (portal-rex-disconnect connection)
      (with-temp-buffer
        (should (string-match-p "portal-rex-connect"
                                (cadr (should-error (portal-rex--command-connection)
                                                    :type 'user-error))))))))

(ert-deftest portal-rex-renaming-a-block-sets-its-label ()
  (portal-rex-tests--with (server)
    (portal-fake-rex-command server :sessions [(:session_id "session:a" :label "work")])
    (portal-rex-tests--blocks server "a" (portal-rex-tests--block "1" "shell")
                              (portal-rex-tests--block "2" "logs" "detached")
                              (portal-rex-tests--block "3" "shell"))
    (let ((connection (portal-rex-tests--connect server)))
      (should (equal (portal-rex-tests--names)
                     '("*rex: work/logs*" "*rex: work/shell*" "*rex: work/shell*<2>")))
      (with-current-buffer "*rex: work/shell*"
        ;; Portal's rename command starts from the block's label, and sets it.
        (should (equal (portal-rex-tests--answering '("api")
                         (call-interactively #'portal-terminal-rename))
                       '(("Terminal name: " nil "shell"))))
        (should (equal (portal-rex-tests--request server "session.set_block_label")
                       '(:session_id "session:a" :block_id "block:1" :label "api")))
        ;; The buffer's name follows the block's.
        (should (equal (buffer-name) "*rex: work/api*"))
        (should (equal portal-rex--block-label "api")))
      ;; The other shell's buffer, named apart from this one's, takes the
      ;; plain name once it is free.
      (should (equal (buffer-name (portal-rex-block-buffer connection "block:3"))
                     "*rex: work/shell*"))
      ;; A detached block sends no event, and is renamed all the same.
      (with-current-buffer "*rex: work/logs*"
        (portal-terminal-rename "errors")
        (should (equal (buffer-name) "*rex: work/errors*")))
      ;; The server's refusal, in its words, and the name stays.
      (with-current-buffer "*rex: work/api*"
        (should (equal (cadr (should-error (portal-terminal-rename "a\tb") :type 'user-error))
                       "Cannot rename Rex block api: session.set_block_label: label must be at most 128 characters without control characters"))
        (should (equal (buffer-name) "*rex: work/api*")))
      ;; Other terminals' buffers are renamed as ever.
      (with-temp-buffer
        (portal-terminal-mode)
        (portal-terminal-rename "portal-rex-tests-plain")
        (should (equal (buffer-name) "portal-rex-tests-plain")))
      ;; A name given by hand stays while the labels do.
      (with-current-buffer (portal-rex-block-buffer connection "block:3")
        (rename-buffer "my shell"))
      (portal-rex-tests--session-event server "a" "session_view_changed" :revision 9)
      (portal-rex-tests--settle connection)
      (should (equal (portal-rex-tests--names connection)
                     '("*rex: work/api*" "*rex: work/errors*" "my shell"))))))

(defconst portal-rex-tests--guide
  (expand-file-name "../docs/rex.md" (file-name-directory (or load-file-name buffer-file-name)))
  "The Rex guide, whose examples tests run.")

(defun portal-rex-tests--example (name)
  "Return the Rex guide's example NAME, the Emacs Lisp block after its marker."
  (with-temp-buffer
    (insert-file-contents portal-rex-tests--guide)
    (unless (re-search-forward (format "^<!-- example: %s -->\n```elisp\n" (regexp-quote name)) nil t)
      (error "docs/rex.md has no example %s" name))
    (let ((start (point)))
      (re-search-forward "^```$")
      (car (read-from-string (concat "(progn\n" (buffer-substring-no-properties
                                                  start (match-beginning 0))
                                     ")"))))))

(ert-deftest portal-rex-project-recipe-gives-each-project-a-session ()
  ;; The recipe in docs/rex.md, as the guide has it.
  (portal-rex-tests--with (server)
    (portal-fake-rex-command server :sessions [(:session_id "session:a" :label "work")])
    (let* ((connection (portal-rex-tests--connect server))
           (root (file-name-as-directory (make-temp-file "rex-projects" t)))
           (alpha (expand-file-name "alpha/" root))
           (beta (expand-file-name "beta/" root))
           (project-find-functions
            (list (lambda (directory)
                    (seq-some (lambda (project)
                                (and (string-prefix-p project (expand-file-name directory))
                                     (cons 'transient project)))
                              (list alpha beta)))))
           (portal-rex-session-function portal-rex-session-function))
      (make-directory (expand-file-name "src" alpha) t)
      (make-directory beta t)
      (unwind-protect
          (save-window-excursion
            (eval (portal-rex-tests--example "rex-project-session") t)
            (with-temp-buffer
              ;; A terminal in each of two projects: two sessions, named
              ;; after them, made without a question.
              (should-not (portal-rex-tests--answering nil
                            (let ((default-directory alpha))
                              (call-interactively #'portal-rex-new-terminal))
                            (let ((default-directory beta))
                              (call-interactively #'portal-rex-new-terminal)))))
            (should (equal (mapcar (lambda (session) (plist-get session :label))
                                   (portal-rex-connection-sessions connection))
                           '("work" "alpha" "beta")))
            ;; A third, from deeper in a project, joins its session.
            (with-temp-buffer
              (let ((default-directory (expand-file-name "src/" alpha)))
                (call-interactively #'portal-rex-new-terminal)))
            (should (equal (mapcar (lambda (session) (plist-get session :label))
                                   (portal-rex-connection-sessions connection))
                           '("work" "alpha" "beta")))
            (should (equal (portal-rex-tests--names)
                           '("*rex: alpha/shell*" "*rex: alpha/shell*<2>" "*rex: beta/shell*")))
            ;; Outside any project, the default's question.
            (with-temp-buffer
              (let ((default-directory root))
                (should (equal (caar (portal-rex-tests--answering '("work")
                                       (call-interactively #'portal-rex-new-terminal)))
                               "Rex session for the terminal (a new name creates one): ")))))
        (delete-directory root t)))))

;;; Restoring the arrangement

(defmacro portal-rex-tests--restoring (&rest body)
  "Run BODY with nothing to restore or say, and leave nothing behind.
The placeholders BODY leaves are killed, and the timers it arms cancelled."
  (declare (indent 0))
  `(let ((portal-rex--unrestored nil)
         (portal-rex-connect-at-startup nil))
     (unwind-protect (progn ,@body)
       (mapc #'kill-buffer (portal-rex--placeholders))
       (dolist (timer '(portal-rex--restore-timer portal-rex--report-timer))
         (when (timerp (symbol-value timer)) (cancel-timer (symbol-value timer)))
         (set timer nil)))))

(defun portal-rex-tests--said ()
  "Return what Portal says, now, about what it could not restore."
  (string-trim-right (portal-rex-tests--messages (portal-rex--report-unrestored))))

(defun portal-rex-tests--restore ()
  "Start restoring, as Emacs does once idle, and wait until every connection has opened."
  (portal-rex--restore)
  (dolist (connection (copy-sequence portal-rex--connections))
    (portal-rex-tests--until connection
                             (lambda () (not (portal-rex-connection-opening connection))))))

(defun portal-rex-tests--record (server block session &optional block-label session-label)
  "Return the record of BLOCK, in SESSION on SERVER, a socket or a host."
  `((server . ,server) (block . ,(concat "block:" block)) (session . ,(concat "session:" session))
    (block-label . ,(or block-label block)) (session-label . ,(or session-label session))))

(ert-deftest portal-rex-fake-reattaches-as-a-real-server ()
  ;; The same check runs against a real server in the real-server tier.
  (portal-rex-tests--with (server)
    (portal-rex-tests--restoring
      (let ((connection (portal-rex-tests--connect server)))
        (portal-rex-parity-check-reattach connection "block:fake-1")))))

(ert-deftest portal-rex-bookmark-names-the-block-and-jumps-to-it ()
  (portal-rex-tests--with (server)
    (portal-rex-tests--restoring
      (portal-fake-rex-command server :sessions [(:session_id "session:a" :label "work")])
      (portal-rex-tests--blocks server "a" (portal-rex-tests--block "1" "api")
                                (portal-rex-tests--block "2" "logs"))
      (let* ((socket (portal-fake-rex-socket server))
             (bookmark-alist nil)
             (bookmark-save-flag nil)
             (bookmark-default-file (expand-file-name "bookmarks" (portal-fake-rex-directory server)))
             (connection (portal-rex-tests--connect server))
             (jump (lambda (name)
                     (let (shown)
                       (save-current-buffer
                         (bookmark-jump name (lambda (buffer) (setq shown buffer))))
                       shown))))
        (with-current-buffer "*rex: work/api*"
          ;; A bookmark records the server and the block's ID; the labels
          ;; are there to read.
          (should (equal (portal-rex-bookmark-make-record)
                         `("rex: work/api"
                           (server . ,(abbreviate-file-name socket))
                           (block . "block:1") (session . "session:a")
                           (block-label . "api") (session-label . "work")
                           (handler . portal-rex-bookmark-jump))))
          (bookmark-set "api"))
        (with-current-buffer "*rex: work/logs*" (bookmark-set "logs"))
        (with-temp-buffer
          (should-error (portal-rex-bookmark-make-record) :type 'user-error))
        ;; Emacs connected, the jump shows the block's buffer.
        (should (eq (funcall jump "api") (portal-rex-block-buffer connection "block:1")))
        ;; Disconnected, it connects first.
        (portal-rex-disconnect connection)
        (should-not (portal-rex-buffers))
        (let ((shown (funcall jump "logs")))
          (should (equal (buffer-name shown) "*rex: work/logs*"))
          (should (eq shown (portal-rex-block-buffer (car (portal-rex-connections)) "block:2"))))
        ;; A block that has closed is gone, and the jump says so.
        (portal-rex-tests--blocks server "a" (portal-rex-tests--block "1" "api"))
        (portal-rex-disconnect (car (portal-rex-connections)))
        (should (equal (cadr (should-error (funcall jump "logs") :type 'user-error))
                       (format "Rex block work/logs has closed: it is gone from the server at %s"
                               (abbreviate-file-name socket))))
        ;; So does one whose buffer alone was killed, by a kill that asked
        ;; nothing, while Emacs stays connected.
        (with-current-buffer "*rex: work/api*"
          (let ((inhibit-message t)
                (kill-buffer-query-functions nil))
            (kill-buffer)))
        (should (string-prefix-p "Rex block work/api still runs, but its buffer was killed"
                                 (cadr (should-error (funcall jump "api") :type 'user-error))))
        (portal-rex-disconnect (car (portal-rex-connections)))
        ;; No server, and a server on another machine: each says why.
        (portal-fake-rex-command server :upgrade "refuse")
        (should (string-prefix-p (format "Cannot connect to the Rex server at %s: The server refused"
                                         (abbreviate-file-name socket))
                                 (cadr (should-error (funcall jump "api") :type 'user-error))))
        (should-not portal-rex--connections)
        (portal-fake-rex-command server :upgrade "ok")
        (bookmark-prop-set "api" 'server "studio")
        (should (equal (cadr (should-error (funcall jump "api") :type 'user-error))
                       "Cannot reach the Rex host studio: Portal connects only to the Rex server on this machine"))
        (should-not portal-rex--connections)))))

(defvar desktop-buffer-ok-count)
(defvar desktop-buffer-fail-count)
(defvar desktop-first-buffer)
(defvar desktop-delay-hook)

(defun portal-rex-tests--read-desktop (directory &optional tabs)
  "Restore the buffers of the desktop saved in DIRECTORY, and the frame's TABS.
`desktop-read' does nothing in batch Emacs; this evaluates the desktop
file, which restores each buffer, and runs the hooks `desktop-read' runs,
in its order, giving the frame TABS where its frameset would."
  (let ((inhibit-message t)
        (desktop-buffer-ok-count 0)
        (desktop-buffer-fail-count 0)
        (desktop-first-buffer nil))
    (load (desktop-full-file-name directory) nil t t)
    (run-hooks 'desktop-delay-hook)
    (setq desktop-delay-hook nil)
    (when tabs (set-frame-parameter nil 'tabs tabs))
    (run-hooks 'desktop-after-read-hook)))

(ert-deftest portal-rex-desktop-restores-each-block-into-its-buffer ()
  (require 'desktop)
  (portal-rex-tests--with (server)
    (portal-rex-tests--restoring
      (portal-fake-rex-command server :sessions [(:session_id "session:a" :label "work")
                                                 (:session_id "session:b" :label "play")])
      (portal-rex-tests--blocks server "a" (portal-rex-tests--block "1" "api")
                                (portal-rex-tests--block "2" "logs"))
      (portal-rex-tests--blocks server "b" (portal-rex-tests--block "3" "shell")
                                (portal-rex-tests--block "4" "shell"))
      (let* ((directory (portal-fake-rex-directory server))
             (desktop-globals-to-save nil)
             (desktop-locals-to-save nil)
             (desktop-restore-frames nil)
             (desktop-load-locked-desktop t)
             (desktop-dirname nil)
             (desktop-base-file-name "rex-desktop")
             (desktop-base-lock-name "rex-desktop.lock")
             (desktop-buffer-mode-handlers desktop-buffer-mode-handlers)
             (connection (portal-rex-tests--connect server))
             (api (portal-rex-block-buffer connection "block:1"))
             (shell (portal-rex-block-buffer connection "block:4")))
        ;; Plain buffers are not part of this.
        (cl-letf (((symbol-function 'desktop-save-buffer-p)
                   (lambda (_file name &rest _)
                     (string-prefix-p "*rex: " name))))
          (save-window-excursion
            (delete-other-windows)
            (switch-to-buffer api)
            (let ((other (split-window)))
              (set-window-buffer other shell)
              ;; A tab not selected names its windows' buffers.
              (let* ((saved (window-state-get (frame-root-window) t))
                     (tabs `((current-tab (name . "here")) (tab (name . "there") (ws . ,saved))))
                     (old-tabs (frame-parameter nil 'tabs)))
                (desktop-save directory t)
                (desktop-release-lock directory)
                ;; Emacs quits; the block whose buffer is api is relabelled,
                ;; and logs closes, meanwhile.
                (portal-rex-disconnect connection)
                (should-not (portal-rex-buffers))
                (portal-rex-tests--blocks server "a" (portal-rex-tests--block "1" "api-2"))
                (unwind-protect
                    (progn
                      (portal-rex-tests--read-desktop directory tabs)
                      ;; At once, without the server: a placeholder of each, under
                      ;; its old name, which says what it waits for.
                      (should-not portal-rex--connections)
                      (should (equal (sort (mapcar #'buffer-name (portal-rex--placeholders)) #'string<)
                                     '("*rex: play/shell*" "*rex: play/shell*<2>"
                                       "*rex: work/api*" "*rex: work/logs*")))
                      (with-current-buffer "*rex: play/shell*<2>"
                        (should (eq major-mode 'portal-rex-placeholder-mode))
                        (should (string-search "block:4 on the server at" (buffer-string)))
                        (should (string-search "Emacs has not connected to its server yet."
                                               (buffer-string)))
                        (should buffer-read-only)
                        (should-not portal-input-mode))
                      ;; Emacs connects once idle, and asks for no answer meanwhile.
                      (should (timerp portal-rex--restore-timer))
                      (let ((placeholders (mapcar (lambda (name) (cons name (get-buffer name)))
                                                  '("*rex: work/api*" "*rex: play/shell*"
                                                    "*rex: play/shell*<2>"))))
                        (portal-rex-tests--restore)
                        (setq connection (car (portal-rex-connections)))
                        ;; Each placeholder is its block's buffer now; the
                        ;; relabelled one takes its new name.
                        (should (eq (portal-rex-block-buffer connection "block:1")
                                    (cdr (assoc "*rex: work/api*" placeholders))))
                        (should (eq (portal-rex-block-buffer connection "block:3")
                                    (cdr (assoc "*rex: play/shell*" placeholders))))
                        (should (eq (portal-rex-block-buffer connection "block:4")
                                    (cdr (assoc "*rex: play/shell*<2>" placeholders))))
                        (should (equal (portal-rex-tests--names)
                                       '("*rex: play/shell*" "*rex: play/shell*<2>"
                                         "*rex: work/api-2*")))
                        (with-current-buffer (portal-rex-block-buffer connection "block:4")
                          (should (eq major-mode 'portal-terminal-mode))
                          (should (equal portal-rex-session-id "session:b"))
                          (should (string-search "once a window shows this buffer" (buffer-string))))
                        ;; The tab not yet selected finds its buffers by the
                        ;; names they were saved with, as a file's: shell's,
                        ;; but not the block relabelled meanwhile, as a file
                        ;; renamed meanwhile.
                        (let ((state (alist-get 'ws (cdr (nth 1 (frame-parameter nil 'tabs))))))
                          (window-state-put state (frame-root-window))
                          (let ((shown (mapcar #'window-buffer (window-list nil 'nomini))))
                            (should (memq (portal-rex-block-buffer connection "block:4") shown))
                            (should-not (memq (portal-rex-block-buffer connection "block:1")
                                              shown)))))
                      ;; The closed block's placeholder has gone, and Emacs says so once.
                      (should-not (portal-rex--placeholders))
                      (should-not (get-buffer "*rex: work/logs*"))
                      (should (equal (portal-rex-tests--said)
                                     "Could not restore Rex block work/logs: it has closed"))
                      (should (equal (portal-rex-tests--said) ""))
                      ;; Reading the desktop while connected gives the blocks' buffers.
                      (portal-rex-tests--read-desktop directory)
                      (should-not (portal-rex--placeholders))
                      (should (equal (portal-rex-tests--names)
                                     '("*rex: play/shell*" "*rex: play/shell*<2>"
                                       "*rex: work/api-2*"))))
                  (set-frame-parameter nil 'tabs old-tabs))))))))))

(ert-deftest portal-rex-restored-blocks-that-swapped-labels-take-their-names ()
  ;; Two blocks swap labels while Emacs is not running: each placeholder
  ;; meets the other's name as it becomes its block's buffer, and each
  ;; ends with its own block's name.
  (portal-rex-tests--with (server)
    (portal-rex-tests--restoring
      (portal-fake-rex-command server :sessions [(:session_id "session:a" :label "work")])
      (portal-rex-tests--blocks server "a" (portal-rex-tests--block "1" "b")
                                (portal-rex-tests--block "2" "a"))
      (let* ((socket (abbreviate-file-name (portal-fake-rex-socket server)))
             (first (portal-rex-desktop-restore
                     nil "*rex: work/a*" (portal-rex-tests--record socket "1" "a" "a" "work")))
             (second (portal-rex-desktop-restore
                      nil "*rex: work/b*" (portal-rex-tests--record socket "2" "a" "b" "work"))))
        (portal-rex-tests--restore)
        (let ((connection (car (portal-rex-connections))))
          (should (eq (portal-rex-block-buffer connection "block:1") first))
          (should (eq (portal-rex-block-buffer connection "block:2") second)))
        (should (equal (buffer-name first) "*rex: work/b*"))
        (should (equal (buffer-name second) "*rex: work/a*"))))))

(ert-deftest portal-rex-exiting-disconnects-after-what-saves-the-arrangement ()
  ;; desktop-save-mode saves from `kill-emacs-query-functions', before this
  ;; hook; a configuration that saves from the hook itself, added before or
  ;; after Emacs connects, still runs while the blocks have buffers.
  (portal-rex-tests--with (server)
    (let* ((kill-emacs-hook nil)
           seen
           (save (lambda () (push (length (portal-rex-buffers)) seen))))
      (add-hook 'kill-emacs-hook save)
      (portal-rex-tests--connect server)
      (add-hook 'kill-emacs-hook (lambda () (funcall save)))
      (run-hooks 'kill-emacs-hook)
      (should (equal seen '(1 1)))
      (should-not (portal-rex-buffers)))))

(ert-deftest portal-rex-connect-at-startup-needs-only-the-autoloads ()
  ;; A fresh Emacs with Portal's autoloads alone: the option set, it
  ;; connects once started; not set, Portal is not even loaded.
  (let* ((root (file-name-directory (locate-library "portal-rex")))
         (directory (make-temp-file "rex-autoloads" t))
         (autoloads (expand-file-name "rex-autoloads.el" directory))
         (run (lambda (option)
                (with-temp-buffer
                  (call-process
                   (expand-file-name invocation-name invocation-directory) nil t nil
                   "-Q" "--batch" "-L" root "-l" autoloads
                   "--eval"
                   (format "(progn (setq portal-rex-connect-at-startup %s
                                          portal-rex-socket %S)
                                   (run-hooks 'emacs-startup-hook)
                                   (prin1 (list (featurep 'portal-rex)
                                                (and (boundp 'portal-rex--restore-timer)
                                                     (timerp portal-rex--restore-timer)))))"
                           option (expand-file-name "none" directory)))
                  (car (read-from-string
                        (buffer-substring (line-beginning-position) (point-max))))))))
    (unwind-protect
        (progn
          (let ((inhibit-message t))
            (loaddefs-generate root autoloads))
          (should (equal (funcall run "nil") '(nil nil)))
          (should (equal (funcall run "t") '(t t))))
      (delete-directory directory t))))

(ert-deftest portal-rex-desktop-read-while-connected-gives-the-blocks-names ()
  ;; The same swap, with the desktop read while Emacs is connected: the
  ;; desktop names each block's buffer as it was saved, which is now the
  ;; other's name; then each takes its own block's name back.
  (require 'desktop)
  (portal-rex-tests--with (server)
    (portal-rex-tests--restoring
      (portal-fake-rex-command server :sessions [(:session_id "session:a" :label "work")])
      (portal-rex-tests--blocks server "a" (portal-rex-tests--block "1" "a")
                                (portal-rex-tests--block "2" "b"))
      (let* ((directory (portal-fake-rex-directory server))
             (desktop-globals-to-save nil)
             (desktop-locals-to-save nil)
             (desktop-restore-frames nil)
             (desktop-base-file-name "rex-desktop")
             (desktop-base-lock-name "rex-desktop.lock")
             (connection (portal-rex-tests--connect server))
             (first (portal-rex-block-buffer connection "block:1"))
             (second (portal-rex-block-buffer connection "block:2")))
        (cl-letf (((symbol-function 'desktop-save-buffer-p)
                   (lambda (_file name &rest _) (string-prefix-p "*rex: " name))))
          (desktop-save directory t)
          (desktop-release-lock directory)
          (portal-rex-tests--blocks server "a" (portal-rex-tests--block "1" "b")
                                    (portal-rex-tests--block "2" "a"))
          (portal-rex-tests--session-event server "a" "session_view_changed" :revision 2)
          (portal-rex-tests--settle connection)
          (portal-rex-tests--read-desktop directory)
          (should-not (portal-rex--placeholders))
          (should (eq (portal-rex-block-buffer connection "block:1") first))
          (should (equal (list (buffer-name first) (buffer-name second))
                         '("*rex: work/b*" "*rex: work/a*"))))))))

(ert-deftest portal-rex-desktop-restoring-lazily-while-connected-keeps-names ()
  ;; A desktop that restores its buffers lazily, from an idle timer after
  ;; it has been read, while Emacs is connected.
  (require 'desktop)
  (portal-rex-tests--with (server)
    (portal-rex-tests--restoring
      (portal-fake-rex-command server :sessions [(:session_id "session:a" :label "work")])
      (portal-rex-tests--blocks server "a" (portal-rex-tests--block "1" "a")
                                (portal-rex-tests--block "2" "b"))
      (let* ((directory (portal-fake-rex-directory server))
             (desktop-globals-to-save nil)
             (desktop-locals-to-save nil)
             (desktop-restore-frames nil)
             (desktop-restore-eager 0)
             (desktop-base-file-name "rex-desktop")
             (desktop-base-lock-name "rex-desktop.lock")
             (desktop-buffer-args-list nil)
             (connection (portal-rex-tests--connect server)))
        (cl-letf (((symbol-function 'desktop-save-buffer-p)
                   (lambda (_file name &rest _) (equal name "*rex: work/a*"))))
          (desktop-save directory t)
          (desktop-release-lock directory)
          ;; Relabelled since: the desktop will give it its old name.
          (portal-rex-tests--blocks server "a" (portal-rex-tests--block "1" "c")
                                    (portal-rex-tests--block "2" "b"))
          (portal-rex-tests--session-event server "a" "session_view_changed" :revision 2)
          (portal-rex-tests--settle connection)
          (portal-rex-tests--read-desktop directory)
          ;; Nothing yet: the buffer waits to be restored.
          (should desktop-buffer-args-list)
          (let ((inhibit-message t))
            (desktop-lazy-complete))
          ;; Restored, it has its own name back.
          (should (equal (portal-rex-tests--names connection)
                         '("*rex: work/b*" "*rex: work/c*"))))))))

(ert-deftest portal-rex-desktop-clear-ends-no-block ()
  ;; `desktop-revert' and `desktop-change-dir' clear the desktop first,
  ;; killing every buffer; killing a block's buffer would end the block.
  (require 'desktop)
  (portal-rex-tests--with (server)
    (portal-rex-tests--restoring
      (portal-fake-rex-command server :sessions [(:session_id "session:a" :label "work")])
      (portal-rex-tests--blocks server "a" (portal-rex-tests--block "1" "api"))
      (let* ((connection (portal-rex-tests--connect server))
             (buffer (portal-rex-block-buffer connection "block:1"))
             (record (portal-rex-tests--record "studio" "9" "z" "far" "home"))
             (placeholder (portal-rex-desktop-restore nil "*rex: home/far*" record))
             (other (get-buffer-create "*rex-tests-other*"))
             (desktop-clear-preserve-buffers
              (append desktop-clear-preserve-buffers
                      (list (regexp-quote (buffer-name (messages-buffer)))
                            "\\*fake-rex-server.*"))))
        (portal-rex-tests--asked server connection)
        (save-window-excursion
          (cl-letf (((symbol-function 'buffer-list)
                     (lambda (&rest _) (list buffer placeholder other))))
            (desktop-clear)))
        (should-not (buffer-live-p other))
        (should (eq (portal-rex-block-buffer connection "block:1") buffer))
        (should (buffer-live-p placeholder))
        (should-not (member "block.close" (portal-rex-tests--asked server connection)))
        ;; The desktop read after finds the placeholder, makes no other, and
        ;; tries its server again.
        (when (timerp portal-rex--restore-timer) (cancel-timer portal-rex--restore-timer))
        (setq portal-rex--restore-timer nil)
        (should (eq (portal-rex-desktop-restore nil "*rex: home/far*" record) placeholder))
        (should (timerp portal-rex--restore-timer))
        (should (equal (mapcar #'buffer-name (portal-rex--placeholders)) '("*rex: home/far*")))))))

(ert-deftest portal-rex-desktop-read-while-listing-waits-only-for-its-session ()
  ;; Connected, with another session's blocks still being listed: a block
  ;; whose own session was listed without it has closed, and says so; one
  ;; whose session is still being listed waits for the answer.
  (portal-rex-tests--with (server)
    (portal-rex-tests--restoring
      (portal-fake-rex-command server :sessions [(:session_id "session:a" :label "work")
                                                 (:session_id "session:b" :label "play")])
      (portal-rex-tests--blocks server "a" (portal-rex-tests--block "1" "api"))
      (portal-rex-tests--blocks server "b" (portal-rex-tests--block "2" "shell"))
      (let* ((connection (portal-rex-tests--connect server))
             (socket (abbreviate-file-name (portal-fake-rex-socket server))))
        (portal-fake-rex-command server :hold "session.list_blocks")
        (portal-rex-tests--session-event server "b" "session_view_changed" :revision 2)
        (portal-rex-tests--until connection
                                 (lambda () (assoc "session:b" (portal-rex-connection-lists connection))))
        (should-not (portal-rex-desktop-restore
                     nil "*rex: work/old*" (portal-rex-tests--record socket "9" "a" "old" "work")))
        (should (equal (portal-rex-tests--said) "Could not restore Rex block work/old: it has closed"))
        (let ((waiting (portal-rex-desktop-restore
                        nil "*rex: play/new*" (portal-rex-tests--record socket "3" "b" "new" "play"))))
          (should (eq (buffer-local-value 'major-mode waiting) 'portal-rex-placeholder-mode))
          ;; The answer lists no such block: the placeholder goes, said once.
          (portal-fake-rex-command server :release "session.list_blocks")
          (portal-rex-tests--settle connection)
          (should-not (buffer-live-p waiting))
          (should (equal (portal-rex-tests--said)
                         "Could not restore Rex block play/new: it has closed")))))))

(ert-deftest portal-rex-restore-says-what-a-server-slow-to-list-holds-back ()
  ;; The server takes the connection, then does not list its blocks in
  ;; time: the placeholders say so, once, and become their blocks' buffers
  ;; when the answer comes.
  (portal-rex-tests--with (server)
    (portal-rex-tests--restoring
      (portal-fake-rex-command server :sessions [(:session_id "session:a" :label "work")])
      (portal-rex-tests--blocks server "a" (portal-rex-tests--block "1" "api"))
      (let* ((socket (abbreviate-file-name (portal-fake-rex-socket server)))
             (waiting (portal-rex-desktop-restore
                       nil "*rex: work/api*" (portal-rex-tests--record socket "1" "a" "api" "work")))
             (portal-rex-timeout 0.3)
             connection)
        (portal-fake-rex-command server :hold "session.list_blocks")
        (should (equal
                 (string-trim-right
                  (portal-rex-tests--messages
                    (portal-rex--restore)
                    (setq connection (car portal-rex--connections))
                    ;; Batch Emacs takes the server's messages by asking
                    ;; for them; its timer gives up waiting for the list,
                    ;; and the next says why.
                    (let ((deadline (+ (float-time) 2)))
                      (while (and (or (portal-rex-connection-opening connection)
                                      portal-rex--report-timer)
                                  (< (float-time) deadline))
                        (portal-rex--pump connection)
                        (accept-process-output nil 0.05)))))
                 (format "Could not restore Rex block work/api: The Rex server at %s has not listed its blocks within 0.3 seconds; each comes when it does"
                         socket)))
        (should (portal-rex-live-p connection))
        (with-current-buffer waiting
          (should (eq major-mode 'portal-rex-placeholder-mode))
          (should (string-search "has not listed its blocks" (buffer-string))))
        (portal-fake-rex-command server :release "session.list_blocks")
        (portal-rex-tests--settle connection)
        (should (eq (portal-rex-block-buffer connection "block:1") waiting))))))

(ert-deftest portal-rex-restore-says-once-what-it-could-not-restore ()
  (portal-rex-tests--with (server)
    (portal-rex-tests--restoring
      (portal-fake-rex-command server :sessions [(:session_id "session:a" :label "work")])
      (portal-rex-tests--blocks server "a" (portal-rex-tests--block "1" "api"))
      (let* ((socket (abbreviate-file-name (portal-fake-rex-socket server)))
             (missing (abbreviate-file-name
                       (expand-file-name "none" (portal-fake-rex-directory server))))
             (make (lambda (name record)
                     (with-current-buffer (portal-rex-desktop-restore nil name record)
                       (current-buffer)))))
        ;; A stopped server, a host Portal cannot reach, a block that has
        ;; closed, and a server that is not answering yet.
        (funcall make "gone" (portal-rex-tests--record missing "9" "z"))
        (funcall make "far" (portal-rex-tests--record "studio" "8" "y" "far" "home"))
        (funcall make "*rex: work/old*" (portal-rex-tests--record socket "7" "a" "old" "work"))
        (funcall make "*rex: work/api*" (portal-rex-tests--record socket "1" "a" "api" "work"))
        (portal-fake-rex-command server :upgrade "refuse")
        (let ((portal-rex-timeout 0.3))
          (portal-rex-tests--restore))
        ;; Nothing connected; each waits and says why.
        (should-not portal-rex--connections)
        (with-current-buffer "far"
          (should (string-search "Cannot reach the Rex host studio" (buffer-string))))
        (with-current-buffer "gone"
          (should (string-search "No Rex server is running: there is no socket at" (buffer-string))))
        (should (equal (portal-rex-tests--said)
                       (concat
                        (format "Could not restore Rex block z/9: No Rex server is running: there is no socket at %s; " missing)
                        "Could not restore Rex block home/far: Cannot reach the Rex host studio: Portal connects only to the Rex server on this machine; "
                        (format "Could not restore Rex blocks work/old, work/api: Cannot connect to the Rex server at %s: The server refused the connection: HTTP/1.1 400 Bad Request" socket))))
        ;; Once the server takes connections, connecting restores what it
        ;; can, and says what has closed.
        (portal-fake-rex-command server :upgrade "ok")
        (let ((connection (portal-rex-tests--connect server)))
          (should (eq (portal-rex-block-buffer connection "block:1") (get-buffer "*rex: work/api*")))
          (should-not (get-buffer "*rex: work/old*"))
          (should (equal (portal-rex-tests--said)
                         "Could not restore Rex block work/old: it has closed"))
          (should (equal (sort (mapcar #'buffer-name (portal-rex--placeholders)) #'string<)
                         '("far" "gone"))))))))

(ert-deftest portal-rex-connect-at-startup-waits-for-nothing ()
  (portal-rex-tests--with (server)
    (portal-rex-tests--restoring
      ;; Off, as by default: nothing.
      (portal-rex-at-startup)
      (should-not portal-rex--restore-timer)
      (let ((portal-rex-connect-at-startup t)
            (portal-rex-socket (portal-fake-rex-socket server)))
        (portal-rex-at-startup)
        (should (timerp portal-rex--restore-timer))
        ;; It returns before the server has answered.
        (portal-fake-rex-command server :hold "session.attach_all")
        (portal-rex--restore)
        (let ((connection (car portal-rex--connections)))
          (should connection)
          (should-not (portal-rex-live-p connection))
          (portal-fake-rex-command server :release "session.attach_all")
          (portal-rex-tests--until connection
                                   (lambda () (not (portal-rex-connection-opening connection))))
          (should (portal-rex-live-p connection))
          (should (equal (portal-rex-tests--names) '("*rex: fake/shell*")))
          (should (equal (portal-rex-tests--said) ""))
          (portal-rex-disconnect connection))
        ;; A server that never answers is given up after the timeout, and
        ;; one that is stopped at once; each is said once.
        (portal-fake-rex-command server :welcome :false)
        (should (equal (string-trim-right
                        (portal-rex-tests--messages
                          (let ((portal-rex-timeout 0.3))
                            (portal-rex--restore)
                            (let ((connection (car portal-rex--connections)))
                              ;; Its timer gives up, and the next says why.
                              (while (or (portal-rex-connection-opening connection)
                                         portal-rex--report-timer)
                                (accept-process-output nil 0.05))))))
                       (format "The Rex server at %s did not answer within 0.3 seconds"
                               (abbreviate-file-name (portal-fake-rex-socket server)))))
        (should-not portal-rex--connections)
        (portal-fake-rex-command server :welcome t)
        (let ((portal-rex-socket (expand-file-name "none" (portal-fake-rex-directory server))))
          (portal-rex--restore))
        (should-not portal-rex--connections)
        (should (string-prefix-p "No Rex server is running" (portal-rex-tests--said)))))))

;;; What a block's program is doing

(defun portal-rex-tests--report (server block id &rest record)
  "Make the fake SERVER's BLOCK report RECORD as its record ID, \"\" for the root."
  (portal-fake-rex-command server :block_event block :name "program_status_changed"
                           :payload (list :id id :record record :reason "report")))

(defun portal-rex-tests--clear (server block &rest ids)
  "Make the fake SERVER's BLOCK drop its records IDS, as a program clearing them."
  (portal-fake-rex-command server :block_event block :name "program_status_removed"
                           :payload (list :ids (vconcat ids) :reason "clear")))

(defun portal-rex-tests--status (buffer)
  "Return BUFFER's status, as its metadata gives it, without its time.
BUFFER is a buffer or its name."
  (let ((status (plist-get (portal-terminal-metadata (get-buffer buffer)) :status)))
    (cl-loop for (key value) on status by #'cddr
             unless (eq key :time) append (list key value))))

(defmacro portal-rex-tests--changes (connection &rest body)
  "Run BODY, let CONNECTION handle what it brings, and return the status changes.
Each is (BUFFER-NAME OLD-STATE NEW-STATE NEW-MESSAGE), oldest first, from
`portal-rex-status-functions'."
  (declare (indent 1))
  `(let* (changes
          (portal-rex-status-functions
           (list (lambda (buffer old new)
                   (push (list (buffer-name buffer) (plist-get old :state)
                               (plist-get new :state) (plist-get new :message))
                         changes)))))
     ,@body
     ;; The server answers after the events it sent before, handled in order.
     (portal-rex-call ,connection "server.version")
     (nreverse changes)))

(ert-deftest portal-rex-status-comes-from-the-first-ask ()
  ;; What the server kept before Emacs connected: an agent asking a
  ;; question, with a background shell running, in one block, and nothing
  ;; in the other.
  (portal-rex-tests--with (server)
    (portal-fake-rex-command server :sessions [(:session_id "session:a" :label "work")])
    (portal-rex-tests--blocks server "a" (portal-rex-tests--block "1" "claude")
                              (portal-rex-tests--block "2" "shell"))
    (portal-rex-tests--report server "block:1" "" :state "blocked" :kind "question"
                              :app "claude-code" :msg "answer: Clean up?\e[31m\n now‮"
                              :updated_at "2026-11-17T20:13:05+13:00")
    (portal-rex-tests--report server "block:1" "b26" :state "working" :app "claude-code"
                              :title "Pause ‮in the background"
                              :updated_at "2026-11-17T20:13:06+13:00")
    (let* ((before (float-time))
           (connection (portal-rex-tests--connect server))
           (claude (portal-rex-block-buffer connection "block:1"))
           (shell (portal-rex-block-buffer connection "block:2")))
      ;; Connecting does not wait for the answers.
      (should (equal (plist-get (portal-fake-rex-request
                                 server "com.superlogical.terminal.program_status")
                                :payload)
                     '(:session_id "session:a" :block_id "block:1" :args nil)))
      (portal-rex-tests--until connection
                               (lambda () (plist-get (portal-terminal-metadata claude) :status)))
      ;; The most urgent record's, its text plain.
      (should (equal (portal-rex-tests--status claude)
                     '(:state blocked :kind "question" :message "answer: Clean up? [31m  now"
                       :app "claude-code" :waiting t :seen nil)))
      (should (<= before (plist-get (plist-get (portal-terminal-metadata claude) :status) :time)
                  (float-time)))
      (should-not (plist-get (portal-terminal-metadata shell) :status))
      ;; Each block once.
      (should (equal (portal-rex-tests--asked server connection t)
                     '("session.attach_all" "session.list_blocks"
                       "com.superlogical.terminal.program_status")))
      ;; A block made later is asked once it has a buffer.
      (portal-rex-tests--report server "block:3" "" :state "done" :app "claude-code")
      (portal-rex-tests--blocks server "a" (portal-rex-tests--block "1" "claude")
                                (portal-rex-tests--block "2" "shell")
                                (portal-rex-tests--block "3" "later"))
      (portal-rex-tests--session-event server "a" "block_created" :block_id "block:3")
      (portal-rex-tests--settle connection)
      (portal-rex-tests--until
       connection (lambda () (portal-rex-tests--status "*rex: work/later*")))
      (should (equal (portal-rex-tests--status "*rex: work/later*")
                     '(:state done :kind nil :message nil :app "claude-code" :waiting t :seen nil)))
      (should (equal (portal-rex-tests--asked server connection t)
                     '("session.list_blocks" "com.superlogical.terminal.program_status"))))))

(ert-deftest portal-rex-status-follows-every-blocks-events ()
  ;; A Claude Code turn, as the spike recorded one, in a block no window
  ;; has shown: Emacs has joined no session, and hears it all the same.
  (portal-rex-tests--with (server)
    (let* ((connection (portal-rex-tests--connect server))
           (buffer (portal-rex-block-buffer connection "block:fake-1"))
           (name (buffer-name buffer))
           (stamp 0)
           (report (lambda (id &rest record)
                     (apply #'portal-rex-tests--report server "block:fake-1" id
                            :app "claude-code"
                            :updated_at (format "2026-11-17T20:13:%02d+13:00" (cl-incf stamp))
                            record)))
           heard
           (portal-rex-event-functions
            (list (lambda (_connection event)
                    (push (plist-get (plist-get (plist-get (plist-get event :payload) :payload)
                                                :event)
                                     :payload)
                          heard)))))
      (portal-rex-tests--settle connection)
      (should-not (portal-rex-tests--status buffer))
      (should (equal (portal-rex-tests--changes connection (funcall report "" :state "working"))
                     `((,name nil working nil))))
      (should (equal (portal-rex-tests--status buffer)
                     '(:state working :kind nil :message nil :app "claude-code" :waiting nil :seen nil)))
      ;; The hook's functions see the event too.
      (should (equal (plist-get (car heard) :name) "program_status_changed"))
      (should (equal (portal-rex-tests--changes connection
                       (funcall report "" :state "working" :msg "Reading slides.ts"))
                     `((,name working working "Reading slides.ts"))))
      ;; A background shell's record changes nothing: the root works too.
      (should-not (portal-rex-tests--changes connection
                    (funcall report "b26dx2o1u" :state "working" :title "Pause for 30 seconds")))
      (should (equal (portal-rex-tests--changes connection
                       (funcall report "" :state "blocked" :kind "permission"
                                :msg "approve Bash: date > now.txt"))
                     `((,name working blocked "approve Bash: date > now.txt"))))
      (should (equal (portal-rex-tests--status buffer)
                     '(:state blocked :kind "permission" :message "approve Bash: date > now.txt"
                       :app "claude-code" :waiting t :seen nil)))
      (should-not (portal-rex-tests--changes connection
                    (portal-rex-tests--clear server "block:fake-1" "b26dx2o1u")))
      (should (equal (portal-rex-tests--changes connection (funcall report "" :state "done"))
                     `((,name blocked done nil))))
      (should (plist-get (plist-get (portal-terminal-metadata buffer) :status) :waiting))
      ;; Interrupted, or a permission refused: the user was there.
      (should (equal (portal-rex-tests--changes connection (funcall report "" :state "idle"))
                     `((,name done nil nil))))
      (should-not (portal-rex-tests--status buffer))
      (should (equal (portal-rex-tests--changes connection
                       (funcall report "" :state "error" :msg "There's an issue with the model"))
                     `((,name nil error "There's an issue with the model"))))
      (should (equal (portal-rex-tests--changes connection
                       (portal-rex-tests--clear server "block:fake-1" ""))
                     `((,name error nil nil))))
      ;; The block's other events, and those of a block Emacs has no
      ;; buffer for, change no status.
      (should-not (portal-rex-tests--changes connection
                    (portal-fake-rex-command server :block_event "block:fake-1"
                                             :name "title_changed" :payload '(:title "claude"))
                    (portal-fake-rex-command server :block_event "block:fake-1"
                                             :name "size_changed" :payload '(:columns 80 :rows 24))
                    (portal-rex-tests--report server "block:none" "" :state "blocked")))
      (should (equal (plist-get (car heard) :block_id) "block:none")))))

(ert-deftest portal-rex-status-is-the-most-urgent-record ()
  (portal-rex-tests--with (server)
    (let* ((connection (portal-rex-tests--connect server))
           (buffer (portal-rex-block-buffer connection "block:fake-1"))
           (state (lambda () (plist-get (portal-rex-tests--status buffer) :state))))
      (portal-rex-tests--report server "block:fake-1" "" :state "working" :msg "root")
      (portal-rex-tests--report server "block:fake-1" "a" :state "done")
      (portal-rex-tests--report server "block:fake-1" "a/b" :state "error" :msg "child failed")
      (portal-rex-tests--report server "block:fake-1" "c" :state "blocked" :kind "auth" :msg "sign in")
      (portal-rex-tests--settle connection)
      (should (equal (portal-rex-tests--status buffer)
                     '(:state blocked :kind "auth" :message "sign in" :app nil :waiting t :seen nil)))
      (portal-rex-tests--clear server "block:fake-1" "c")
      (portal-rex-tests--settle connection)
      (should (equal (plist-get (portal-rex-tests--status buffer) :message) "child failed"))
      ;; A record takes its children with it.
      (portal-rex-tests--clear server "block:fake-1" "a")
      (portal-rex-tests--settle connection)
      (should (equal (portal-rex-tests--status buffer)
                     '(:state working :kind nil :message "root" :app nil :waiting nil :seen nil)))
      ;; Of two as urgent, the root's.
      (portal-rex-tests--report server "block:fake-1" "d" :state "working" :msg "child")
      (portal-rex-tests--settle connection)
      (should (equal (plist-get (portal-rex-tests--status buffer) :message) "root"))
      ;; A state no program should send counts for nothing.
      (portal-rex-tests--report server "block:fake-1" "" :state "bogus")
      (portal-rex-tests--clear server "block:fake-1" "d")
      (portal-rex-tests--settle connection)
      (should-not (funcall state))
      ;; The server's answer is what it keeps: the same, asked again.
      (portal-rex-tests--report server "block:fake-1" "e" :state "done")
      (setf (portal-rex-connection-status-asked connection) nil)
      (portal-rex--ask-statuses connection "session:fake-1")
      (portal-rex-tests--settle connection)
      (should (eq (funcall state) 'done)))))

(ert-deftest portal-rex-status-orders-and-marks-the-picker ()
  ;; One agent asks, one works and one has finished, not looked at; a
  ;; shell says nothing.  The picker lists those that wait first, the one
  ;; that has waited longest at the top, each marked, with its message.
  (portal-rex-tests--with (server)
    (portal-fake-rex-command server :sessions [(:session_id "session:a" :label "work")])
    (portal-rex-tests--blocks server "a" (portal-rex-tests--block "1" "asking")
                              (portal-rex-tests--block "2" "working")
                              (portal-rex-tests--block "3" "done")
                              (portal-rex-tests--block "4" "shell"))
    (let* ((connection (portal-rex-tests--connect server))
           (buffers (mapcar (lambda (id) (portal-rex-block-buffer connection id))
                            '("block:1" "block:2" "block:3" "block:4"))))
      (portal-rex-tests--settle connection)
      (portal-rex-tests--report server "block:3" "" :state "done" :app "claude-code")
      (portal-rex-tests--settle connection)
      (portal-rex-tests--report server "block:1" "" :state "blocked" :kind "question"
                                :app "claude-code" :msg "Clean up the task now?")
      (portal-rex-tests--report server "block:2" "" :state "working" :app "claude-code"
                                :msg "Reading slides.ts")
      (portal-rex-tests--settle connection)
      (pcase-let* ((`(,asking ,working ,done ,shell) buffers)
                   (offered (portal-terminal--candidates
                             (portal-terminal--recent (portal-terminal-buffers)))))
        (should (equal (seq-take (mapcar #'cdr offered) 2) (list done asking)))
        (should (equal (sort (seq-drop (mapcar #'cdr offered) 2) :key #'buffer-name)
                       (list shell working)))
        (dolist (case `((,asking "● question") (,working "⋯ working") (,done "✓ done")))
          (should (string-search (cadr case) (car (rassq (car case) offered)))))
        (should (equal (portal-terminal--annotation asking) "  Clean up the task now?"))
        (should (equal (portal-terminal--annotation working) "  Reading slides.ts"))
        (should (equal (portal-terminal--annotation done) "  just now"))
        (should-not (portal-terminal--annotation shell))))))

(ert-deftest portal-rex-status-functions-see-each-change-in-turn ()
  ;; The first ask's answer changes the status outside any event, and its
  ;; first hook function waits for the server meanwhile, as the event
  ;; hook's may: the event that came after the answer is a change every
  ;; function sees after that one.
  (portal-rex-tests--with (server)
    (portal-rex-tests--report server "block:fake-1" "" :state "blocked" :updated_at "1")
    (portal-fake-rex-command
     server :after "com.superlogical.terminal.program_status"
     :then [(:block_event "block:fake-1" :name "program_status_changed"
                          :payload (:id "" :record (:state "working" :updated_at "2")
                                    :reason "report"))])
    (let* (seen connection called
           (portal-rex-status-functions
            (list (lambda (_buffer old new)
                    (push (list 'first (plist-get old :state) (plist-get new :state)) seen)
                    (unless called
                      (setq called t)
                      (should (portal-rex-call connection "server.version"))))
                  (lambda (_buffer old new)
                    (push (list 'second (plist-get old :state) (plist-get new :state)) seen)))))
      (setq connection (portal-rex-tests--connect server))
      (portal-rex-tests--until connection (lambda () (= (length seen) 4)))
      (should (equal (reverse seen)
                     '((first nil blocked) (second nil blocked)
                       (first blocked working) (second blocked working)))))))

;;; Saying when a block starts to wait

(defmacro portal-rex-tests--echoed (connection &rest body)
  "Run BODY, let CONNECTION handle what it brings, and return the blocks announced.
They are the lines `portal-rex-echo-status' added to *Messages*, oldest first."
  (declare (indent 1))
  `(seq-filter (lambda (line) (string-prefix-p "portal: " line))
               (split-string (portal-rex-tests--messages
                               ,@body
                               (portal-rex-tests--settle ,connection))
                             "\n" t)))

(defmacro portal-rex-tests--announcing (bindings &rest body)
  "Run BODY with a connection to a fake server and the echo area announcing.
BINDINGS names the server, the connection, the block's buffer, its name
and a function that makes the block report its root record."
  (declare (indent 1))
  (pcase-let ((`(,server ,connection ,buffer ,name ,report) bindings))
    `(portal-rex-tests--with (,server)
       (let* ((portal-rex-status-announce t)
              (portal-rex--echo-interval 0)
              (,connection (portal-rex-tests--connect ,server))
              (,buffer (portal-rex-block-buffer ,connection "block:fake-1"))
              (,name (buffer-name ,buffer))
              (stamp 0)
              (,report (lambda (&rest record)
                         (apply #'portal-rex-tests--report ,server "block:fake-1" ""
                                :app "claude-code"
                                :updated_at (format "2026-11-17T20:13:%02d+13:00"
                                                    (cl-incf stamp))
                                record))))
         (ignore ,name ,report)
         (portal-rex-tests--settle ,connection)
         ,@body))))

(defun portal-rex-tests--wait-for-timers (seconds)
  "Let Emacs run its timers for SECONDS.
A connection's events wait meanwhile: Emacs handles them as it waits for
the server."
  (let ((end (+ (float-time) seconds)))
    (while (< (float-time) end)
      (accept-process-output nil 0.02))))

(ert-deftest portal-rex-echo-says-when-a-block-starts-to-wait ()
  (portal-rex-tests--announcing (server connection buffer name report)
    (should-not (portal-rex-tests--echoed connection (funcall report :state "working")))
    (should (equal (portal-rex-tests--echoed connection
                     (funcall report :state "blocked" :kind "question"
                              :msg "Clean up the task now?"))
                   (list (format "portal: %s asks: Clean up the task now?" name))))
    ;; Still asking the same: nothing new.
    (should-not (portal-rex-tests--echoed connection
                  (funcall report :state "blocked" :kind "question"
                           :msg "Clean up the task now?")))
    ;; Something else, straight after: said.
    (should (equal (portal-rex-tests--echoed connection
                     (funcall report :state "blocked" :kind "permission"
                              :msg "approve Bash: git push"))
                   (list (format "portal: %s needs permission: approve Bash: git push" name))))
    (should (equal (portal-rex-tests--echoed connection
                     (funcall report :state "working")
                     (funcall report :state "blocked" :kind "auth")
                     (funcall report :state "working")
                     (funcall report :state "blocked" :kind "question")
                     (funcall report :state "working")
                     (funcall report :state "blocked")
                     (funcall report :state "done"))
                   (list (format "portal: %s needs a credential" name)
                         (format "portal: %s asks a question" name)
                         (format "portal: %s is blocked" name)
                         (format "portal: %s is done" name))))
    ;; Seen, then failed.
    (should-not (portal-rex-tests--echoed connection
                  (funcall report :state "idle")))
    (should (equal (portal-rex-tests--echoed connection
                     (funcall report :state "error" :msg "There's an issue with the model"))
                   (list (format "portal: %s failed: There's an issue with the model" name))))
    ;; A status going away says nothing.
    (should-not (portal-rex-tests--echoed connection
                  (portal-rex-tests--clear server "block:fake-1" "")))
    ;; One line, as wide as the frame.
    (let ((said (portal-rex-tests--echoed connection
                  (funcall report :state "blocked" :kind "question"
                           :msg (make-string 300 ?x)))))
      (should (= (length said) 1))
      (should (= (string-width (car said)) (1- (frame-width))))
      (should (string-suffix-p "x…" (car said))))
    ;; Turned off: nothing.
    (funcall report :state "working")
    (let ((portal-rex-status-announce nil))
      (should-not (portal-rex-tests--echoed connection
                    (funcall report :state "done"))))))

(ert-deftest portal-rex-echo-says-each-change-as-it-was ()
  ;; A hook function ahead of the announcement waits for the server, and
  ;; the block stops asking meanwhile: the question is still said.
  (portal-rex-tests--with (server)
    (portal-rex-tests--report server "block:fake-1" "" :state "blocked" :kind "question"
                              :msg "Clean up?" :updated_at "1")
    (portal-fake-rex-command
     server :after "com.superlogical.terminal.program_status"
     :then [(:block_event "block:fake-1" :name "program_status_changed"
                          :payload (:id "" :record (:state "working" :updated_at "2")
                                    :reason "report"))])
    (let* ((portal-rex-status-announce t)
           (portal-rex--echo-interval 0)
           connection called seen
           (portal-rex-status-functions
            (list (lambda (_buffer _old new)
                    (push (plist-get new :state) seen)
                    (unless called
                      (setq called t)
                      (should (portal-rex-call connection "server.version"))))
                  #'portal-rex-echo-status))
           (said (seq-filter
                  (lambda (line) (string-prefix-p "portal: " line))
                  (split-string
                   (portal-rex-tests--messages
                     (setq connection (portal-rex-tests--connect server))
                     (portal-rex-tests--until connection (lambda () (= (length seen) 2))))
                   "\n" t))))
      (should (equal said (list (format "portal: %s asks: Clean up?"
                                        (buffer-name (portal-rex-block-buffer
                                                      connection "block:fake-1")))))))))

(ert-deftest portal-rex-echo-leaves-the-selected-block-alone ()
  (portal-rex-tests--announcing (server connection buffer name report)
    (save-window-excursion
      (set-window-buffer (selected-window) buffer)
      (should-not (portal-rex-tests--echoed connection
                    (funcall report :state "blocked" :kind "question" :msg "Clean up?"))))
    ;; Not said later either: it was seen.
    (should-not (portal-rex-tests--echoed connection
                  (portal-rex-tests--wait-for-timers 0.1)))
    (should (equal (portal-rex-tests--echoed connection
                     (funcall report :state "working")
                     (funcall report :state "done"))
                   (list (format "portal: %s is done" name))))))

(ert-deftest portal-rex-echo-waits-for-the-minibuffer ()
  (portal-rex-tests--announcing (server connection buffer name report)
    (let ((reading t))
      (cl-letf (((symbol-function 'active-minibuffer-window)
                 (lambda () (and reading (minibuffer-window)))))
        ;; Typing is not interrupted: nothing is said while reading.
        (should-not (portal-rex-tests--echoed connection
                      (funcall report :state "blocked" :kind "question" :msg "Clean up?")
                      (funcall report :state "working")
                      (funcall report :state "blocked" :kind "permission" :msg "approve Bash")
                      (portal-rex-tests--settle connection)))
        ;; One minibuffer closes, inside another: still nothing.
        (should-not (portal-rex-tests--echoed connection
                      (run-hooks 'minibuffer-exit-hook)
                      (portal-rex-tests--wait-for-timers 0.1)))
        ;; The last closes: what the block waits for then is said, once.
        (should (equal (portal-rex-tests--echoed connection
                         (setq reading nil)
                         (run-hooks 'minibuffer-exit-hook)
                         (portal-rex-tests--wait-for-timers 0.1))
                       (list (format "portal: %s needs permission: approve Bash" name))))
        (should-not (memq #'portal-rex--echo-minibuffer-closing minibuffer-exit-hook))
        ;; A block that stopped waiting meanwhile is not said.
        (setq reading t)
        (should-not (portal-rex-tests--echoed connection
                      (funcall report :state "working")
                      (funcall report :state "done")
                      (funcall report :state "working")
                      (portal-rex-tests--settle connection)
                      (setq reading nil)
                      (run-hooks 'minibuffer-exit-hook)
                      (portal-rex-tests--wait-for-timers 0.1)))))))

(ert-deftest portal-rex-echo-says-a-block-once-in-a-while ()
  (portal-rex-tests--announcing (server connection buffer name report)
    (let ((portal-rex--echo-interval 0.5))
      ;; Two changes in the interval: the first now, the later one at its end.
      (should (equal (portal-rex-tests--echoed connection
                       (funcall report :state "blocked" :kind "question" :msg "Clean up?")
                       (funcall report :state "blocked" :kind "permission" :msg "approve Bash")
                       (funcall report :state "error" :msg "API error"))
                     (list (format "portal: %s asks: Clean up?" name))))
      (should (equal (portal-rex-tests--echoed connection
                       (portal-rex-tests--wait-for-timers 0.7))
                     (list (format "portal: %s failed: API error" name))))
      ;; A change that stops waiting in the interval drops what was pending.
      (should-not (portal-rex-tests--echoed connection
                    (funcall report :state "working")
                    (funcall report :state "done")
                    (funcall report :state "working")
                    (portal-rex-tests--settle connection)
                    (portal-rex-tests--wait-for-timers 0.7)))
      ;; After the interval, said at once.
      (should (equal (portal-rex-tests--echoed connection
                       (funcall report :state "done"))
                     (list (format "portal: %s is done" name)))))))

(ert-deftest portal-rex-status-on-a-server-that-cannot-say ()
  (portal-rex-tests--with (server)
    (portal-fake-rex-command server :sessions [(:session_id "session:a" :label "work")
                                               (:session_id "session:b" :label "play")])
    (portal-rex-tests--blocks server "a" (portal-rex-tests--block "1" "api"))
    (portal-rex-tests--blocks server "b" (portal-rex-tests--block "2" "shell"))
    (portal-rex-tests--report server "block:1" "" :state "done")
    (portal-rex-tests--report server "block:2" "" :state "done")
    ;; One block's ask fails: the other has its status, and the first
    ;; follows its events from then on.  Nothing is said.
    (portal-fake-rex-command server :after "com.superlogical.terminal.program_status"
                             :then [(:error "com.superlogical.terminal.program_status"
                                            :code "internal" :message "busy" :status 500)])
    (let* ((said nil)
           (connection nil))
      (setq said (portal-rex-tests--messages
                   (setq connection (portal-rex-tests--connect server))
                   (portal-rex-tests--settle connection)))
      (should (equal said ""))
      (should (equal (mapcar (lambda (buffer) (plist-get (portal-rex-tests--status buffer) :state))
                             (list "*rex: work/api*" "*rex: play/shell*"))
                     '(done nil)))
      (portal-rex-tests--report server "block:2" "" :state "working")
      (portal-rex-tests--settle connection)
      (should (eq (plist-get (portal-rex-tests--status "*rex: play/shell*") :state) 'working))
      (portal-rex-disconnect connection))
    ;; A server without the method: no block has a status, nothing is
    ;; said, and a block made later is not asked.
    (portal-fake-rex-command server :error "com.superlogical.terminal.program_status"
                             :code "method_not_found"
                             :message "method not found: \"program_status\"" :status 404)
    (let (connection)
      (should (equal (portal-rex-tests--messages
                       (setq connection (portal-rex-tests--connect server))
                       (portal-rex-tests--settle connection))
                     ""))
      (should-not (cl-some (lambda (buffer) (plist-get (portal-terminal-metadata buffer) :status))
                           (portal-rex-buffers connection)))
      (should (member "com.superlogical.terminal.program_status"
                      (portal-rex-tests--asked server connection t)))
      (portal-rex-tests--blocks server "a" (portal-rex-tests--block "1" "api")
                                (portal-rex-tests--block "3" "later"))
      (portal-rex-tests--session-event server "a" "block_created" :block_id "block:3")
      (portal-rex-tests--settle connection)
      (should (get-buffer "*rex: work/later*"))
      (should (equal (portal-rex-tests--asked server connection t) '("session.list_blocks"))))))

;;; What the mode line says of it

(defmacro portal-rex-tests--status-mode (&rest body)
  "Run BODY with `portal-rex-status-mode' on, and every mode line's redraws.
They are in `redraws', newest first: t for every mode line, nil for the
current buffer's.  The mode is off again after, and `global-mode-string'
as it was."
  (declare (indent 0))
  `(let ((global-mode-string nil)
         (portal-rex-status-functions nil)
         (redraws nil))
     (cl-letf (((symbol-function 'force-mode-line-update)
                (lambda (&optional all) (push (and all t) redraws))))
       (unwind-protect
           (progn (portal-rex-status-mode) ,@body)
         (portal-rex-status-mode -1)))))

(defun portal-rex-tests--count ()
  "Return what `global-mode-string' says of the blocks that wait.
Batch Emacs draws no mode line, and `format-mode-line' gives nothing: the
construct the mode adds is evaluated here as a mode line would."
  (if (memq 'portal-rex--waiting-mode-line (ensure-list global-mode-string))
      (or (eval (cadr portal-rex--waiting-mode-line) t) "")
    ""))

(defun portal-rex-tests--mark (buffer)
  "Return what BUFFER's `mode-line-process' says of its program.
That is its construct's, evaluated as a mode line would: it is there
whether a mode is on or not, before `:disconnected'."
  (with-current-buffer buffer
    (should (equal (last mode-line-process 2)
                   '((portal-terminal--status (:eval (portal-rex--state-mark)))
                     (portal-rex--disconnected ":disconnected"))))
    (or (and portal-terminal--status (portal-rex--state-mark)) "")))

(ert-deftest portal-rex-status-mode-counts-the-blocks-that-wait ()
  (portal-rex-tests--with (server)
    (portal-fake-rex-command server :sessions [(:session_id "session:a" :label "work")])
    (portal-rex-tests--blocks server "a" (portal-rex-tests--block "1" "claude")
                              (portal-rex-tests--block "2" "codex")
                              (portal-rex-tests--block "3" "shell"))
    (let* ((connection (portal-rex-tests--connect server))
           (claude (portal-rex-block-buffer connection "block:1"))
           (codex (portal-rex-block-buffer connection "block:2"))
           (shell (portal-rex-block-buffer connection "block:3"))
           (window-buffer (window-buffer (selected-window)))
           (report (lambda (block &rest record)
                     (apply #'portal-rex-tests--report server block "" record)
                     (portal-rex-tests--settle connection))))
      (portal-rex-tests--settle connection)
      (unwind-protect
          (portal-rex-tests--status-mode
            ;; Nothing waits: nothing is said, and the mode line keeps
            ;; what was there.
            (should (equal global-mode-string '("" portal-rex--waiting-mode-line)))
            (should (equal (portal-rex-tests--count) ""))
            ;; A block at work does not wait.
            (funcall report "block:3" :state "working" :msg "make")
            (should (equal (portal-rex-tests--count) ""))
            (setq redraws nil)
            ;; An agent asks: every mode line is redrawn, once.
            (funcall report "block:1" :state "blocked" :kind "question" :msg "Clean up?")
            (should (equal (portal-rex-tests--count) "Rex 1● "))
            (should (equal (delq nil redraws) '(t)))
            (let ((shown (portal-rex-tests--count)))
              (should (eq (get-text-property 0 'face shown) 'portal-rex-waiting))
              (should (equal (get-text-property 0 'help-echo shown)
                             (format "Rex blocks waiting for you:\n%s  blocked: Clean up?\nmouse-1: go to each in turn, the one waiting longest first"
                                     (buffer-name claude))))
              ;; A click goes to them.
              (should (eq (lookup-key (get-text-property 0 'local-map shown)
                                      [mode-line mouse-1])
                          #'portal-rex-next-waiting)))
            ;; Another finishes: two wait, the one that waited longest first.
            (funcall report "block:2" :state "done")
            (should (equal (portal-rex-tests--count) "Rex 2● "))
            (should (equal (get-text-property 0 'help-echo (portal-rex-tests--count))
                           (format "Rex blocks waiting for you:\n%s  blocked: Clean up?\n%s  done\nmouse-1: go to each in turn, the one waiting longest first"
                                   (buffer-name claude) (buffer-name codex))))
            ;; A message that changes, or a block at work, redraws no
            ;; other mode line: the count is the same.
            (setq redraws nil)
            (funcall report "block:1" :state "blocked" :kind "permission" :msg "approve Bash")
            (funcall report "block:3" :state "working" :msg "make test")
            (should-not (delq nil redraws))
            ;; The block in the selected window is not counted: you are
            ;; looking at it.
            (set-window-buffer (selected-window) claude)
            (should (equal (portal-rex-tests--count) "Rex 1● "))
            (set-window-buffer (selected-window) shell)
            (should (equal (portal-rex-tests--count) "Rex 2● "))
            ;; Answered, it waits no more.
            (setq redraws nil)
            (funcall report "block:1" :state "working")
            (should (equal (portal-rex-tests--count) "Rex 1● "))
            (should (equal (delq nil redraws) '(t)))
            ;; Used, a finished block is seen and still counted, and no
            ;; other mode line is redrawn: the count is the same.
            (cl-letf (((symbol-function 'portal-view-buffers) (lambda (&rest _) (list codex)))
                      ((symbol-function 'portal-rex--in-use-p)
                       (lambda () (eq (current-buffer) codex)))
                      ((symbol-function 'portal--rex-take) #'ignore))
              (setq redraws nil)
              (portal-rex--claim-used))
            (should (plist-get (plist-get (portal-terminal-metadata codex) :status) :seen))
            (should (equal (portal-rex-tests--count) "Rex 1● "))
            (should-not (delq nil redraws))
            ;; Off, the mode says nothing, whatever waits, and leaves the
            ;; mode line as it found it.
            (funcall report "block:2" :state "error" :msg "API error")
            (should (equal (portal-rex-tests--count) "Rex 1● "))
            (portal-rex-status-mode -1)
            (should-not global-mode-string)
            (should-not portal-rex-status-functions)
            (should (equal (portal-rex-tests--count) ""))
            (setq global-mode-string '("" "12:00"))
            (portal-rex-status-mode)
            (should (equal global-mode-string '("" "12:00" portal-rex--waiting-mode-line)))
            (should (equal (portal-rex-tests--count) "Rex 1● "))
            (portal-rex-status-mode -1)
            (should (equal global-mode-string '("" "12:00")))
            (setq global-mode-string 'display-time-string)
            (portal-rex-status-mode)
            (should (equal global-mode-string
                           '("" display-time-string portal-rex--waiting-mode-line))))
        (set-window-buffer (selected-window) window-buffer)))))

(ert-deftest portal-rex-status-mode-loses-a-killed-block ()
  (portal-rex-tests--with (server)
    (let* ((connection (portal-rex-tests--connect server))
           (buffer (portal-rex-block-buffer connection "block:fake-1")))
      (portal-rex-tests--settle connection)
      (portal-rex-tests--report server "block:fake-1" "" :state "blocked")
      (portal-rex-tests--settle connection)
      (portal-rex-tests--status-mode
        (should (equal (portal-rex-tests--count) "Rex 1● "))
        (setq redraws nil)
        ;; As when its block closes.
        (portal-rex--kill-buffer connection "block:fake-1")
        (should-not (buffer-live-p buffer))
        (should (equal redraws '(t)))
        (should (equal (portal-rex-tests--count) ""))))))

(ert-deftest portal-rex-block-mode-line-names-its-programs-state ()
  (portal-rex-tests--with (server)
    (let* ((connection (portal-rex-tests--connect server))
           (buffer (portal-rex-block-buffer connection "block:fake-1"))
           (stamp 0)
           (report (lambda (&rest record)
                     (apply #'portal-rex-tests--report server "block:fake-1" ""
                            :app "claude-code"
                            :updated_at (format "2026-11-17T20:13:%02d+13:00" (cl-incf stamp))
                            record)
                     (portal-rex-tests--settle connection))))
      (portal-rex-tests--settle connection)
      ;; No mode is needed: the mark is part of the buffer.
      (should-not portal-rex-status-mode)
      (should (equal (portal-rex-tests--mark buffer) ""))
      (let (redraws)
        (cl-letf (((symbol-function 'force-mode-line-update)
                   (lambda (&optional all) (push (list (current-buffer) all) redraws))))
          (funcall report :state "working" :msg "Reading slides.ts"))
        ;; Its own mode line is redrawn.
        (should (equal redraws `((,buffer nil)))))
      (should (equal (portal-rex-tests--mark buffer) ":working"))
      (let ((shown (portal-rex-tests--mark buffer)))
        (should (equal (get-text-property 0 'help-echo shown)
                       "claude-code is working: Reading slides.ts"))
        (should-not (get-text-property 0 'face shown)))
      (funcall report :state "blocked" :kind "permission" :msg "approve Bash: git push")
      (should (equal (portal-rex-tests--mark buffer) ":blocked"))
      (let ((shown (portal-rex-tests--mark buffer)))
        (should (equal (get-text-property 0 'help-echo shown)
                       "claude-code is blocked (permission): approve Bash: git push"))
        (should (eq (get-text-property 0 'face shown) 'portal-rex-waiting)))
      (funcall report :state "done")
      (should (equal (portal-rex-tests--mark buffer) ":done"))
      (funcall report :state "error" :msg "API error")
      (should (equal (portal-rex-tests--mark buffer) ":failed"))
      ;; Seen, a failure still shows, as it still waits.
      (cl-letf (((symbol-function 'portal-view-buffers) (lambda (&rest _) (list buffer)))
                ((symbol-function 'portal-rex--in-use-p)
                 (lambda () (eq (current-buffer) buffer)))
                ((symbol-function 'portal--rex-take) #'ignore))
        (portal-rex--claim-used))
      (should (plist-get (plist-get (portal-terminal-metadata buffer) :status) :seen))
      (should (equal (portal-rex-tests--mark buffer) ":failed"))
      (should (eq (get-text-property 0 'face (portal-rex-tests--mark buffer)) 'portal-rex-waiting))
      (funcall report :state "idle")
      (should (equal (portal-rex-tests--mark buffer) "")))))

;;; A finished block, seen

;; The blocks a test plays the pane in use for: batch Emacs shows no view.
(defmacro portal-rex-tests--using (buffers in-use &rest body)
  "Run BODY with BUFFERS the shown blocks, and the one IN-USE names in use.
IN-USE is a variable, a buffer or nil, read as `portal-rex--claim-used'
asks; the graphical suites drive that from real windows."
  (declare (indent 2))
  `(cl-letf (((symbol-function 'portal-view-buffers) (lambda (&rest _) ,buffers))
             ((symbol-function 'portal-rex--in-use-p)
              (lambda () (eq (current-buffer) ,in-use)))
             ((symbol-function 'portal--rex-take) #'ignore))
     ,@body))

(ert-deftest portal-rex-a-finished-block-waits-seen-or-not ()
  (portal-rex-tests--with (server)
    (portal-fake-rex-command server :sessions [(:session_id "session:a" :label "work")])
    (portal-rex-tests--blocks server "a" (portal-rex-tests--block "1" "claude")
                              (portal-rex-tests--block "2" "codex"))
    (let* ((connection (portal-rex-tests--connect server))
           (claude (portal-rex-block-buffer connection "block:1"))
           (codex (portal-rex-block-buffer connection "block:2"))
           (name (buffer-name claude))
           (stamp 0)
           (report (lambda (block &rest record)
                     (apply #'portal-rex-tests--report server block ""
                            :app "claude-code"
                            :updated_at (format "2026-11-17T20:13:%02d+13:00" (cl-incf stamp))
                            record)))
           (portal-rex-status-announce t)
           (portal-rex--echo-interval 0)
           (window-buffer (window-buffer (selected-window)))
           in-use changes)
      (portal-rex-tests--settle connection)
      (unwind-protect
          (portal-rex-tests--using (list claude codex) in-use
            (portal-rex-tests--status-mode
              (add-hook 'portal-rex-status-functions
                        (lambda (buffer old new)
                          (push (list (buffer-name buffer) (copy-sequence old) (copy-sequence new))
                                changes)))
              (add-hook 'portal-rex-status-functions #'portal-rex-echo-status)
              (funcall report "block:1" :state "working")
              (funcall report "block:2" :state "blocked" :kind "question" :msg "Clean up?")
              (portal-rex-tests--settle connection)
              ;; Finished, not seen: it waits, and is said once.
              (should (equal (portal-rex-tests--echoed connection
                               (funcall report "block:1" :state "done" :msg "All tests pass"))
                             (list (concat "portal: " name " is done: All tests pass"))))
              (let ((done '(:state done :kind nil :message "All tests pass"
                            :app "claude-code" :waiting t)))
                (should (equal (portal-rex-tests--status claude) (append done '(:seen nil))))
                (should (equal (portal-rex-waiting-buffers) (list codex claude)))
                (should (equal (portal-rex-tests--count) "Rex 2● "))
                ;; Looking elsewhere sees nothing.
                (setq changes nil)
                (portal-rex--claim-used)
                (should-not changes)
                ;; Using its buffer sees it, once: the hook runs with
                ;; `:seen' changed and the rest as it was, and nothing is
                ;; said again.
                (setq in-use claude)
                (should (equal (portal-rex-tests--echoed connection (portal-rex--claim-used))
                               nil))
                (pcase-let ((`((,buffer ,old ,new)) changes))
                  (should (equal buffer name))
                  (should (equal (plist-put (copy-sequence old) :seen t) new))
                  (should-not (plist-get old :seen))
                  (should (plist-get new :seen)))
                (setq changes nil)
                (portal-rex--claim-used)
                (should-not changes)
                ;; Seen, it is what it was: done, waiting and counted.
                (setq in-use nil)
                (should (equal (portal-rex-tests--status claude) (append done '(:seen t))))
                (should (equal (portal-rex-waiting-buffers) (list codex claude)))
                (should (equal (portal-rex-tests--count) "Rex 2● "))
                ;; The same report, asked again after a loss, stays seen.
                (setf (portal-rex-connection-status-asked connection) nil)
                (portal-rex--ask-statuses connection "session:a")
                (portal-rex-tests--settle connection)
                (should (equal (portal-rex-tests--status claude) (append done '(:seen t)))))
              ;; Its program reports again: gone from all three.
              (setq changes nil)
              (funcall report "block:1" :state "working" :msg "Reading slides.ts")
              (portal-rex-tests--settle connection)
              (should (equal (portal-rex-tests--status claude)
                             '(:state working :kind nil :message "Reading slides.ts"
                               :app "claude-code" :waiting nil :seen nil)))
              (should (equal (mapcar (lambda (change) (plist-get (nth 2 change) :state)) changes)
                             '(working)))
              (should (equal (portal-rex-waiting-buffers) (list codex)))
              (should (equal (portal-rex-tests--count) "Rex 1● "))
              ;; A report that arrives while the buffer is in use is seen
              ;; at once, and waits all the same.
              (setq in-use claude)
              (funcall report "block:1" :state "error" :msg "API error")
              (portal-rex-tests--settle connection)
              (should (equal (portal-rex-tests--status claude)
                             '(:state error :kind nil :message "API error"
                               :app "claude-code" :waiting t :seen t)))
              (setq in-use nil)
              (should (equal (portal-rex-waiting-buffers) (list codex claude)))
              (should (equal (portal-rex-tests--count) "Rex 2● "))
              ;; A blocked block is seen as well, and waits until answered.
              (setq in-use codex)
              (portal-rex--claim-used)
              (setq in-use nil)
              (should (equal (portal-rex-tests--status codex)
                             '(:state blocked :kind "question" :message "Clean up?"
                               :app "claude-code" :waiting t :seen t)))
              ;; The block ends: gone from all three.
              (setq redraws nil)
              (portal-rex--kill-buffer connection "block:1")
              (should-not (buffer-live-p claude))
              (should (equal (delq nil redraws) '(t)))
              (should (equal (portal-rex-waiting-buffers) (list codex)))
              (should (equal (portal-rex-tests--count) "Rex 1● "))))
        (set-window-buffer (selected-window) window-buffer)))))

;;; Going to the next block that waits

(defmacro portal-rex-tests--going (bindings &rest body)
  "Run BODY with three blocks of a fake server, as `portal-rex-next-waiting' sees them.
BINDINGS names the connection, the blocks' buffers claude, codex and
shell, a function that makes a block, \"block:1\" to \"block:3\", report
its root record, and a function that runs the command and returns what
it said.  BODY starts in the buffer `*origin*', alone in its frame.
Batch Emacs shows no view: the pane in use is the selected window, its
use is taken as the window hooks take it after each run, and the blocks
that had the keyboard are in `focused', newest first."
  (declare (indent 1))
  (pcase-let ((`(,connection ,claude ,codex ,shell ,report ,run) bindings))
    `(portal-rex-tests--with (server)
       (portal-fake-rex-command server :sessions [(:session_id "session:a" :label "work")])
       (portal-rex-tests--blocks server "a" (portal-rex-tests--block "1" "claude")
                                 (portal-rex-tests--block "2" "codex")
                                 (portal-rex-tests--block "3" "shell"))
       (let* ((,connection (portal-rex-tests--connect server))
              (,claude (portal-rex-block-buffer ,connection "block:1"))
              (,codex (portal-rex-block-buffer ,connection "block:2"))
              (,shell (portal-rex-block-buffer ,connection "block:3"))
              (origin (get-buffer-create "*origin*"))
              (configuration (current-window-configuration))
              (portal-rex--next-waiting nil)
              (stamp 0)
              (focused nil)
              (,report (lambda (block &rest record)
                         (apply #'portal-rex-tests--report server block ""
                                :updated_at (format "2026-11-24T20:13:%02d+13:00"
                                                    (cl-incf stamp))
                                record)
                         (portal-rex-tests--settle ,connection)))
              (,run (lambda ()
                      (string-trim
                       (portal-rex-tests--messages
                         (call-interactively #'portal-rex-next-waiting)
                         (portal-rex--claim-used))))))
         (ignore ,claude ,codex ,shell ,report ,run)
         (portal-rex-tests--settle ,connection)
         (cl-letf (((symbol-function 'portal-view-buffers)
                    (lambda (&rest _) (list ,claude ,codex ,shell)))
                   ((symbol-function 'portal-rex--in-use-p)
                    (lambda () (eq (current-buffer) (window-buffer (selected-window)))))
                   ((symbol-function 'portal--rex-take) #'ignore)
                   ((symbol-function 'portal-terminal-focus)
                    (lambda () (push (current-buffer) focused))))
           (unwind-protect
               (progn
                 (delete-other-windows)
                 (switch-to-buffer origin)
                 ,@body)
             (set-window-configuration configuration)
             (kill-buffer origin)))))))

(ert-deftest portal-rex-next-waiting-goes-to-each-then-back ()
  (portal-rex-tests--going (connection claude codex shell report run)
    ;; Two agents finish, claude first; the shell is at work.
    (funcall report "block:1" :state "done")
    (funcall report "block:3" :state "working" :msg "make")
    (funcall report "block:2" :state "done")
    (should (equal (portal-rex-waiting-buffers) (list claude codex)))
    ;; The one that has waited longest, with the keyboard in it.
    (should (equal (funcall run) ""))
    (should (eq (window-buffer (selected-window)) claude))
    (should (equal focused (list claude)))
    ;; Gone to, it is seen, and still waits until its program reports
    ;; again or it ends.
    (should (equal (portal-rex-tests--status claude)
                   '(:state done :kind nil :message nil :app nil :waiting t :seen t)))
    ;; Then the next: the one gone to is passed over.
    (should (equal (funcall run) ""))
    (should (eq (window-buffer (selected-window)) codex))
    (should (equal focused (list codex claude)))
    (should (equal (portal-rex-waiting-buffers) (list claude)))
    ;; Then back where it began: both wait still, gone to in this round.
    (should (equal (funcall run) "The 2 agents still waiting were gone to already; back to *origin*"))
    (should (eq (window-buffer (selected-window)) (get-buffer "*origin*")))
    (should (equal focused (list codex claude)))
    (should-not portal-rex--next-waiting)
    (should (equal (portal-rex-waiting-buffers) (list claude codex)))
    ;; The next round goes to them again.
    (should (equal (funcall run) ""))
    (should (eq (window-buffer (selected-window)) claude))
    ;; Each reports again, and nothing waits: back, and then it stays.
    (funcall report "block:1" :state "working")
    (funcall report "block:2" :state "idle")
    (should (equal (funcall run) "No other agent is waiting; back to *origin*"))
    (should (eq (window-buffer (selected-window)) (get-buffer "*origin*")))
    (should (equal (funcall run) "No agent is waiting"))
    (should (eq (window-buffer (selected-window)) (get-buffer "*origin*")))))

(ert-deftest portal-rex-next-waiting-passes-a-block-gone-to ()
  (portal-rex-tests--going (connection claude codex shell report run)
    (funcall report "block:1" :state "blocked" :kind "question" :msg "Clean up?")
    (funcall report "block:2" :state "done")
    (should (equal (funcall run) ""))
    (should (eq (window-buffer (selected-window)) claude))
    ;; Not answered, it still waits, and the next run passes over it.
    (should (plist-get (plist-get (portal-terminal-metadata claude) :status) :waiting))
    (should (equal (funcall run) ""))
    (should (eq (window-buffer (selected-window)) codex))
    ;; A block that starts to wait meanwhile comes after the last one gone to.
    (funcall report "block:3" :state "error" :msg "API error")
    (should (equal (funcall run) ""))
    (should (eq (window-buffer (selected-window)) shell))
    ;; The blocks gone to wait still, the finished one seen: this is the end.
    (should (equal (portal-rex-waiting-buffers) (list claude codex)))
    (funcall report "block:2" :state "working")
    (should (equal (funcall run)
                   "The 2 agents still waiting were gone to already; back to *origin*"))
    (should (eq (window-buffer (selected-window)) (get-buffer "*origin*")))
    ;; The next round starts over, with it.
    (should (equal (funcall run) ""))
    (should (eq (window-buffer (selected-window)) claude))))

(ert-deftest portal-rex-next-waiting-returns-to-the-window-it-began-in ()
  (portal-rex-tests--going (connection claude codex shell report run)
    (funcall report "block:1" :state "done")
    (funcall report "block:2" :state "blocked" :kind "permission")
    (let ((first (selected-window))
          (other (split-window)))
      (should (equal (funcall run) ""))
      (should (eq (window-buffer first) claude))
      ;; Moved to another window, a block gone to goes on from there.
      (switch-to-buffer (get-buffer "*scratch*"))
      (select-window other)
      (switch-to-buffer claude)
      (should (equal (funcall run) ""))
      (should (eq (window-buffer other) codex))
      (should (equal (funcall run)
                     "The 2 agents still waiting were gone to already; back to *origin*"))
      (should (eq (selected-window) first))
      (should (eq (window-buffer first) (get-buffer "*origin*")))
      ;; The finished one's program starts again: it waits no more.
      (funcall report "block:1" :state "working")
      ;; Run from elsewhere than the block gone to last, it starts a new
      ;; round, which returns there.
      (should (equal (funcall run) ""))
      (should (eq (window-buffer first) codex))
      (switch-to-buffer (get-buffer "*scratch*"))
      (should (equal (funcall run) ""))
      (should (eq (window-buffer first) codex))
      (should (equal (funcall run)
                     "The one agent still waiting was gone to already; back to *scratch*"))
      (should (eq (window-buffer first) (get-buffer "*scratch*"))))))

;;; The sidebar of terminals

(require 'portal-terminal-sidebar)

(defmacro portal-rex-tests--sidebar (&rest body)
  "Run BODY with the sidebar of terminals shown beside the selected window.
The windows are as they were after, and the sidebar's buffer is killed."
  (declare (indent 0))
  `(let ((portal-terminal-sidebar-width 32)
         (portal-terminal-sidebar--folded nil)
         (display-buffer-alist nil))
     (unwind-protect
         (save-window-excursion
           (delete-other-windows)
           (portal-terminal-sidebar)
           (should (get-buffer-window portal-terminal-sidebar--name))
           ,@body)
       (when (get-buffer portal-terminal-sidebar--name)
         (kill-buffer portal-terminal-sidebar--name)))))

(defun portal-rex-tests--sidebar-rows ()
  "Return the sidebar's lines trimmed, each run of spaces in them one space."
  (with-current-buffer portal-terminal-sidebar--name
    (mapcar (lambda (line) (replace-regexp-in-string " +" " " (string-trim line)))
            (split-string (buffer-substring-no-properties (point-min) (point-max)) "\n" t))))

(defun portal-rex-tests--sidebar-on (text)
  "Move point in the sidebar, and in its window, to the line that begins with TEXT."
  (with-current-buffer portal-terminal-sidebar--name
    (goto-char (point-min))
    (re-search-forward (concat "^ *" (regexp-quote text)))
    (beginning-of-line)
    (set-window-point (get-buffer-window (current-buffer)) (point))))

(defun portal-rex-tests--sidebar-at ()
  "Return the trimmed line at point in the sidebar's window."
  (with-current-buffer portal-terminal-sidebar--name
    (save-excursion
      (goto-char (window-point (get-buffer-window (current-buffer))))
      (replace-regexp-in-string " +" " " (string-trim (thing-at-point 'line t))))))

(defun portal-rex-tests--sidebar-drawn (connection)
  "Handle what CONNECTION's server has sent, then flush any pending redraw timer."
  (portal-rex-tests--settle connection)
  (when (timerp portal-terminal-sidebar--timer)
    (let ((timer portal-terminal-sidebar--timer))
      (cancel-timer timer)
      (apply (timer--function timer) (timer--args timer)))))

(defun portal-rex-tests--own-terminal (name)
  "Return a buffer named NAME that is one of Portal's own terminals to the lists.
It has the target of a terminal view, as one shown in a window has, and no view."
  (let ((buffer (generate-new-buffer name)))
    (with-current-buffer buffer
      (portal-terminal-mode)
      (setq portal-view--target (format "terminal:test-%s" name)))
    (setq portal-view--buffers (append portal-view--buffers (list buffer)))
    buffer))

(defun portal-rex-tests--end-own-terminal (buffer)
  "End BUFFER, from `portal-rex-tests--own-terminal'."
  (setq portal-view--buffers (delq buffer portal-view--buffers))
  (when (buffer-live-p buffer)
    (with-current-buffer buffer (setq portal-view--target nil))
    (kill-buffer buffer)))

(ert-deftest portal-terminal-sidebar-groups-blocks-by-session ()
  (portal-rex-tests--with (server)
    (portal-fake-rex-command server :sessions [(:session_id "session:a" :label "workspace")
                                               (:session_id "session:b" :label "portal")
                                               (:session_id "session:c" :label "obento")])
    (portal-rex-tests--blocks server "a" (portal-rex-tests--block "1" "ai")
                              (portal-rex-tests--block "2" "shell"))
    (portal-rex-tests--blocks server "b" (portal-rex-tests--block "3" "linux-web-view-page"))
    (portal-rex-tests--blocks server "c")
    (let ((connection (portal-rex-tests--connect server))
          (own (portal-rex-tests--own-terminal "*terminal: workspace*")))
      (unwind-protect
          (let ((ai (portal-rex-block-buffer connection "block:1"))
                (shell (portal-rex-block-buffer connection "block:2"))
                (page (portal-rex-block-buffer connection "block:3")))
            (portal-rex-tests--settle connection)
            (portal-rex-tests--report server "block:3" "" :state "blocked" :kind "permission"
                                      :app "claude-code" :msg "approve Bash: git push")
            (portal-rex-tests--settle connection)
            ;; The sessions in the server's order, an empty one too, each
            ;; with its blocks in the order they were made; Portal's own
            ;; terminals after, at the root.
            (should (equal (funcall portal-terminal-sidebar-entries-function)
                           `(((session . "session:a") (:label "workspace") ,ai ,shell)
                             ((session . "session:b") (:label "portal") ,page)
                             ((session . "session:c") (:label "obento"))
                             ,own)))
            (should (equal (portal-terminal-sidebar-buffers) (list ai shell page own)))
            (portal-rex-tests--sidebar
              (should (equal (portal-rex-tests--sidebar-rows)
                             '("workspace" "ai" "shell"
                               ;; Cut to the window, the program and the mark kept.
                               "portal" "C linux-web… claude-code ●" "approve Bash: git push"
                               "obento"
                               "terminal: workspace")))
              (with-current-buffer portal-terminal-sidebar--name
                (let ((face-at (lambda (text)
                                 (goto-char (point-min))
                                 (re-search-forward (concat "^ *\\(?:[^ ] \\)?\\(" (regexp-quote text) "\\)"))
                                 (get-text-property (match-beginning 1) 'face))))
                  ;; A session's heading bold, an empty one's dimmed, Portal's
                  ;; own terminal in a face of its own, a block in none.
                  (should (eq (funcall face-at "workspace") 'portal-terminal-sidebar-session))
                  (should (eq (funcall face-at "obento") 'portal-terminal-sidebar-empty-session))
                  (should (eq (funcall face-at "terminal: workspace")
                              'portal-terminal-sidebar-terminal))
                  (should-not (funcall face-at "ai"))
                  (should (eq (funcall face-at "approve") 'portal-terminal-status-blocked)))
                ;; A heading is indented less than its rows.
                (goto-char (point-min))
                (should (looking-at " workspace"))
                (forward-line 1)
                (should (looking-at "     ai"))))
            ;; A block's row is an Embark terminal target.
            (portal-rex-tests--sidebar
              (portal-rex-tests--sidebar-on "shell")
              (with-current-buffer portal-terminal-sidebar--name
                (goto-char (window-point (get-buffer-window (current-buffer))))
                (should (equal (car (portal-terminal-embark--sidebar-target))
                               'portal-terminal))
                (should (equal (cadr (portal-terminal-embark--sidebar-target))
                               (buffer-name shell))))))
        (portal-rex-tests--end-own-terminal own)))))

(ert-deftest portal-terminal-sidebar-names-the-program-of-a-block-never-shown ()
  ;; What tells an idle agent from a shell, before any window shows them.
  (portal-rex-tests--with (server)
    (portal-fake-rex-command server :sessions [(:session_id "session:a" :label "work")])
    (portal-rex-tests--blocks server "a" (portal-rex-tests--block "1" "agent")
                              (portal-rex-tests--block "2" "shell"))
    (portal-fake-rex-command server :terminal "block:1" :process (portal-rex-tests--claude 40))
    (portal-fake-rex-command server :terminal "block:2" :process (portal-rex-tests--shell 50))
    (let ((connection (portal-rex-tests--connect server)))
      (portal-rex-tests--settle connection)
      (portal-rex-tests--sidebar
        (should (equal (portal-rex-tests--sidebar-rows)
                       '("work" "C agent claude" "Z shell zsh")))
        ;; The shell starts vim, and the row says so with no key pressed.
        (portal-rex-tests--runs server "block:2" :pid 51 :user_id 501 :name "vim" :argv0 "vim")
        (portal-rex-tests--sidebar-drawn connection)
        (should (equal (portal-rex-tests--sidebar-rows)
                       '("work" "C agent claude" "V shell vim")))))))

;; Next, previous and by index walk the sidebar's order, the terminals'
;; and not the window's: shown or not, a block keeps its place.
(ert-deftest portal-terminal-next-walks-the-sidebars-rows ()
  (portal-rex-tests--with (server)
    (portal-fake-rex-command server :sessions [(:session_id "session:a" :label "work")
                                               (:session_id "session:b" :label "portal")])
    (portal-rex-tests--blocks server "a" (portal-rex-tests--block "1" "claude")
                              (portal-rex-tests--block "2" "shell"))
    (portal-rex-tests--blocks server "b" (portal-rex-tests--block "3" "agent"))
    (let ((connection (portal-rex-tests--connect server))
          (own (portal-rex-tests--own-terminal "*terminal: notes*"))
          (file (get-buffer-create "*a file*")))
      (unwind-protect
          (let* ((claude (portal-rex-block-buffer connection "block:1"))
                 (shell (portal-rex-block-buffer connection "block:2"))
                 (agent (portal-rex-block-buffer connection "block:3"))
                 (highlighted
                  (lambda ()
                    ;; No redisplay in batch Emacs, so no selection hook:
                    ;; the highlight is moved as that hook moves it.
                    (with-current-buffer portal-terminal-sidebar--name
                      (portal-terminal-sidebar--highlight)
                      (string-trim (buffer-substring-no-properties
                                    (overlay-start portal-terminal-sidebar--overlay)
                                    (overlay-end portal-terminal-sidebar--overlay))))))
                 (index (lambda (digit)
                          (let ((last-command-event (+ ?0 digit)))
                            (portal-terminal-select-index))
                          (current-buffer))))
            (portal-rex-tests--settle connection)
            (portal-rex-tests--sidebar
              (should (equal (portal-rex-tests--sidebar-rows)
                             '("work" "claude" "shell" "portal" "agent" "terminal: notes")))
              ;; From a session's last block to the next session's first,
              ;; then to Portal's own terminal, and from the last row to
              ;; the first: the highlight a row down each time.
              (switch-to-buffer shell)
              (should (equal (funcall highlighted) "shell"))
              (dolist (row '("agent" "terminal: notes" "claude" "shell"))
                (portal-terminal-next)
                (should (equal (funcall highlighted) row)))
              (portal-terminal-previous)
              (should (eq (current-buffer) claude))
              (portal-terminal-previous)
              (should (eq (current-buffer) own))
              ;; From a buffer that is not a terminal: the first, the last.
              (switch-to-buffer file)
              (portal-terminal-next)
              (should (eq (current-buffer) claude))
              (switch-to-buffer file)
              (portal-terminal-previous)
              (should (eq (current-buffer) own)))
            ;; The sidebar hidden, the order is the same.
            (should-not (get-buffer-window portal-terminal-sidebar--name))
            (should (equal (mapcar index '(0 1 2 3)) (list claude shell agent own)))
            (should-error (funcall index 4) :type 'user-error)
            ;; A block first shown, its view opening, keeps its index.
            (with-current-buffer agent (setq portal-view--target "terminal:test-agent"))
            (setq portal-view--buffers (append portal-view--buffers (list agent)))
            (should (memq agent (portal-view-buffers 'terminal)))
            (should (equal (mapcar index '(0 1 2 3)) (list claude shell agent own)))
            (with-current-buffer agent (setq portal-view--target nil))
            (setq portal-view--buffers (delq agent portal-view--buffers)))
        (kill-buffer file)
        (portal-rex-tests--end-own-terminal own)))))

(ert-deftest portal-terminal-sidebar-follows-statuses-in-place ()
  (portal-rex-tests--with (server)
    (portal-fake-rex-command server :sessions [(:session_id "session:a" :label "work")
                                               (:session_id "session:b" :label "portal")])
    (portal-rex-tests--blocks server "a" (portal-rex-tests--block "1" "claude")
                              (portal-rex-tests--block "2" "codex"))
    (portal-rex-tests--blocks server "b" (portal-rex-tests--block "3" "agent"))
    (let ((connection (portal-rex-tests--connect server))
          (report (lambda (block &rest record)
                    (apply #'portal-rex-tests--report server block "" record))))
      (portal-rex-tests--settle connection)
      (portal-rex-tests--sidebar
        (should (equal (portal-rex-tests--sidebar-rows)
                       '("work" "claude" "codex" "portal" "agent")))
        (portal-rex-tests--sidebar-on "codex")
        ;; An agent in a block never shown asks: its row shows the mark and
        ;; the question, in its place, with no key pressed; point stays.
        (funcall report "block:1" :state "blocked" :kind "question" :app "claude-code"
                 :msg "Clean up the task now?")
        (portal-rex-tests--sidebar-drawn connection)
        (should (equal (portal-rex-tests--sidebar-rows)
                       '("work" "C claude claude-code ●" "Clean up the task now?" "codex"
                         "portal" "agent")))
        (should (equal (portal-rex-tests--sidebar-at) "codex"))
        ;; Each state its mark, a row never moving: failed and done.
        (funcall report "block:2" :state "error" :app "codex" :msg "API error")
        (funcall report "block:3" :state "working" :app "pi" :msg "Reading slides.ts")
        (portal-rex-tests--sidebar-drawn connection)
        (should (equal (portal-rex-tests--sidebar-rows)
                       '("work" "C claude claude-code ●" "Clean up the task now?"
                         "C codex codex ✗" "API error" "portal" "P agent pi ⋯")))
        (should (equal (portal-rex-tests--sidebar-at) "C codex codex ✗"))
        (funcall report "block:1" :state "done" :app "claude-code")
        (portal-rex-tests--sidebar-drawn connection)
        (should (equal (portal-rex-tests--sidebar-rows)
                       '("work" "C claude claude-code ✓" "C codex codex ✗" "API error"
                         "portal" "P agent pi ⋯")))
        ;; A block that closes leaves; a session made appears, dimmed.
        (portal-rex-tests--blocks server "a" (portal-rex-tests--block "1" "claude"))
        (portal-rex-tests--session-event server "a" "block_closed" :block_id "block:2")
        (portal-fake-rex-command server :event (portal-rex-tests--event "later"))
        (portal-rex-tests--sidebar-drawn connection)
        (should (equal (portal-rex-tests--sidebar-rows)
                       '("work" "C claude claude-code ✓" "portal" "P agent pi ⋯" "later")))))))

(ert-deftest portal-terminal-sidebar-folds-a-session ()
  (portal-rex-tests--with (server)
    (portal-fake-rex-command server :sessions [(:session_id "session:a" :label "work")
                                               (:session_id "session:b" :label "portal")])
    (portal-rex-tests--blocks server "a" (portal-rex-tests--block "1" "claude"))
    (portal-rex-tests--blocks server "b" (portal-rex-tests--block "3" "agent")
                              (portal-rex-tests--block "4" "shell"))
    (let ((connection (portal-rex-tests--connect server)))
      (portal-rex-tests--settle connection)
      (portal-rex-tests--sidebar
        (portal-rex-tests--sidebar-on "portal")
        (with-current-buffer portal-terminal-sidebar--name
          (goto-char (window-point (get-buffer-window (current-buffer))))
          (call-interactively (keymap-lookup portal-terminal-sidebar-mode-map "TAB")))
        ;; Its rows are left out, and its heading counts its blocks.
        (should (equal (portal-rex-tests--sidebar-rows) '("work" "claude" "portal 2")))
        ;; Its agent starts to wait: the heading shows the mark, with no
        ;; key pressed, and the fold stays through every redraw.
        (portal-rex-tests--report server "block:4" "" :state "working")
        (portal-rex-tests--report server "block:3" "" :state "blocked" :kind "question")
        (portal-rex-tests--sidebar-drawn connection)
        (should (equal (portal-rex-tests--sidebar-rows) '("work" "claude" "portal 2 ●")))
        (with-current-buffer portal-terminal-sidebar--name (revert-buffer))
        (should (equal (portal-rex-tests--sidebar-rows) '("work" "claude" "portal 2 ●")))
        ;; Kept by ID: through a new label and a new block.
        (portal-rex-tests--session-event server "b" "session_label_changed" :label "web")
        (portal-rex-tests--blocks server "b" (portal-rex-tests--block "3" "agent")
                                  (portal-rex-tests--block "4" "shell")
                                  (portal-rex-tests--block "5" "more"))
        (portal-rex-tests--session-event server "b" "block_created" :block_id "block:5")
        (portal-rex-tests--sidebar-drawn connection)
        (should (equal (portal-rex-tests--sidebar-rows) '("work" "claude" "web 3 ●")))
        ;; The highlight of a folded block is on its heading.
        (switch-to-buffer (portal-rex-block-buffer connection "block:4"))
        (with-current-buffer portal-terminal-sidebar--name
          (portal-terminal-sidebar--highlight)
          (should (equal (get-text-property (overlay-start portal-terminal-sidebar--overlay)
                                            'portal-terminal-sidebar-item)
                         '(session . "session:b"))))
        ;; RET on the heading unfolds it.
        (portal-rex-tests--sidebar-on "web")
        (with-current-buffer portal-terminal-sidebar--name
          (goto-char (window-point (get-buffer-window (current-buffer))))
          (call-interactively (keymap-lookup portal-terminal-sidebar-mode-map "RET")))
        (should (equal (portal-rex-tests--sidebar-rows)
                       '("work" "claude" "web" "agent ●" "question" "shell ⋯" "more")))))))

(ert-deftest portal-terminal-sidebar-renames-rex-blocks-and-session-headings ()
  (portal-rex-tests--with (server)
    (portal-fake-rex-command server :sessions [(:session_id "session:a" :label "work")
                                               (:session_id "session:b" :label "empty")])
    (portal-rex-tests--blocks server "a" (portal-rex-tests--block "1" "shell")
                              (portal-rex-tests--block "2" "logs" "detached"))
    (portal-rex-tests--blocks server "b")
    (let* ((connection (portal-rex-tests--connect server))
           (shell (portal-rex-block-buffer connection "block:1"))
           (logs (portal-rex-block-buffer connection "block:2"))
           (portal-terminal-sidebar-preview nil))
      (portal-rex-tests--sidebar
        (portal-terminal-sidebar-select)
        (let ((sidebar (selected-window)))
          (portal-rex-tests--sidebar-on "logs")
          (portal-rex-tests--answering '("errors")
            (call-interactively (keymap-lookup portal-terminal-sidebar-mode-map "r")))
          (should (equal (portal-rex-tests--request server "session.set_block_label")
                         '(:session_id "session:a" :block_id "block:2" :label "errors")))
          (should (equal (buffer-name logs) "*rex: work/errors*"))
          (should (equal (portal-rex-tests--sidebar-rows) '("work" "shell" "errors" "empty")))
          (should (eq (portal-terminal-sidebar-entry-at-point) logs))
          (portal-rex-tests--answering '("a\tb")
            (should-error (portal-terminal-sidebar-rename) :type 'user-error))
          (should (equal (buffer-name logs) "*rex: work/errors*"))
          (portal-rex-tests--sidebar-on "shell")
          (portal-rex-tests--answering '("api") (portal-terminal-sidebar-rename))
          (should (equal (buffer-name shell) "*rex: work/api*"))
          ;; A folded heading targets the session, not its first child.
          (portal-rex-tests--sidebar-on "work")
          (portal-terminal-sidebar-toggle-fold)
          (portal-rex-tests--answering '("server") (portal-terminal-sidebar-rename))
          (should (equal (portal-rex-tests--request server "session.set_label")
                         '(:session_id "session:a" :label "server")))
          (portal-rex-tests--sidebar-drawn connection)
          (should (equal (portal-rex-tests--sidebar-rows) '("server 2" "empty")))
          (should (equal (buffer-name shell) "*rex: server/api*"))
          (should (equal (buffer-name logs) "*rex: server/errors*"))
          (should (equal (portal-terminal-sidebar-entry-at-point) '(session . "session:a")))
          (portal-rex-tests--sidebar-on "empty")
          (portal-rex-tests--answering '("ready") (portal-terminal-sidebar-rename))
          (portal-rex-tests--sidebar-drawn connection)
          (should (equal (portal-rex-tests--sidebar-rows) '("server 2" "ready")))
          (should (eq (selected-window) sidebar))
          (should (equal (buffer-name) portal-terminal-sidebar--name)))))))

(ert-deftest portal-terminal-sidebar-starts-a-block-in-the-session-at-point ()
  (portal-rex-tests--with (server)
    (portal-fake-rex-command server :sessions [(:session_id "session:a" :label "work")
                                               (:session_id "session:b" :label "empty")])
    (portal-rex-tests--blocks server "a" (portal-rex-tests--block "1" "claude"))
    (portal-rex-tests--blocks server "b")
    (let ((connection (portal-rex-tests--connect server)))
      (portal-rex-tests--settle connection)
      (portal-rex-tests--sidebar
        (let ((main (selected-window)))
          (portal-terminal-sidebar-select)
          (portal-rex-tests--sidebar-on "empty")
          (call-interactively (keymap-lookup portal-terminal-sidebar-mode-map "c"))
          ;; A block of that session, in the window used last.
          (should (eq (selected-window) main))
          (should (equal (buffer-local-value 'portal-rex-session-id (window-buffer main))
                         "session:b"))
          (portal-rex-tests--sidebar-drawn connection)
          (should (equal (portal-rex-tests--sidebar-rows) '("work" "claude" "empty" "shell"))))))))

(ert-deftest portal-terminal-sidebar-heads-each-server-when-there-are-two ()
  (portal-rex-tests--with (one two)
    (portal-fake-rex-command one :sessions [(:session_id "session:a" :label "work")])
    (portal-rex-tests--blocks one "a" (portal-rex-tests--block "1" "claude"))
    (portal-fake-rex-command two :sessions [(:session_id "session:b" :label "elsewhere")])
    (portal-rex-tests--blocks two "b" (portal-rex-tests--block "2" "shell"))
    (let ((first (portal-rex-tests--connect one)))
      (portal-rex-tests--settle first)
      (portal-rex-tests--sidebar
        (should (equal (portal-rex-tests--sidebar-rows) '("work" "claude")))
        (let ((second (portal-rex-tests--connect two)))
          (portal-rex-tests--sidebar-drawn second)
          ;; A socket's name is cut at its start, which they share, when it
          ;; is too long, as a Mac's temporary directory makes it; Linux's
          ;; /tmp is not.
          (should (equal (mapcar (lambda (row) (string-remove-prefix "…" row))
                                 (portal-rex-tests--sidebar-rows))
                         (cl-flet ((end (name) (substring name (max 0 (- (length name) 27)))))
                           (list (end (portal-rex--named first)) "work" "claude"
                                 (end (portal-rex--named second)) "elsewhere" "shell"))))
          ;; Server headings are not clickable, while session headings hover on their own line.
          (with-current-buffer portal-terminal-sidebar--name
            (let ((server-pos (portal-terminal-sidebar--find
                               (cons 'server (portal-rex-connection-socket first))))
                  (session-pos (portal-terminal-sidebar--find '(session . "session:a"))))
              (should-not (get-text-property server-pos 'mouse-face))
              (should (eq (get-text-property session-pos 'mouse-face)
                          'portal-terminal-sidebar-hover))
              (save-excursion
                (goto-char session-pos)
                (should-not (get-text-property (line-end-position) 'mouse-face)))))
          ;; One ends: its heading and its sessions go.
          (portal-rex-disconnect first)
          (portal-rex-tests--sidebar-drawn second)
          (should (equal (portal-rex-tests--sidebar-rows) '("elsewhere" "shell"))))))))

(provide 'portal-rex-tests)
;;; portal-rex-tests.el ends here
