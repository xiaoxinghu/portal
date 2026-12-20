;;; portal-rex-gui-tests.el --- Rex connections in graphical Emacs -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;; The seam that batch Emacs cannot show: with nobody waiting on a
;; connection, the native module tells Emacs through the notification pipe
;; that messages wait, from the main run loop, so that blocks' buffers
;; follow a server while Emacs is idle.  The server is
;; test/fake-rex-server.py on a socket of its own, never the user's Rex
;; server; test/portal-rex-tests.el covers the client's behavior in batch.
;;
;; The tests before the heading "A block's screen" need only a graphical
;; frame's event loop, where the module's timers and its sockets' wakes
;; run: the record, answers and events in an idle Emacs, buffers following
;; the server, and what a block's program says.  Two open a block's view
;; and wait for nothing it draws.  From that heading on, every test waits
;; for a block's screen, a fed terminal painted from the block's stream:
;; among them a lost connection coming back by itself as the same client,
;; and a restarted server's buffers replacing the old.  The file runs in
;; test/views-gui.sh on macOS and in test/linux-gui.sh on Linux.

(require 'ert)
(require 'portal-rex)
(require 'portal-terminal-sidebar)
(require 'portal-fake-rex)

(defun portal-rex-gui-tests--wait (done &optional seconds)
  "Let Emacs idle, as between commands, until DONE returns non-nil.
Fail after SECONDS, by default 5.  Nothing here asks a connection for
its messages: only the module's record can bring them."
  (let ((deadline (+ (float-time) (or seconds 5))))
    (while (and (not (funcall done)) (< (float-time) deadline))
      (accept-process-output nil 0.01))
    (should (funcall done))))

(defun portal-rex-gui-tests--messages (function)
  "Call FUNCTION and return what it added to *Messages*."
  (let ((start (with-current-buffer (messages-buffer) (point-max))))
    (funcall function)
    (with-current-buffer (messages-buffer)
      (buffer-substring-no-properties start (point-max)))))

(ert-deftest portal-rex-gui-commands-connect-and-disconnect ()
  :tags '(:gui)
  (portal-fake-rex-with (server)
    (let* ((portal-rex-socket (portal-fake-rex-socket server))
           (name (abbreviate-file-name portal-rex-socket)))
      (unwind-protect
          (progn
            (should (equal (portal-rex-gui-tests--messages
                            (lambda () (call-interactively #'portal-rex-connect)))
                           (format "Connected to the Rex server at %s, which has 1 session\n"
                                   name)))
            (should (equal (plist-get (portal-rex-call nil "session.list") :sessions)
                           [(:session_id "session:fake-1" :label "fake")]))
            (should (equal (portal-rex-gui-tests--messages
                            (lambda () (call-interactively #'portal-rex-connect)))
                           (format "Already connected to the Rex server at %s\n" name)))
            (should (= (length (portal-rex-connections)) 1))
            (should (equal (portal-rex-gui-tests--messages
                            (lambda () (call-interactively #'portal-rex-disconnect)))
                           (format "Disconnected from the Rex server at %s\n" name)))
            (should (equal (plist-get (portal-fake-rex-take server :disconnected) :code) 1000))
            (should-not (portal-rex-connections))
            (should-error (call-interactively #'portal-rex-disconnect) :type 'user-error))
        (mapc #'portal-rex-disconnect (portal-rex-connections))))))

(ert-deftest portal-rex-gui-records-bring-messages-to-an-idle-emacs ()
  :tags '(:gui)
  (portal-fake-rex-with (left right)
    (let* (seen answers
           (portal-rex-event-functions
            (list (lambda (from event)
                    (push (cons from (plist-get (plist-get event :payload) :type)) seen))))
           (first (portal-rex-connect (portal-fake-rex-socket left)))
           (second (portal-rex-connect (portal-fake-rex-socket right))))
      (unwind-protect
          (progn
            ;; Events, from two servers, each with its connection, in order.
            (portal-fake-rex-command left :event '(:type "one"))
            (portal-fake-rex-command left :event '(:type "two"))
            (portal-fake-rex-command right :event '(:type "three"))
            (portal-rex-gui-tests--wait (lambda () (= (length seen) 3)))
            (should (equal (mapcar #'cdr (cl-remove second (reverse seen) :key #'car))
                           '("one" "two")))
            (should (equal (cl-remove first seen :key #'car) (list (cons second "three"))))
            ;; A call's answer runs its callback.
            (portal-rex-call-async first "session.list" nil
                                   (lambda (result failure) (push (list result failure) answers)))
            (portal-rex-call-async first "no.such_method" nil
                                   (lambda (result failure) (push (list result failure) answers)))
            (portal-rex-gui-tests--wait (lambda () (= (length answers) 2)))
            (should (plist-get (car (nth 1 answers)) :sessions))
            (should (equal (plist-get (cadr (nth 0 answers)) :code) "method_not_found"))
            ;; A waiting call takes its answer itself; the record that
            ;; follows it finds nothing and harms nothing.
            (should (portal-rex-call second "server.version"))
            (portal-rex-gui-tests--wait (lambda () t))
            (portal-fake-rex-command right :event '(:type "four"))
            (portal-rex-gui-tests--wait (lambda () (equal (cdar seen) "four")))
            ;; A server that ends the connection for good is reported once,
            ;; with Emacs idle, and the other connection carries on.
            (let ((said (portal-rex-gui-tests--messages
                         (lambda ()
                           (portal-fake-rex-command left :close 1002 :reason "protocol error")
                           (portal-rex-gui-tests--wait
                            (lambda () (not (portal-rex-live-p first))))
                           (portal-rex-gui-tests--wait (lambda () t))))))
              (should (equal said
                             (format "Lost the Rex server at %s: The server closed the connection (1002: protocol error)\n"
                                     (abbreviate-file-name (portal-fake-rex-socket left))))))
            (should (equal (portal-rex-connections) (list second)))
            (should (portal-rex-call second "session.list")))
        (mapc #'portal-rex-disconnect (portal-rex-connections))))))

(ert-deftest portal-rex-gui-buffers-follow-the-server-with-emacs-idle ()
  :tags '(:gui)
  (portal-fake-rex-with (server)
    (let ((portal-rex-socket (portal-fake-rex-socket server))
          (session-event
           (lambda (type &rest fields)
             (portal-fake-rex-command
              server :event (list :type "session_event"
                                  :payload (list :session_id "session:fake-1"
                                                 :event (list :type type :payload fields))))))
          (completions (lambda ()
                         (sort (all-completions "*rex: " #'internal-complete-buffer) #'string<))))
      (unwind-protect
          (save-window-excursion
            (call-interactively #'portal-rex-connect)
            ;; What C-x b completes over: one buffer for each block.
            (should (equal (funcall completions) '("*rex: fake/shell*")))
            ;; Shown, a block's buffer gets its terminal view, and its text
            ;; is the view's placard.
            (switch-to-buffer "*rex: fake/shell*")
            (redisplay t)
            (should portal-view--target)
            (should (equal (portal-view-buffers 'terminal) (list (current-buffer))))
            (should (string-prefix-p "This terminal is showing in another pane." (buffer-string)))
            ;; A block made elsewhere, renamed and closed: its buffer comes,
            ;; is renamed and goes, with nothing asking the connection.
            (portal-fake-rex-command
             server :blocks '(:session:fake-1
                              [(:block_id "block:fake-1" :label "shell" :placement "placed")
                               (:block_id "block:fake-2" :label "logs" :placement "placed")]))
            (funcall session-event "block_created" :block_id "block:fake-2")
            (portal-rex-gui-tests--wait
             (lambda () (equal (funcall completions) '("*rex: fake/logs*" "*rex: fake/shell*"))))
            (portal-fake-rex-command
             server :blocks '(:session:fake-1
                              [(:block_id "block:fake-1" :label "shell" :placement "placed")
                               (:block_id "block:fake-2" :label "build" :placement "placed")]))
            (funcall session-event "session_view_changed" :revision 2)
            (portal-rex-gui-tests--wait
             (lambda () (equal (funcall completions) '("*rex: fake/build*" "*rex: fake/shell*"))))
            ;; The buffer on show is killed under its window.
            (let ((shown (current-buffer)))
              (funcall session-event "block_closed" :block_id "block:fake-1")
              (portal-rex-gui-tests--wait (lambda () (not (buffer-live-p shown))))
              (should (buffer-live-p (window-buffer))))
            (should (equal (funcall completions) '("*rex: fake/build*")))
            ;; A session renamed, then destroyed.
            (funcall session-event "session_label_changed" :label "real")
            (portal-rex-gui-tests--wait
             (lambda () (equal (funcall completions) '("*rex: real/build*"))))
            (portal-fake-rex-command server :event '(:type "session_destroyed"
                                                     :payload (:session_id "session:fake-1")))
            (portal-rex-gui-tests--wait (lambda () (null (funcall completions))))
            (should (equal (portal-rex-connection-sessions (car (portal-rex-connections))) []))
            ;; A lost server takes its buffers.
            (portal-fake-rex-command
             server :sessions [(:session_id "session:fake-1" :label "fake")])
            (portal-fake-rex-command server :event '(:type "session_created"
                                                     :payload (:session (:session_id "session:fake-1"
                                                                         :label "fake"))))
            (portal-rex-gui-tests--wait
             (lambda () (equal (funcall completions)
                               '("*rex: fake/build*" "*rex: fake/shell*"))))
            (switch-to-buffer "*rex: fake/build*")
            (let ((inhibit-message t))
              (portal-fake-rex-command server :close 1002 :reason "protocol error")
              (portal-rex-gui-tests--wait (lambda () (null (portal-rex-connections)))))
            (should-not (funcall completions)))
        (mapc #'portal-rex-disconnect (portal-rex-connections))))))

(ert-deftest portal-rex-gui-choosing-a-block-shows-it ()
  :tags '(:gui)
  (portal-fake-rex-with (server)
    (portal-fake-rex-command
     server :blocks '(:session:fake-1
                      [(:block_id "block:fake-1" :label "shell" :placement "placed")
                       (:block_id "block:fake-2" :label "logs" :placement "placed")]))
    (let ((portal-rex-socket (portal-fake-rex-socket server)))
      (unwind-protect
          (save-window-excursion
            (delete-other-windows)
            (switch-to-buffer (get-buffer-create "*rex-gui-elsewhere*"))
            (portal-rex-connect)
            (let ((logs (get-buffer "*rex: fake/logs*")))
              ;; Listed among the terminals before any window shows it.
              (should (memq logs (portal-terminal-buffers)))
              (should-not (buffer-local-value 'portal-view--target logs))
              ;; Chosen, it is shown, and so opens its view.
              (portal-terminal--visit logs)
              (should (eq (window-buffer) logs))
              (redisplay t)
              (should (buffer-local-value 'portal-view--target logs))
              (should (equal (plist-get (portal-fake-rex-request server "session.own_block")
                                        :payload)
                             '(:session_id "session:fake-1" :block_ids ["block:fake-2"]
                               :mode "request")))
              ;; It is the terminal the chooser and next and previous go by.
              (should (memq logs (portal-terminal-buffers)))
              (portal-terminal-next)
              (should (equal (buffer-name) "*rex: fake/shell*"))))
        (mapc #'portal-rex-disconnect (portal-rex-connections))
        (kill-buffer "*rex-gui-elsewhere*")))))

;;; What a block's program says

(ert-deftest portal-rex-gui-a-blocks-status-is-asked-again-after-a-loss ()
  :tags '(:gui)
  ;; Nothing is replayed after a loss: what a block's program reported
  ;; meanwhile, what it runs and where, come from asking the block again
  ;; once Emacs is back, for a block no window has shown.
  (portal-fake-rex-with (server)
    (portal-fake-rex-command server :terminal "block:fake-1"
                             :process `(:foreground (:pid 7 :name "zsh" :argv0 "-zsh"
                                                     :cwd ,(directory-file-name
                                                            (file-truename "~/")))
                                        :last_exit :null))
    (let* ((portal-rex-socket (portal-fake-rex-socket server))
           (connection (portal-rex-connect))
           (buffer (portal-rex-block-buffer connection "block:fake-1"))
           (state (lambda ()
                    (plist-get (plist-get (portal-terminal-metadata buffer) :status) :state)))
           (report (lambda (state stamp)
                     (portal-fake-rex-command
                      server :block_event "block:fake-1" :name "program_status_changed"
                      :payload (list :id "" :record (list :state state :updated_at stamp)
                                     :reason "report"))))
           changes
           (portal-rex-status-functions
            (list (lambda (_buffer old new)
                    (push (list (plist-get old :state) (plist-get new :state)) changes))))
           (inhibit-message t))
      (unwind-protect
          (progn
            (funcall report "working" "1")
            (portal-rex-gui-tests--wait (lambda () (eq (funcall state) 'working)))
            (should (equal (plist-get (portal-terminal-metadata buffer) :program) "zsh"))
            (should (equal (plist-get (portal-terminal-metadata buffer) :directory)
                           (file-truename "~/")))
            (portal-fake-rex-command server :upgrade "refuse")
            (portal-fake-rex-command server :drop_control t)
            (portal-rex-gui-tests--wait (lambda () (not (portal-rex-live-p connection))))
            ;; The turn ends while Emacs is away, and the shell moves and
            ;; starts vim.
            (funcall report "done" "2")
            (portal-fake-rex-command server :terminal "block:fake-1"
                                     :process '(:foreground (:pid 8 :name "vim" :argv0 "vim")
                                                :last_exit :null)
                                     :pwd (directory-file-name
                                           (file-truename temporary-file-directory)))
            (should (eq (funcall state) 'working))
            (portal-fake-rex-command server :upgrade "ok")
            (portal-rex-gui-tests--wait (lambda () (eq (funcall state) 'done)) 10)
            (should (equal (reverse changes) '((nil working) (working done))))
            (should (plist-get (plist-get (portal-terminal-metadata buffer) :status) :waiting))
            (portal-rex-gui-tests--wait
             (lambda () (equal (plist-get (portal-terminal-metadata buffer) :program) "vim")))
            (portal-rex-gui-tests--wait
             (lambda () (equal (plist-get (portal-terminal-metadata buffer) :directory)
                               (file-truename temporary-file-directory)))))
        (mapc #'portal-rex-disconnect (portal-rex-connections))))))

(ert-deftest portal-rex-gui-the-echo-area-says-a-block-asks ()
  :tags '(:gui)
  ;; An agent asking in a block no window shows reaches an idle Emacs's
  ;; echo area, and stays in *Messages*.
  (portal-fake-rex-with (server)
    (let* ((portal-rex-socket (portal-fake-rex-socket server))
           (portal-rex-status-announce t)
           (connection (portal-rex-connect))
           (buffer (portal-rex-block-buffer connection "block:fake-1"))
           (line (format "portal: %s asks: Clean up the task now?" (buffer-name buffer))))
      (unwind-protect
          (progn
            (should-not (eq buffer (window-buffer (selected-window))))
            (message nil)
            (should (string-search
                     line
                     (portal-rex-gui-tests--messages
                      (lambda ()
                        (portal-fake-rex-command
                         server :block_event "block:fake-1" :name "program_status_changed"
                         :payload '(:id "" :record (:state "blocked" :kind "question"
                                                    :msg "Clean up the task now?")
                                    :reason "report"))
                        (portal-rex-gui-tests--wait
                         (lambda () (equal (current-message) line))))))))
        (message nil)
        (mapc #'portal-rex-disconnect (portal-rex-connections))))))

(ert-deftest portal-rex-gui-the-sidebar-follows-an-idle-emacs ()
  :tags '(:gui)
  ;; The sidebar shown: an agent in a block never visited asks, and its
  ;; row says so in its place with no key pressed.  Resized, as by a drag,
  ;; it keeps the width through balancing and a hide and show.  Without
  ;; icons, whatever fonts this machine has.
  (portal-fake-rex-with (server)
    (let* ((portal-rex-socket (portal-fake-rex-socket server))
           (connection (portal-rex-connect))
           (buffer (portal-rex-block-buffer connection "block:fake-1"))
           (portal-terminal-sidebar-width 32)
           (portal-terminal-sidebar--folded nil)
           (portal-terminal-sidebar-program-icons nil)
           (display-buffer-alist nil)
           (rows (lambda ()
                   (with-current-buffer portal-terminal-sidebar--name
                     (mapcar (lambda (line) (replace-regexp-in-string " +" " " (string-trim line)))
                             (split-string (buffer-substring-no-properties (point-min) (point-max))
                                           "\n" t)))))
           (inhibit-message t))
      (unwind-protect
          (save-window-excursion
            (delete-other-windows)
            (switch-to-buffer (get-buffer-create "*sidebar-gui-file*"))
            (portal-terminal-sidebar)
            (redisplay t)
            (should (eq (window-buffer (selected-window)) (get-buffer "*sidebar-gui-file*")))
            (should (equal (funcall rows) '("fake" "shell")))
            (portal-fake-rex-command
             server :block_event "block:fake-1" :name "program_status_changed"
             :payload (list :id "" :record '(:state "blocked" :kind "question" :app "claude-code"
                                             :msg "Clean up the task now?")
                            :reason "report"))
            ;; The question is cut to the sidebar's width, which the platform's
            ;; fonts and fringes decide: on Linux here it fits whole.
            (portal-rex-gui-tests--wait
             (lambda () (let ((shown (funcall rows)))
                          (and (equal (take 2 shown) '("fake" "C shell claude-code ●"))
                               (string-prefix-p "Clean up the task no" (nth 2 shown))))))
            (should-not (get-buffer-window buffer t))
            ;; Wider by a drag's worth: redisplay records it.
            (split-window-right)
            (let ((sidebar (get-buffer-window portal-terminal-sidebar--name)))
              (should (= (window-total-width sidebar) 32))
              (with-selected-window sidebar (enlarge-window-horizontally 7))
              (redisplay t)
              (should (= portal-terminal-sidebar-width 39))
              (balance-windows)
              (redisplay t)
              (should (= (window-total-width sidebar) 39)))
            (portal-terminal-sidebar)
            (redisplay t)
            (should-not (get-buffer-window portal-terminal-sidebar--name))
            (portal-terminal-sidebar)
            (redisplay t)
            (should (= (window-total-width (get-buffer-window portal-terminal-sidebar--name)) 39))
            (should (eq (window-buffer (selected-window)) (get-buffer "*sidebar-gui-file*"))))
        (when (get-buffer portal-terminal-sidebar--name) (kill-buffer portal-terminal-sidebar--name))
        (when (get-buffer "*sidebar-gui-file*") (kill-buffer "*sidebar-gui-file*"))
        (mapc #'portal-rex-disconnect (portal-rex-connections))))))

(ert-deftest portal-rex-gui-sidebar-keys-rename-through-the-minibuffer ()
  :tags '(:gui)
  (portal-fake-rex-with (server)
    (let* ((connection (portal-rex-connect (portal-fake-rex-socket server)))
           (terminal (portal-rex-block-buffer connection "block:fake-1"))
           (portal-terminal-sidebar-preview nil)
           (portal-terminal-sidebar--folded nil)
           (file (generate-new-buffer "*sidebar-keys-file*")))
      (unwind-protect
          (save-window-excursion
            (delete-other-windows)
            (switch-to-buffer file)
            (portal-terminal-sidebar-select)
            (let ((sidebar (selected-window)))
              ;; Real command-loop keys, including the rename prompt, rather
              ;; than calling handlers or replacing the minibuffer reader.
              (execute-kbd-macro (kbd "M-< n r C-a C-k api RET"))
              (portal-rex-gui-tests--wait
               (lambda () (equal (buffer-name terminal) "*rex: fake/api*")))
              (should (eq (selected-window) sidebar))
              (should (eq (portal-terminal-sidebar-entry-at-point) terminal))
              (execute-kbd-macro (kbd "p r C-a C-k work RET"))
              (portal-rex-gui-tests--wait
               (lambda () (equal (buffer-name terminal) "*rex: work/api*")))
              (should (eq (selected-window) sidebar))
              (execute-kbd-macro (kbd "TAB"))
              (should (eq (portal-terminal-sidebar--at 'portal-terminal-sidebar-heading) 'folded))
              (execute-kbd-macro (kbd "<right> <right>"))
              (should (eq (portal-terminal-sidebar-entry-at-point) terminal))
              (execute-kbd-macro (kbd "v"))
              (should portal-terminal-sidebar-preview)
              (portal-rex-gui-tests--wait
               (lambda () (get-buffer-window terminal)))
              (execute-kbd-macro (kbd "v"))
              (should-not portal-terminal-sidebar-preview)
              (should (get-buffer-window file))
              (execute-kbd-macro (kbd "q"))
              (should-not (get-buffer-window portal-terminal-sidebar--name))
              (should (eq (current-buffer) file))))
        (when (get-buffer portal-terminal-sidebar--name) (kill-buffer portal-terminal-sidebar--name))
        (kill-buffer file)
        (mapc #'portal-rex-disconnect (portal-rex-connections))))))

;;; A block's screen

(declare-function portal--terminal-text "portal-terminal" (target))
(declare-function portal--terminal-paste "portal-terminal" (target text &optional enter))
(declare-function portal-test-native-key "test-terminal-input" (code flags text &optional windowless))
(declare-function portal-test-native-target-frame "test-terminal-input" (title))
(declare-function portal-test-native-focus-target "test-terminal-input" ())

(defun portal-rex-gui-tests--state (target)
  "The state of the block shown in TARGET, as the native module reports it."
  (plist-get (plist-get (portal--inspect target) :rex) :state))

(defun portal-rex-gui-tests--shows (target text)
  "Wait until TARGET's terminal shows TEXT, in its screen or history."
  (portal-rex-gui-tests--wait (lambda () (string-search text (portal--terminal-text target)))))

(defun portal-rex-gui-tests--none (server method &optional seconds)
  "Fail if SERVER is sent a request for METHOD within SECONDS, by default 0.3."
  (should-error (portal-fake-rex-take
                 server (lambda (report)
                          (equal (plist-get (plist-get report :request) :method) method))
                 (or seconds 0.3))))

(defun portal-rex-gui-tests--written (server)
  "The data of the next write SERVER is asked for."
  (plist-get (plist-get (portal-fake-rex-request server "com.superlogical.terminal.write")
                        :payload)
             :args))

(defun portal-rex-gui-tests--focus (focused)
  "Have Emacs gain the keyboard, when FOCUSED, or lose it to another app.
A test can neither take the keyboard from Emacs nor keep it there, as the
VM's desktop may take it back at any moment, so the frames say what they
would, and `after-focus-change-function' runs as it would.
`portal-rex-gui-tests--unfocus' ends this."
  (advice-add 'frame-focus-state :override (if focused (lambda (&rest _) t) #'ignore)
              '((name . portal-rex-gui-tests)))
  (funcall after-focus-change-function)
  (redisplay t))

(defun portal-rex-gui-tests--unfocus ()
  "Let the frames say again whether they have the keyboard."
  (advice-remove 'frame-focus-state 'portal-rex-gui-tests))

(defmacro portal-rex-gui-tests--showing (server &rest body)
  "Connect to SERVER, show its block in the selected window, and run BODY.
BODY runs with `target' bound to the block's terminal once it is live,
and the buffer current."
  (declare (indent 1))
  `(let ((portal-rex-socket (portal-fake-rex-socket ,server)))
     (unwind-protect
         (save-window-excursion
           (delete-other-windows)
           (portal-rex-gui-tests--focus t)
           (portal-rex-connect)
           (switch-to-buffer "*rex: fake/shell*")
           (redisplay t)
           (let ((target portal-view--target))
             (should target)
             (portal-rex-gui-tests--wait
              (lambda () (equal (portal-rex-gui-tests--state target) "live")))
             ,@body))
       (portal-rex-gui-tests--unfocus)
       (mapc #'portal-rex-disconnect (portal-rex-connections)))))

(ert-deftest portal-rex-gui-shows-a-block-in-its-buffer ()
  :tags '(:gui)
  (portal-fake-rex-with (server)
    ;; The screen the block had before Emacs came, in two parts.
    (portal-fake-rex-command server :screen '(:block:fake-1 "\e[H\e[2Jbefore Emacs\r\n$ "))
    (portal-fake-rex-command server :paint_part 10)
    (portal-rex-gui-tests--showing server
      ;; The sequence: attach, claim, take it as it is in the pane in use,
      ;; size it to the pane, stream, paint.
      (should (equal (plist-get (portal-fake-rex-request server "session.attach") :payload)
                     '(:session_id "session:fake-1")))
      (should (equal (plist-get (portal-fake-rex-request server "session.own_block") :payload)
                     '(:session_id "session:fake-1" :block_ids ["block:fake-1"] :mode "request")))
      (should (equal (plist-get (portal-fake-rex-request server "session.own_block") :payload)
                     '(:session_id "session:fake-1" :block_ids ["block:fake-1"] :mode "take")))
      (let ((args (plist-get (plist-get (portal-fake-rex-request
                                         server "com.superlogical.terminal.resize")
                                        :payload)
                             :args))
            (state (portal--inspect target)))
        (should (equal (list (plist-get args :columns) (plist-get args :rows))
                       (list (plist-get state :columns) (plist-get state :rows))))
        (should (> (plist-get args :cell_width_px) 0))
        (should (equal (plist-get (plist-get state :rex) :columns) (plist-get args :columns))))
      (portal-fake-rex-request server "data.connect")
      (should (equal (plist-get (portal-fake-rex-take server :stream) :stream) "block:fake-1"))
      (let ((args (plist-get (plist-get (portal-fake-rex-request
                                         server "com.superlogical.terminal.format")
                                        :payload)
                             :args)))
        (should (equal (plist-get args :format) "vt"))
        (should (eq (plist-get args :unwrap) t))
        ;; The terminal keeps its own theme's palette.
        (should-not (plist-member args :extra_palette)))
      (portal-fake-rex-request server "com.superlogical.terminal.blob_read")
      (portal-rex-gui-tests--shows target "before Emacs")
      ;; The program's output, split anywhere, with Rex's messages cut out.
      (portal-fake-rex-command server :output "block:fake-1" :data "from the stream" :split 3)
      (portal-fake-rex-command server :rex "block:fake-1" :message '(:type "theme"))
      (portal-fake-rex-command server :output "block:fake-1" :data ", still")
      (portal-rex-gui-tests--shows target "$ from the stream, still")
      ;; A narrower pane resizes the block.
      (let ((columns (plist-get (portal--inspect target) :columns)))
        (split-window-right)
        (redisplay t)
        (let ((args (plist-get (plist-get (portal-fake-rex-request
                                           server "com.superlogical.terminal.resize")
                                          :payload)
                               :args)))
          (should (< (plist-get args :columns) columns))
          (portal-rex-gui-tests--wait
           (lambda () (equal (plist-get (plist-get (portal--inspect target) :rex) :columns)
                             (plist-get args :columns))))))
      ;; Hidden, the block's terminal stays current, and showing it again
      ;; paints nothing anew.
      (delete-other-windows)
      (switch-to-buffer (get-buffer-create "*rex-gui-elsewhere*"))
      (redisplay t)
      (should-not (plist-get (portal--inspect target) :visible))
      (portal-fake-rex-command server :output "block:fake-1" :data "\r\nwhile hidden")
      (portal-rex-gui-tests--shows target "while hidden")
      (switch-to-buffer "*rex: fake/shell*")
      (redisplay t)
      (should (equal portal-view--target target))
      (should (plist-get (portal--inspect target) :visible))
      (portal-rex-gui-tests--none server "com.superlogical.terminal.format")
      (portal-rex-gui-tests--none server "data.connect" 0.01)
      (kill-buffer "*rex-gui-elsewhere*"))))

(defun portal-rex-gui-tests--opacities (target)
  "The opacities TARGET's background is drawn at: Ghostty's and its pane's."
  (let ((state (portal--inspect target)))
    (mapcar (lambda (key) (/ (round (* 1000 (plist-get state key))) 1000.0))
            '(:ghostty-opacity :pane-opacity))))

(ert-deftest portal-rex-gui-a-see-through-block-draws-its-background-once ()
  :tags '(:gui)
  (let ((original portal-terminal-opacity))
    (unwind-protect
        (portal-fake-rex-with (server)
          (setopt portal-terminal-opacity 0.85)
          (portal-rex-gui-tests--showing server
            ;; Below 1 its pane draws the background, at the opacity, and
            ;; Ghostty's own is clear: drawn by both, the grid is a darker box.
            (should (equal (portal-rex-gui-tests--opacities target) '(0.0 0.85)))
            ;; At 1 both draw it, as before there was an opacity.
            (setopt portal-terminal-opacity 1)
            (should (equal (portal-rex-gui-tests--opacities target) '(1.0 1.0)))
            (setopt portal-terminal-opacity 0.5)
            (should (equal (portal-rex-gui-tests--opacities target) '(0.0 0.5)))))
      (setopt portal-terminal-opacity original))))

(ert-deftest portal-rex-gui-types-in-order-and-answers-no-query ()
  :tags '(:gui)
  (portal-fake-rex-with (server)
    (portal-rex-gui-tests--showing server
      (select-frame-set-input-focus (selected-frame))
      (portal-terminal-focus)
      (should (equal (plist-get (plist-get (portal-fake-rex-request server "block.event")
                                           :payload)
                                :event)
                     '(:type "focus" :payload (:action "in"))))
      ;; One write at a time: keys typed while one is out wait, and go
      ;; together, in order.
      (portal-fake-rex-command server :hold "com.superlogical.terminal.write")
      (should (portal-test-native-key 0 0 "a"))
      (should (equal (portal-rex-gui-tests--written server) '(:data "a")))
      (should (portal-test-native-key 11 0 "b"))
      (should (portal-test-native-key 8 0 "c"))
      (should (portal-test-native-key 2 0 "d"))
      (portal-rex-gui-tests--none server "com.superlogical.terminal.write")
      (portal-fake-rex-command server :release "com.superlogical.terminal.write")
      (should (equal (portal-rex-gui-tests--written server) '(:data "bcd")))
      ;; Queries in the block's output are the server's to answer: the
      ;; terminal answers none.  The key typed after them is all it writes.
      (portal-fake-rex-command server :output "block:fake-1"
                               :data "\e[c\e[>c\e[6n\e]11;?\a\e[?2004$p queried")
      (portal-rex-gui-tests--shows target "queried")
      (should (portal-test-native-key 7 0 "x"))
      (should (equal (portal-rex-gui-tests--written server) '(:data "x")))
      ;; Its own focus report too: the block hears of focus as an event.
      (portal-fake-rex-command server :output "block:fake-1" :data "\e[?1004h")
      (portal-fake-rex-command server :output "block:fake-1" :data "focus on")
      (portal-rex-gui-tests--shows target "focus on")
      (portal-input-unfocus)
      (should (equal (plist-get (plist-get (plist-get (portal-fake-rex-request server "block.event")
                                                      :payload)
                                           :event)
                                :payload)
                     '(:action "out")))
      (portal-rex-gui-tests--none server "com.superlogical.terminal.write"))))

(ert-deftest portal-rex-gui-a-block-reports-no-command-that-ends ()
  :tags '(:gui)
  ;; A block's output can be replayed, so the marks of a shell's
  ;; integration in it report no command, though a function listens.
  (portal-fake-rex-with (server)
    (let* ((calls nil)
           (record (lambda (command) (push command calls))))
      (unwind-protect
          (portal-rex-gui-tests--showing server
            ;; Added once the block shows, so the module is asked for its
            ;; commands.
            (add-hook 'portal-terminal-command-functions record)
            (should (equal portal-terminal--command-heard target))
            (portal-fake-rex-command
             server :output "block:fake-1"
             :data "\e]133;C\amade\r\n\e]133;D;0\a\e]133;A\a$ marked")
            ;; Shown, so parsed: the marks came before it.
            (portal-rex-gui-tests--shows target "marked")
            (accept-process-output nil 0.5)
            (should-not calls))
        (remove-hook 'portal-terminal-command-functions record)))))

;;; A block's details

(defun portal-rex-gui-tests--event (server name &rest payload)
  "Have SERVER's block report the terminal event NAME with PAYLOAD."
  (portal-fake-rex-command server :block_event "block:fake-1" :name name :payload payload))

(defun portal-rex-gui-tests--fact (key)
  "The fact KEY of the current buffer's terminal, as Portal has it."
  (plist-get (portal-terminal-metadata) key))

(ert-deftest portal-rex-gui-a-blocks-details-reach-its-buffer ()
  :tags '(:gui)
  (portal-fake-rex-with (server)
    (let* ((base (file-name-as-directory (file-truename (make-temp-file "rex-gui" t))))
           (start (file-name-as-directory (expand-file-name "start" base)))
           (spaced (file-name-as-directory (expand-file-name "a b" base))))
      (make-directory start)
      (make-directory spaced)
      (unwind-protect
          (progn
            ;; What the block's terminal says before Emacs shows it.
            (portal-fake-rex-command
             server :terminal "block:fake-1" :title "before"
             :process `(:foreground (:pid 7 :name "zsh" :argv0 "-zsh"
                                     :cwd ,(directory-file-name start))
                        :last_exit :null))
            (portal-rex-gui-tests--showing server
              (let ((buffer (current-buffer)))
                ;; Asked once, as the block is claimed.
                (portal-rex-gui-tests--wait
                 (lambda () (equal (portal-rex-gui-tests--fact :title) "before")))
                (should (equal (portal-rex-gui-tests--fact :program) "zsh"))
                (should (equal (portal-rex-gui-tests--fact :directory) start))
                (should (equal default-directory start))
                (should (equal portal-rex-block-directory (directory-file-name start)))
                ;; A program sets the title, and one starts.
                (portal-rex-gui-tests--event server "title_changed" :title "vim notes.txt"
                                             :owner '(:pid 9 :name "vim"))
                (portal-rex-gui-tests--event server "process_changed" :generation 3
                                             :foreground `(:pid 9 :name "vim" :argv0 "vim"
                                                           :cwd ,(directory-file-name start)))
                (portal-rex-gui-tests--wait
                 (lambda () (equal (portal-rex-gui-tests--fact :program) "vim")))
                (should (equal (portal-rex-gui-tests--fact :title) "vim notes.txt"))
                (should (equal (substring-no-properties (portal-terminal--annotation buffer))
                               "  vim"))
                ;; The shell reports a new directory: C-x C-f starts there.
                (portal-rex-gui-tests--event
                 server "pwd_changed"
                 :pwd (concat "file://localhost"
                             (string-replace " " "%20" (directory-file-name spaced))))
                (portal-rex-gui-tests--wait (lambda () (equal default-directory spaced)))
                (should (equal (portal-rex-gui-tests--fact :directory) spaced))
                (should (equal (car (portal-terminal--context)) nil))
                (should (equal (cdr (portal-terminal--context)) spaced))
                ;; One from another machine, as from ssh inside the block,
                ;; is not this Mac's.
                (portal-rex-gui-tests--event server "pwd_changed"
                                             :pwd "file://elsewhere.example/srv")
                (portal-rex-gui-tests--event server "title_changed" :title "after ssh")
                (portal-rex-gui-tests--wait
                 (lambda () (equal (portal-rex-gui-tests--fact :title) "after ssh")))
                (should (equal default-directory spaced))
                ;; The chooser lists it, by its title and directory.
                (should (memq buffer (portal-terminal-buffers)))
                (let ((candidate (car (rassq buffer (portal-terminal--candidates
                                                     (portal-terminal-buffers))))))
                  (should (string-search "after ssh" candidate))
                  (should (string-search (abbreviate-file-name (directory-file-name spaced))
                                         candidate)))
                ;; A block made to stay after its program ends says so.
                (portal-rex-gui-tests--event server "child_exited" :exit_code 0)
                (portal-rex-gui-tests--wait (lambda () (portal-rex-gui-tests--fact :exited)))
                (should-not (portal-rex-gui-tests--fact :program))
                (should (string-search ":exited" (format-mode-line mode-line-process)))
                (should (buffer-live-p buffer)))))
        (delete-directory base t)))))

(ert-deftest portal-rex-gui-a-block-whose-program-ends-takes-its-buffer ()
  :tags '(:gui)
  (portal-fake-rex-with (server)
    (portal-rex-gui-tests--showing server
      (let* ((buffer (current-buffer))
             exits
             (watcher (lambda (_symbol value operation where)
                        (when (and (eq operation 'set) (eq where buffer) value)
                          (push value exits)))))
        (add-variable-watcher 'portal-terminal--exited watcher)
        (unwind-protect
            (let ((said
                   (portal-rex-gui-tests--messages
                    (lambda ()
                      ;; The shell exits: the server says so, ends the
                      ;; block's stream and closes the block, as a real
                      ;; one was seen to, in that order.
                      (portal-rex-gui-tests--event server "child_exited" :exit_code 0)
                      (portal-fake-rex-command server :rex "block:fake-1"
                                               :message '(:type "child_exited" :exit_code 0))
                      (portal-fake-rex-command server :end_stream "block:fake-1" :code 4000
                                               :reason "block closed")
                      (portal-fake-rex-command server :blocks '(:session:fake-1 []))
                      (portal-fake-rex-command
                       server :event '(:type "session_event"
                                       :payload (:session_id "session:fake-1"
                                                 :event (:type "block_closed"
                                                         :payload (:block_id "block:fake-1")))))
                      ;; A "rex-block" record sent before all this, as the
                      ;; one for the block going live may be, is read now,
                      ;; ahead of the `block_closed' waiting behind it in the
                      ;; pipe: the module, having had the stream's end, must
                      ;; not describe it yet.  Only the fake's output was
                      ;; read so far, and the module given a moment more.
                      (accept-process-output (portal-fake-rex-process server) 0.05 nil 1)
                      (should (buffer-live-p buffer))
                      (portal-view--dispatch (concat "rex-block " target))
                      (portal-rex-gui-tests--wait (lambda () (not (buffer-live-p buffer))))
                      ;; Long past the moment a block that stayed would say so.
                      (let ((deadline (+ (float-time) 0.5)))
                        (while (< (float-time) deadline) (accept-process-output nil 0.05)))))))
              ;; Its buffer went with it, never having shown that the program
              ;; exited, nor that the stream ended.
              (should-not exits)
              (should-not (string-search "Rex block" said)))
          (remove-variable-watcher 'portal-terminal--exited watcher))))))

;;; How a block is resized

(ert-deftest portal-rex-gui-the-minibuffer-and-a-drag-resize-a-block-once-at-most ()
  :tags '(:gui)
  (portal-fake-rex-with (server)
    (portal-rex-gui-tests--showing server
      (let ((buffer (current-buffer))
            (pane (selected-window))
            (active nil)
            (grid (portal-rex-gui-tests--size server)))
        ;; The minibuffer covers the pane's bottom and goes: the block keeps
        ;; its grid.  Its window grows and is selected, kept so through
        ;; redisplay, and it is active while `active' is.
        (cl-letf (((symbol-function 'minibuffer-window-active-p) (lambda (_) active))
                  (resize-mini-windows nil))
          (let ((edges (window-inside-pixel-edges pane))
                (height (window-pixel-height (minibuffer-window))))
            (setq active t)
            (window-resize (minibuffer-window) 4)
            (select-window (minibuffer-window))
            (redisplay t)
            (should (with-current-buffer buffer (portal-view-shrunk-p)))
            (should (< (nth 3 (window-inside-pixel-edges pane)) (nth 3 edges)))
            (portal-rex-gui-tests--none server "com.superlogical.terminal.resize")
            (window-resize (minibuffer-window)
                           (- height (window-pixel-height (minibuffer-window))) nil nil t)
            (setq active nil)
            (select-window pane)
            (redisplay t)
            (should (equal (window-inside-pixel-edges pane) edges))
            (should-not (with-current-buffer buffer (portal-view-shrunk-p)))
            (should (equal (car (portal-rex-gui-tests--grid target)) grid))
            (portal-rex-gui-tests--none server "com.superlogical.terminal.resize")))
        ;; Its pane narrowed step by step, as by a drag: one resize, once
        ;; the grid has settled, and the frame held across the new grid is
        ;; let go.
        (let ((right (split-window-right)))
          (redisplay t)
          (dotimes (_ 4)
            (with-selected-window right (enlarge-window-horizontally 3))
            (redisplay t))
          (let ((size (portal-rex-gui-tests--size server)))
            (should (< (car size) (car grid)))
            (portal-rex-gui-tests--none server "com.superlogical.terminal.resize")
            (portal-rex-gui-tests--wait
             (lambda () (equal (car (portal-rex-gui-tests--grid target)) size)))
            (portal-rex-gui-tests--wait
             (lambda () (not (plist-get (portal--inspect target) :frame-held))))))))))

;;; Who sizes a block

(defun portal-rex-gui-tests--claim (server)
  "Wait for the next claim SERVER reports and return its mode."
  (plist-get (plist-get (portal-fake-rex-request server "session.own_block") :payload) :mode))

(defun portal-rex-gui-tests--size (server &optional predicate)
  "Wait for the next resize SERVER reports matching PREDICATE.
Return its grid as (COLUMNS ROWS)."
  (let* ((report (portal-fake-rex-take
                  server
                  (lambda (report)
                    (let ((request (plist-get report :request)))
                      (and (equal (plist-get request :method) "com.superlogical.terminal.resize")
                           (or (null predicate)
                               (let ((args (plist-get (plist-get request :payload) :args)))
                                 (funcall predicate (list (plist-get args :columns)
                                                          (plist-get args :rows))))))))))
         (args (plist-get (plist-get (plist-get report :request) :payload) :args)))
    (list (plist-get args :columns) (plist-get args :rows))))

(defun portal-rex-gui-tests--grid (target)
  "The block's grid, as the stream last said, and the terminal's own."
  (let ((state (portal--inspect target)))
    (list (list (plist-get (plist-get state :rex) :columns) (plist-get (plist-get state :rex) :rows))
          (list (plist-get state :columns) (plist-get state :rows)))))

(defun portal-rex-gui-tests--mark (buffer)
  "What BUFFER's mode line says after its mode's name."
  (format-mode-line (buffer-local-value 'mode-line-process buffer) nil nil buffer))

(ert-deftest portal-rex-gui-the-client-last-used-sizes-a-block ()
  :tags '(:gui)
  (portal-fake-rex-with (server)
    ;; Rex's app has the block, at its size, when Emacs comes.
    (portal-fake-rex-command server :claim "block:fake-1" :client "client:app" :name "Rex.app"
                             :columns 60 :rows 15)
    (let ((portal-rex-socket (portal-fake-rex-socket server))
          (left (selected-window)))
      (unwind-protect
          (save-window-excursion
            (delete-other-windows)
            (setq left (selected-window))
            (switch-to-buffer (get-buffer-create "*rex-gui-elsewhere*"))
            (portal-rex-gui-tests--focus t)
            (portal-rex-connect)
            ;; Placed in a pane that is not in use: Emacs requests the
            ;; block, sends its pane's size for later, and draws the block
            ;; at the app's size, saying so.
            (let* ((right (split-window-right))
                   (buffer (get-buffer "*rex: fake/shell*"))
                   target)
              (set-window-buffer right buffer)
              (redisplay t)
              (setq target (buffer-local-value 'portal-view--target buffer))
              (should target)
              (portal-rex-gui-tests--wait
               (lambda () (equal (portal-rex-gui-tests--state target) "live")))
              (should (equal (portal-rex-gui-tests--claim server) "request"))
              (let ((wanted (portal-rex-gui-tests--size server)))
                (should wanted)
                (should-not (equal wanted '(60 15)))
                (portal-rex-gui-tests--wait
                 (lambda () (equal (portal-rex-gui-tests--grid target) '((60 15) (60 15)))))
                (portal-rex-gui-tests--wait
                 (lambda () (string-search ":sized by Rex.app" (portal-rex-gui-tests--mark buffer))))
                ;; Its pane resized: the new size goes for later, and the
                ;; block stays the app's.
                (with-selected-window right (enlarge-window-horizontally 8))
                (redisplay t)
                (should (portal-rex-gui-tests--size server (lambda (size) (> (car size) (car wanted))))))
              (portal-rex-gui-tests--none server "session.own_block" 0.1)
              (should (equal (portal-rex-gui-tests--grid target) '((60 15) (60 15))))
              ;; Its pane selected: Emacs takes the block, which takes the
              ;; pane's size, and the mark goes.
              (select-window right)
              (redisplay t)
              (should (equal (portal-rex-gui-tests--claim server) "take"))
              (portal-rex-gui-tests--wait
               (lambda () (let ((grid (portal-rex-gui-tests--grid target)))
                            (and (not (equal (car grid) '(60 15))) (equal (car grid) (cadr grid))))))
              (portal-rex-gui-tests--wait
               (lambda () (not (string-search "sized" (portal-rex-gui-tests--mark buffer)))))
              ;; Selecting another pane claims nothing; coming back takes
              ;; the block again, which leaves it as it is.
              (select-window left)
              (redisplay t)
              (portal-rex-gui-tests--none server "session.own_block" 0.1)
              (select-window right)
              (redisplay t)
              (should (equal (portal-rex-gui-tests--claim server) "take"))
              ;; Emacs loses the keyboard with the pane selected, and the app
              ;; takes the block: Emacs follows, and claims nothing.
              (portal-rex-gui-tests--focus nil)
              (portal-fake-rex-command server :claim "block:fake-1" :client "client:app"
                                       :name "Rex.app")
              (portal-rex-gui-tests--wait
               (lambda () (equal (portal-rex-gui-tests--grid target) '((60 15) (60 15)))))
              (portal-rex-gui-tests--wait
               (lambda () (string-search ":sized by Rex.app" (portal-rex-gui-tests--mark buffer))))
              (portal-rex-gui-tests--none server "session.own_block" 0.1)
              ;; Emacs gets the keyboard back with the pane selected: it
              ;; takes the block.
              (portal-rex-gui-tests--focus t)
              (should (equal (portal-rex-gui-tests--claim server) "take"))
              (portal-rex-gui-tests--wait
               (lambda () (not (equal (car (portal-rex-gui-tests--grid target)) '(60 15)))))
              ;; The app takes it while Emacs is not using the block, which
              ;; is then switched into the pane in use: the view comes, and
              ;; Emacs takes the block.
              (select-window left)
              (redisplay t)
              (portal-fake-rex-command server :claim "block:fake-1" :client "client:app")
              (portal-rex-gui-tests--wait
               (lambda () (equal (car (portal-rex-gui-tests--grid target)) '(60 15))))
              (portal-rex-gui-tests--none server "session.own_block" 0.1)
              (switch-to-buffer buffer)
              (redisplay t)
              (should (eq (buffer-local-value 'portal-view--window buffer) left))
              (should (equal (portal-rex-gui-tests--claim server) "take"))
              ;; The app takes it while Emacs keeps the keyboard, as a phone
              ;; would: a key typed takes it back before it is written.
              (portal-fake-rex-command server :claim "block:fake-1" :client "client:app")
              (portal-rex-gui-tests--wait
               (lambda () (string-search ":sized" (portal-rex-gui-tests--mark buffer))))
              ;; Keys go to this frame by name: the VM's desktop may take
              ;; activation back from a test's Emacs at any moment.
              (select-frame-set-input-focus (selected-frame))
              (should (portal-view--with-frame-title (selected-frame)
                                                     #'portal-test-native-target-frame))
              (portal-test-native-focus-target)
              (portal-terminal-focus)
              (should (portal-test-native-key 0 0 "a"))
              (should (equal (portal-rex-gui-tests--claim server) "take"))
              (should (equal (portal-rex-gui-tests--written server) '(:data "a")))
              (portal-rex-gui-tests--none server "session.own_block" 0.05)
              (portal-input-unfocus)))
        (portal-rex-gui-tests--unfocus)
        (portal-test-native-target-frame nil)
        (mapc #'portal-rex-disconnect (portal-rex-connections))
        (kill-buffer "*rex-gui-elsewhere*")))))

(ert-deftest portal-rex-gui-desktop-puts-blocks-back-in-their-panes ()
  :tags '(:gui)
  ;; Three blocks across two tabs and a split; Emacs quits and starts
  ;; again with the desktop: the same blocks in the same panes, showing
  ;; their screens, with no command given.
  (require 'desktop)
  (require 'tab-bar)
  (portal-fake-rex-with (server)
    (portal-fake-rex-command server :sessions [(:session_id "session:a" :label "work")
                                               (:session_id "session:b" :label "play")])
    (portal-fake-rex-command server :blocks '(:session:a [(:block_id "block:1" :label "api")
                                                         (:block_id "block:2" :label "logs")]
                                              :session:b [(:block_id "block:3" :label "shell")]))
    (portal-fake-rex-command server :screen '(:block:1 "\e[H\e[2Japi screen"
                                              :block:2 "\e[H\e[2Jlogs screen"
                                              :block:3 "\e[H\e[2Jshell screen"))
    (let* ((directory (make-temp-file "rex-desktop" t))
           (desktop-globals-to-save nil)
           (desktop-load-locked-desktop t)
           (desktop-restore-frames t)
           (desktop-restore-eager t)
           (desktop-dirname nil)
           (desktop-buffers-not-to-save-function
            (lambda (_file name &rest _) (string-prefix-p "*rex: " name)))
           (portal-rex-socket (portal-fake-rex-socket server))
           (tabs (and (boundp 'tab-bar-mode) tab-bar-mode))
           (configuration (current-window-configuration))
           (shows (lambda (window text)
                    (portal-rex-gui-tests--wait
                     (lambda ()
                       (let ((target (buffer-local-value 'portal-view--target
                                                         (window-buffer window))))
                         (and target
                              (equal (portal-rex-gui-tests--state target) "live")
                              (string-search text (portal--terminal-text target)))))))))
      (unwind-protect
          (progn
            (portal-rex-connect)
            (tab-bar-mode 1)
            (tab-bar-close-other-tabs)
            (delete-other-windows)
            (switch-to-buffer "*rex: work/api*")
            (set-window-buffer (split-window-below) "*rex: work/logs*")
            (tab-bar-new-tab)
            (delete-other-windows)
            (switch-to-buffer "*rex: play/shell*")
            (redisplay t)
            (desktop-save directory t)
            ;; Emacs quits: its buffers go, and Rex keeps the blocks.
            (mapc #'portal-rex-disconnect (portal-rex-connections))
            (tab-bar-close-other-tabs)
            (delete-other-windows)
            (switch-to-buffer "*scratch*")
            ;; It starts again and reads the desktop, which waits for no server.
            (let ((inhibit-message t))
              (desktop-read directory))
            (should-not (portal-rex-connections))
            (should (equal (buffer-local-value 'major-mode (window-buffer))
                           'portal-rex-placeholder-mode))
            ;; Once idle, it connects, and each pane shows its block.
            (portal-rex-gui-tests--wait (lambda () (null (portal-rex--placeholders))))
            (should (equal (buffer-name (window-buffer)) "*rex: play/shell*"))
            (should (= (length (window-list nil 'nomini)) 1))
            (funcall shows (selected-window) "shell screen")
            (tab-bar-select-tab 1)
            (redisplay t)
            (let ((windows (window-list nil 'nomini (frame-first-window))))
              (should (equal (mapcar (lambda (window) (buffer-name (window-buffer window))) windows)
                             '("*rex: work/api*" "*rex: work/logs*")))
              (funcall shows (car windows) "api screen")
              (funcall shows (cadr windows) "logs screen")))
        (mapc #'portal-rex-disconnect (portal-rex-connections))
        (mapc #'kill-buffer (portal-rex--placeholders))
        (ignore-errors (desktop-release-lock directory))
        (setq desktop-dirname nil)
        (tab-bar-close-other-tabs)
        (tab-bar-mode (if tabs 1 -1))
        (set-window-configuration configuration)
        (delete-directory directory t)))))

;;; Holding up

(defun portal-rex-gui-tests--paints (server)
  "How many times SERVER is asked for a screen, from its reports so far."
  (cl-count-if (lambda (report)
                 (equal (plist-get (plist-get report :request) :method)
                        "com.superlogical.terminal.format"))
               (portal-fake-rex-reports server)))

(ert-deftest portal-rex-gui-a-blocks-last-lines-are-read ()
  :tags '(:gui)
  (portal-fake-rex-with (server)
    (portal-fake-rex-command server :screen '(:block:fake-1 "\e[H\e[2Jpainted one\r\npainted two\r\n"))
    (portal-rex-gui-tests--showing server
      (let ((block (current-buffer))
            (reads (lambda (lines text &optional buffer)
                     (portal-rex-gui-tests--wait
                      (lambda () (equal (portal-terminal-tail lines buffer) text))))))
        (portal-fake-rex-take server :stream)
        (funcall reads 5 "painted one\npainted two")
        (portal-fake-rex-command server :output "block:fake-1" :data "streamed three\r\n")
        (funcall reads 2 "painted two\nstreamed three")
        ;; Hidden, its screen is fed still, and read as it is by now.
        (switch-to-buffer (get-buffer-create "*scratch*"))
        (redisplay t)
        (should-not (plist-get (portal--inspect target) :visible))
        (portal-fake-rex-command server :output "block:fake-1" :data "hidden four\r\n")
        (funcall reads 2 "streamed three\nhidden four" block)))))

(ert-deftest portal-rex-gui-a-stream-that-drops-resumes ()
  :tags '(:gui)
  (portal-fake-rex-with (server)
    (portal-fake-rex-command server :screen '(:block:fake-1 "\e[H\e[2Jfirst paint\r\n"))
    (portal-rex-gui-tests--showing server
      (portal-fake-rex-take server :stream)
      (portal-fake-rex-command server :output "block:fake-1" :data "before the drop ")
      (portal-rex-gui-tests--shows target "before the drop")
      (setf (portal-fake-rex-reports server) nil)
      ;; The stream drops; what the program writes meanwhile follows it,
      ;; once resumed from the byte after those Emacs took, painting nothing.
      (portal-fake-rex-command server :drop_stream "block:fake-1")
      (portal-fake-rex-command server :output "block:fake-1" :data "while away ")
      (let ((resumed (portal-fake-rex-take server :resumed)))
        (should (equal (plist-get resumed :resumed) "block:fake-1"))
        (should (> (plist-get resumed :from) 0)))
      (portal-fake-rex-command server :output "block:fake-1" :data "after")
      (portal-rex-gui-tests--shows target "before the drop while away after")
      (should (equal (portal-rex-gui-tests--state target) "live"))
      (should (= (portal-rex-gui-tests--paints server) 0))
      ;; The server asks for a new stream, as when it could hold no more:
      ;; a new ticket, and a new paint, on a reset terminal.
      (portal-fake-rex-command server :screen '(:block:fake-1 "\e[H\e[2Jsecond paint\r\n"))
      (portal-fake-rex-command server :end_stream "block:fake-1" :code 1013
                               :reason "data reconnect required")
      (portal-fake-rex-request server "data.connect")
      (portal-fake-rex-request server "com.superlogical.terminal.format")
      (portal-rex-gui-tests--shows target "second paint")
      (should-not (string-search "first paint" (portal--terminal-text target)))
      ;; A resume the server refuses, as one that could not keep the
      ;; stream, starts over too.
      (portal-fake-rex-command server :screen '(:block:fake-1 "\e[H\e[2Jthird paint\r\n"))
      (portal-fake-rex-command server :lose_stream "block:fake-1")
      (portal-fake-rex-request server "data.connect")
      (portal-rex-gui-tests--shows target "third paint")
      (should (equal (portal-rex-gui-tests--state target) "live"))
      ;; Typing reaches the block all along.
      (portal--terminal-paste target "x")
      (should (equal (portal-rex-gui-tests--written server) '(:data "x"))))))

(ert-deftest portal-rex-gui-a-lost-connection-comes-back ()
  :tags '(:gui)
  (portal-fake-rex-with (server)
    (portal-rex-gui-tests--showing server
      (let ((buffer (current-buffer))
            (name (abbreviate-file-name portal-rex-socket))
            (token (plist-get (plist-get (portal-rex-connection-welcome
                                          (car (portal-rex-connections)))
                                         :client)
                              :reconnect_token))
            said)
        (portal-fake-rex-take server :stream)
        (setf (portal-fake-rex-reports server) nil)
        (setq
         said
         (portal-rex-gui-tests--messages
          (lambda ()
            ;; The control connection drops, and the server is not there to
            ;; take it back yet: the buffer stays, marked, its stream
            ;; still live, and typing in it goes nowhere, and says so.
            (portal-fake-rex-command server :upgrade "refuse")
            (portal-fake-rex-command server :drop_control t)
            (portal-rex-gui-tests--wait
             (lambda () (and (equal (portal-rex-gui-tests--state target) "disconnected")
                             (buffer-local-value 'portal-rex--disconnected buffer))))
            (should (buffer-live-p buffer))
            (should (buffer-local-value 'portal-rex--disconnected buffer))
            (should (string-search ":disconnected" (format-mode-line mode-line-process)))
            (should-not (portal-rex-connections))
            (portal-fake-rex-command server :output "block:fake-1" :data "still here")
            (portal-rex-gui-tests--shows target "still here")
            (portal--terminal-paste target "lost")
            (portal-rex-gui-tests--wait
             (lambda () (with-current-buffer (messages-buffer)
                          (string-search "is not connected" (buffer-string)))))
            ;; The server takes it back, as the same client: no command
            ;; brings it, nothing is painted again, and typing goes.
            (portal-fake-rex-command server :upgrade "ok")
            (portal-rex-gui-tests--wait
             (lambda () (equal (portal-rex-gui-tests--state target) "live"))
             10)
            (portal-rex-gui-tests--wait (lambda () (portal-rex-connections))))))
        (should (equal (plist-get (plist-get (portal-fake-rex-take server :hello) :hello)
                                  :reconnect_token)
                       token))
        (should (eq (plist-get (plist-get (portal-rex-connection-welcome
                                           (car (portal-rex-connections)))
                                          :client)
                               :resumed)
                    t))
        (should (equal said
                       (concat (format "Lost the Rex server at %s: The connection to the server was lost; connecting again\n"
                                       name)
                               "Rex block shell is not connected: what you type goes nowhere until its server is back\n"
                               (format "Back on the Rex server at %s\n" name))))
        (should-not (buffer-local-value 'portal-rex--disconnected buffer))
        (should (= (portal-rex-gui-tests--paints server) 0))
        (portal--terminal-paste target "back")
        (should (equal (portal-rex-gui-tests--written server) '(:data "back")))
        (portal-fake-rex-command server :output "block:fake-1" :data " and on")
        (portal-rex-gui-tests--shows target "still here and on")))))

(ert-deftest portal-rex-gui-a-loss-while-coming-back-keeps-the-buffers ()
  :tags '(:gui)
  ;; The connection drops again while it attaches after a loss: the
  ;; buffers stay, and the next try brings it back.
  (portal-fake-rex-with (server)
    (portal-rex-gui-tests--showing server
      (let ((buffer (current-buffer))
            (connection (car (portal-rex-connections)))
            (inhibit-message t))
        (portal-fake-rex-command server :hold "session.attach_all")
        (setf (portal-fake-rex-reports server) nil)
        (portal-fake-rex-command server :drop_control t)
        (portal-fake-rex-request server "session.attach_all")
        (should (eq (portal-rex-connection-state connection) 'attaching))
        (portal-fake-rex-command server :drop_control t)
        (portal-fake-rex-request server "session.attach_all")
        (should (buffer-live-p buffer))
        (should-not (eq (portal-rex-connection-state connection) 'closed))
        (portal-fake-rex-command server :release "session.attach_all")
        (portal-rex-gui-tests--wait (lambda () (portal-rex-live-p connection)) 10)
        (portal-rex-gui-tests--wait
         (lambda () (equal (portal-rex-gui-tests--state target) "live")))
        (should (eq (portal-rex-block-buffer connection "block:fake-1") buffer))
        (should-not (buffer-local-value 'portal-rex--disconnected buffer))))))

(ert-deftest portal-rex-gui-a-session-destroyed-while-coming-back ()
  :tags '(:gui)
  ;; Coming back, Emacs waits for every session's blocks; the last of
  ;; them is destroyed before its answer comes.  The return finishes all
  ;; the same, and the other session's block is live.
  (portal-fake-rex-with (server)
    (portal-fake-rex-command server :sessions [(:session_id "session:fake-1" :label "fake")
                                               (:session_id "session:two" :label "two")])
    (portal-fake-rex-command server :blocks '(:session:two [(:block_id "block:two" :label "b"
                                                             :placement "placed")]))
    (portal-rex-gui-tests--showing server
      (let ((connection (car (portal-rex-connections)))
            (name (abbreviate-file-name portal-rex-socket))
            said)
        (setq said
              (portal-rex-gui-tests--messages
               (lambda ()
                 ;; The first session's blocks are answered, the second's held.
                 (portal-fake-rex-command server :after "session.list_blocks"
                                          :then [(:hold "session.list_blocks")])
                 (setf (portal-fake-rex-reports server) nil)
                 (portal-fake-rex-command server :drop_control t)
                 (portal-fake-rex-take
                  server (lambda (report)
                           (equal (plist-get (plist-get (plist-get report :request) :payload)
                                             :session_id)
                                  "session:two"))
                  10)
                 (portal-fake-rex-command server :sessions [(:session_id "session:fake-1"
                                                             :label "fake")])
                 (portal-fake-rex-command server :event '(:type "session_destroyed"
                                                          :payload (:session_id "session:two")))
                 (portal-rex-gui-tests--wait
                  (lambda () (equal (portal-rex-gui-tests--state target) "live")))
                 (portal-fake-rex-command server :release "session.list_blocks"))))
        (should (portal-rex-live-p connection))
        (should-not (get-buffer "*rex: two/b*"))
        (should (string-suffix-p
                 (format "Back on the Rex server at %s; its block *rex: two/b* went meanwhile\n" name)
                 said))))))

(ert-deftest portal-rex-gui-a-server-that-refuses-emacs-ends-the-tries ()
  :tags '(:gui)
  ;; Lost, then refused for good as it tries again, as by a server
  ;; restarted with no API revision in common: Emacs stops, says so, and
  ;; the buffers go.
  (portal-fake-rex-with (server)
    (portal-rex-gui-tests--showing server
      (let* ((buffer (current-buffer))
             (connection (car (portal-rex-connections)))
             (name (abbreviate-file-name portal-rex-socket))
             (said (portal-rex-gui-tests--messages
                    (lambda ()
                      (portal-fake-rex-command server :refuse_hello 1008
                                               :reason "no common API revision")
                      (portal-fake-rex-command server :drop_control t)
                      (portal-rex-gui-tests--wait
                       (lambda () (eq (portal-rex-connection-state connection) 'closed))
                       10)))))
        (should-not (buffer-live-p buffer))
        (should-not (portal-rex-connections))
        (should (equal said
                       (format (concat "Lost the Rex server at %s: The connection to the server was lost; connecting again\n"
                                       "Stopped connecting to the Rex server at %s: The server closed the connection (1008: no common API revision)\n")
                               name name)))))))

(ert-deftest portal-rex-gui-a-restarted-server-has-other-blocks ()
  :tags '(:gui)
  (portal-fake-rex-with (server)
    (portal-fake-rex-command
     server :blocks '(:session:fake-1
                      [(:block_id "block:fake-1" :label "shell" :placement "placed")
                       (:block_id "block:fake-2" :label "logs" :placement "placed")]))
    (portal-fake-rex-command server :screen '(:block:fake-1 "\e[H\e[2Jbefore the restart\r\n"))
    (portal-rex-gui-tests--showing server
      (let ((name (abbreviate-file-name portal-rex-socket))
            (names (lambda () (sort (mapcar #'buffer-name (portal-rex-buffers)) #'string<)))
            said)
        (portal-rex-gui-tests--shows target "before the restart")
        (should (equal (funcall names) '("*rex: fake/logs*" "*rex: fake/shell*")))
        (setf (portal-fake-rex-reports server) nil)
        ;; The server restarts with its shell, a new block, and not the
        ;; other: Emacs comes back to it as a new client, with the buffers
        ;; it has and one message about what went.  The shell starts
        ;; again from the beginning, painted afresh.
        (portal-fake-rex-command server :screen '(:block:fake-1 "\e[H\e[2Jafter the restart\r\n"))
        (setq said
              (portal-rex-gui-tests--messages
               (lambda ()
                 (portal-fake-rex-command
                  server :restart
                  '(:sessions [(:session_id "session:fake-1" :label "fake")]
                    :blocks (:session:fake-1
                             [(:block_id "block:fake-1" :label "shell" :placement "placed")
                              (:block_id "block:fake-3" :label "build" :placement "placed")])))
                 (portal-rex-gui-tests--wait
                  (lambda () (equal (funcall names) '("*rex: fake/build*" "*rex: fake/shell*")))
                  10)
                 (portal-rex-gui-tests--shows target "after the restart"))))
        (should (equal said
                       (format (concat "Lost the Rex server at %s: The connection to the server was lost; connecting again\n"
                                       "Back on the Rex server at %s; its block *rex: fake/logs* went meanwhile\n")
                               name name)))
        (should (equal (plist-get (portal-fake-rex-request server "session.attach") :payload)
                       '(:session_id "session:fake-1")))
        (should-not (string-search "before the restart" (portal--terminal-text target)))
        (should (equal (portal-rex-gui-tests--state target) "live"))
        ;; Again, with none of its sessions: every buffer goes, said once.
        (setq said
              (portal-rex-gui-tests--messages
               (lambda ()
                 (portal-fake-rex-command server :restart '(:sessions [] :blocks ()))
                 (portal-rex-gui-tests--wait (lambda () (null (funcall names))) 10)
                 (portal-rex-gui-tests--wait (lambda () (portal-rex-connections))))))
        (should (equal said
                       (format (concat "Lost the Rex server at %s: The connection to the server was lost; connecting again\n"
                                       "Back on the Rex server at %s; 2 of its blocks went meanwhile: *rex: fake/build*, *rex: fake/shell*\n")
                               name name)))))))

(ert-deftest portal-rex-gui-a-flood-leaves-emacs-responsive ()
  :tags '(:gui)
  ;; A program floods its block, shown and then buried: the stream is read
  ;; as fast as the terminal parses, Emacs's timers keep their time, and
  ;; every line arrives.
  (portal-fake-rex-with (server)
    (portal-rex-gui-tests--showing server
      (portal-fake-rex-take server :stream)
      (dolist (shown '(t nil))
        (let* ((prefix (if shown "shown " "buried "))
               (tail (mapconcat (lambda (number) (format "%s%d" prefix number))
                                (number-sequence 199990 200000) "\n"))
               (last (float-time)) (gap 0)
               (timer (run-at-time 0 0.01 (lambda ()
                                            (let ((now (float-time)))
                                              (setq gap (max gap (- now last)) last now))))))
          (unless shown
            (switch-to-buffer (get-buffer-create "*rex-gui-elsewhere*"))
            (redisplay t))
          (unwind-protect
              (progn
                (portal-fake-rex-command server :flood "block:fake-1" :lines 200000
                                         :prefix prefix)
                (portal-fake-rex-take server :flooded 60)
                ;; Its last lines, on the screen once the history is cleared:
                ;; a terminal read whole with megabytes of history behind it
                ;; comes back short.
                (portal-fake-rex-command server :output "block:fake-1" :data "\e[3J")
                (portal-rex-gui-tests--wait
                 (lambda () (string-search tail (portal--terminal-text target)))
                 30))
            (cancel-timer timer))
          (message "Rex flood, %s: longest gap between timer runs %.0f ms"
                   (if shown "shown" "buried") (* 1000 gap))
          (should (< gap 0.5))
          (switch-to-buffer "*rex: fake/shell*")
          (redisplay t)))
      (kill-buffer "*rex-gui-elsewhere*"))))

;;; A block that waits

(defvar portal-rex-gui-tests--drawn nil
  "What each mode line drawn said of the blocks that wait, newest first.
Each is (WINDOW . MARK).")

(ert-deftest portal-rex-gui-every-mode-line-counts-the-blocks-that-wait ()
  :tags '(:gui)
  ;; Emacs selects each window in turn to draw its mode line: the block
  ;; left out is the one in the window the user selected, in every window.
  (portal-fake-rex-with (server)
    (portal-fake-rex-command
     server :blocks '(:session:fake-1
                      [(:block_id "block:fake-1" :label "shell" :placement "placed")
                       (:block_id "block:fake-2" :label "agent" :placement "placed")]))
    (let ((global-mode-string nil)
          (portal-rex-gui-tests--drawn nil))
      (unwind-protect
          (portal-rex-gui-tests--showing server
            (portal-rex-status-mode)
            (setq global-mode-string
                  (append global-mode-string
                          '((:eval (progn (push (cons (selected-window) (portal-rex--waiting-mark))
                                                portal-rex-gui-tests--drawn)
                                          "")))))
            (let* ((block (selected-window))
                   (other (split-window-below))
                   (agent (get-buffer "*rex: fake/agent*"))
                   (draw (lambda ()
                           (setq portal-rex-gui-tests--drawn nil)
                           (force-mode-line-update t)
                           (redisplay t)
                           (let ((said (delete-dups
                                        (mapcar (lambda (entry)
                                                  (substring-no-properties (or (cdr entry) "")))
                                                portal-rex-gui-tests--drawn))))
                             ;; Both windows drew a mode line, saying the same.
                             (should (memq block (mapcar #'car portal-rex-gui-tests--drawn)))
                             (should (memq other (mapcar #'car portal-rex-gui-tests--drawn)))
                             (should (= (length said) 1))
                             (car said)))))
              (set-window-buffer other "*scratch*")
              (portal-rex-gui-tests--event server "program_status_changed"
                                           :id "" :record '(:state "blocked" :msg "Clean up?"))
              (portal-fake-rex-command server :block_event "block:fake-2"
                                       :name "program_status_changed"
                                       :payload '(:id "" :record (:state "done")))
              (portal-rex-gui-tests--wait
               (lambda ()
                 (and (plist-get (plist-get (portal-terminal-metadata (current-buffer)) :status)
                                 :waiting)
                      (plist-get (plist-get (portal-terminal-metadata agent) :status) :waiting))))
              ;; The blocked block in the selected window is left out.
              (should (equal (funcall draw) "Rex 1● "))
              ;; Selected elsewhere, it counts.
              (select-window other)
              (should (equal (funcall draw) "Rex 2● "))))
        (portal-rex-status-mode -1)))))

(provide 'portal-rex-gui-tests)
;;; portal-rex-gui-tests.el ends here
