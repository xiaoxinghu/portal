;;; portal-tests.el --- Real WebKit loading checks -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Run in a disposable graphical Emacs, with portal.el already loaded.  Web
;; buffers and placement are tested in batch by portal-web-tests.el.

(require 'ert)
(require 'portal)

(declare-function portal--inspect "portal-view" (target))
(declare-function portal--web-load "portal-web" (target url))
(declare-function portal-excalidraw-gui--js "portal-excalidraw-gui-tests" (script))
(declare-function portal-terminal-test--wait "portal-terminal-tests" (predicate))
(declare-function portal-test-native-click "test-terminal-input" (x y))
(declare-function portal-test-native-key "test-terminal-input" (code flags text &optional windowless))
(declare-function portal-test-native-target-frame "test-terminal-input" (title))
(declare-function portal-test-responder "test-terminal-input" ())
(declare-function portal-test-sheet "test-terminal-input" (&optional button text))
(declare-function portal-test-web-mock-capture "test-terminal-input" (on))
(declare-function portal-terminal-test--wait "portal-terminal-tests" (predicate))
(declare-function portal-integration-test--emacs-input "portal-integration-tests" ())

(defmacro portal-test--with-web (&rest body)
  "Run BODY in one window, then kill the web buffers it opened."
  (declare (indent 0))
  `(progn
     (skip-unless (eq window-system 'ns))
     (let ((buffers (portal-view-buffers 'web)))
       (save-window-excursion
         (unwind-protect
             (progn (delete-other-windows) ,@body)
           (dolist (buffer (portal-view-buffers 'web))
             (unless (memq buffer buffers) (kill-buffer buffer))))))))

(defun portal-test--wait-for-page (title &optional target)
  "Wait for web view TARGET to finish loading a page titled TITLE.
TARGET defaults to the selected pane's view.  Return its state."
  (let ((target (or target (portal-view-target)))
        (deadline (+ (float-time) 15))
        state)
    (while (progn
             (redisplay t)
             (setq state (portal--inspect target))
             (and (< (float-time) deadline)
                  (not (and (equal (plist-get state :title) title)
                            (not (plist-get state :loading))))))
      (accept-process-output nil 0.01))
    (should (equal (plist-get state :title) title))
    (should-not (plist-get state :loading))
    (should-not (plist-get state :error))
    state))

(defun portal-test--shown (target window)
  "Whether web view TARGET is visible within WINDOW's text area."
  (redisplay t)
  (let ((state (portal--inspect target)))
    (and (plist-get state :visible)
         (equal (plist-get state :edges) (window-inside-pixel-edges window)))))

(ert-deftest portal-web-runs-javascript-and-keeps-its-page-while-hidden ()
  :tags '(:gui)
  (portal-test--with-web
    (portal-open-url
     "data:text/html,<title>Initial</title><h1>WebKit works</h1><script>document.title='JS works'</script>")
    (portal-test--wait-for-page "JS works")
    (let ((buffer (current-buffer))
          (target (portal-view-target)))
      (should (portal-test--shown target (selected-window)))
      (quit-window)
      (redisplay t)
      (should-not (plist-get (portal--inspect target) :visible))
      (switch-to-buffer buffer)
      (should (portal-test--shown target (selected-window)))
      (portal-test--wait-for-page "JS works")
      ;; The same view loads another page.
      (portal--web-load target "data:text/html,<title>Second</title>")
      (portal-test--wait-for-page "Second")
      (kill-buffer buffer)
      (should-not (portal--inspect target)))))

(defun portal-test--user-agent (options)
  "Open a web view with OPTIONS in a new buffer and return its page's user agent."
  (portal-web--visit nil "user agent"
                     (lambda ()
                       (portal-web--open
                        "data:text/html,<script>document.title='UA '+navigator.userAgent</script>"
                        options)))
  (let ((deadline (+ (float-time) 15))
        state)
    (while (progn
             (redisplay t)
             (setq state (portal--inspect (portal-view-target)))
             (and (< (float-time) deadline)
                  (not (and (string-prefix-p "UA " (or (plist-get state :title) ""))
                            (not (plist-get state :loading))))))
      (accept-process-output nil 0.01))
    (should (string-prefix-p "UA " (or (plist-get state :title) "")))
    (substring (plist-get state :title) 3)))

(ert-deftest portal-web-ordinary-pages-claim-safari-and-hosted-apps-do-not ()
  :tags '(:gui)
  ;; Google refuses to sign in to a page whose user agent does not claim Safari.
  (portal-test--with-web
    (let ((ordinary (portal-test--user-agent nil))
          (hosted (portal-test--user-agent '(:hosted t))))
      (should (string-match-p " Version/[0-9.]+ Safari/[0-9.]+\\'" ordinary))
      (should (string-prefix-p hosted ordinary))
      (should-not (string-match-p "Safari" hosted)))))

(ert-deftest portal-web-loads-local-file-with-relative-javascript ()
  :tags '(:gui)
  (portal-test--with-web
    (let* ((directory (make-temp-file "portal-web-" t))
           (file (expand-file-name "Résumé #%?.HTML" directory)))
      (unwind-protect
          (progn
            (with-temp-file file
              (insert "<title>Initial</title><script src='script.js'></script>"))
            (with-temp-file (expand-file-name "script.js" directory)
              (insert "document.title = 'Local assets work';"))
            (with-temp-buffer
              (setq buffer-file-name file)
              (call-interactively #'portal-render-html))
            (portal-test--wait-for-page "Local assets work"))
        (delete-directory directory t)))))

;;; JavaScript dialogs

(defmacro portal-test--with-dialogs (&rest body)
  "Run BODY with the app host's dialogs page in the selected pane.
The test-only injector targets its frame, where the page's sheets show."
  (declare (indent 0))
  `(portal-test--with-web
     (skip-unless (file-executable-p (portal-server-program-file)))
     (select-frame-set-input-focus (selected-frame))
     (sit-for 0.1)
     (should (portal-view--with-frame-title (selected-frame)
                                            #'portal-test-native-target-frame))
     (unwind-protect
         (progn
           (portal-web--visit-hosted "/dialogs" "dialogs")
           (portal-test--wait-for-page "Dialogs")
           ,@body)
       (portal-test-native-target-frame nil)
       ;; A click into the page asks Emacs to select its pane.
       (setq unread-command-events nil))))

(defun portal-test--sheet (&optional button text)
  "The sheet on the targeted frame, as a plist, or nil without one.
With BUTTON, press its button so titled instead, after putting TEXT, if
given, in its text field."
  (if button
      (should (portal-test-sheet button text))
    (let ((json (portal-test-sheet)))
      (and json (json-parse-string json :object-type 'plist :array-type 'list
                                   :false-object nil :null-object nil)))))

(defun portal-test--wait-for-sheet (text)
  "Wait for a sheet on the targeted frame saying TEXT, and return it."
  (let (sheet)
    (portal-terminal-test--wait
     (lambda () (member text (plist-get (setq sheet (portal-test--sheet)) :texts))))
    sheet))

(defun portal-test--no-sheet ()
  "Wait for the targeted frame to have no sheet."
  (portal-terminal-test--wait (lambda () (not (portal-test--sheet)))))

(defun portal-test--click (id)
  "Click the dialogs page's element ID with the real mouse.
A dialog it opens holds the page until answered, so no script may wait
on the page meanwhile."
  (let ((point (portal-excalidraw-gui--js
                (format "const r = document.getElementById(%S).getBoundingClientRect();
                         return [Math.round(r.left + r.width / 2), Math.round(r.top + r.height / 2)];"
                        id))))
    (should (portal-test-native-click (aref point 0) (aref point 1)))))

(ert-deftest portal-web-dialogs-give-the-page-its-answers ()
  :tags '(:gui)
  (portal-test--with-dialogs
    (portal-test--click "alert")
    (let ((sheet (portal-test--wait-for-sheet "Hello from the page")))
      (should (member "127.0.0.1 says" (plist-get sheet :texts)))
      (should (equal (plist-get sheet :buttons) '("OK")))
      (should-not (plist-get sheet :field))
      ;; The keyboard is the sheet's, for Return and Escape.
      (should (plist-get sheet :key)))
    (portal-test--sheet "OK")
    (portal-test--wait-for-page "alert: closed")
    (portal-test--no-sheet)
    ;; The page has the keyboard back, and its next click is its own.
    (portal-terminal-test--wait
     (lambda () (string-match-p "WebPage in \\*portal: dialogs\\*" (portal-test-responder))))
    (dolist (case '(("Cancel" "confirm: false") ("OK" "confirm: true")))
      (portal-test--click "confirm")
      (should (member "Cancel" (plist-get (portal-test--wait-for-sheet "Keep going?") :buttons)))
      (portal-test--sheet (car case))
      (portal-test--wait-for-page (cadr case)))
    (portal-test--click "prompt")
    (should (equal (plist-get (portal-test--wait-for-sheet "Your name?") :field) "Ada"))
    (portal-test--sheet "OK" "Grace Hopper")
    (portal-test--wait-for-page "prompt: \"Grace Hopper\"")
    (portal-test--click "prompt")
    (portal-test--wait-for-sheet "Your name?")
    (portal-test--sheet "Cancel")
    (portal-test--wait-for-page "prompt: null")))

(ert-deftest portal-web-dialog-waits-while-its-page-is-hidden ()
  :tags '(:gui)
  (portal-test--with-dialogs
    (let ((buffer (current-buffer))
          (target (portal-view-target)))
      (portal-test--click "prompt")
      (portal-test--wait-for-sheet "Your name?")
      (quit-window)
      (redisplay t)
      (should-not (plist-get (portal--inspect target) :visible))
      (portal-test--no-sheet)
      ;; Shown again, the page still waits on the same question.
      (switch-to-buffer buffer)
      (should (equal (plist-get (portal-test--wait-for-sheet "Your name?") :field) "Ada"))
      (portal-test--sheet "OK")
      (portal-test--wait-for-page "prompt: \"Ada\"" target)
      ;; Closing the view answers its dialog and takes the sheet down.
      (portal-test--click "confirm")
      (portal-test--wait-for-sheet "Keep going?")
      (kill-buffer buffer)
      (should-not (portal--inspect target))
      (portal-test--no-sheet))))

(ert-deftest portal-web-asks-before-leaving-a-page-that-guards-it ()
  :tags '(:gui)
  (portal-test--with-dialogs
    (let ((target (portal-view-target)))
      ;; WebKit asks only for a page the user has used, as a click does.
      (portal-test--click "guard")
      (portal-terminal-test--wait
       (lambda () (portal-excalidraw-gui--js "return document.getElementById('guard').checked;")))
      ;; Following a link and reloading both ask; staying keeps the page.
      (dolist (leave (list (lambda () (portal-test--click "leave"))
                           (lambda () (portal-web-reload))))
        (funcall leave)
        (let ((sheet (portal-test--wait-for-sheet "Leave this page?")))
          (should (member "Stay on Page" (plist-get sheet :buttons))))
        (portal-test--sheet "Stay on Page")
        (portal-test--no-sheet)
        (should (portal-excalidraw-gui--js
                 "return location.pathname.endsWith('/dialogs')
                   && document.getElementById('guard').checked;")))
      (portal-test--click "leave")
      (portal-test--wait-for-sheet "Leave this page?")
      (portal-test--sheet "Leave Page")
      (portal-test--wait-for-page "Hello, world!" target))))

;;; Passwords

;; The app host's sign-in page takes any user name with the password
;; "portal"; see host/sign-in.ts.
(ert-deftest portal-web-asks-for-a-password-once ()
  :tags '(:gui)
  (portal-test--with-dialogs
    (let* ((host (progn (string-match "//\\([^/]+\\)" (portal-server-url))
                        (match-string 1 (portal-server-url))))
           (title (format "Log in to “%s”" host))
           (asks "“Portal” asks for a user name and password. The password will be sent unencrypted."))
      (portal-web--visit-hosted "/sign-in" "sign-in")
      (let ((sheet (portal-test--wait-for-sheet title)))
        (should (member asks (plist-get sheet :texts)))
        (should (equal (plist-get sheet :fields) '("" "")))
        ;; Hosted apps keep nothing, so the sheet offers to remember nothing.
        (should (equal (sort (plist-get sheet :buttons) #'string<) '("Cancel" "Log In"))))
      ;; Cancelled, the page is what the server sends without a password.
      (portal-test--sheet "Cancel")
      (portal-test--wait-for-page "Not signed in")
      (portal-web-reload)
      (portal-test--wait-for-sheet title)
      (portal-test--sheet "Log In" ["Ada" "wrong"])
      (let ((sheet (portal-test--wait-for-sheet
                    (concat "The user name or password was incorrect. " asks))))
        (should (equal (plist-get sheet :fields) '("Ada" ""))))
      (portal-test--sheet "Log In" ["Ada" "portal"])
      (portal-test--wait-for-page "Signed in as Ada")
      (portal-test--no-sheet)
      ;; WebKit keeps the password for the session, so reloading asks nothing.
      (portal-excalidraw-gui--js "document.title = 'Reloading'; return true;")
      (portal-test--wait-for-page "Reloading")
      (portal-web-reload)
      (portal-test--wait-for-page "Signed in as Ada")
      (should-not (portal-test--sheet))
      ;; An ordinary page, with a session of its own, asks too and offers to
      ;; remember, which this test leaves off to keep out of the keychain.
      (portal-open-url (portal-excalidraw-gui--js "return location.href;"))
      (should (member "Remember this password"
                      (plist-get (portal-test--wait-for-sheet title) :buttons)))
      (portal-test--sheet "Log In" ["Grace" "portal"])
      (portal-test--wait-for-page "Signed in as Grace"))))

(defun portal-test--serve (routes)
  "Serve ROUTES on a local port, and return the server process.
ROUTES is an alist of each path to the HTTP response, headers and body,
sent before the connection closes."
  (make-network-process
   :name "portal-test-http" :server t :host 'local :service t :family 'ipv4
   :noquery t :coding 'binary
   :filter (lambda (connection request)
             (when (string-match "\\`GET \\([^ ]+\\)" request)
               (process-send-string
                connection
                (or (cdr (assoc (match-string 1 request) routes))
                    "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n"))
               (delete-process connection)))))

(defun portal-test--response (headers body)
  "An HTTP response with HEADERS, a list of header lines, and BODY."
  (concat "HTTP/1.1 200 OK\r\n" (mapconcat (lambda (header) (concat header "\r\n")) headers)
          (format "Content-Length: %d\r\nConnection: close\r\n\r\n" (length body)) body))

(defun portal-test--wait-for-message (pattern start)
  "Wait for a message matching PATTERN in *Messages*, after position START."
  (let ((deadline (+ (float-time) 15)) found)
    (while (and (not (setq found (with-current-buffer (messages-buffer)
                                   (save-excursion
                                     (goto-char start)
                                     (re-search-forward pattern nil t)))))
                (< (float-time) deadline))
      (redisplay t)
      (accept-process-output nil 0.01))
    (should found)))

;;; Camera and microphone

(defun portal-test--capture (constraints)
  "Have the visible page ask for CONSTRAINTS, getUserMedia's, with mock devices.
The page's title then says what it got, or the error's name."
  (should (portal-test-web-mock-capture t))
  (portal-excalidraw-gui--js
   (format "document.title = 'Asking';
navigator.mediaDevices.getUserMedia(%s).then(
  (stream) => {
    document.title = 'Got ' + stream.getTracks().map((track) => track.kind).sort().join(' ');
    stream.getTracks().forEach((track) => track.stop());
  },
  (error) => { document.title = error.name; });
return true;" constraints)))

;; The core decides who may and who is asked; see test/portal-web-tests.c.
(ert-deftest portal-web-pages-ask-for-the-camera-and-microphone ()
  :tags '(:gui)
  (portal-test--with-dialogs
    (let* ((server (portal-test--serve
                    `(("/" . ,(portal-test--response '("Content-Type: text/html")
                                                     "<title>Media</title><p>Media")))))
           (port (process-contact server :service))
           (camera "Allow “127.0.0.1” to use your camera?")
           (both "Allow “127.0.0.1” to use your camera and microphone?"))
      (unwind-protect
          (progn
            (portal-open-url (format "http://127.0.0.1:%d/" port))
            (portal-test--wait-for-page "Media")
            (portal-test--capture "{video: true}")
            (let ((sheet (portal-test--wait-for-sheet camera)))
              (should (member "It may use it again until Emacs quits." (plist-get sheet :texts)))
              (should (equal (sort (plist-get sheet :buttons) #'string<) '("Allow" "Don’t Allow"))))
            ;; Escape refuses, as the sheet has the keyboard.
            (should (portal-test-native-key 53 0 "\e" t))
            (portal-test--wait-for-page "NotAllowedError")
            (portal-test--no-sheet)
            ;; Hidden, the page's question waits for it; Allow grants.
            (let ((buffer (current-buffer)))
              (portal-test--capture "{audio: true, video: true}")
              (portal-test--wait-for-sheet both)
              (quit-window)
              (redisplay t)
              (portal-test--no-sheet)
              (switch-to-buffer buffer)
              (portal-test--wait-for-sheet both)
              (portal-test--sheet "Allow")
              (portal-test--wait-for-page "Got audio video")))
        (delete-process server)))))

;; Names, directories and failures are the core's; see test/portal-web-tests.c.
(ert-deftest portal-web-downloads-instead-of-failing-and-says-so ()
  :tags '(:gui)
  (portal-test--with-web
    (let* ((directory (file-name-as-directory (make-temp-file "portal-downloads-" t)))
           (original portal-web-download-directory)
           (server (portal-test--serve
                    `(("/" . ,(portal-test--response '("Content-Type: text/html")
                                                     "<title>Page</title>"))
                      ("/report" . ,(portal-test--response
                                     '("Content-Type: text/plain"
                                       "Content-Disposition: attachment; filename=\"report.txt\"")
                                     "report"))
                      ("/broken" . ,(concat "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\n"
                                            "Content-Disposition: attachment; filename=\"broken.bin\"\r\n"
                                            "Content-Length: 100000\r\n\r\nonly a little")))))
           (base (format "http://127.0.0.1:%d" (process-contact server :service)))
           (file (lambda (name) (expand-file-name name directory))))
      (unwind-protect
          (let ((start (with-current-buffer (messages-buffer) (point-max))))
            (setopt portal-web-download-directory directory)
            (portal-open-url (concat base "/"))
            (portal-test--wait-for-page "Page")
            (let ((target (portal-view-target)))
              ;; A response marked as an attachment leaves the page as it was.
              (portal--web-load target (concat base "/report"))
              (portal-test--wait-for-message
               (concat "^Downloaded " (regexp-quote (abbreviate-file-name (funcall file "report.txt"))) "$")
               start)
              (should (equal (with-temp-buffer
                               (insert-file-contents-literally (funcall file "report.txt"))
                               (buffer-string))
                             "report"))
              ;; A failure reaches Emacs as a message, not as a dead page.
              (portal--web-load target (concat base "/broken"))
              (portal-test--wait-for-message
               (concat "^Could not download "
                       (regexp-quote (abbreviate-file-name (funcall file "broken.bin"))) ": .")
               start)
              (let ((state (portal--inspect target)))
                (should (equal (plist-get state :title) "Page"))
                (should-not (plist-get state :error)))
              ;; Only complete files remain.
              (should (equal (directory-files directory nil "\\`[^.]") '("report.txt")))))
        (setopt portal-web-download-directory original)
        (delete-process server)
        (delete-directory directory t)))))

(defmacro portal-test--with-page-scripts (&rest body)
  "Run BODY with page scripts reaching this frame's visible web view."
  (declare (indent 0))
  `(progn
     (select-frame-set-input-focus (selected-frame))
     (sit-for 0.1)
     (should (portal-view--with-frame-title (selected-frame)
                                            #'portal-test-native-target-frame))
     (unwind-protect (progn ,@body)
       (portal-test-native-target-frame nil))))

;; The page stops its work when Emacs hides it, as the About page's animation does.
(ert-deftest portal-web-pages-learn-when-they-are-hidden ()
  :tags '(:gui)
  (portal-test--with-web
    (portal-test--with-page-scripts
      (portal-open-url "data:text/html,<title>Visible</title>")
      (portal-test--wait-for-page "Visible")
      (let ((buffer (current-buffer))
            (target (portal-view-target)))
        ;; WebKit tells the page it is visible a little after it is placed.
        (portal-terminal-test--wait
         (lambda () (equal (portal-excalidraw-gui--js "return document.visibilityState;")
                           "visible")))
        (portal-excalidraw-gui--js
         "window.hiddenSeen = false;
          document.addEventListener('visibilitychange', () => {
            if (document.hidden) window.hiddenSeen = true;
          });
          return true;")
        (quit-window)
        (redisplay t)
        (sleep-for 0.5)
        (switch-to-buffer buffer)
        (portal-test--wait-for-page "Visible" target)
        (should (portal-test--shown target (selected-window)))
        (should (portal-excalidraw-gui--js "return window.hiddenSeen;"))))))

(defun portal-test--wait-for-selection (expected)
  "Wait until the page's selection is EXPECTED, its text @ its start offset."
  (portal-terminal-test--wait
   (lambda ()
     (equal (portal-excalidraw-gui--js
             "const s = getSelection();
              return s.rangeCount ? s.toString() + '@' + s.getRangeAt(0).startOffset : '';")
            expected))))

(defun portal-test--about (value expected)
  "Whether VALUE, a number of CSS pixels, is EXPECTED to the nearest pixel."
  (<= (abs (- value expected)) 1))

(defun portal-test--wait-for-echo (text)
  "Wait for the echo area to show TEXT."
  (portal-terminal-test--wait (lambda () (equal (current-message) text))))

(defconst portal-test--gap-page
  (concat "data:text/html,<title>Gap</title><input autofocus spellcheck=false>"
          "<p id=a>apple a</p><p id=b>apple b</p><div style='height:3000px'></div>"
          "<p id=c>apple c</p><p id=d>apple d</p><div style='height:3000px'></div>"
          "<p id=e>apple e</p>")
  "A page whose five matches of apple are on either side of long gaps.")

(defun portal-test--wait-for-match (id)
  "Wait until the page's selection is a match in its paragraph with ID."
  (portal-terminal-test--wait
   (lambda ()
     (equal (portal-excalidraw-gui--js
             "const s = getSelection();
              return s.rangeCount && s.toString() ? s.anchorNode.parentElement.id : '';")
            id))))

(defun portal-test--find (keys)
  "Run `portal-web-find', typing KEYS in its minibuffer."
  (let ((unread-command-events (listify-key-sequence (kbd keys))))
    (portal-web-find)))

(ert-deftest portal-web-find-refines-from-the-same-start ()
  :tags '(:gui)
  (portal-test--with-web
    (portal-test--with-page-scripts
      (portal-open-url (concat "data:text/html,<title>Edits</title><p>ape apple apricot apple</p>"
                               "<p><script>document.write('zz '.repeat(180))</script></p>"))
      (portal-test--wait-for-page "Edits")
      (let ((portal-web-find-history nil)
            (portal-web-find-minibuffer-map (copy-keymap portal-web-find-minibuffer-map))
            (checks '(("1/4 ap" "ap@0") ("1/2 app" "app@4") ("1/4 ap" "ap@0")
                      ("2/4 ap" "ap@4") ("1/2 app" "app@4")
                      ("No match for \"appx\"" "app@4") ("1/2 app" "app@4")))
            (say (symbol-function 'portal-web--say))
            message)
        ;; Wait inside the real minibuffer, before RET can finish the search.
        (keymap-set portal-web-find-minibuffer-map "<f8>"
                    (lambda ()
                      (interactive)
                      (pcase-let ((`(,echo ,selection) (pop checks)))
                        (portal-terminal-test--wait (lambda () (equal message echo)))
                        (portal-test--wait-for-selection selection)
                        (setq message nil))))
        (cl-letf (((symbol-function 'portal-web--say)
                   (lambda (text) (setq message text) (funcall say text))))
          (portal-test--find "ap <f8> p <f8> DEL <f8> C-s <f8> p <f8> x <f8> DEL <f8> RET")
          (should-not checks)
          (portal-test--wait-for-echo "1/2 app")
          (portal-test--wait-for-selection "app@4")
          ;; A new reading places its own start and RET lifts the typing cap.
          (setq checks '(("100+ zz" "zz@0")))
          (portal-test--find "zz <f8> RET")
          (should-not checks)
          (portal-test--wait-for-echo "1/180 zz")
          ;; RET can overtake the refinement, but keeps C-r's direction.
          (portal-test--find "ap C-r p RET")
          (portal-test--wait-for-selection "app@18")
          (portal-test--wait-for-echo "Wrapped 2/2 app"))))))

(ert-deftest portal-web-find-refines-without-a-viewport-caret ()
  :tags '(:gui)
  (portal-test--with-web
    (portal-test--with-page-scripts
      ;; The viewport scan hits only the empty overlay down the middle.
      (portal-open-url (concat "data:text/html,<title>Overlay</title><p>ape apple apple</p>"
                               "<div style='position:fixed;inset:0 35vw'></div>"))
      (portal-test--wait-for-page "Overlay")
      (portal-web--search "a" nil 'type)
      (portal-test--wait-for-selection "a@0")
      (portal-web--search "app" nil 'type)
      (portal-test--wait-for-selection "app@4")
      (portal-web--search "a" nil 'type)
      (portal-test--wait-for-selection "a@0"))))

(ert-deftest portal-web-finds-text-from-the-minibuffer-and-emacs-keeps-the-keyboard ()
  :tags '(:gui)
  (portal-test--with-web
    (portal-test--with-page-scripts
      (let ((portal-web-find-history nil)
            (case-fold-search t)
            (search-upper-case t))
        (portal-open-url "data:text/html,<title>Find</title><p>apple banana apple Apple</p>")
        (portal-test--wait-for-page "Find")
        ;; Typing finds the first match, C-s the second. RET stays on it.
        (portal-test--find "apple C-s RET")
        (portal-test--wait-for-selection "apple@13")
        (portal-web-find-previous)
        (portal-test--wait-for-selection "apple@0")
        ;; The echo area says which match of how many, and when it wrapped.
        (portal-test--wait-for-echo "1/3 apple")
        (portal-web-find-next)
        (portal-test--wait-for-echo "2/3 apple")
        (portal-web-find-next)
        (portal-test--wait-for-selection "Apple@19")
        (portal-test--wait-for-echo "3/3 apple")
        (portal-web-find-next)
        (portal-test--wait-for-selection "apple@0")
        (portal-test--wait-for-echo "Wrapped 1/3 apple")
        ;; An upper-case letter makes case matter.
        (portal-test--find "Apple RET")
        (portal-test--wait-for-selection "Apple@19")
        (portal-test--wait-for-echo "1/1 Apple")
        (portal-test--find "zzz RET")
        (portal-test--wait-for-echo "No match for \"zzz\"")
        ;; The page counts so many matches and no more.
        (portal-open-url "data:text/html,<title>Many</title><script>document.write('ab '.repeat(1100))</script>")
        (portal-test--wait-for-page "Many")
        (portal-test--find "ab RET")
        (portal-test--wait-for-echo "1000+ ab")
        ;; The page never took the keyboard.
        (should-not (portal-input--action "focused"))
        (portal-integration-test--emacs-input)))))

(defun portal-test--scroll-to (id)
  "Scroll the page so that its element with ID is at the top of the view.
Blur any focused field first so WebKit does not scroll back to reveal it."
  (let ((script (format "const el = document.getElementById('%s');
                         if (document.activeElement && document.activeElement !== document.body)
                           document.activeElement.blur();
                         el.scrollIntoView();
                         await new Promise((r) => requestAnimationFrame(() => requestAnimationFrame(r)));
                         return Math.abs(el.getBoundingClientRect().top) <= 1;"
                        id)))
    (portal-terminal-test--wait (lambda () (portal-excalidraw-gui--js script)))))

(ert-deftest portal-web-find-starts-from-what-is-on-screen ()
  :tags '(:gui)
  (portal-test--with-web
    (portal-test--with-page-scripts
      (let ((portal-web-find-history nil))
        (portal-open-url portal-test--gap-page)
        (portal-test--wait-for-page "Gap")
        ;; A find that finding ended before it started does nothing.
        (let ((target (portal-view-target)))
          (portal--web-find target "apple" nil nil)
          (portal--web-find-done target))
        (sit-for 0.5)
        (should (equal (portal-excalidraw-gui--js "return getSelection().toString();") ""))
        ;; Finds sent at once run one after another, and the last says
        ;; where it is among them all.
        (dotimes (_ 3) (portal-web--search "apple" nil))
        (portal-test--wait-for-match "c")
        (portal-test--wait-for-echo "3/5 apple")
        ;; End finding after dispatching the caret script but before
        ;; WebKit can answer. The previously selected match must survive.
        (portal-web--search "applex" nil 'type)
        (portal-web--find-end)
        (sit-for 0.5)
        (portal-test--wait-for-match "c")
        (portal-test--scroll-to "a")
        (portal-excalidraw-gui--js "getSelection().removeAllRanges(); return true;")
        ;; Scrolled past the first matches, a find selects the first in view,
        ;; and says where it is among them all.
        (portal-test--scroll-to "c")
        (portal-test--find "apple RET")
        (portal-test--wait-for-match "c")
        (portal-test--wait-for-echo "3/5 apple")
        (portal-web-find-next)
        (portal-test--wait-for-match "d")
        (portal-test--wait-for-echo "4/5 apple")
        ;; Scrolled back up, finding starts from the top again, which is no
        ;; wrapping around; going back from the first match is.
        (portal-test--scroll-to "a")
        (portal-web-find-next)
        (portal-test--wait-for-match "a")
        (portal-test--wait-for-echo "1/5 apple")
        (portal-web-find-previous)
        (portal-test--wait-for-match "e")
        (portal-test--wait-for-echo "Wrapped 5/5 apple")
        ;; Going backward starts from the bottom of the view.
        (portal-test--scroll-to "a")
        (portal-web-find-previous)
        (portal-test--wait-for-match "b")
        (portal-test--wait-for-echo "2/5 apple")
        ;; A reload is a new page: the next find starts from its view.
        (portal-excalidraw-gui--js "window.before = true; return true;")
        (portal-web-reload)
        (portal-terminal-test--wait
         (lambda () (equal (portal-excalidraw-gui--js "return window.before ? 'old' : document.title;")
                           "Gap")))
        (portal-test--scroll-to "c")
        (portal-web-find-previous)
        (portal-test--wait-for-match "d")
        (portal-test--wait-for-echo "4/5 apple")))))

;; Edge cases of WebKit's own finding, whose plain case the tests above
;; cover: right to left, the second match is left of the first, and wrapping
;; goes by the document's order; in a frame, finding goes on from the frame's
;; match, and Portal cannot tell which of them it is.
(ert-deftest portal-web-find-goes-in-the-documents-order-and-through-frames ()
  :tags '(:gui :expensive)
  (portal-test--with-web
    (portal-test--with-page-scripts
      (let ((portal-web-find-history nil)
            (selected "const s = document.querySelector('iframe').contentDocument.getSelection();
                       return s.rangeCount && s.toString() ? s.anchorNode.parentElement.id : '';"))
        (portal-open-url "data:text/html,<title>Right to left</title><p dir=rtl>apple x apple y</p>")
        (portal-test--wait-for-page "Right to left")
        (portal-test--find "apple RET")
        (portal-test--wait-for-selection "apple@0")
        (portal-test--wait-for-echo "1/2 apple")
        (portal-web-find-next)
        (portal-test--wait-for-selection "apple@8")
        (portal-test--wait-for-echo "2/2 apple")
        (portal-web-find-next)
        (portal-test--wait-for-selection "apple@0")
        (portal-test--wait-for-echo "Wrapped 1/2 apple")
        (portal-open-url "data:text/html,<title>Framed</title><p id=a>apple a</p><iframe srcdoc='<p id=b>apple b</p><p id=c>apple c</p>'></iframe>")
        (portal-test--wait-for-page "Framed")
        (portal-test--find "apple RET")
        (portal-test--wait-for-match "a")
        (portal-test--wait-for-echo "1/3 apple")
        (cl-flet ((step (text action echo id)
                    (message nil)
                    (portal-web--search text nil action)
                    (portal-test--wait-for-echo echo)
                    (should (equal (portal-excalidraw-gui--js selected) id))))
          (step "apple" 'move "3 apple" "b")
          (step "apple" 'move "3 apple" "c")
          (step "applex" 'type "No match for \"applex\"" "c")
          (step "apple" 'type "3 apple" "c")
          (step "apple" 'accept "3 apple" "c"))))))

(ert-deftest portal-web-zoom-lays-the-page-out-again-and-stays-with-its-site ()
  :tags '(:gui)
  (portal-test--with-web
    (portal-test--with-page-scripts
      (let ((portal-web-zoom-levels nil)
            (url "data:text/html,<title>Zoom</title>"))
        (unwind-protect
            (progn
              (portal-open-url url)
              (portal-test--wait-for-page "Zoom")
              (let ((width (portal-excalidraw-gui--js "return innerWidth;")))
                (portal-web-zoom-in)
                (portal-web-zoom-in)
                (should (equal (plist-get (portal--inspect (portal-view-target)) :zoom) 125))
                ;; At 125%, the page lays out a viewport 4/5 as wide.
                (portal-terminal-test--wait
                 (lambda () (portal-test--about (portal-excalidraw-gui--js "return innerWidth;")
                                                (* width 0.8))))
                ;; A new view of the same site opens at its level.
                (kill-buffer)
                (portal-open-url url)
                (portal-test--wait-for-page "Zoom")
                (should (equal (plist-get (portal--inspect (portal-view-target)) :zoom) 125))
                (portal-terminal-test--wait
                 (lambda () (portal-test--about (portal-excalidraw-gui--js "return innerWidth;")
                                                (* width 0.8))))
                (portal-web-zoom-reset)
                (portal-terminal-test--wait
                 (lambda () (= (portal-excalidraw-gui--js "return innerWidth;") width)))))
          (portal--web-zoom "" 100))))))

(provide 'portal-tests)
