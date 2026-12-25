;;; portal-linux-web-tests.el --- Portal's web views on Linux -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;; Web views in a pgtk Emacs on Wayland: a WPE WebKit page, the content of
;; native/Linux/web.c, its frames shown by the presenter of
;; native/Linux/presenter.c.  Loaded by test/linux-gui.sh after the views'
;; and terminals' suites, whose helpers these use, on the desktop of
;; test/linux-desktop.sh.  They need portal-web.so, which a build makes
;; where WPE WebKit's development files are, and WPE WebKit itself; without
;; either they are skipped, and linux-gui.sh checks what a web view says.
;;
;; The page these load is the terminals' orange, a new shade within a few
;; levels of it at every animation frame, over a pane that is green
;; underneath, so a page that covers its pane shows orange at its corners
;; and no green anywhere.  It writes what it saw to its title as JSON every
;; 100 ms: the keys, its field, clicks, scrolling and its animation frames.

(require 'ert)
(require 'cl-lib)
(require 'json)
(require 'portal-web)
(require 'portal-linux-gui-tests)
(require 'portal-linux-terminal-tests)

(defconst portal-linux-web--page
  "<!doctype html><meta charset=utf-8><title>{}</title>
<style>
html,body{margin:0;background:#f98128}
body{height:4000px}
#field{position:fixed;left:40px;top:40px;width:400px;height:60px;font-size:30px}
#link{position:fixed;left:40px;top:200px;font-size:40px}
</style>
<input id=field spellcheck=false autofocus><a id=link href=\"#clicked\">A link</a>
<script>
const state = {keys: [], frames: 0, long: 0, clicks: 0, detail: 0};
let last = 0;
requestAnimationFrame(function frame(now) {
  // A gap only while the page is shown: a hidden page draws nothing.
  if (last && now - last > 50 && document.visibilityState === 'visible') state.long++;
  last = now;
  const k = ++state.frames % 8;
  document.body.style.background = `rgb(${249 - k}, ${129 + k}, ${40 - k})`;
  requestAnimationFrame(frame);
});
document.addEventListener('visibilitychange', () => { last = 0; });
addEventListener('keydown', (event) => {
  if (event.ctrlKey && event.key === 'k') event.preventDefault();
  state.keys.push((event.ctrlKey ? 'C-' : '') + (event.altKey ? 'M-' : '') + event.key +
                  (event.defaultPrevented ? '!' : ''));
  state.keys = state.keys.slice(-20);
});
addEventListener('mousedown', (event) => {
  state.clicks++;
  state.detail = event.detail;
  // A double click moves the page within its document, as an app's routes do.
  if (event.detail === 2) history.pushState(null, '', '?moved');
});
setInterval(() => {
  Object.assign(state, {field: field.value, focus: document.activeElement.id,
                        scroll: Math.round(scrollY), hash: location.hash});
  document.title = JSON.stringify(state);
}, 100);
</script>"
  "The page the tests load.")

(defvar portal-linux-web--directory nil "The page's directory, for the test that runs.")

(defconst portal-linux-web--absent
  "\\`\\(?:Web views on Linux need WPE WebKit, which is not installed: install \\|This build of Portal has no web views: build it again where WPE WebKit's development files are installed\\)"
  "What a web view says where WPE WebKit or the build's web views are missing.")

(defun portal-linux-web--usable ()
  "Skip the test where this build of Portal has no web views, or WPE WebKit is missing.
Any other failure to open a web view fails the test."
  (portal-view--load)
  (let ((target (condition-case failure (portal--open "web" nil)
                  (error (if (string-match-p portal-linux-web--absent (cadr failure))
                             (ert-skip (format "No web views: %s" (cadr failure)))
                           (signal (car failure) (cdr failure)))))))
    (portal--close target)))

(defmacro portal-linux-web--with (&rest body)
  "Run BODY in a frame of one pane, with neither menu bar nor tool bar.
`portal-linux-web--open' opens pages in it; each is closed after, and the
page's directory deleted."
  (declare (indent 0))
  `(let ((menu menu-bar-mode) (tool tool-bar-mode)
         (before (portal-view-buffers 'web))
         (portal-linux-web--directory (make-temp-file "portal-linux-web-" t)))
     (portal-linux-gui--tool "grim")
     (portal-linux-gui--tool "wtype")
     (portal-linux-web--usable)
     (unwind-protect
         (save-window-excursion
           (menu-bar-mode -1)
           (tool-bar-mode -1)
           (delete-other-windows)
           ,@body)
       (dolist (buffer (append (portal-view-buffers 'web) (portal-view-buffers 'terminal)))
         (unless (memq buffer before)
           (let ((portal-terminal-confirm-kill nil)) (kill-buffer buffer))))
       (portal-linux-gui--pause 0.1)
       (discard-input)
       (setq unread-command-events nil)
       (delete-directory portal-linux-web--directory t)
       (menu-bar-mode (if menu 1 -1))
       (tool-bar-mode (if tool 1 -1)))))

(defun portal-linux-web--file (name text)
  "Write TEXT to NAME in the page's directory, and return its file URL."
  (let ((file (expand-file-name name portal-linux-web--directory)))
    (with-temp-file file (insert text))
    (concat "file://" file)))

(defun portal-linux-web--seen (&optional target)
  "What the page in TARGET last wrote to its title, as a plist, or nil."
  (let ((title (portal-linux-gui--get :title target)))
    (and title (string-prefix-p "{" title)
         (json-parse-string title :object-type 'plist :array-type 'list))))

(defun portal-linux-web--open (&optional url options)
  "Open URL, or the tests' page, in the selected pane, in a new buffer.
The view has OPTIONS besides those `portal-web-open' gives it.  Its pane
is green underneath, and its keymap one of the test's own.  Returns the
view's target once the page has loaded and shows."
  (switch-to-buffer (generate-new-buffer "*portal-linux-web*"))
  (face-remap-add-relative 'default :background portal-linux-gui--pane)
  (let ((target (portal-web--open
                 (or url (portal-linux-web--file "page.html" portal-linux-web--page))
                 options)))
    (use-local-map (make-sparse-keymap))
    (portal-linux-gui--wait (lambda () (portal-linux-gui--get :showing target)))
    (portal-linux-gui--wait (lambda () (not (portal-linux-gui--get :loading target))))
    (unless url
      (portal-linux-gui--wait (lambda () (portal-linux-web--seen target))))
    target))

(defun portal-linux-web--focus (target)
  "Give TARGET the keyboard."
  (let ((portal-linux-gui--target target))
    (portal-linux-gui--focus)))

(defun portal-linux-web--wait-for (target key predicate)
  "Wait for PREDICATE to hold of what the page in TARGET saw of KEY."
  (let (seen)
    (ert-info ((lambda () (format "The page saw: %S" seen)))
      (portal-linux-gui--wait
       (lambda () (funcall predicate (plist-get (setq seen (portal-linux-web--seen target)) key)))))))

(defun portal-linux-web--processes (name)
  "The processes called NAME that descend from this Emacs."
  (let ((parents (make-hash-table)))
    (dolist (pid (list-system-processes))
      (when-let* ((attributes (process-attributes pid)))
        (puthash pid (cons (alist-get 'ppid attributes) (alist-get 'comm attributes))
                 parents)))
    (cl-loop for pid being the hash-keys of parents using (hash-values entry)
             when (and (equal (cdr entry) name)
                       (cl-loop for up = (car entry) then (car (gethash up parents))
                                while (and up (> up 1))
                                thereis (= up (emacs-pid))))
             collect pid)))

;;; The page

(ert-deftest portal-linux-gui-web-page-shows-in-its-pane-and-ends-with-it ()
  :tags '(:gui)
  (portal-linux-web--with
    (let* ((target (portal-linux-web--open))
           (window (selected-window)))
      (should (equal (portal-linux-gui--get :url target)
                     (concat "file://" (expand-file-name "page.html" portal-linux-web--directory))))
      (should (eql (portal-linux-gui--get :memory_frames target) 0))
      (portal-linux-terminal--covers window target)
      ;; Through a split and back.
      (set-window-buffer (split-window-below) (get-buffer-create "*scratch*"))
      (portal-linux-terminal--covers window target)
      (delete-other-windows window)
      (portal-linux-terminal--covers window target)
      ;; WebKit's processes are Emacs's, and go with the view.
      (should (portal-linux-web--processes "WPEWebProcess"))
      (kill-buffer (window-buffer window))
      (should-not (portal--inspect target))
      (portal-linux-gui--wait (lambda () (null (portal-linux-web--processes "WPEWebProcess"))))
      (portal-linux-gui--wait (lambda () (null (portal-linux-web--processes "WPENetworkProcess")))))))

(ert-deftest portal-linux-gui-web-page-outlives-its-web-process ()
  :tags '(:gui)
  (portal-linux-web--with
    (let ((target (portal-linux-web--open)))
      (let ((processes (portal-linux-web--processes "WPEWebProcess")))
        (should (= (length processes) 1))
        (signal-process (car processes) 'KILL))
      (portal-linux-gui--wait (lambda () (portal-linux-gui--get :terminated target)))
      (should (equal (portal-linux-gui--get :error target) "The page's web process stopped."))
      ;; Loading it again brings the page back, in a new process.
      (portal-web-reload)
      (portal-linux-gui--wait (lambda () (not (portal-linux-gui--get :terminated target))))
      (portal-linux-web--wait-for target :frames (lambda (frames) (and frames (> frames 10))))
      (portal-linux-terminal--covers (selected-window) target))))

(ert-deftest portal-linux-gui-web-page-plays-a-file-of-its-directory ()
  :tags '(:gui)
  "A page's media is read by its web process, which WebKit's sandbox shows its directory."
  (portal-linux-web--with
    (let ((clip (expand-file-name "clip.webm" portal-linux-web--directory)))
      (unless (eql 0 (call-process (portal-linux-gui--tool "ffmpeg") nil nil nil
                                   "-loglevel" "error" "-f" "lavfi" "-i"
                                   "testsrc=duration=4:size=320x240:rate=30"
                                   "-c:v" "libvpx" "-y" clip))
        (ert-skip "ffmpeg here makes no VP8"))
      (let ((target (portal-linux-web--open
                     (portal-linux-web--file
                      "video.html"
                      "<!doctype html><video src=clip.webm autoplay muted loop></video>
<script>setInterval(() => { const v = document.querySelector('video');
  document.title = JSON.stringify({time: v.currentTime, error: v.error && v.error.code}); }, 100);
</script>"))))
        (portal-linux-web--wait-for target :time (lambda (time) (and time (> time 1))))
        (should (eq (plist-get (portal-linux-web--seen target) :error) :null))))))

(ert-deftest portal-linux-gui-web-page-moves-to-a-file-of-another-directory ()
  :tags '(:gui)
  "A page loading a file of another directory is a web view made again, while it draws."
  (portal-linux-web--with
    (let ((target (portal-linux-web--open))
          (other (make-temp-file "portal-linux-web-other-" t)))
      (unwind-protect
          (let ((page (expand-file-name "page.html" other)))
            (with-temp-file page (insert portal-linux-web--page))
            ;; Back and forth between the two, the page animating all the while.
            (dolist (url (list (concat "file://" page)
                               (portal-linux-web--file "page.html" portal-linux-web--page)
                               (concat "file://" page)))
              (portal-web-load-url url)
              (portal-linux-gui--wait (lambda () (equal (portal-linux-gui--get :url target) url)))
              (portal-linux-web--wait-for target :frames (lambda (frames) (and frames (> frames 30))))
              (portal-linux-terminal--covers (selected-window) target)))
        (delete-directory other t)))))

(ert-deftest portal-linux-gui-web-page-loads-again-what-it-is-still-loading ()
  :tags '(:gui)
  "Where a load is going is not the document on screen: loading it again loads it."
  (portal-linux-web--with
    (let* ((target (portal-linux-web--open))
           (requests 0)
           ;; A server that takes each request and never answers it.
           (server (make-network-process
                    :name "portal-linux-web-slow" :server t :host "127.0.0.1" :service t
                    :family 'ipv4 :noquery t
                    :log (lambda (_server _client _message) (cl-incf requests))
                    :filter #'ignore)))
      (unwind-protect
          (let ((url (format "http://127.0.0.1:%d/slow" (process-contact server :service))))
            (portal-web-load-url url)
            (portal-linux-gui--wait (lambda () (>= requests 1)))
            (portal-linux-gui--wait (lambda () (portal-linux-gui--get :loading target)))
            (portal-linux-gui--pause 0.3)
            ;; Reloading would load the page on screen again, and ask nothing.
            (portal-web-load-url url)
            (portal-linux-gui--wait (lambda () (>= requests 2)))
            ;; Closed with the load under way, nothing of it runs on.
            (kill-buffer (window-buffer (selected-window)))
            (portal-linux-gui--wait
             (lambda () (null (portal-linux-web--processes "WPEWebProcess")))))
        (delete-process server)))))

;;; Busy Lisp

(ert-deftest portal-linux-gui-web-page-draws-while-lisp-is-busy ()
  :tags '(:gui)
  "WebKit runs on a thread of its own, which busy Lisp and collections leave alone."
  (portal-linux-web--with
    (let ((target (portal-linux-web--open)))
      (portal-linux-terminal--covers (selected-window) target)
      (let ((long (plist-get (portal-linux-web--seen target) :long))
            (before (portal-linux-gui--get :committed target))
            (deadline (+ (float-time) 0.5)))
        ;; Half a second of Lisp, and a collection of a few million conses.
        (while (< (float-time) deadline))
        (let ((garbage (make-list 3000000 nil))) (ignore garbage))
        (garbage-collect)
        (should (> (- (portal-linux-gui--get :committed target) before) 25))
        ;; The page never went 50 ms without an animation frame.
        (portal-linux-gui--pause 0.3)
        (should (= (plist-get (portal-linux-web--seen target) :long) long))))))

(ert-deftest portal-linux-gui-web-page-leaves-a-terminal-its-frames ()
  :tags '(:gui)
  "A terminal under output beside a page shows 60 frames a second, as the page does."
  (portal-linux-web--with
    (let* ((page (portal-linux-web--open))
           (right (split-window-right))
           (terminal (progn
                       (select-window right)
                       (portal-linux-terminal--open))))
      (portal-linux-web--focus terminal)
      (portal-linux-terminal--run terminal "yes")
      (portal-linux-gui--pause 1)
      (let ((terminal-before (portal-linux-gui--get :committed terminal))
            (page-before (portal-linux-gui--get :committed page))
            (start (float-time)))
        (portal-linux-gui--pause 2)
        (let ((seconds (- (float-time) start)))
          (ert-info ((format "Terminal %s, page %s frames in %.2f s"
                             (- (portal-linux-gui--get :committed terminal) terminal-before)
                             (- (portal-linux-gui--get :committed page) page-before) seconds))
            (should (> (/ (- (portal-linux-gui--get :committed terminal) terminal-before) seconds)
                       55))
            (should (> (/ (- (portal-linux-gui--get :committed page) page-before) seconds)
                       55))))))))

;;; Keys

(ert-deftest portal-linux-gui-web-page-takes-text-and-keeps-the-chords-it-uses ()
  :tags '(:gui)
  (portal-linux-web--with
    (let ((target (portal-linux-web--open)))
      (keymap-set (current-local-map) "C-c t" #'portal-linux-gui--mark)
      (portal-linux-web--focus target)
      (portal-linux-web--wait-for target :focus (lambda (focus) (equal focus "field")))
      (portal-linux-gui--type "hello")
      (portal-linux-web--wait-for target :field (lambda (text) (equal text "hello")))
      ;; The input method composes: a dead key and a letter make one character.
      (portal-linux-gui--type "-k" "dead_acute" "-k" "e")
      (portal-linux-web--wait-for target :field (lambda (text) (equal text "helloé")))
      ;; The page uses Control-K: it and the key after it stay with the page.
      (portal-linux-gui--type "-M" "ctrl" "-k" "k" "-m" "ctrl" "-k" "b")
      (portal-linux-web--wait-for target :field (lambda (text) (equal text "helloéb")))
      (should (member "C-k!" (plist-get (portal-linux-web--seen target) :keys)))
      (should-not unread-command-events)
      ;; Reports go to their presses by the time each press was given at.
      (should (portal-linux-gui--get :keys_by_time target))
      ;; It does not use Control-C: that and t are Emacs's.
      (let ((portal-linux-gui--ran nil))
        (portal-linux-gui--type "-M" "ctrl" "-k" "c" "-m" "ctrl" "-k" "t")
        (portal-linux-gui--handoff)
        (should portal-linux-gui--ran))
      (portal-linux-gui--wait (lambda () (portal-linux-gui--get :focused target)))
      (portal-linux-web--wait-for target :keys (lambda (keys) (member "C-c" keys)))
      (should (equal (plist-get (portal-linux-web--seen target) :field) "helloéb")))))

(ert-deftest portal-linux-gui-web-page-answers-an-offer-after-more-presses-than-it-keeps ()
  :tags '(:gui)
  "A busy page given more presses than Portal keeps still answers the offer after them."
  (portal-linux-web--with
    (let ((target (portal-linux-web--open
                   (portal-linux-web--file
                    "many.html"
                    "<!doctype html><title>ready</title><script>
let count = 0;
addEventListener('keydown', (event) => {
  // Busy at the second key, while the rest pile up behind it.
  if (++count === 2) { const end = performance.now() + 400; while (performance.now() < end); }
  if (event.ctrlKey && event.key === 'k') { event.preventDefault(); document.title = 'kept ' + count; }
  else document.title = 'keys ' + count;
});
</script>"))))
      (keymap-set (current-local-map) "C-k" #'portal-linux-gui--mark)
      (portal-linux-web--focus target)
      ;; One key alone first, whose report matches reports to presses by time.
      (portal-linux-gui--type "x")
      (portal-linux-gui--wait (lambda () (portal-linux-gui--get :keys_by_time target)))
      (let ((portal-linux-gui--ran nil))
        (portal-linux-gui--type (make-string 80 ?a) "-M" "ctrl" "-k" "k" "-m" "ctrl")
        (portal-linux-gui--wait
         (lambda () (equal (portal-linux-gui--get :title target) "kept 82")))
        (portal-linux-gui--wait (lambda () (not (portal-linux-gui--get :offering target))))
        (portal-linux-gui--pause 0.3)
        (should-not portal-linux-gui--ran)
        (should-not unread-command-events)))))

(ert-deftest portal-linux-gui-web-page-busy-past-an-offer-answers-only-its-own ()
  :tags '(:gui)
  "A report that comes after its offer gave up settles no later offer of the same chord."
  (portal-linux-web--with
    (let ((target (portal-linux-web--open
                   (portal-linux-web--file
                    "busy.html"
                    "<!doctype html><title>ready</title><script>
let count = 0;
addEventListener('keydown', (event) => {
  if (!event.ctrlKey || event.key !== 'k') return;
  // The first Control-K finds the page busy past the offer's second, and
  // is not used; the second is used.
  if (++count === 1) { const end = performance.now() + 2500; while (performance.now() < end); }
  else event.preventDefault();
  document.title = 'keys ' + count;
});
</script>"))))
      (keymap-set (current-local-map) "C-k" #'portal-linux-gui--mark)
      (portal-linux-web--focus target)
      (let ((portal-linux-gui--ran nil))
        ;; The first: no answer within the second, so it is Emacs's.
        (portal-linux-gui--type "-M" "ctrl" "-k" "k" "-m" "ctrl")
        (portal-linux-gui--handoff)
        (should portal-linux-gui--ran))
      ;; The second, offered while the first's report is still to come,
      ;; which says that one was not used: the second's own report keeps
      ;; it with the page.
      (portal-linux-gui--wait (lambda () (portal-linux-gui--get :focused target)))
      (let ((portal-linux-gui--ran nil))
        (portal-linux-gui--type "-M" "ctrl" "-k" "k" "-m" "ctrl")
        (portal-linux-gui--wait (lambda () (equal (portal-linux-gui--get :title target) "keys 2")))
        (portal-linux-gui--wait (lambda () (not (portal-linux-gui--get :offering target))))
        (portal-linux-gui--pause 0.3)
        (should-not portal-linux-gui--ran)
        (should-not unread-command-events)))))

;;; The pointer

(ert-deftest portal-linux-gui-web-page-takes-the-pointer-and-the-wheel ()
  :tags '(:gui)
  (portal-linux-web--with
    (let* ((target (portal-linux-web--open))
           (window (selected-window))
           (scale (portal-linux-gui--scale)))
      (portal-linux-terminal--covers window target)
      (pcase-let ((`(,left ,top . ,_) (portal-linux-gui--box window)))
        (let ((x (/ left scale)) (y (/ top scale)))
          ;; Over the field, the pointer is a text cursor; over the link, a hand.
          (portal-linux-gui--point 'move (+ x 100) (+ y 60) 'move (+ x 120) (+ y 70))
          (portal-linux-gui--wait (lambda () (equal (portal-linux-gui--get :cursor target) "text")))
          (portal-linux-gui--point 'move (+ x 60) (+ y 225))
          (portal-linux-gui--wait
           (lambda () (equal (portal-linux-gui--get :cursor target) "pointer")))
          ;; A click follows the link, and gives the view the keyboard.
          (portal-linux-gui--point 'click)
          (portal-linux-web--wait-for target :hash (lambda (hash) (equal hash "#clicked")))
          ;; The page's URL is the fragment's, though no document loaded.
          (portal-linux-gui--wait
           (lambda () (string-suffix-p "page.html#clicked" (portal-linux-gui--get :url target))))
          ;; Two clicks are a double click.
          (portal-linux-gui--point 'move (+ x 600) (+ y 400) 'click 'click)
          (portal-linux-web--wait-for target :detail (lambda (detail) (eql detail 2)))
          ;; The page moved itself to page.html?moved; loading the page it
          ;; left loads that, where reloading would keep the query.
          (portal-linux-gui--wait
           (lambda () (string-suffix-p "page.html?moved" (portal-linux-gui--get :url target))))
          (let ((url (concat "file://" (expand-file-name "page.html" portal-linux-web--directory))))
            (portal-web-load-url url)
            (portal-linux-gui--wait (lambda () (equal (portal-linux-gui--get :url target) url)))
            (portal-linux-gui--wait (lambda () (not (portal-linux-gui--get :loading target))))
            (portal-linux-web--wait-for target :frames (lambda (frames) (and frames (> frames 5)))))
          ;; Three notches of the wheel, one an event as a wheel sends them,
          ;; are three of WebKit's steps.
          (portal-linux-gui--point 'scroll 1 'wait 50 'scroll 1 'wait 50 'scroll 1)
          (portal-linux-web--wait-for target :scroll (lambda (scroll) (and scroll (> scroll 0))))
          (portal-linux-gui--pause 0.5)
          (let ((scroll (plist-get (portal-linux-web--seen target) :scroll)))
            (ert-info ((format "Scrolled %s pixels" scroll))
              (should (< 150 scroll 320))))
          (portal-linux-gui--events))))))

;;; The web primitives

(defun portal-linux-web--serve (routes)
  "Serve ROUTES on 127.0.0.1, and return the server process.
Each route is (PATH . RESPONSE): RESPONSE is the text of an HTML page, or a
plist of :type, :headers, a string of header lines, :body, and :hold, a
number of the body's bytes after which the server sends nothing more,
holding the connection open.  The server's `:requests' property lists the
paths asked for, newest first.  `portal-linux-web--stop' ends it."
  (let ((server
         (make-network-process
          :name "portal-linux-web-server" :server t :host "127.0.0.1" :service t
          :family 'ipv4 :noquery t :coding 'binary
          :filter
          (lambda (client text)
            (let ((request (concat (process-get client :request) text)))
              (process-put client :request request)
              (when (and (string-match "\\`GET \\([^ ?]*\\)[^ ]* HTTP" request)
                         (string-search "\r\n\r\n" request))
                (let* ((path (match-string 1 request))
                       (server (process-get client :server))
                       (response (cdr (assoc path (process-get server :routes))))
                       (response (if (stringp response) (list :body response) response))
                       (body (encode-coding-string (or (plist-get response :body) "") 'utf-8)))
                  (process-put server :requests (cons path (process-get server :requests)))
                  (process-send-string
                   client
                   (concat (if response "HTTP/1.1 200 OK\r\n" "HTTP/1.1 404 Not Found\r\n")
                           "Content-Type: " (or (plist-get response :type) "text/html; charset=utf-8")
                           "\r\n" (or (plist-get response :headers) "")
                           (format "Content-Length: %d\r\nConnection: close\r\n\r\n"
                                   (length body))
                           (if-let* ((hold (plist-get response :hold)))
                               (substring body 0 hold)
                             body)))
                  (unless (plist-get response :hold)
                    (process-send-eof client))))))
          :log (lambda (server client _message)
                 (process-put client :server server)
                 (process-put server :clients (cons client (process-get server :clients)))))))
    (process-put server :routes routes)
    server))

(defun portal-linux-web--stop (server)
  "End SERVER and its connections."
  (mapc #'delete-process (process-get server :clients))
  (delete-process server))

(defun portal-linux-web--address (server &optional path)
  "The URL of PATH, or of nothing, on SERVER."
  (format "http://127.0.0.1:%d%s" (process-contact server :service) (or path "")))

(defun portal-linux-web--opened ()
  "The URLs the desktop was asked to open so far, from PORTAL_TEST_BROWSER's file."
  (let ((file (getenv "PORTAL_TEST_BROWSER")))
    (and file (file-exists-p file)
         (with-temp-buffer
           (insert-file-contents file)
           (split-string (buffer-string) "\n" t)))))

(defun portal-linux-web--link-point (window x y)
  "The point X, Y of WINDOW's page, in CSS pixels, on the desktop, as (X Y)."
  (pcase-let ((`(,left ,top . ,_) (portal-linux-gui--box window))
              (scale (portal-linux-gui--scale)))
    (list (+ (/ left scale) x) (+ (/ top scale) y))))

(defun portal-linux-web--click (window x y)
  "Click the point X, Y of WINDOW's page, in CSS pixels, with the desktop's pointer."
  (pcase-let ((`(,px ,py) (portal-linux-web--link-point window x y)))
    (portal-linux-gui--point 'move px py 'click)))

(defconst portal-linux-web--app
  "<!doctype html><meta charset=utf-8><title>{}</title>
<style>
html{background:rgba(255,0,0,var(--portal-view-opacity,1))}
body{margin:0}
a{position:fixed;left:40px;font-size:30px;line-height:40px}
#file{top:20px} #away{top:100px} #window{top:180px}
iframe{position:fixed;left:40px;top:260px;width:300px;height:80px;border:0}
</style>
<a id=file href=\"%s\">A file</a><a id=away href=\"%s\">Away</a>
<a id=window href=\"%s\" target=_blank>A window</a>
<iframe src=\"%s\"></iframe>
<script>
const state = {received: []};
window.portalBridge.receive = (message) => {
  state.received.push(message.word);
  if (message.go) location = message.go;
  return 'ok';
};
portalBridge.postMessage({type: 'hello', word: 'hi', nested: {list: [1, 2]}});
setInterval(() => {
  state.opacity = getComputedStyle(document.documentElement).getPropertyValue('--portal-view-opacity');
  document.title = JSON.stringify(state);
}, 100);
</script>"
  "A hosted app's page, with a link to a file, one to another site, one to
a window and a frame of another site, each a format argument.")

(defconst portal-linux-web--frame
  "<!doctype html><title>frame</title><p>A frame<script>
// Neither reaches the bridge: the frame is of another site.
try { top.portalBridge.postMessage({type: 'frame'}); } catch (error) {}
try { window.webkit.messageHandlers.portal.postMessage(['{\"type\":\"frame\"}', 'frame']); } catch (error) {}
try { window.portalBridge.postMessage({type: 'frame'}); } catch (error) {}
</script>"
  "A frame of another site in the hosted app's page.")

(ert-deftest portal-linux-gui-web-hosted-page-talks-over-the-bridge-and-keeps-to-its-site ()
  :tags '(:gui)
  "A hosted app posts and receives over the bridge, its frames do not, and
it keeps to its own site: a link to a file goes to Emacs, other sites to
the browser, whether a link the user clicked or its script goes there."
  (skip-unless (getenv "PORTAL_TEST_BROWSER"))
  (portal-linux-web--with
    (let* ((other (portal-linux-web--serve
                   `(("/frame.html" . ,portal-linux-web--frame)
                     ("/away.html" . "<title>away</title>")
                     ("/moved.html" . "<title>moved</title>"))))
           (file (portal-linux-web--file "notes.txt" "Notes"))
           (app nil)
           (messages nil)
           (portal-web-bridge-function (lambda (message) (push message messages))))
      (unwind-protect
          (progn
            (setq app (portal-linux-web--serve nil))
            (process-put app :routes
                         `(("/app.html" . ,(format portal-linux-web--app file
                                                   (portal-linux-web--address other "/away.html")
                                                   (portal-linux-web--address app "/window.html")
                                                   (portal-linux-web--address other "/frame.html")))
                           ("/window.html" . "<title>window</title>")))
            (let* ((target (portal-linux-web--open
                            (portal-linux-web--address app "/app.html") '(:hosted t)))
                   (window (selected-window))
                   (url (portal-linux-gui--get :url target)))
              ;; The app's message, as it posted it, and no frame's.
              (portal-linux-gui--wait (lambda () messages))
              (portal-linux-gui--wait
               (lambda () (member "/frame.html" (process-get other :requests))))
              (portal-linux-gui--pause 0.5)
              (should (equal messages '((:type "hello" :word "hi" :nested (:list [1 2])))))
              ;; Emacs's message reaches the app's receive.
              (portal-web-send '(:word "back"))
              (portal-linux-web--wait-for target :received
                                          (lambda (received) (member "back" received)))
              ;; A link to a file is Emacs's to visit.
              (setq unread-command-events nil)
              (portal-linux-web--click window 60 40)
              (portal-linux-gui--wait
               (lambda () (member `(portal-web-follow (,target ,file)) unread-command-events)))
              (setq unread-command-events nil)
              ;; A link to another site opens in the browser, and the app stays.
              (portal-linux-web--click window 60 120)
              (portal-linux-gui--wait
               (lambda () (member (portal-linux-web--address other "/away.html")
                                  (portal-linux-web--opened))))
              ;; So does its script's move there, found as the response comes.
              (portal-web-send `(:word "go" :go ,(portal-linux-web--address other "/moved.html")))
              (portal-linux-gui--wait
               (lambda () (member (portal-linux-web--address other "/moved.html")
                                  (portal-linux-web--opened))))
              (portal-linux-gui--pause 0.3)
              (should (equal (portal-linux-gui--get :url target) url))
              (should-not (portal-linux-gui--get :error target))
              ;; The frame of another site loaded in its frame, not the browser.
              (should-not (cl-find-if (lambda (url) (string-search "frame" url))
                                      (portal-linux-web--opened)))))
        (portal-linux-web--stop other)
        (when app (portal-linux-web--stop app))))))

(ert-deftest portal-linux-gui-web-hosted-page-shows-through-at-its-opacity ()
  :tags '(:gui)
  "A see-through hosted app draws no backing, and learns its opacity, which
its own background takes: Emacs's pane shows through it."
  (portal-linux-web--with
    (let* ((app (portal-linux-web--serve
                 `(("/app.html" . ,(format portal-linux-web--app "#" "#" "#" "about:blank")))))
           (target (portal-linux-web--open (portal-linux-web--address app "/app.html")
                                           '(:hosted t :opacity 0.5)))
           (window (selected-window)))
      (unwind-protect
          (cl-flet ((middle ()
                      (pcase-let ((`(,left ,top ,right ,bottom) (portal-linux-gui--box window)))
                        (portal-linux-gui--pixel (portal-linux-gui--screen)
                                                 (/ (+ left right) 2) (- bottom 40)))))
            (portal-linux-web--wait-for target :opacity (lambda (value) (equal value "0.500")))
            (should-not (portal-linux-gui--get :backing target))
            ;; Half the page's red over the pane's green.
            (portal-linux-gui--pause 0.3)
            (pcase-let ((`(,red ,green ,blue) (middle)))
              (ert-info ((format "Seen %s %s %s" red green blue))
                (should (< 100 red 160))
                (should (< 100 green 160))
                (should (< blue 20))))
            ;; Opaque again: the backing and no property, the red its own.
            (portal--web-opacity 1)
            (portal-linux-web--wait-for target :opacity (lambda (value) (equal value "")))
            (should (portal-linux-gui--get :backing target))
            (portal-linux-gui--pause 0.3)
            (pcase-let ((`(,red ,green ,blue) (middle)))
              (ert-info ((format "Seen %s %s %s" red green blue))
                (should (> red 240))
                (should (< green 20))
                (should (< blue 20)))))
        (portal-linux-web--stop app)))))

(defconst portal-linux-web--words
  "<!doctype html><meta charset=utf-8><title>{}</title>
<style>p{font-size:30px;margin:10px 40px}</style>
<p>An apple a day.<p>Apples and pears.<p>The last APPLE.
<script>
setInterval(() => {
  const selection = getSelection();
  const range = selection.rangeCount && selection.getRangeAt(0);
  document.title = JSON.stringify({
    selected: selection.toString(),
    paragraph: range ? [...document.querySelectorAll('p')].indexOf(
      range.startContainer.parentElement) : -1,
    dark: matchMedia('(prefers-color-scheme: dark)').matches,
    width: innerWidth,
  });
}, 100);
</script>"
  "A page with apples to find, which says what is selected, the appearance
it sees and its width.")

(defun portal-linux-web--find (target text &optional backward case-sensitive action)
  "Find TEXT in TARGET's page, and return its found record's arguments."
  (let* ((found nil)
         (portal-view-record-handlers
          (cons (cons "found" (lambda (&rest arguments) (setq found arguments)))
                portal-view-record-handlers)))
    (portal--web-find target text backward case-sensitive action)
    (portal-linux-gui--wait (lambda () found))
    found))

(ert-deftest portal-linux-gui-web-page-finds-and-counts-its-matches ()
  :tags '(:gui)
  "Finding selects the next match, wrapping, counts them all, and cannot
say which of them is selected."
  (portal-linux-web--with
    (let ((target (portal-linux-web--open (portal-linux-web--file "words.html"
                                                                  portal-linux-web--words))))
      (portal-linux-web--wait-for target :paragraph #'numberp)
      ;; Three matches, ignoring case; the index unknown.
      (pcase-let ((`(,_ ,found ,index ,count ,_ ,wrapped ,_) (portal-linux-web--find target "apple")))
        (should (equal (list found index count wrapped) '("1" "0" "3" "-1"))))
      (portal-linux-web--wait-for target :paragraph (lambda (paragraph) (eql paragraph 0)))
      (should (equal (downcase (plist-get (portal-linux-web--seen target) :selected)) "apple"))
      ;; The next, from the selection, and around the end to the first.
      (portal-linux-web--find target "apple" nil nil 'move)
      (portal-linux-web--wait-for target :paragraph (lambda (paragraph) (eql paragraph 1)))
      (should (equal (nth 3 (portal-linux-web--find target "apple" nil nil 'accept)) "3"))
      (portal-linux-gui--pause 0.3)
      (should (eql (plist-get (portal-linux-web--seen target) :paragraph) 1))
      (portal--web-find target "applex" nil nil 'type)
      (portal--web-find-done target)
      (portal-linux-gui--pause 0.3)
      (should (equal (plist-get (portal-linux-web--seen target) :selected) "Apple"))
      (portal-linux-web--find target "apple")
      (portal-linux-web--wait-for target :paragraph (lambda (paragraph) (eql paragraph 2)))
      (portal-linux-web--find target "apple")
      (portal-linux-web--wait-for target :paragraph (lambda (paragraph) (eql paragraph 0)))
      ;; Backward, around the start to the last.
      (portal-linux-web--find target "apple" t)
      (portal-linux-web--wait-for target :paragraph (lambda (paragraph) (eql paragraph 2)))
      ;; None of what is not there; with case, one match.
      (pcase-let ((`(,_ ,found ,_ ,count . ,_) (portal-linux-web--find target "banana")))
        (should (equal (list found count) '("0" "0"))))
      (pcase-let ((`(,_ ,found ,_ ,count . ,_) (portal-linux-web--find target "APPLE" nil t)))
        (should (equal (list found count) '("1" "1"))))
      (portal-linux-web--wait-for target :selected (lambda (selected) (equal selected "APPLE")))
      ;; A failed refinement restores the selected range.
      (portal-linux-web--find target "APPLEX" nil t 'type)
      (portal-linux-gui--pause 0.3)
      (should (equal (plist-get (portal-linux-web--seen target) :selected) "APPLE"))
      ;; Done finding, the selection stays for the next find.
      (portal--web-find-done target)
      (portal-linux-gui--pause 0.3)
      (should (equal (plist-get (portal-linux-web--seen target) :selected) "APPLE")))))

(ert-deftest portal-linux-gui-web-page-finds-more-than-it-counts ()
  :tags '(:gui)
  "Past the most a page counts, finding says there are more."
  (portal-linux-web--with
    (let ((target (portal-linux-web--open
                   (portal-linux-web--file
                    "many.html"
                    (concat "<!doctype html><title>many</title><p>"
                            (mapconcat #'identity (make-list 1200 "pear") " "))))))
      (pcase-let ((`(,_ ,found ,_ ,count . ,_) (portal-linux-web--find target "pear")))
        (should (equal found "1"))
        (should (equal count "1000+")))
      (should (equal (nth 3 (portal-linux-web--find target "pear" nil nil 'type)) "100+"))
      (should (equal (nth 3 (portal-linux-web--find target "pear" nil nil 'accept)) "1000+")))))

(ert-deftest portal-linux-gui-web-page-shows-its-zoom-and-the-appearance ()
  :tags '(:gui)
  "A page lays itself out again at its site's zoom, and sees the appearance
set last, which is every page's."
  (portal-linux-web--with
    (let ((target (portal-linux-web--open (portal-linux-web--file "words.html"
                                                                  portal-linux-web--words)))
          (appearance portal-web-appearance))
      (unwind-protect
          (progn
            (portal-linux-web--wait-for target :width #'numberp)
            (let ((width (plist-get (portal-linux-web--seen target) :width)))
              ;; A file's page has no host: its site is "".
              (portal--web-zoom "" 200)
              (should (eql (portal-linux-gui--get :zoom target) 200))
              (portal-linux-web--wait-for target :width
                                          (lambda (now) (and now (<= (abs (- (* 2 now) width)) 2))))
              (portal--web-zoom "" 100)
              (portal-linux-web--wait-for target :width (lambda (now) (eql now width))))
            (setq portal-web-appearance 'dark)
            (portal-linux-web--wait-for target :dark (lambda (dark) (eq dark t)))
            (should (eq (portal-linux-gui--get :dark target) t))
            (setq portal-web-appearance 'light)
            (portal-linux-web--wait-for target :dark (lambda (dark) (eq dark :false)))
            (should-not (portal-linux-gui--get :dark target))
            ;; A new page starts in it.
            (setq portal-web-appearance 'dark)
            (let ((second (portal-linux-web--open (portal-linux-web--file
                                                   "second.html" portal-linux-web--words))))
              (portal-linux-web--wait-for second :dark (lambda (dark) (eq dark t)))))
        (setq portal-web-appearance appearance)
        (portal--web-zoom "" 100)))))

(defun portal-linux-web--run (type)
  "Run the queued event of TYPE, once one is queued, as the command loop would."
  (portal-linux-gui--wait (lambda () (assq type unread-command-events)))
  (let ((event (assq type unread-command-events)))
    (setq unread-command-events (delq event unread-command-events))
    (funcall (lookup-key global-map (vector type)) event)))

(ert-deftest portal-linux-gui-web-windows-open-in-their-own-buffers-and-close-themselves ()
  :tags '(:gui)
  "A page's window, by a link to target=_blank or by window.open, is a web
view of its own with its opener, which may close itself; WebKit's
processes end with the last of them."
  (portal-linux-web--with
    (let ((display-buffer-alist nil)
          (opener-url
           (portal-linux-web--file
            "opener.html"
            "<!doctype html><title>Opener</title>
<style>a{position:fixed;left:40px;font-size:30px;line-height:40px}#tab{top:20px}#popup{top:100px}</style>
<a id=tab href=tab.html target=_blank>Tab</a>
<a id=popup href=# onclick=\"window.open('popup.html', 'signin', 'width=400,height=500'); return false\">Popup</a>
<script>addEventListener('message', (e) => { document.title = 'Opener heard ' + e.data; });</script>")))
      (portal-linux-web--file "tab.html" "<title>Tab</title><p>A new tab")
      (portal-linux-web--file
       "popup.html"
       "<title>Popup</title>
<style>a{position:fixed;left:40px;top:20px;font-size:30px;line-height:40px}</style>
<a href=# onclick=\"window.close(); return false\">Close</a><script>
document.title = window.opener ? 'Popup with opener' : 'Popup without opener';
if (window.opener) window.opener.postMessage('hello', '*');
</script>")
      (let* ((opener (portal-linux-web--open opener-url))
             (buffer (current-buffer)))
        (cl-flet ((open-window (y)
                    ;; Clicked in the opener, alone in the frame; the
                    ;; window's buffer is shown beside it, and then alone.
                    (delete-other-windows)
                    (switch-to-buffer buffer)
                    (portal-linux-gui--wait (lambda () (portal-linux-gui--get :showing opener)))
                    (portal-linux-web--click (selected-window) 60 y)
                    (portal-linux-web--run 'portal-web-opened)
                    (should-not (eq (current-buffer) buffer))
                    (should (eq major-mode 'portal-web-mode))
                    (delete-other-windows)
                    (current-buffer)))
          ;; A link to target=_blank: a buffer of its own, named after its page.
          (let* ((tab (open-window 40))
                 (target (buffer-local-value 'portal-view--target tab)))
            (portal-linux-gui--wait (lambda () (equal (portal-linux-gui--get :title target) "Tab")))
            (portal-linux-gui--wait (lambda () (equal (buffer-name tab) "*portal: tab.html*")))
            ;; Closing it from Emacs leaves the process it shares with its
            ;; opener alone.
            (kill-buffer tab)
            (portal-linux-gui--pause 0.5)
            (should-not (portal-linux-gui--get :terminated opener)))
          ;; window.open: the window has its opener, which hears from it.
          (let* ((popup (open-window 120))
                 (target (buffer-local-value 'portal-view--target popup)))
            (portal-linux-gui--wait
             (lambda () (equal (portal-linux-gui--get :title target) "Popup with opener")))
            (portal-linux-gui--wait
             (lambda () (equal (portal-linux-gui--get :title opener) "Opener heard hello")))
            ;; It closes itself, and its buffer goes.
            (portal-linux-gui--wait (lambda () (portal-linux-gui--get :showing target)))
            (portal-linux-web--click (selected-window) 60 40)
            (portal-linux-web--run 'portal-web-closed)
            (should-not (buffer-live-p popup))
            (should-not (portal--inspect target)))
          ;; The opener lives on, and its process ends with it.
          (should-not (portal-linux-gui--get :terminated opener))
          (kill-buffer buffer)
          (portal-linux-gui--wait
           (lambda () (null (portal-linux-web--processes "WPEWebProcess")))))))))

(ert-deftest portal-linux-gui-web-window-asked-while-emacs-waits-on-webkit ()
  :tags '(:gui)
  "WebKit's thread waits on Emacs's for a window, which may be waiting on
WebKit's, opening or closing another view: the window is then refused,
and neither waits for ever."
  (portal-linux-web--with
    (let* ((display-buffer-alist nil)
           (target (portal-linux-web--open
                    (portal-linux-web--file
                     "opener.html"
                     "<!doctype html><title>{}</title>
<style>a{position:fixed;left:0;top:0;width:100%;height:100%;font-size:30px}</style>
<a href=# onclick=\"setTimeout(() => { state.asked++;
 if (window.open('about:blank', '_blank')) state.opened++; else state.refused++; }, 300);
 return false\">Open</a>
<script>const state = {asked: 0, opened: 0, refused: 0};
setInterval(() => { document.title = JSON.stringify(state); }, 50);</script>")))
           (window (selected-window))
           (clicks 12))
      (portal-linux-gui--wait (lambda () (portal-linux-web--seen target)))
      (dotimes (_ clicks)
        (portal-linux-web--click window 200 200)
        ;; The click reaches the page, which asks for its window 300 ms
        ;; later, while Emacs's thread does nothing but wait on WebKit's,
        ;; again and again: only such a wait can answer it.
        (portal-linux-gui--pause 0.1)
        (let ((deadline (+ (float-time) 0.5)))
          (while (< (float-time) deadline)
            (portal--close (portal--open "web" nil))))
        (portal-linux-gui--pause 0.1))
      (portal-linux-web--wait-for target :asked (lambda (asked) (eql asked clicks)))
      (let ((seen (portal-linux-web--seen target)))
        (message "Windows opened %s, refused %s" (plist-get seen :opened) (plist-get seen :refused))
        (should (= (+ (plist-get seen :opened) (plist-get seen :refused)) clicks)))
      ;; Each window opened is a view Emacs hears of.
      (while (assq 'portal-web-opened unread-command-events)
        (portal-linux-web--run 'portal-web-opened))
      (should (= (1- (length (portal-view-buffers 'web)))
                 (plist-get (portal-linux-web--seen target) :opened))))))

(ert-deftest portal-linux-gui-web-page-downloads-where-emacs-says ()
  :tags '(:gui)
  "A link to download, and a response the server marks as an attachment,
download into the directory Lisp chose, each under a new name; one still
running when its page closes is cancelled, and leaves no file."
  (portal-linux-web--with
    (let* ((directory (make-temp-file "portal-linux-web-downloads-" t))
           (portal-web-download-directory directory)
           (server (portal-linux-web--serve
                    `(("/page.html" . "<!doctype html><title>links</title>
<style>a{position:fixed;left:40px;font-size:30px;line-height:40px}#one{top:20px}#two{top:100px}#slow{top:180px}</style>
<a id=one href=/one.txt download=first.txt>One</a>
<a id=two href=/two.bin>Two</a>
<a id=slow href=/slow.bin>Slow</a>")
                      ("/one.txt" :type "text/plain" :body "First")
                      ("/two.bin" :type "text/plain"
                       :headers "Content-Disposition: attachment; filename=\"second.txt\"\r\n"
                       :body "Second")
                      ("/slow.bin" :type "application/octet-stream" :body ,(make-string 200000 ?x)
                       :hold 1000))))
           (said nil))
      (unwind-protect
          (cl-letf* ((message (symbol-function 'message))
                     ((symbol-function 'message)
                      (lambda (format &rest arguments)
                        (when format (push (apply #'format-message format arguments) said))
                        (apply message format arguments))))
            (portal--web-download-directory directory)
            (let* ((target (portal-linux-web--open (portal-linux-web--address server "/page.html")))
                   (window (selected-window))
                   (url (portal-linux-gui--get :url target)))
              (cl-flet ((saved (name text)
                          (let ((file (expand-file-name name directory)))
                            (portal-linux-gui--wait
                             (lambda () (and (file-exists-p file)
                                             (equal (with-temp-buffer
                                                      (insert-file-contents file)
                                                      (buffer-string))
                                                    text))))
                            (portal-linux-gui--wait
                             (lambda () (member (format "Downloaded %s" (abbreviate-file-name file))
                                                said))))))
                (portal-linux-web--click window 60 40)
                (saved "first.txt" "First")
                (portal-linux-web--click window 60 120)
                (saved "second.txt" "Second")
                ;; The same again: a new name.
                (portal-linux-web--click window 60 40)
                (saved "first (1).txt" "First"))
              ;; The page stayed where it was.
              (should (equal (portal-linux-gui--get :url target) url))
              ;; One that never ends, cancelled with its page.
              (portal-linux-web--click window 60 200)
              (portal-linux-gui--wait
               (lambda () (member (format "Downloading %s..."
                                          (abbreviate-file-name
                                           (expand-file-name "slow.bin" directory)))
                                  said)))
              (portal-linux-gui--pause 0.5)
              (kill-buffer (window-buffer window))
              (portal-linux-gui--pause 1)
              (should (equal (sort (directory-files directory nil "\\`[^.]") #'string<)
                             '("first (1).txt" "first.txt" "second.txt")))))
        (portal-linux-web--stop server)
        (delete-directory directory t)))))

(ert-deftest portal-linux-gui-web-hosted-page-downloads-what-it-makes ()
  :tags '(:gui)
  "A hosted app's link to download what it made, a blob of its own, downloads
it, from the document or made and clicked out of it, rather than leaving
the app for the browser."
  (skip-unless (getenv "PORTAL_TEST_BROWSER"))
  (portal-linux-web--with
    (let* ((directory (make-temp-file "portal-linux-web-downloads-" t))
           (portal-web-download-directory directory)
           (server (portal-linux-web--serve
                    `(("/app.html" . "<!doctype html><title>app</title>
<style>#link,#made{position:fixed;left:40px;font-size:30px;line-height:40px}
#link{top:20px}#made{top:100px}</style>
<a id=link download=linked.txt>Linked</a><span id=made>Made</span>
<script>
const url = (text) => URL.createObjectURL(new Blob([text], {type: 'text/plain'}));
link.href = url('Linked');
made.onclick = () => {
  const anchor = document.createElement('a');
  anchor.download = 'made.txt';
  anchor.href = url('Made');
  anchor.click();
};
</script>")))))
      (unwind-protect
          (progn
            (portal--web-download-directory directory)
            (let* ((before (portal-linux-web--opened))
                   (target (portal-linux-web--open (portal-linux-web--address server "/app.html")
                                                   '(:hosted t)))
                   (window (selected-window))
                   (url (portal-linux-gui--get :url target)))
              (cl-flet ((saved (name text)
                          (let ((file (expand-file-name name directory)))
                            (portal-linux-gui--wait
                             (lambda () (and (file-exists-p file)
                                             (equal (with-temp-buffer
                                                      (insert-file-contents file)
                                                      (buffer-string))
                                                    text)))))))
                (portal-linux-web--click window 60 40)
                (saved "linked.txt" "Linked")
                (portal-linux-web--click window 60 120)
                (saved "made.txt" "Made"))
              (portal-linux-gui--pause 0.3)
              (should (equal (portal-linux-web--opened) before))
              (should (equal (portal-linux-gui--get :url target) url))))
        (portal-linux-web--stop server)
        (delete-directory directory t)))))

(ert-deftest portal-linux-gui-web-page-says-what-linux-lacks ()
  :tags '(:gui)
  "Printing fails, saying so; a message for a page that cannot receive it
fails as it is sent.  A page's camera and microphone are asked about:
`portal-linux-gui-web-page-asks-for-the-camera-and-microphone'."
  (portal-linux-web--with
    (let ((target (portal-linux-web--open
                   (portal-linux-web--file "lacks.html" "<!doctype html><title>lacks</title>"))))
      (should (string-match-p "cannot print a page on Linux: WPE WebKit"
                              (cadr (should-error (portal--web-print target nil)))))
      (should (string-match-p "cannot print a page on Linux"
                              (cadr (should-error (portal--web-print target "/tmp/page.pdf")))))
      (should (string-match-p "not a hosted app"
                              (cadr (should-error (portal--web-send target "{}"))))))))

;;; Hosted apps on the app host

(ert-deftest portal-linux-gui-web-hosted-apps-run-on-the-app-host ()
  :tags '(:gui)
  "A Markdown preview and a drawing run on the app host the build made,
the drawing saved over the bridge."
  (skip-unless (file-executable-p (portal-server-program-file)))
  (require 'portal-excalidraw)
  (portal-linux-web--with
    (let ((readme (expand-file-name "README.md" portal-linux-web--directory))
          (file (expand-file-name "drawing.excalidraw" portal-linux-web--directory))
          (display-buffer-alist nil)
          document)
      (unwind-protect
          (progn
            (with-temp-file readme (insert "# Read me\n\nA preview.\n"))
            (portal-render-markdown readme)
            (let ((target (portal-view-target)))
              (portal-linux-gui--wait
               (lambda () (equal (portal-linux-gui--get :title target) "README.md")))
              (should (string-prefix-p (portal-server-url) (portal-linux-gui--get :url target))))
            (delete-other-windows)
            (find-file file)
            (setq document (current-buffer))
            (should (eq major-mode 'portal-excalidraw-mode))
            (portal-linux-gui--wait (lambda () (buffer-local-value 'portal-excalidraw--ready document)))
            (portal-excalidraw-save)
            (should (file-exists-p file))
            (should-not (buffer-modified-p))
            (should (equal (plist-get (json-parse-string
                                       (with-temp-buffer (insert-file-contents file) (buffer-string))
                                       :object-type 'plist)
                                      :type)
                           "excalidraw")))
        (when (buffer-live-p document)
          (with-current-buffer document
            (portal-excalidraw--close)
            (set-buffer-modified-p nil)
            (kill-buffer document)))
        (portal-stop-server)))))


;;; What a toolkit would draw

(defconst portal-linux-web--asking-page
  "<!doctype html><meta charset=utf-8><title>{}</title>
<style>
html,body{margin:0;background:#f98128;font-size:30px}
#field{position:fixed;left:40px;top:40px;width:400px;height:60px;font-size:30px}
#choice{position:fixed;left:40px;top:160px;width:300px;height:60px;font-size:30px}
#link{position:fixed;left:40px;top:280px;font-size:40px}
#own{position:fixed;left:500px;top:160px;width:200px;height:200px;background:#0a0;
     cursor:url(data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAABAAAAAQCAYAAAAf8/9hAAAAGElEQVR4nGNgYPj/nzI8asCoAaMGDBMDADKm/hDlteSrAAAAAElFTkSuQmCC) 3 5, auto}
#files{position:fixed;left:-1000px}
</style>
<input id=field spellcheck=false value=\"Copy me\">
<select id=choice><option value=one>One</option>
<optgroup label=Later><option value=two>Two</option><option value=three disabled>Three</option>
</optgroup></select>
<a id=link href=\"linked.html\">A link</a><div id=own></div>
<input id=files type=file multiple>
<script>
const state = {answers: [], keys: []};
const say = (answer) => state.answers.push(answer);
choice.addEventListener('change', () => say('select:' + choice.value));
files.addEventListener('change', () => say('files:' + [...files.files].map(f => f.name).join(',')));
files.addEventListener('cancel', () => say('files:cancelled'));
addEventListener('mousedown', () => { state.clicks = (state.clicks || 0) + 1; });
addEventListener('keydown', async (event) => {
  state.keys.push(event.key + ' ' + event.code);
  state.keys = state.keys.slice(-20);
  if (document.activeElement === field) return;
  switch (event.key) {
  case 'a': alert('Hello,\\nthere'); say('alert'); break;
  case 'c': say('confirm:' + confirm('Sure?')); break;
  case 'p': say('prompt:' + prompt('Name?', 'Ada')); break;
  case 'f': files.click(); break;
  case 'l':
    addEventListener('beforeunload', (e) => { e.preventDefault(); e.returnValue = 'Unsaved'; });
    say('leaving');
    break;
  case 'm':
    try {
      const stream = await navigator.mediaDevices.getUserMedia({audio: true, video: true});
      stream.getTracks().forEach((track) => track.stop());
      say('media:granted');
    } catch (error) { say('media:' + error.name); }
    break;
  case 'y': field.select(); say('copy:' + document.execCommand('copy')); field.blur(); break;
  }
});
setInterval(() => {
  Object.assign(state, {field: field.value, focus: document.activeElement.id});
  document.title = JSON.stringify(state);
}, 100);
</script>"
  "A page that asks what a toolkit would draw, as its keys and clicks say.")

(defvar portal-linux-web--asked nil
  "What the questions answered by `portal-linux-web--answer' asked, newest first:
each prompt, and for a choice the choices offered after it.")

(defun portal-linux-web--answer (target &rest replies)
  "Wait for the page in TARGET to ask a question, and answer it with REPLIES.
Each minibuffer function the question calls returns the next reply, or
quits for `quit'.  Returns the question's message."
  (let (seen)
    (ert-info ((lambda () (format "Asked nothing; the page saw %S" seen)))
      (portal-linux-gui--wait (lambda ()
                                (setq seen (portal-linux-web--seen target))
                                (assoc target portal-web--questions)))))
  (setq unread-command-events
        (seq-remove (lambda (event) (eq (car-safe event) 'portal-web-ask))
                    unread-command-events))
  (let ((message (cdr (assoc target portal-web--questions)))
        (reply (lambda (prompt &rest _)
                 (push prompt portal-linux-web--asked)
                 (let ((next (pop replies)))
                   (if (eq next 'quit) (signal 'quit nil) next)))))
    (cl-letf (((symbol-function 'y-or-n-p) reply)
              ((symbol-function 'read-string) reply)
              ((symbol-function 'read-char-from-minibuffer) reply)
              ((symbol-function 'read-file-name) reply)
              ((symbol-function 'completing-read)
               (lambda (prompt collection &rest _)
                 (push (all-completions "" collection) portal-linux-web--asked)
                 (funcall reply prompt))))
      (portal-web--ask-next))
    message))

(defun portal-linux-web--answers (target)
  "What the page in TARGET said of its questions' answers, oldest first."
  (plist-get (portal-linux-web--seen target) :answers))

(defun portal-linux-web--open-asking ()
  "Open the asking page and give it the keyboard, its field not focused."
  (let ((target (portal-linux-web--open
                 (portal-linux-web--file "asking.html" portal-linux-web--asking-page))))
    (portal-linux-gui--wait (lambda () (portal-linux-web--seen target)))
    (portal-linux-web--focus target)
    target))

(ert-deftest portal-linux-gui-web-page-asks-its-dialogs-in-the-minibuffer ()
  :tags '(:gui)
  (let ((step "opening the page"))
   (ert-info ((lambda () (format "At: %s" step)))
  (portal-linux-web--with
    (let* ((target (portal-linux-web--open-asking))
           (box (portal-linux-gui--box (selected-window)))
           (scale (portal-linux-gui--scale))
           (portal-linux-web--asked nil))
      (setq step "An alert waits for RET, and says who speaks.")
      (portal-linux-gui--type "a")
      (should (equal (plist-get (portal-linux-web--answer target ?\r) :kind) "alert"))
      (should (equal (car portal-linux-web--asked) "This page says: Hello,\nthere (RET) "))
      (portal-linux-web--wait-for target :answers (lambda (answers) (member "alert" answers)))
      (setq step "Confirm is y or n, and quitting is Cancel.")
      (portal-linux-gui--type "c")
      (portal-linux-web--answer target t)
      (portal-linux-web--wait-for target :answers (lambda (a) (member "confirm:true" a)))
      (portal-linux-gui--type "c")
      (portal-linux-web--answer target 'quit)
      (portal-linux-web--wait-for target :answers (lambda (a) (member "confirm:false" a)))
      (setq step "A prompt's text, or null when quit.")
      (portal-linux-gui--type "p")
      (should (equal (plist-get (portal-linux-web--answer target "Grace") :text) "Ada"))
      (portal-linux-web--wait-for target :answers (lambda (a) (member "prompt:Grace" a)))
      (portal-linux-gui--type "p")
      (portal-linux-web--answer target 'quit)
      (portal-linux-web--wait-for target :answers (lambda (a) (member "prompt:null" a)))
      (setq step "Asked in the minibuffer itself, typed into, its default editable; and")
      ;; the view gets the keyboard back.
      (portal-linux-gui--type "p")
      (ert-info ("The real prompt")
        (portal-linux-gui--wait (lambda () (assoc target portal-web--questions))))
      (start-process "portal-linux-web-type" nil "sh" "-c"
                     "sleep 0.5; wtype ' Lovelace'; wtype -k Return")
      (portal-web--ask-next)
      (portal-linux-web--wait-for target :answers (lambda (a) (member "prompt:Ada Lovelace" a)))
      (ert-info ("The view's keyboard back")
        (portal-linux-gui--wait (lambda () (portal-linux-gui--get :focused target))))
      (setq step "Leaving a page that asks first: staying keeps it, leaving reloads it.")
      ;; WebKit asks only once the page has been clicked: keys do not count.
      (portal-linux-gui--type "l")
      (portal-linux-web--wait-for target :answers (lambda (a) (member "leaving" a)))
      (pcase-let ((`(,left ,top . ,_) box))
        (portal-linux-gui--point 'move (+ (/ left scale) 300) (+ (/ top scale) 400)
                                 'move (+ (/ left scale) 600) (+ (/ top scale) 500) 'click))
      (portal-linux-web--wait-for target :clicks (lambda (clicks) (and clicks (> clicks 0))))
      (portal-web-reload)
      (should (equal (plist-get (portal-linux-web--answer target nil) :kind) "leave"))
      (portal-linux-gui--pause 0.5)
      (should (member "leaving" (portal-linux-web--answers target)))
      (portal-web-reload)
      (portal-linux-web--answer target t)
      (portal-linux-web--wait-for target :answers (lambda (a) (null a)))
      (should-not portal-web--questions))))))

(ert-deftest portal-linux-gui-web-page-asks-only-once-shown ()
  :tags '(:gui)
  (portal-linux-web--with
    (let* ((target (portal-linux-web--open-asking))
           (page (current-buffer)))
      (portal-linux-gui--type "a")
      (portal-linux-gui--wait (lambda () (assoc target portal-web--questions)))
      ;; Hidden, the page's question waits.
      (switch-to-buffer (get-buffer-create "*scratch*"))
      (should-not (portal-web--askable))
      (switch-to-buffer page)
      (should (portal-web--askable))
      ;; Closing the page drops its question, answered as the view goes.
      (kill-buffer page)
      (should-not (portal-web--askable))
      (should-not portal-web--questions))))

(ert-deftest portal-linux-gui-web-page-chooses-from-its-menus ()
  :tags '(:gui)
  (portal-linux-web--with
    (let* ((target (portal-linux-web--open-asking))
           (window (selected-window))
           (scale (portal-linux-gui--scale))
           (linked (portal-linux-web--file "linked.html" "<title>Linked</title>"))
           (portal-linux-web--asked nil))
      (pcase-let ((`(,left ,top . ,_) (portal-linux-gui--box window)))
        (let ((x (/ left scale)) (y (/ top scale)))
          ;; A <select>'s menu: its options in order, a group's under its
          ;; label, the disabled left out, the selected the default.
          (portal-linux-gui--point 'move (+ x 100) (+ y 190) 'click)
          (let ((message (portal-linux-web--answer target "Later: Two")))
            (should (equal (plist-get message :kind) "select")))
          (should (equal (car portal-linux-web--asked) "Choose (default One): "))
          (should (equal (cadr portal-linux-web--asked) '("One" "Later: Two")))
          (portal-linux-web--wait-for target :answers (lambda (a) (member "select:two" a)))
          ;; A menu WebKit closes, as its page goes, is not asked: and a
          ;; context menu that a newer one replaced.
          (portal-linux-gui--point 'move (+ x 120) (+ y 190) 'click)
          (portal-linux-gui--wait (lambda () (assoc target portal-web--questions)))
          (setq unread-command-events nil)
          (portal-web-reload)
          (portal-linux-gui--wait (lambda () (not (assoc target portal-web--questions))))
          (portal-linux-web--wait-for target :answers #'null)
          (portal-linux-gui--wait (lambda () (not (portal-linux-gui--get :loading target))))
          (portal-linux-gui--point 'move (+ x 600) (+ y 500) 'click 273 'wait 100 'click 273)
          (portal-linux-gui--wait
           (lambda () (= 1 (seq-count (lambda (question) (equal (car question) target))
                                      portal-web--questions))))
          (portal-linux-gui--pause 0.3)
          (should (= 1 (seq-count (lambda (question) (equal (car question) target))
                                  portal-web--questions)))
          (portal-linux-web--answer target 'quit)
          ;; Closed after the choice, the menu opens again.
          (portal-linux-gui--point 'move (+ x 120) (+ y 190) 'click)
          (portal-linux-web--answer target "Later: Two")
          (portal-linux-web--wait-for target :answers (lambda (a) (member "select:two" a)))
          (portal-linux-gui--point 'move (+ x 100) (+ y 190) 'click)
          (portal-linux-web--answer target "One")
          (portal-linux-web--wait-for target :answers (lambda (a) (member "select:one" a)))
;; The context menu of a link copies its address to Emacs's
          ;; clipboard, and downloads it where Emacs says; it opens no new
          ;; window, whose web process WebKit would make its own.
          (gui-set-selection 'CLIPBOARD "before")
          (portal-linux-gui--point 'move (+ x 60) (+ y 300) 'click 273)
          (portal-linux-web--answer target "Copy Link")
          (should (member "Copy Link" (cadr portal-linux-web--asked)))
          (should-not (member "Open Link in New Window" (cadr portal-linux-web--asked)))
          (should-not (member "Inspect Element" (cadr portal-linux-web--asked)))
          (portal-linux-gui--wait
           (lambda () (equal (gui-get-selection 'CLIPBOARD 'UTF8_STRING) linked)))
          (let ((directory (make-temp-file "portal-linux-web-downloads-" t)))
            (unwind-protect
                (progn
                  (portal--web-download-directory directory)
                  (portal-linux-gui--point 'click 273)
                  (portal-linux-web--answer target "Download Linked File")
                  (portal-linux-gui--wait
                   (lambda () (file-exists-p (expand-file-name "linked.html" directory)))))
              (portal--web-download-directory
               (expand-file-name portal-web-download-directory))
              (delete-directory directory t)))
          ;; Quitting a menu chooses nothing; a later one is asked.
          (portal-linux-gui--point 'move (+ x 600) (+ y 500) 'click 273)
          (portal-linux-web--answer target 'quit)
          (should (member "Reload" (cadr portal-linux-web--asked)))
          (portal-linux-gui--point 'click 273)
          (portal-linux-web--answer target "Reload")
          (portal-linux-web--wait-for target :answers (lambda (a) (null a))))))))

(ert-deftest portal-linux-gui-web-page-shares-emacs-clipboard ()
  :tags '(:gui)
  (portal-linux-web--with
    (let ((target (portal-linux-web--open-asking))
          (window (selected-window))
          (scale (portal-linux-gui--scale)))
      ;; What the page copies is Emacs's to yank, and other programs'.
      (portal-linux-gui--type "y")
      (portal-linux-web--wait-for target :answers (lambda (a) (member "copy:true" a)))
      (portal-linux-gui--wait (lambda () (equal (car kill-ring) "Copy me")))
      (should (string-prefix-p "Copy me" (portal-linux-terminal--clipboard)))
      ;; What Emacs killed is the page's to paste, by its context menu.
      (gui-set-selection 'CLIPBOARD "from Emacs")
      (portal-linux-gui--pause 0.3)
      (pcase-let ((`(,left ,top . ,_) (portal-linux-gui--box window)))
        (let ((x (/ left scale)) (y (/ top scale)))
          (portal-linux-gui--point 'move (+ x 100) (+ y 70) 'click)
          (portal-linux-web--wait-for target :focus (lambda (focus) (equal focus "field")))
          (portal-linux-gui--point 'click 273)
          (portal-linux-web--answer target "Paste")
          (portal-linux-web--wait-for target :field
                                      (lambda (text) (and text (string-search "from Emacs" text))))
          ;; Another program's, too.
          (portal-linux-terminal--set-clipboard "from elsewhere")
          (portal-linux-gui--pause 0.3)
          (portal-linux-gui--point 'click 273)
          (portal-linux-web--answer target "Paste")
          (portal-linux-web--wait-for target :field
                                      (lambda (text)
                                        (and text (string-search "from elsewhere" text))))
          ;; A clipboard cleared, or holding no text, pastes nothing, not
          ;; the text it held before: cleared after Emacs's text too.
          (let ((before (plist-get (portal-linux-web--seen target) :field)))
            (dolist (clear (list (lambda () (portal-linux-terminal--set-clipboard nil))
                                 (lambda ()
                                   (gui-set-selection 'CLIPBOARD "from Emacs again")
                                   (portal-linux-gui--pause 0.3)
                                   (portal-linux-terminal--set-clipboard nil)
                                   ;; Emacs hears it lost the clipboard when it
                                   ;; next reads its events, later while busy.
                                   (portal-linux-gui--wait
                                    (lambda () (not (gui-backend-selection-owner-p 'CLIPBOARD)))))
                                 (lambda ()
                                   (should (eql 0 (call-process-shell-command
                                                   "printf '\\211PNG' | wl-copy --type image/png"))))))
              (funcall clear)
              (portal-linux-gui--pause 0.3)
              (portal-linux-gui--point 'click 273)
              (portal-linux-web--answer target "Paste")
              (portal-linux-gui--pause 0.5)
              (should (equal (plist-get (portal-linux-web--seen target) :field) before)))))))))

(ert-deftest portal-linux-gui-web-page-chooses-files-by-name ()
  :tags '(:gui)
  (portal-linux-web--with
    (let ((target (portal-linux-web--open-asking))
          (one (expand-file-name "one.txt" portal-linux-web--directory))
          (two (expand-file-name "two.txt" portal-linux-web--directory))
          (portal-linux-web--asked nil))
      (dolist (file (list one two)) (with-temp-file file (insert "text")))
      ;; Several files, until a directory ends them; the same one once.
      (portal-linux-gui--type "f")
      (should (eq (plist-get (portal-linux-web--answer target one two one
                                                       portal-linux-web--directory)
                             :multiple)
                  t))
      (portal-linux-web--wait-for target :answers
                                  (lambda (a) (member "files:one.txt,two.txt" a)))
      ;; None chosen is a cancel.
      (portal-linux-gui--type "f")
      (portal-linux-web--answer target 'quit)
      (portal-linux-web--wait-for target :answers (lambda (a) (member "files:cancelled" a))))))

(ert-deftest portal-linux-gui-web-page-asks-for-the-camera-and-microphone ()
  :tags '(:gui)
  "The core's rules decide on a page's devices, and the user when they ask.
The page has WebKit's stand-ins for the devices, as linux-gui.sh asks."
  (skip-unless (getenv "PORTAL_TEST_WEB_MOCK_CAPTURE"))
  (portal-linux-web--with
    (let ((target (portal-linux-web--open-asking))
          (portal-linux-web--asked nil))
      (portal-linux-gui--type "m")
      (let ((message (portal-linux-web--answer target nil)))
        (should (equal (plist-get message :kind) "media"))
        (should (eq (plist-get message :camera) t))
        (should (eq (plist-get message :microphone) t)))
      (should (equal (car portal-linux-web--asked)
                     "Allow this page to use your camera and microphone? It may use it again until Emacs quits. "))
      (portal-linux-web--wait-for target :answers (lambda (a) (member "media:NotAllowedError" a)))
      (portal-linux-gui--type "m")
      (portal-linux-web--answer target t)
      (portal-linux-web--wait-for target :answers (lambda (a) (member "media:granted" a)))
      ;; Granted, the page is not asked again until Emacs quits.
      (portal-linux-gui--type "m")
      (portal-linux-web--wait-for target :answers
                                  (lambda (a) (= 2 (cl-count "media:granted" a :test #'equal))))
      (should-not portal-web--questions))))

(ert-deftest portal-linux-gui-web-page-shows-its-own-cursor ()
  :tags '(:gui)
  "A page's CSS cursor image is the pointer over it.
Where WPE WebKit gives the image no pixels, as 2.54's release build does,
reading them inside an assertion it compiles away, the pointer keeps its
shape: that is all this WebKit lets the test see."
  (portal-linux-web--with
    (let ((target (portal-linux-web--open-asking))
          (window (selected-window))
          (scale (portal-linux-gui--scale)))
      (pcase-let ((`(,left ,top . ,_) (portal-linux-gui--box window)))
        (let ((x (/ left scale)) (y (/ top scale)))
          (portal-linux-gui--point 'move (+ x 600) (+ y 260) 'move (+ x 610) (+ y 270))
          (portal-linux-gui--wait
           (lambda () (or (equal (portal-linux-gui--get :cursor target) "image")
                          (> (portal-linux-gui--get :empty_cursors target) 0))))
          (unless (equal (portal-linux-gui--get :cursor target) "image")
            (should-not (portal-linux-gui--get :cursor target)))
          ;; Off it, a named shape again.
          (portal-linux-gui--point 'move (+ x 100) (+ y 70))
          (portal-linux-gui--wait
           (lambda () (equal (portal-linux-gui--get :cursor target) "text"))))))))

(ert-deftest portal-linux-gui-web-page-sees-keys-as-a-browser-does ()
  :tags '(:gui)
  (portal-linux-web--with
    (let ((target (portal-linux-web--open-asking))
          (layout (lambda (name)
                    (should (equal (string-trim
                                    (with-output-to-string
                                      (call-process "hyprctl" nil standard-output nil "eval"
                                                    (format "hl.config({input = {kb_layout = '%s'}})"
                                                            name))))
                                   "ok")))))
      (portal-linux-gui--point 'move 0 0)
      ;; A dead key is Dead, and the key after it the character composed.
      (portal-linux-gui--type "-k" "dead_acute" "-k" "e")
      ;; wtype's own keymap makes the code: only the key is the layout's.
      (portal-linux-web--wait-for target :keys
                                  (lambda (keys)
                                    (seq-some (lambda (key) (string-prefix-p "é " key)) keys)))
      (should (seq-some (lambda (key) (string-prefix-p "Dead " key))
                        (plist-get (portal-linux-web--seen target) :keys)))
      ;; A key's code is where it is, and its key what the layout makes it:
      ;; WPE's own keymap plays no part.  Typed by the compositor, as a
      ;; keyboard would, on a German layout.
      (unwind-protect
          (progn
            (funcall layout "de")
            (dolist (key '("z" "odiaeresis"))
              (should (equal (string-trim
                              (with-output-to-string
                                (call-process "hyprctl" nil standard-output nil "eval"
                                              (format "hl.dispatch(hl.dsp.send_shortcut({mods = '', key = '%s', window = 'activewindow'}))"
                                                      key))))
                             "ok")))
            (portal-linux-web--wait-for target :keys (lambda (keys) (member "z KeyY" keys)))
            (portal-linux-web--wait-for target :keys
                                        (lambda (keys) (member "ö Semicolon" keys))))
        (funcall layout "us")))))

;;; Memory frames

(ert-deftest portal-linux-web-memory-page-draws-in-memory ()
  :tags '(:gui)
  "Where WebKit is told of no GPU, a page draws in memory, which the presenter shows.
Run alone by test/linux-gui.sh, in an Emacs with PORTAL_TEST_WEB_MEMORY set:
only the first page of a process decides."
  (skip-unless (getenv "PORTAL_TEST_WEB_MEMORY"))
  (portal-linux-web--with
    (let ((target (portal-linux-web--open)))
      (portal-linux-terminal--covers (selected-window) target)
      (should (> (portal-linux-gui--get :memory_frames target) 10))
      (should (= (portal-linux-gui--get :memory_frames target)
                 (portal-linux-gui--get :rendered target))))))

;;; Without WPE WebKit

(ert-deftest portal-linux-web-without-wpe-says-what-to-install ()
  :tags '(:gui)
  "Where WPE WebKit is not installed, or the build had no web views, Portal works.
Run alone by test/linux-gui.sh, in an Emacs with PORTAL_TEST_NO_WPE set,
in which WPE WebKit's library cannot be opened."
  (skip-unless (getenv "PORTAL_TEST_NO_WPE"))
  (portal-view--load)
  (let* ((before (portal--open "terminal" '(:directory "/" :test-pattern t)))
         (next (format "web:%d" (1+ (string-to-number (cadr (split-string before ":")))))))
    (portal--close before)
    (should (string-match-p portal-linux-web--absent
                            (cadr (should-error (portal--open "web" nil) :type 'error))))
    ;; A failed open leaves nothing behind, and a second fails the same way.
    (should-not (portal--inspect next))
    (should-error (portal--open "web" nil) :type 'error))
  ;; Terminals work.
  (portal-linux-terminal--with
    (portal-linux-terminal--covers (selected-window) (portal-linux-terminal--open))))

(provide 'portal-linux-web-tests)
;;; portal-linux-web-tests.el ends here
