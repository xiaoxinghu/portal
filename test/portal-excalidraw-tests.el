;;; portal-excalidraw-tests.el --- Drawing persistence contract -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
(require 'ert)
(require 'cl-lib)
(require 'portal-fake-native
         (expand-file-name "portal-fake-native"
                           (file-name-directory
                            (or load-file-name
                                (bound-and-true-p byte-compile-current-file)
                                buffer-file-name))))
(require 'portal-excalidraw)

(defconst portal-excalidraw-test--scene
  "{\"type\":\"excalidraw\",\"version\":2,\"elements\":[{\"id\":\"image\",\"type\":\"image\",\"fileId\":\"asset\"}],\"appState\":{},\"files\":{\"asset\":{\"dataURL\":\"data:image/png;base64,AAAA\"}}}")

(defmacro portal-excalidraw-test--buffer (&rest body)
  (declare (indent 0))
  `(with-temp-buffer
     (cl-letf (((symbol-function 'portal-excalidraw--start) #'ignore))
       (portal-excalidraw-mode))
     (unwind-protect (progn ,@body)
       (setq portal-excalidraw--ready nil)
       (set-buffer-modified-p nil))))

(ert-deftest portal-excalidraw-rejects-invalid-data-before-replacing-buffer ()
  (portal-excalidraw-test--buffer
    (let ((before (buffer-string)))
      (should-error (portal-excalidraw--scene "{\"type\":\"other\",\"elements\":[]}"))
      (should (equal before (buffer-string)))
      (should-not (buffer-modified-p)))))

(ert-deftest portal-excalidraw-initial-load-and-undo-track-saved-scene ()
  (portal-excalidraw-test--buffer
    (portal-excalidraw--message (list :type "loaded" :json portal-excalidraw--empty))
    (should portal-excalidraw--ready)
    (should-not (buffer-modified-p))
    (portal-excalidraw--message '(:type "dirty"))
    (should (buffer-modified-p))
    (portal-excalidraw--message (list :type "change" :json portal-excalidraw-test--scene))
    (should (buffer-modified-p))
    (should (string-match-p "data:image/png;base64,AAAA" (buffer-string)))
    (portal-excalidraw--message (list :type "change" :json portal-excalidraw--empty))
    (should-not (buffer-modified-p))))

(ert-deftest portal-excalidraw-save-flushes-pending-edits-and-embeds-images ()
  (let ((file (make-temp-file "portal-drawing-" nil ".excalidraw")) sent)
    (unwind-protect
        (portal-excalidraw-test--buffer
          (setq buffer-file-name file portal-excalidraw--ready t)
          (set-visited-file-modtime)
          (cl-letf (((symbol-function 'portal-web-send)
                     (lambda (message)
                       (push message sent)
                       (when (equal (plist-get message :type) "snapshot")
                         (portal-excalidraw--message
                          (list :type "snapshot" :request (plist-get message :request)
                                :json portal-excalidraw-test--scene))))))
            (portal-excalidraw-save)
            (should-not (buffer-modified-p))
            (should (equal (plist-get (car sent) :type) "saved"))
            (should (equal (with-temp-buffer (insert-file-contents file) (buffer-string))
                           (concat portal-excalidraw-test--scene "\n")))))
      (delete-file file))))

(ert-deftest portal-excalidraw-failed-save-keeps-drawing-modified ()
  (portal-excalidraw-test--buffer
    (setq portal-excalidraw--ready t)
    (let (sent)
      (cl-letf (((symbol-function 'portal-web-send)
                 (lambda (message)
                   (push message sent)
                   (when (equal (plist-get message :type) "snapshot")
                     (portal-excalidraw--message
                      (list :type "snapshot" :request (plist-get message :request)
                            :json portal-excalidraw-test--scene)))))
                ((symbol-function 'save-buffer) (lambda (&rest _) (error "Disk full"))))
        (should-error (portal-excalidraw-save))
        (should (buffer-modified-p))
        (should (equal (plist-get (car sent) :type) "error"))
        (should-not (cl-find "saved" sent :key (lambda (message) (plist-get message :type)) :test #'equal))))))

(ert-deftest portal-excalidraw-late-snapshot-cannot-overwrite-newer-scene ()
  (portal-excalidraw-test--buffer
    (setq portal-excalidraw--request 2)
    (portal-excalidraw--scene portal-excalidraw-test--scene)
    (portal-excalidraw--message (list :type "snapshot" :request 1 :json portal-excalidraw--empty))
    (should (string-match-p "base64,AAAA" (buffer-string)))
    (should-not portal-excalidraw--reply)))

(ert-deftest portal-excalidraw-normal-save-aborts-if-snapshot-fails ()
  (let ((file (make-temp-file "portal-drawing-" nil ".excalidraw" portal-excalidraw--empty)))
    (unwind-protect
        (portal-excalidraw-test--buffer
          (setq buffer-file-name file portal-excalidraw--ready t
                portal-excalidraw--error "Editor stopped")
          (set-visited-file-modtime)
          (portal-excalidraw--scene portal-excalidraw-test--scene)
          (should-error (save-buffer))
          (should (equal (with-temp-buffer (insert-file-contents file) (buffer-string))
                         portal-excalidraw--empty)))
      (delete-file file))))

(ert-deftest portal-excalidraw-untitled-drawing-requires-discard-confirmation ()
  (portal-excalidraw-test--buffer
    (portal-excalidraw--scene portal-excalidraw-test--scene)
    (let ((native-comp-enable-subr-trampolines nil) asked)
      (cl-letf (((symbol-function 'yes-or-no-p) (lambda (_) (setq asked t) nil)))
        (should-not (portal-excalidraw--query-kill))
        (should asked)))))

(ert-deftest portal-excalidraw-reopen-preserves-unsaved-buffer ()
  (portal-excalidraw-test--buffer
    (portal-excalidraw--scene portal-excalidraw-test--scene)
    (setq portal-excalidraw--error "WebKit stopped")
    (cl-letf (((symbol-function 'portal-excalidraw--start) #'ignore))
      (portal-excalidraw-reopen))
    (should-not portal-excalidraw--error)
    (should (buffer-modified-p))
    (should (string-match-p "base64,AAAA" (buffer-string)))))

(ert-deftest portal-excalidraw-revert-replaces-the-buffer-with-the-saved-drawing ()
  (let ((file (make-temp-file "portal-drawing-" nil ".excalidraw" portal-excalidraw--empty))
        (starts 0))
    (unwind-protect
        (portal-excalidraw-test--buffer
          (setq buffer-file-name file)
          (set-visited-file-modtime)
          (portal-excalidraw--scene portal-excalidraw-test--scene)
          (should (buffer-modified-p))
          (cl-letf (((symbol-function 'portal-excalidraw--start) (lambda () (cl-incf starts))))
            (revert-buffer nil t))
          (should (equal (buffer-string) portal-excalidraw--empty))
          (should-not (buffer-modified-p))
          (should (= starts 1)))
      (delete-file file))))

(ert-deftest portal-excalidraw-revert-takes-a-file-changed-on-disk-without-asking ()
  (let ((file (make-temp-file "portal-drawing-" nil ".excalidraw" portal-excalidraw--empty)))
    (unwind-protect
        (portal-excalidraw-test--buffer
          (setq buffer-file-name file
                buffer-file-truename (abbreviate-file-name (file-truename file)))
          (set-file-times file (time-subtract nil 60))
          (set-visited-file-modtime)
          (portal-excalidraw--scene portal-excalidraw--empty t)
          (should-not (buffer-modified-p))
          ;; Another program saves the drawing.
          (write-region portal-excalidraw-test--scene nil file nil 'silent)
          (cl-letf (((symbol-function 'ask-user-about-supersession-threat)
                     (lambda (_) (ert-fail "Asked whether to edit the buffer")))
                    ((symbol-function 'portal-excalidraw--start) #'ignore))
            (revert-buffer nil t))
          (should (equal (buffer-string) portal-excalidraw-test--scene))
          (should-not (buffer-modified-p)))
      (delete-file file))))

(defun portal-excalidraw-test--screen-tag ()
  "What the drawing's own part of `mode-line-process' says.
Batch Emacs formats no mode line; the graphical tests read the real one."
  (mapconcat (lambda (part)
               (or (and (eq (car-safe part) :eval) (eval (cadr part) t)) ""))
             mode-line-process ""))

(ert-deftest portal-excalidraw-mode-line-follows-the-screen-the-page-shows ()
  (portal-excalidraw-test--buffer
    (portal-excalidraw--message (list :type "loaded" :json portal-excalidraw--empty))
    (should (equal portal-excalidraw--mode "draw"))
    (should (equal (portal-excalidraw-test--screen-tag) ""))
    (portal-excalidraw--message '(:type "mode" :mode "arrange"))
    (should (equal portal-excalidraw--mode "arrange"))
    (should (equal (portal-excalidraw-test--screen-tag) ":Arrange"))
    ;; The keyboard's light still comes first.
    (should (eq (cadr mode-line-process) 'portal-input-mode-line-process))
    (let ((unread-command-events nil))
      (portal-excalidraw--message '(:type "mode" :mode "present")))
    (should (equal (portal-excalidraw-test--screen-tag) ":Present"))
    (portal-excalidraw--message '(:type "mode" :mode "slideshow"))
    (should (equal portal-excalidraw--mode "present"))
    (should-not portal-excalidraw--error)
    (portal-excalidraw--message '(:type "mode" :mode "draw"))
    (should (equal (portal-excalidraw-test--screen-tag) ""))
    (should-not (buffer-modified-p))))

(ert-deftest portal-excalidraw-arrange-and-draw-ask-the-page-for-their-screen ()
  (portal-excalidraw-test--buffer
    (let (sent)
      (cl-letf (((symbol-function 'portal-web-send) (lambda (message) (push message sent))))
        (should-error (portal-excalidraw-arrange) :type 'user-error)
        (should-not sent)
        (setq portal-excalidraw--ready t)
        (portal-excalidraw-arrange)
        (should (equal (pop sent) '(:type "mode" :mode "arrange")))
        ;; The mode line waits for the page to say so.
        (should (equal portal-excalidraw--mode "draw"))
        (portal-excalidraw-draw)
        (should (equal (pop sent) '(:type "mode" :mode "draw")))
        (setq portal-excalidraw--error "WebKit stopped")
        (should-error (portal-excalidraw-arrange) :type 'user-error)
        (should-not sent)
        (should-not (buffer-modified-p))))))

(ert-deftest portal-excalidraw-reopened-drawing-comes-back-in-the-editor ()
  (portal-excalidraw-test--buffer
    (setq portal-excalidraw--ready t)
    (portal-excalidraw--message '(:type "mode" :mode "arrange"))
    (cl-letf (((symbol-function 'portal-excalidraw--flush) #'ignore)
              ((symbol-function 'portal-excalidraw--start) #'ignore))
      (portal-excalidraw-reopen))
    (should (equal portal-excalidraw--mode "draw"))
    ;; So does a page that loads again by itself.
    (portal-excalidraw--message '(:type "mode" :mode "arrange"))
    (cl-letf (((symbol-function 'portal-web-send) #'ignore))
      (portal-excalidraw--message '(:type "ready")))
    (should (equal portal-excalidraw--mode "draw"))))

(ert-deftest portal-excalidraw-loads-the-drawing-into-its-hosted-app-over-the-bridge ()
  (portal-fake-native-reset)
  (cl-letf (((symbol-function 'portal-start-server) #'ignore)
            ((symbol-function 'portal-server-url) (lambda () "http://127.0.0.1:1/token")))
    (save-window-excursion
      (portal-excalidraw)
      (let ((buffer (current-buffer))
            (target (portal-view-target)))
        (unwind-protect
            (let ((state (portal--inspect target)))
              (should (equal (plist-get state :options) '(:inspectable t :hosted t)))
              (should (equal (plist-get state :url) "http://127.0.0.1:1/token/excalidraw/"))
              (portal-fake-native-post target "{\"type\":\"ready\"}")
              (portal-fake-native-send (format "bridge %s\n" target))
              (should (equal (json-parse-string (cadr (car (portal-fake-native-calls 'portal--web-send)))
                                                :object-type 'plist)
                             (list :type "load" :json portal-excalidraw--empty :name "untitled")))
              (portal-fake-native-post target (json-serialize (list :type "loaded" :json portal-excalidraw-test--scene)))
              (portal-fake-native-send (format "bridge %s\n" target))
              (should portal-excalidraw--ready)
              (should (string-match-p "base64,AAAA" (buffer-string)))
              ;; No pane shows a still of the drawing, so none was taken.
              (should-not (portal-fake-native-calls 'portal--still))
              ;; A pane that does has one taken when it appears, and again
              ;; when the app has drawn the drawing: the page had finished
              ;; loading before it was sent one.
              (let ((portal-view-stills t)
                    (portal-view--stills-refused nil))
                (set-window-buffer (split-window-right) buffer)
                (portal-view-sync)
                (should (= (length (portal-fake-native-calls 'portal--still)) 1))
                (portal-fake-native-post target (json-serialize (list :type "loaded" :json portal-excalidraw-test--scene)))
                (portal-fake-native-send (format "bridge %s\n" target))
                (should (= (length (portal-fake-native-calls 'portal--still)) 2))
                (should (cl-every #'cadr (portal-fake-native-calls 'portal--still)))
                ;; Its other messages take none.
                (portal-fake-native-post target (json-serialize (list :type "change" :json portal-excalidraw-test--scene)))
                (portal-fake-native-send (format "bridge %s\n" target))
                (should (= (length (portal-fake-native-calls 'portal--still)) 2))))
          (with-current-buffer buffer
            (setq portal-excalidraw--ready nil)
            (set-buffer-modified-p nil))
          (kill-buffer buffer))
        (should-not (portal-fake-native-targets))))))

;; Presenting: the slide window, its frame, and each way it ends.  The fake
;; module opens the window as WebKit would when the page calls window.open,
;; and a pane stands in for the frame, which batch Emacs cannot make.

(ert-deftest portal-excalidraw-present-asks-the-page-and-stops-presenting-asks-back ()
  (portal-excalidraw-test--buffer
    (let (sent)
      (cl-letf (((symbol-function 'portal-web-send) (lambda (message) (push message sent))))
        (should-error (portal-excalidraw-present) :type 'user-error)
        (setq portal-excalidraw--ready t)
        (portal-excalidraw-present)
        (should (equal (pop sent) '(:type "mode" :mode "present")))
        (should-error (portal-excalidraw-stop-presenting) :type 'user-error)
        (should-not sent)
        ;; A notice is said, and is no failure of the drawing.
        (let ((inhibit-message t))
          (portal-excalidraw--message '(:type "notice" :message "No slides")))
        (should-not portal-excalidraw--error)))))

;; Next and previous from Emacs, and the slide in the mode line.

(ert-deftest portal-excalidraw-next-and-previous-slide-ask-the-page-while-presenting ()
  (portal-excalidraw-test--buffer
    (should (eq (keymap-lookup portal-excalidraw-mode-map "C-c C-n")
                #'portal-excalidraw-next-slide))
    (should (eq (keymap-lookup portal-excalidraw-mode-map "C-c C-p")
                #'portal-excalidraw-previous-slide))
    (let (sent)
      (cl-letf (((symbol-function 'portal-web-send) (lambda (message) (push message sent))))
        (setq portal-excalidraw--ready t)
        ;; Outside Present, they say so and ask the page nothing.
        (dolist (screen '("draw" "arrange"))
          (portal-excalidraw--message (list :type "mode" :mode screen))
          (should (equal (cadr (should-error (portal-excalidraw-next-slide)
                                             :type 'user-error))
                         "The drawing is not being presented"))
          (should-error (portal-excalidraw-previous-slide) :type 'user-error))
        (should-not sent)
        (let ((unread-command-events nil))
          (portal-excalidraw--message '(:type "mode" :mode "present")))
        (portal-excalidraw-next-slide)
        (should (equal (pop sent) '(:type "slide" :delta 1)))
        (portal-excalidraw-previous-slide)
        (should (equal (pop sent) '(:type "slide" :delta -1)))
        ;; A prefix argument moves that many.
        (let ((current-prefix-arg 3))
          (call-interactively #'portal-excalidraw-next-slide))
        (should (equal (pop sent) '(:type "slide" :delta 3)))
        (let ((current-prefix-arg 2))
          (call-interactively #'portal-excalidraw-previous-slide))
        (should (equal (pop sent) '(:type "slide" :delta -2)))
        ;; Nor while the drawing has failed.
        (setq portal-excalidraw--error "WebKit stopped")
        (should-error (portal-excalidraw-next-slide) :type 'user-error)
        (should-not sent)
        (should-not (buffer-modified-p))))))

(ert-deftest portal-excalidraw-mode-line-shows-the-slide-presented ()
  (portal-excalidraw-test--buffer
    (portal-excalidraw--message (list :type "loaded" :json portal-excalidraw--empty))
    ;; A slide said outside Present is not shown.
    (portal-excalidraw--message '(:type "slide" :index 0 :count 2 :name "Opening"))
    (should-not portal-excalidraw--slide)
    (let ((unread-command-events nil))
      (portal-excalidraw--message '(:type "mode" :mode "present")))
    ;; Until the page says which slide, the mode line says only :Present.
    (should (equal (portal-excalidraw-test--screen-tag) ":Present"))
    (portal-excalidraw--message '(:type "slide" :index 2 :count 12 :name "Intro"))
    (should (equal (portal-excalidraw-test--screen-tag) ":Present 3/12"))
    (should (equal (get-text-property 0 'help-echo
                                      (portal-excalidraw--presenting-tag)) nil))
    (should (equal (get-text-property 9 'help-echo (portal-excalidraw--presenting-tag))
                   "Intro"))
    (portal-excalidraw--message '(:type "slide" :index 3 :count 12 :name "Details"))
    (should (equal (portal-excalidraw-test--screen-tag) ":Present 4/12"))
    ;; A slide the page could not be showing is not taken.
    (portal-excalidraw--message '(:type "slide" :index 12 :count 12 :name "Past"))
    (portal-excalidraw--message '(:type "slide" :index -1 :count 12 :name "Before"))
    (portal-excalidraw--message '(:type "slide" :index 1 :count 12))
    (should (equal (portal-excalidraw-test--screen-tag) ":Present 4/12"))
    (should-not portal-excalidraw--error)
    ;; Leaving Present takes it away, and presenting again starts afresh.
    (portal-excalidraw--message '(:type "mode" :mode "arrange"))
    (should (equal (portal-excalidraw-test--screen-tag) ":Arrange"))
    (should-not portal-excalidraw--slide)
    (let ((unread-command-events nil))
      (portal-excalidraw--message '(:type "mode" :mode "present")))
    (should (equal (portal-excalidraw-test--screen-tag) ":Present"))
    (portal-excalidraw--message '(:type "mode" :mode "draw"))
    (should (equal (portal-excalidraw-test--screen-tag) ""))
    ;; Presenting never modifies the buffer.
    (should-not (buffer-modified-p))))

(defvar portal-excalidraw-test--frames nil
  "The frames presenting asked to delete, newest first.")
(defvar portal-excalidraw-test--alist nil
  "The `display-buffer' alist the slide window was shown with.")

(defmacro portal-excalidraw-test--presenting (&rest body)
  "Run BODY with a drawing presenting, its slide window open.
In BODY, `drawing' is the drawing's buffer, `target' its view, `slides'
the slide window's buffer, `window' its view and `frame' the frame its
pane is in, and `pixelwise' what `frame-resize-pixelwise' was before.
Deleting a frame is recorded in `portal-excalidraw-test--frames'."
  (declare (indent 0))
  `(let ((initial-buffers (buffer-list))
         (pixelwise frame-resize-pixelwise)
         (portal-excalidraw-test--frames nil)
         (portal-excalidraw-test--alist nil)
         (display-buffer-alist nil)
         (unread-command-events nil))
     (portal-fake-native-reset)
     (cl-letf (((symbol-function 'portal-start-server) #'ignore)
               ((symbol-function 'portal-server-url) (lambda () "http://127.0.0.1:1/token"))
               ((symbol-function 'display-buffer-pop-up-frame)
                (lambda (buffer alist)
                  (setq portal-excalidraw-test--alist alist)
                  (or (display-buffer-pop-up-window buffer alist)
                      (display-buffer-use-some-window
                       buffer (cons '(inhibit-same-window . t) alist)))))
               ((symbol-function 'delete-frame)
                (lambda (frame &rest _)
                  (push frame portal-excalidraw-test--frames)
                  (run-hook-with-args 'delete-frame-functions frame))))
       (save-window-excursion
         (delete-other-windows)
         (unwind-protect
             (progn
               (portal-excalidraw)
               (let* ((drawing (current-buffer))
                      (target (portal-view-target)))
                 (portal-fake-native-post
                  target (json-serialize (list :type "loaded" :json portal-excalidraw--empty)))
                 (portal-fake-native-send (format "bridge %s\n" target))
                 (should portal-excalidraw--ready)
                 (portal-view-sync)
                 (portal-excalidraw-present)
                 ;; The page opens the slide window, then shows the console.
                 (let ((window (portal-fake-native-open-window
                                target "http://127.0.0.1:1/token/excalidraw/audience")))
                   (portal-fake-native-post target "{\"type\":\"mode\",\"mode\":\"present\"}")
                   (portal-fake-native-send (format "bridge %s\n" target))
                   (portal-excalidraw-test--run-events)
                   (let* ((slides (portal-view--target-buffer window))
                          (frame (window-frame (get-buffer-window slides))))
                     ,@body))))
           (dolist (buffer (cl-set-difference (buffer-list) initial-buffers))
             (when (buffer-live-p buffer) ; A drawing kills its slide window.
               (with-current-buffer buffer
                 (when (derived-mode-p 'portal-excalidraw-mode)
                   (setq portal-excalidraw--ready nil)
                   (set-buffer-modified-p nil)))
               (kill-buffer buffer)))
           (setq frame-resize-pixelwise pixelwise))))
     (should-not (portal-fake-native-targets))))

(defun portal-excalidraw-test--run-events ()
  "Run the commands that native records queued, as the command loop would."
  (while unread-command-events
    (let ((event (pop unread-command-events)))
      (funcall (lookup-key global-map (vector (car event))) event))))

(defun portal-excalidraw-test--sent (target)
  "The messages Emacs sent TARGET's page, oldest first, as plists."
  (mapcar (lambda (call) (json-parse-string (cadr call) :object-type 'plist))
          (seq-filter (lambda (call) (equal (car call) target))
                      (portal-fake-native-calls 'portal--web-send))))

(defun portal-excalidraw-test--told-to-arrange (target)
  "Whether TARGET's page was last told to show Arrange."
  (equal (car (last (portal-excalidraw-test--sent target))) '(:type "mode" :mode "arrange")))

(defun portal-excalidraw-test--gone (drawing slides frame)
  "Check that DRAWING's slide window SLIDES and its FRAME are gone."
  (should-not (buffer-live-p slides))
  (should (equal portal-excalidraw-test--frames (list frame)))
  (when (buffer-live-p drawing)
    (with-current-buffer drawing
      (should-not portal-excalidraw--slides)
      (should-not portal-excalidraw--slides-frame)
      (should-not (buffer-modified-p)))))

(ert-deftest portal-excalidraw-presenting-shows-the-slide-window-in-a-bare-frame ()
  (portal-excalidraw-test--presenting
    ;; The drawing keeps its slide window, a page with no bridge.
    (should (equal (buffer-local-value 'portal-web-opener slides) drawing))
    (with-current-buffer drawing
      (should (eq portal-excalidraw--slides slides))
      (should (eq portal-excalidraw--slides-frame frame))
      (should (equal portal-excalidraw--mode "present")))
    ;; Its frame has nothing of Emacs, and resizes to the pixel.
    (let ((parameters (alist-get 'pop-up-frame-parameters portal-excalidraw-test--alist)))
      (should (assq 'minibuffer parameters))
      (should-not (alist-get 'minibuffer parameters))
      (should (equal (alist-get 'tool-bar-lines parameters) 0))
      (should (equal (alist-get 'name parameters)
                     (format "%s: Slides" (buffer-name drawing)))))
    (should (eq (window-parameter (get-buffer-window slides) 'mode-line-format) 'none))
    (should frame-resize-pixelwise)
    ;; The console has the keyboard back.
    (should (eq (window-buffer) drawing))
    (should (plist-get (portal--inspect target) :focused))
    (should-not (plist-get (portal--inspect window) :focused))
    (should-not (buffer-modified-p drawing))))

(ert-deftest portal-excalidraw-stopping-closes-the-slide-window ()
  (portal-excalidraw-test--presenting
    (with-current-buffer drawing (portal-excalidraw-stop-presenting))
    (portal-excalidraw-test--gone drawing slides frame)
    (should (portal-excalidraw-test--told-to-arrange target))
    ;; The page answers that it shows Arrange.
    (portal-fake-native-post target "{\"type\":\"mode\",\"mode\":\"arrange\"}")
    (portal-fake-native-send (format "bridge %s\n" target))
    (with-current-buffer drawing
      (should (equal portal-excalidraw--mode "arrange"))
      (should-not portal-excalidraw--error))
    (should (equal portal-excalidraw-test--frames (list frame)))))

(ert-deftest portal-excalidraw-the-page-stopping-closes-the-slide-window ()
  ;; Escape or Stop in the console, or Escape in the slide window.
  (portal-excalidraw-test--presenting
    (let ((told (length (portal-excalidraw-test--sent target))))
      (portal-fake-native-post target "{\"type\":\"mode\",\"mode\":\"arrange\"}")
      (portal-fake-native-send (format "bridge %s\n" target))
      (portal-excalidraw-test--gone drawing slides frame)
      ;; The page is in Arrange already, and is not told again.
      (should (= (length (portal-excalidraw-test--sent target)) told)))))

(ert-deftest portal-excalidraw-killing-the-slide-window-stops-presenting ()
  (portal-excalidraw-test--presenting
    (kill-buffer slides)
    (portal-excalidraw-test--gone drawing slides frame)
    (should (portal-excalidraw-test--told-to-arrange target))))

(ert-deftest portal-excalidraw-deleting-the-slide-frame-stops-presenting ()
  (portal-excalidraw-test--presenting
    ;; The frame goes by itself: only Emacs hears it.
    (run-hook-with-args 'delete-frame-functions frame)
    (should-not (buffer-live-p slides))
    (should-not portal-excalidraw-test--frames)
    (with-current-buffer drawing
      (should-not portal-excalidraw--slides)
      (should-not portal-excalidraw--slides-frame))
    (should (portal-excalidraw-test--told-to-arrange target))))

(ert-deftest portal-excalidraw-the-slide-window-closing-itself-stops-presenting ()
  (portal-excalidraw-test--presenting
    (portal-fake-native-send (format "closed %s\n" window))
    (portal-excalidraw-test--run-events)
    (should-not (portal--inspect window))
    (should-not (buffer-live-p slides))
    (with-current-buffer drawing (should-not portal-excalidraw--slides))
    (should (memq frame portal-excalidraw-test--frames))
    (should (portal-excalidraw-test--told-to-arrange target))))

(ert-deftest portal-excalidraw-killing-the-drawing-kills-its-slide-window ()
  (portal-excalidraw-test--presenting
    (with-current-buffer drawing
      (setq portal-excalidraw--ready nil)
      (set-buffer-modified-p nil))
    (kill-buffer drawing)
    (portal-excalidraw-test--gone drawing slides frame)
    (should-not (portal--inspect window))
    ;; Frames resize as they did before presenting.
    (should (eq frame-resize-pixelwise pixelwise))))

(ert-deftest portal-excalidraw-a-new-major-mode-kills-the-slide-window ()
  (portal-excalidraw-test--presenting
    (with-current-buffer drawing
      (setq portal-excalidraw--ready nil)
      (fundamental-mode))
    (portal-excalidraw-test--gone drawing slides frame)))

(ert-deftest portal-excalidraw-reopening-the-drawing-kills-its-slide-window ()
  (portal-excalidraw-test--presenting
    (with-current-buffer drawing
      (cl-letf (((symbol-function 'portal-excalidraw--flush) #'ignore))
        (portal-excalidraw-reopen))
      (should (equal portal-excalidraw--mode "draw")))
    (portal-excalidraw-test--gone drawing slides frame)))

(ert-deftest portal-excalidraw-a-slide-window-not-shown-when-presenting-stopped-closes ()
  ;; Present, then Escape at once: the page opens the window and leaves
  ;; Present before Emacs gets to show the window.
  (portal-excalidraw-test--presenting
    (with-current-buffer drawing (portal-excalidraw-stop-presenting))
    (portal-fake-native-post target "{\"type\":\"mode\",\"mode\":\"arrange\"}")
    (portal-fake-native-send (format "bridge %s\n" target))
    (setq portal-excalidraw-test--frames nil)
    (let ((late (portal-fake-native-open-window
                 target "http://127.0.0.1:1/token/excalidraw/audience")))
      (dolist (mode '("present" "arrange"))
        (portal-fake-native-post target (json-serialize (list :type "mode" :mode mode)))
        (portal-fake-native-send (format "bridge %s\n" target)))
      (portal-excalidraw-test--run-events)
      ;; It is closed without being shown.
      (should-not (portal--inspect late))
      (should-not (portal-view--target-buffer late))
      (should-not portal-excalidraw-test--frames)
      (with-current-buffer drawing
        (should-not portal-excalidraw--slides)
        (should (equal portal-excalidraw--mode "arrange"))))
    ;; The next Present's window stays, even shown before the page says so.
    (let ((next (portal-fake-native-open-window
                 target "http://127.0.0.1:1/token/excalidraw/audience")))
      (portal-excalidraw-test--run-events)
      (should (buffer-live-p (portal-view--target-buffer next)))
      (with-current-buffer drawing
        (should (eq portal-excalidraw--slides (portal-view--target-buffer next)))))))

(ert-deftest portal-excalidraw-ending-a-drawing-closes-slide-windows-not-yet-shown ()
  ;; The page opened a window, and Emacs has not shown it when the drawing's
  ;; view closes: it must not outlive the drawing as a buffer of its own.
  (dolist (end (list (lambda (drawing) (kill-buffer drawing))
                     (lambda (drawing) (with-current-buffer drawing (fundamental-mode)))
                     (lambda (drawing)
                       (with-current-buffer drawing
                         (cl-letf (((symbol-function 'portal-excalidraw--flush) #'ignore))
                           (portal-excalidraw-reopen))))))
    (portal-excalidraw-test--presenting
      (let ((late (portal-fake-native-open-window
                   target "http://127.0.0.1:1/token/excalidraw/audience"))
            (buffers (length (buffer-list))))
        (with-current-buffer drawing
          (setq portal-excalidraw--ready nil)
          (set-buffer-modified-p nil))
        (funcall end drawing)
        (portal-excalidraw-test--run-events)
        (should-not (portal--inspect late))
        (should-not (portal-view--target-buffer late))
        (should-not (buffer-live-p slides))
        ;; Only the slide window's buffer went, and the drawing's if killed.
        (should (<= (length (buffer-list)) (1- buffers)))))))

(ert-deftest portal-excalidraw-the-console-keeps-the-keyboard-after-present-stop-present ()
  ;; Present, Stop and Present before Emacs drains the records: the page's
  ;; three mode messages arrive together, before the second window's record.
  (portal-excalidraw-test--presenting
    (with-current-buffer drawing (portal-excalidraw-stop-presenting))
    (portal-fake-native-post target "{\"type\":\"mode\",\"mode\":\"arrange\"}")
    (portal-fake-native-send (format "bridge %s\n" target))
    (let ((first (portal-fake-native-open-window
                  target "http://127.0.0.1:1/token/excalidraw/audience")))
      (dolist (mode '("present" "arrange" "present"))
        (portal-fake-native-post target (json-serialize (list :type "mode" :mode mode))))
      (portal-fake-native-send (format "bridge %s\n" target))
      (let ((second (portal-fake-native-open-window
                     target "http://127.0.0.1:1/token/excalidraw/audience")))
        (portal-excalidraw-test--run-events)
        (should-not (portal--inspect first))
        (with-current-buffer drawing
          (should (eq portal-excalidraw--slides (portal-view--target-buffer second))))
        (should (eq (window-buffer) drawing))
        (should (plist-get (portal--inspect target) :focused))
        (should-not (plist-get (portal--inspect second) :focused))))))

(ert-deftest portal-excalidraw-a-slide-window-heard-of-after-the-drawing-ended-closes ()
  ;; The page opened a window, and the drawing is killed or reopened before
  ;; Emacs reads the window's record: the core closes a hosted app's
  ;; windows with it, and the window goes, owned by nothing.
  (dolist (end (list (lambda (drawing) (kill-buffer drawing))
                     (lambda (drawing)
                       (with-current-buffer drawing
                         (cl-letf (((symbol-function 'portal-excalidraw--flush) #'ignore))
                           (portal-excalidraw-reopen))))))
    (portal-excalidraw-test--presenting
      (let ((before (buffer-list)) records late)
        (with-current-buffer drawing
          (setq portal-excalidraw--ready nil)
          (set-buffer-modified-p nil))
        ;; Hold the records back, as a pipe Emacs has not read does.
        (cl-letf (((symbol-function 'portal-fake-native-send)
                   (lambda (&rest reads) (setq records (append records reads)))))
          (setq late (portal-fake-native-open-window
                      target "http://127.0.0.1:1/token/excalidraw/audience"))
          (funcall end drawing))
        (apply #'portal-fake-native-send records)
        (portal-excalidraw-test--run-events)
        (should-not (portal--inspect late))
        (should-not (buffer-live-p (portal-view--target-buffer late)))
        (should-not (cl-set-difference (buffer-list) before))))))

(ert-deftest portal-excalidraw-presenting-again-after-reopening-shows-the-slide-window ()
  (portal-excalidraw-test--presenting
    ;; Present, and reopen before Emacs shows the window.
    (with-current-buffer drawing (portal-excalidraw-stop-presenting))
    (portal-fake-native-post target "{\"type\":\"mode\",\"mode\":\"arrange\"}")
    (portal-fake-native-send (format "bridge %s\n" target))
    (portal-fake-native-open-window target "http://127.0.0.1:1/token/excalidraw/audience")
    (portal-fake-native-post target "{\"type\":\"mode\",\"mode\":\"present\"}")
    (portal-fake-native-send (format "bridge %s\n" target))
    (with-current-buffer drawing
      (cl-letf (((symbol-function 'portal-excalidraw--flush) #'ignore))
        (portal-excalidraw-reopen)))
    (portal-excalidraw-test--run-events)
    ;; The new page presents.
    (let ((page (buffer-local-value 'portal-view--target drawing)))
      (portal-fake-native-post
       page (json-serialize (list :type "loaded" :json portal-excalidraw--empty)))
      (portal-fake-native-send (format "bridge %s\n" page))
      (let ((window (portal-fake-native-open-window
                     page "http://127.0.0.1:1/token/excalidraw/audience")))
        (portal-fake-native-post page "{\"type\":\"mode\",\"mode\":\"present\"}")
        (portal-fake-native-send (format "bridge %s\n" page))
        (portal-excalidraw-test--run-events)
        (should (buffer-live-p (portal-view--target-buffer window)))
        (with-current-buffer drawing
          (should (eq portal-excalidraw--slides (portal-view--target-buffer window)))
          (should (equal portal-excalidraw--mode "present")))))))

(ert-deftest portal-excalidraw-a-page-that-loads-again-ends-presenting ()
  (portal-excalidraw-test--presenting
    (portal-fake-native-post target "{\"type\":\"ready\"}")
    (portal-fake-native-send (format "bridge %s\n" target))
    (portal-excalidraw-test--gone drawing slides frame)
    (with-current-buffer drawing (should (equal portal-excalidraw--mode "draw")))))

;; The scratch drawing: one file, written on every change, asking nothing.

(defmacro portal-excalidraw-test--scratch (&rest body)
  "Run BODY with the scratch drawing open in `scratch', its buffer.
Its file, `file', is in a directory of its own, which BODY may remove.
Every question Emacs could ask fails the test.  `sent' holds what Emacs
sent the page, newest first; the page answers a snapshot with
`portal-excalidraw-test--scene', the edit it still had in flight."
  (declare (indent 0))
  `(let* ((directory (make-temp-file "portal-scratch-" t))
          (file (expand-file-name "portal/scratch.excalidraw" directory))
          (portal-excalidraw-scratch-file file)
          (sent nil)
          scratch)
     (unwind-protect
         (cl-letf (((symbol-function 'portal-excalidraw--start) #'ignore)
                   ((symbol-function 'portal-web-send)
                    (lambda (message)
                      (push message sent)
                      (when (equal (plist-get message :type) "snapshot")
                        (portal-excalidraw--message
                         (list :type "snapshot" :request (plist-get message :request)
                               :json portal-excalidraw-test--scene)))))
                   ((symbol-function 'yes-or-no-p) (lambda (prompt) (ert-fail prompt)))
                   ((symbol-function 'y-or-n-p) (lambda (prompt) (ert-fail prompt)))
                   ((symbol-function 'ask-user-about-supersession-threat)
                    (lambda (_) (ert-fail "Asked about a file changed on disk")))
                   ((symbol-function 'ask-user-about-lock)
                    (lambda (&rest _) (ert-fail "Asked about a lock"))))
           (setq scratch (portal-excalidraw--scratch-buffer))
           (with-current-buffer scratch
             (portal-excalidraw--message (list :type "loaded" :json portal-excalidraw--empty))
             ,@body))
       (when (buffer-live-p scratch)
         (with-current-buffer scratch
           (setq portal-excalidraw--ready nil)
           (set-buffer-modified-p nil))
         (kill-buffer scratch))
       (delete-directory directory t))))

(defun portal-excalidraw-test--file (file)
  "FILE's text, or nil when it is missing."
  (when (file-exists-p file)
    (with-temp-buffer (insert-file-contents file) (buffer-string))))

(ert-deftest portal-excalidraw-scratch-is-made-with-its-directory ()
  (portal-excalidraw-test--scratch
    (should (eq major-mode 'portal-excalidraw-mode))
    (should (equal buffer-file-name file))
    (should (equal (portal-excalidraw-test--file file) portal-excalidraw--empty))
    (should-not (buffer-modified-p))
    ;; Asked again, it is the same buffer.
    (should (eq (portal-excalidraw--scratch-buffer) scratch))))

(ert-deftest portal-excalidraw-scratch-change-writes-the-file ()
  (portal-excalidraw-test--scratch
    ;; The page marks it modified first, and writes nothing until the change.
    (portal-excalidraw--message '(:type "dirty"))
    (should-not (buffer-modified-p))
    (portal-excalidraw--message (list :type "change" :json portal-excalidraw-test--scene))
    (should (equal (portal-excalidraw-test--file file)
                   (concat portal-excalidraw-test--scene "\n")))
    (should-not (buffer-modified-p))
    ;; The page is told it is saved, and was asked for nothing.
    (should (equal (plist-get (car sent) :type) "saved"))
    (should-not (cl-find "snapshot" sent :key (lambda (m) (plist-get m :type)) :test #'equal))
    ;; A change back writes again.
    (portal-excalidraw--message (list :type "change" :json portal-excalidraw--empty))
    (should (equal (portal-excalidraw-test--file file) portal-excalidraw--empty))))

(ert-deftest portal-excalidraw-scratch-overwrites-a-file-changed-on-disk ()
  (portal-excalidraw-test--scratch
    (set-file-times file (time-subtract nil 60))
    (set-visited-file-modtime)
    ;; Another Emacs writes its own drawing to the file.
    (write-region "{\"type\":\"excalidraw\",\"elements\":[]}\n" nil file nil 'silent)
    (portal-excalidraw--message (list :type "change" :json portal-excalidraw-test--scene))
    (should (equal (portal-excalidraw-test--file file)
                   (concat portal-excalidraw-test--scene "\n")))
    (should-not (buffer-modified-p))))

(ert-deftest portal-excalidraw-scratch-failed-write-keeps-it-modified ()
  (portal-excalidraw-test--scratch
    (set-file-modes file #o444)
    (let (said)
      (cl-letf (((symbol-function 'message)
                 (lambda (format &rest args) (push (apply #'format-message format args) said))))
        (portal-excalidraw--message (list :type "change" :json portal-excalidraw-test--scene)))
      (should (cl-find-if (lambda (line) (string-prefix-p "Scratch drawing not saved" line))
                          said)))
    (should (buffer-modified-p))
    (should-not portal-excalidraw--error)
    (should (equal (portal-excalidraw-test--file file) portal-excalidraw--empty))
    ;; The next change tries again.
    (set-file-modes file #o644)
    (portal-excalidraw--message (list :type "change" :json portal-excalidraw-test--scene))
    (should-not (buffer-modified-p))
    (should (equal (portal-excalidraw-test--file file)
                   (concat portal-excalidraw-test--scene "\n")))))

(ert-deftest portal-excalidraw-scratch-remakes-a-removed-directory ()
  (portal-excalidraw-test--scratch
    (delete-directory (file-name-directory file) t)
    (portal-excalidraw--message (list :type "change" :json portal-excalidraw-test--scene))
    (should-not (buffer-modified-p))
    (should (equal (portal-excalidraw-test--file file)
                   (concat portal-excalidraw-test--scene "\n")))))

(ert-deftest portal-excalidraw-scratch-killed-writes-what-is-in-flight ()
  (portal-excalidraw-test--scratch
    (setq portal-excalidraw--ready t)
    ;; The page has an edit it has not sent yet; killing asks nothing.
    (kill-buffer scratch)
    (should-not (buffer-live-p scratch))
    (should (equal (portal-excalidraw-test--file file)
                   (concat portal-excalidraw-test--scene "\n")))))

(ert-deftest portal-excalidraw-scratch-killed-with-a-failed-page-asks-nothing ()
  (portal-excalidraw-test--scratch
    (setq portal-excalidraw--ready t portal-excalidraw--error "WebKit stopped")
    (portal-excalidraw--scene portal-excalidraw-test--scene)
    (set-file-modes file #o444)
    (let ((inhibit-message t)) (kill-buffer scratch))
    (should-not (buffer-live-p scratch))))

(ert-deftest portal-excalidraw-scratch-quitting-writes-what-is-in-flight ()
  (portal-excalidraw-test--scratch
    (setq portal-excalidraw--ready t)
    (let ((confirm-kill-emacs nil) (confirm-kill-processes nil) killed)
      (cl-letf (((symbol-function 'kill-emacs) (lambda (&rest _) (setq killed t))))
        (save-buffers-kill-emacs))
      (should killed))
    (should (equal (portal-excalidraw-test--file file)
                   (concat portal-excalidraw-test--scene "\n")))
    (should-not (buffer-modified-p))))

(ert-deftest portal-excalidraw-scratch-quitting-writes-a-drawing-left-modified ()
  ;; A write failed, the file is writable again by the time Emacs quits,
  ;; and another Emacs wrote it meanwhile.
  (portal-excalidraw-test--scratch
    (portal-excalidraw--scene portal-excalidraw-test--scene)
    (should (buffer-modified-p))
    (set-file-times file (time-subtract nil 60))
    (set-visited-file-modtime)
    (write-region "{\"type\":\"excalidraw\",\"elements\":[]}\n" nil file nil 'silent)
    (let ((confirm-kill-emacs nil) (confirm-kill-processes nil) killed)
      (cl-letf (((symbol-function 'kill-emacs) (lambda (&rest _) (setq killed t))))
        (save-buffers-kill-emacs))
      (should killed))
    (should (equal (portal-excalidraw-test--file file)
                   (concat portal-excalidraw-test--scene "\n")))))

(ert-deftest portal-excalidraw-scratch-quitting-leaves-a-drawing-in-no-file-to-emacs ()
  ;; The file still cannot be written: Emacs asks, as for any unsaved file,
  ;; and nothing signals.
  (portal-excalidraw-test--scratch
    (portal-excalidraw--scene portal-excalidraw-test--scene)
    (set-file-modes file #o444)
    (let ((confirm-kill-emacs nil) (confirm-kill-processes nil) killed asked)
      (cl-letf (((symbol-function 'kill-emacs) (lambda (&rest _) (setq killed t)))
                ((symbol-function 'map-y-or-n-p)
                 (lambda (_prompter _actor list &rest _)
                   (setq asked (append asked list))
                   0))
                ((symbol-function 'yes-or-no-p) (lambda (_) nil))
                ((symbol-function 'message) #'ignore))
        (save-buffers-kill-emacs))
      (should (memq scratch asked))
      (should-not killed))
    (should (buffer-modified-p))
    (should (equal (portal-excalidraw-test--file file) portal-excalidraw--empty))
    (set-file-modes file #o644)))

(ert-deftest portal-excalidraw-scratch-written-to-another-file-is-an-ordinary-drawing ()
  (portal-excalidraw-test--scratch
    (setq portal-excalidraw--ready t)
    (portal-excalidraw--message (list :type "change" :json portal-excalidraw-test--scene))
    (let ((copy (expand-file-name "copy.excalidraw" directory)))
      (write-file copy)
      (should (equal (portal-excalidraw-test--file copy)
                     (concat portal-excalidraw-test--scene "\n")))
      ;; It saves when asked, as other drawings do.
      (portal-excalidraw--message (list :type "change" :json portal-excalidraw--empty))
      (should (buffer-modified-p))
      (should (equal (portal-excalidraw-test--file copy)
                     (concat portal-excalidraw-test--scene "\n")))
      ;; The scratch drawing is its file's again, in a buffer of its own.
      (let ((again (portal-excalidraw--scratch-buffer)))
        (unwind-protect
            (with-current-buffer again
              (should-not (eq again scratch))
              (should (equal buffer-file-name file))
              (should (equal (buffer-string) (concat portal-excalidraw-test--scene "\n"))))
          (kill-buffer again))))))

(ert-deftest portal-excalidraw-other-drawings-are-not-written-on-change ()
  (let ((file (make-temp-file "portal-drawing-" nil ".excalidraw" portal-excalidraw--empty)))
    (unwind-protect
        (portal-excalidraw-test--buffer
          (setq buffer-file-name file)
          (set-visited-file-modtime)
          (portal-excalidraw--message '(:type "dirty"))
          (should (buffer-modified-p))
          (portal-excalidraw--message (list :type "change" :json portal-excalidraw-test--scene))
          (should (buffer-modified-p))
          (should (equal (portal-excalidraw-test--file file) portal-excalidraw--empty)))
      (delete-file file))))

(ert-deftest portal-excalidraw-scratch-command-shows-it-and-puts-it-away ()
  (portal-fake-native-reset)
  (let* ((directory (make-temp-file "portal-scratch-" t))
         (portal-excalidraw-scratch-file (expand-file-name "scratch.excalidraw" directory))
         (before (get-buffer-create "*before scratch*"))
         (other (get-buffer-create "*other window*"))
         scratch)
    (cl-letf (((symbol-function 'portal-start-server) #'ignore)
              ((symbol-function 'portal-server-url) (lambda () "http://127.0.0.1:1/token")))
      (save-window-excursion
        (unwind-protect
            (progn
              (delete-other-windows)
              (switch-to-buffer before)
              (let ((right (split-window-right)))
                (set-window-buffer right other)
                (portal-excalidraw-scratch)
                (setq scratch (current-buffer))
                (portal-view-sync)
                (let ((target (buffer-local-value 'portal-view--target scratch)))
                  ;; Shown in the selected window, with the keyboard.
                  (should (eq (window-buffer) scratch))
                  (should (equal buffer-file-name portal-excalidraw-scratch-file))
                  (should (plist-get (portal--inspect target) :focused))
                  (should (eq (window-buffer right) other))
                  ;; Called again, the window shows what it did, and Emacs
                  ;; has the keyboard.
                  (portal-excalidraw-scratch)
                  (portal-view-sync)
                  (should (eq (window-buffer) before))
                  (should-not (plist-get (portal--inspect target) :focused))
                  (should-not (plist-get (portal--inspect target) :visible))
                  ;; Called from another window, it shows there, the same
                  ;; drawing, its view and the keyboard with it.
                  (select-window right)
                  (portal-excalidraw-scratch)
                  (portal-view-sync)
                  (should (eq (window-buffer right) scratch))
                  (should (equal (buffer-local-value 'portal-view--target scratch) target))
                  (should (plist-get (portal--inspect target) :focused))
                  ;; Shown in the first window too, the view comes along.
                  (select-window (previous-window))
                  (portal-excalidraw-scratch)
                  (portal-view-sync)
                  (should (eq (buffer-local-value 'portal-view--window scratch)
                              (selected-window)))
                  (should (plist-get (portal--inspect target) :focused))
                  ;; Put away there, Emacs has the keyboard, though the other
                  ;; window still shows the drawing.
                  (portal-excalidraw-scratch)
                  (portal-view-sync)
                  (should (eq (window-buffer) before))
                  (should (eq (window-buffer right) scratch))
                  (should-not (plist-get (portal--inspect target) :focused)))))
          (when (buffer-live-p scratch)
            (with-current-buffer scratch
              (setq portal-excalidraw--ready nil)
              (set-buffer-modified-p nil))
            (kill-buffer scratch))
          (kill-buffer before)
          (kill-buffer other)
          (delete-directory directory t))))
    (should-not (portal-fake-native-targets))))

(provide 'portal-excalidraw-tests)
