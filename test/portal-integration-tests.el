;;; portal-integration-tests.el --- Native feature coexistence -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Load both graphical test suites and the test-only event injector first.

(require 'portal-terminal-tests)
(require 'portal-excalidraw-gui-tests)
(declare-function portal-test-responder "test-terminal-input" ())
(declare-function portal--inspect "portal-view" (target))

;; Without spell checking, so that macOS's correction panel, whose event
;; loop waits for a key, never holds the thread the next injected key needs.
(defconst portal-integration-test--page
  (concat "data:text/html,<title>Ready</title><input autofocus spellcheck=false>"
          "<script>let down=0,up=0;"
          "document.onkeydown=()=>down++;"
          "document.onkeyup=()=>{up++;document.title="
          "document.querySelector('input').value+':'+down+':'+up}</script>"))

(defun portal-integration-test--emacs-input ()
  "Verify the real editor receives a complete Emacs key sequence."
  (portal-test-native-post-key 7 (ash 1 18) "\C-x")
  (portal-test-native-post-key 11 0 "b")
  (should (equal (with-timeout (3 (ert-fail (format "Emacs did not regain keyboard input: %s"
                                                    (portal-test-responder))))
                   (read-key-sequence-vector nil))
                 (vconcat (kbd "C-x b")))))

(defun portal-integration-test--focus-web (window target)
  "Give web view TARGET, in WINDOW, the keyboard, as RET in its buffer does.
WebKit tells the page later: until it does, a key reaches the page but not
its field.  Wait for that, as a person's next key would."
  (select-window window)
  (portal-input-focus)
  (should (portal-input--action "focused" target))
  (let ((focused (lambda ()
                   (portal-excalidraw-gui--js
                    "return document.hasFocus() && document.activeElement === document.querySelector('input');")))
        (deadline (+ (float-time) 10)))
    (while (and (not (funcall focused)) (< (float-time) deadline))
      (accept-process-output nil 0.02)
      (redisplay t))
    (unless (funcall focused)
      (ert-fail
       (format "The page's field never had focus: page %S, view %S, keyboard in %s, sheet %S"
               (portal-excalidraw-gui--js
                "return {hasFocus: document.hasFocus(), active: document.activeElement?.tagName ?? null, visibility: document.visibilityState};")
               (portal--inspect target) (portal-test-responder)
               (ignore-errors (portal-test--sheet)))))))

(ert-deftest portal-integration-focus-and-cleanup-in-either-startup-order ()
  :tags '(:gui :expensive)
  (skip-unless (fboundp 'portal-test-native-key))
  (dolist (terminal-first '(t nil))
    (portal-test--with-web
      (unwind-protect
          (let (terminal-window web-window terminal-id web-id)
            (select-frame-set-input-focus (selected-frame))
            (sit-for 0.1)
            (if terminal-first
                (progn
                  (portal-terminal)
                  (setq terminal-window (selected-window)
                        terminal-id (portal-view-target))
                  ;; Attach the second feature while the first owns native focus.
                  (select-window (split-window-right))
                  (portal-open-url portal-integration-test--page)
                  (setq web-window (selected-window)
                        web-id (portal-view-target)))
              (portal-open-url portal-integration-test--page)
              (setq web-window (selected-window)
                    web-id (portal-view-target))
              (portal-test--wait-for-page "Ready" web-id)
              (portal-integration-test--focus-web web-window web-id)
              (select-window (split-window-right))
              (portal-terminal)
              (setq terminal-window (selected-window)
                    terminal-id (portal-view-target)))
            (portal-test--wait-for-page "Ready" web-id)
            (should (featurep 'portal-native-module))
            (should (plist-get (portal-terminal-test--state terminal-id) :ready))
            (should (portal-test--shown web-id web-window))
            (select-window terminal-window)
            (portal-terminal-focus)
            (portal-test-native-key 50 (ash 1 18) "`")
            (should-not (plist-get (portal-terminal-test--state terminal-id) :focused))
            (portal-integration-test--emacs-input)
            (portal-terminal-focus)
            (portal-test-native-key 50 (ash 1 18) "`")
            (portal-integration-test--emacs-input)
            (portal-integration-test--focus-web web-window web-id)
            (portal-test-native-key 0 0 "a")
            ;; A terminal must not swallow WebKit's key-up events.
            (portal-test--wait-for-page "a:1:1" web-id)
            (portal-test-native-key 50 (ash 1 18) "`")
            (portal-integration-test--emacs-input)
            (if terminal-first
                (progn
                  (kill-buffer (window-buffer web-window))
                  (should-not (portal--inspect web-id))
                  (select-window terminal-window)
                  (portal-terminal-focus)
                  (should (plist-get (portal-terminal-test--state terminal-id) :focused))
                  (portal-test-native-key 50 (ash 1 18) "`")
                  (portal-integration-test--emacs-input))
              (portal-terminal-close-all)
              (should-not (portal-terminal-test--state terminal-id))
              (portal-integration-test--focus-web web-window web-id)
              (portal-test-native-key 11 0 "b")
              (portal-test--wait-for-page "ab:2:2" web-id)
              (portal-test-native-key 50 (ash 1 18) "`")
              (portal-integration-test--emacs-input)))
        (portal-terminal-close-all)))))

;; Stills.  A pane that shows a view's buffer without the view shows a
;; dimmed picture of it under the placard.  These read what Emacs drew there.

(declare-function portal-test-drawn-color "test-terminal-input" (x y))
(declare-function portal-test-native-target-frame "test-terminal-input" (title))
(defvar portal-view--still)
(defvar portal-view--still-panes)
(defvar portal-view--still-opacity)
(defvar portal-view--window)
(defvar portal-view--closed-text)
(defvar portal-excalidraw--ready)
(declare-function portal-excalidraw--wait "portal-excalidraw" (predicate))
(declare-function portal-excalidraw--close "portal-excalidraw" ())
(declare-function portal-view--background "portal-view" (frame))
(declare-function portal-view--with-frame-title "portal-view" (frame function))

(defun portal-integration-test--still-image (pane)
  "Return the image PANE shows as its buffer's still, or nil."
  (with-current-buffer (window-buffer pane)
    (when-let* ((overlay (cdr (assq pane portal-view--still-panes)))
                (text (or (overlay-get overlay 'after-string)
                          (overlay-get overlay 'before-string))))
      (get-text-property 0 'display text))))

(defun portal-integration-test--above (pane)
  "Return the height of what PANE shows above its buffer's still, in pixels.
A placard's two lines, and nothing in a buffer with text of its own."
  (if (buffer-local-value 'portal-view--closed-text (window-buffer pane))
      (* 2 (frame-char-height (window-frame pane)))
    0))

(defun portal-integration-test--drawn (x y)
  "Return the color Emacs drew at X Y of the selected frame, as (R G B)."
  (redisplay t)
  (portal-view--with-frame-title (selected-frame) #'portal-test-native-target-frame)
  (unwind-protect
      (portal-test-drawn-color x y)
    (portal-test-native-target-frame nil)))

(defun portal-integration-test--near (color expected)
  "Whether COLOR is EXPECTED, both (R G B), but for a display's rounding."
  (and color (cl-every (lambda (a b) (<= (abs (- a b)) 12)) color expected)))

(defun portal-integration-test--still-fits (pane)
  "Check that PANE shows a still of its buffer's view, fitted to PANE.
PANE shows the buffer of a view that another pane of the selected frame
has: the still is under its placard, or above the buffer's own text.
Return the size the still is shown at, as (WIDTH . HEIGHT)."
  (let* ((view (buffer-local-value 'portal-view--window (window-buffer pane)))
         (frame (window-frame pane))
         (line (frame-char-height frame))
         image)
    (should (and view (not (eq view pane))))
    (portal-terminal-test--wait
     (lambda () (setq image (portal-integration-test--still-image pane))))
    (let* ((data (plist-get (cdr image) :data))
           (wide (lambda (start) (logior (ash (aref data start) 24) (ash (aref data (+ start 1)) 16)
                                         (ash (aref data (+ start 2)) 8) (aref data (+ start 3)))))
           (size (image-size image t frame)))
      ;; A PNG of the view, as large as the view is in the screen's pixels.
      (should-not (multibyte-string-p data))
      (should (string-prefix-p "\211PNG\r\n\032\n" data))
      (should (>= (funcall wide 16) (window-body-width view t)))
      (should (>= (funcall wide 20) (window-body-height view t)))
      (should (< (abs (- (/ (float (funcall wide 16)) (funcall wide 20))
                         (/ (float (window-body-width view t)) (window-body-height view t))))
                 0.02))
      ;; Shown no larger than the view, within the pane, which keeps three
      ;; lines for its text.
      (should (<= 1 (car size) (min (window-body-width pane t) (window-body-width view t))))
      (should (<= line (cdr size) (- (window-body-height pane t) (* 3 line))))
      (should (>= (cdr (window-text-pixel-size pane nil t))
                  (+ (portal-integration-test--above pane) (cdr size))))
      size)))

(defun portal-integration-test--still (pane color)
  "Check that PANE shows a still that is COLOR in its middle, dimmed.
COLOR is (R G B), each from 0 to 255, the color the view shows there.
PANE is as `portal-integration-test--still-fits' has it.  Return the
color Emacs drew in the middle of the still."
  (let* ((size (portal-integration-test--still-fits pane))
         (frame (window-frame pane))
         (edges (window-inside-pixel-edges pane))
         (background (portal-view--background frame))
         (dimmed (cl-mapcar (lambda (channel shift)
                              (round (+ (* portal-view--still-opacity channel)
                                        (* (- 1 portal-view--still-opacity)
                                           (logand (ash background shift) 255)))))
                            color '(-16 -8 0)))
         ;; Emacs drew it there, the view's color dimmed over the frame's own,
         ;; and its own background below it.
         (drawn (portal-integration-test--drawn
                 (+ (nth 0 edges) (/ (car size) 2.0))
                 (+ (nth 1 edges) (portal-integration-test--above pane) (/ (cdr size) 2.0))))
         (placard (portal-integration-test--drawn (+ (nth 0 edges) 2) (- (nth 3 edges) 2))))
    (should (portal-integration-test--near
             placard (mapcar (lambda (shift) (logand (ash background shift) 255)) '(-16 -8 0))))
    (unless (portal-integration-test--near drawn dimmed)
      (ert-fail (list "The still is not the view's color, dimmed" :drawn drawn
                      :expected dimmed :background placard :size size)))
    drawn))

(defun portal-integration-test--still-of-a-new-pane (color)
  "Split the selected pane, which has a view, until the new pane's still is COLOR.
Each pane that appears takes a still of the view as it is then, and the
view may not have drawn COLOR, (R G B), by the first.  Return the pane."
  (let ((deadline (+ (float-time) 20))
        pane drawn)
    (while (and (not drawn) (< (float-time) deadline))
      (when pane (delete-window pane))
      (setq pane (split-window-right))
      (portal-view-sync)
      (setq drawn (ignore-error ert-test-failed
                    (portal-integration-test--still pane color)))
      (unless drawn (sit-for 0.2)))
    (portal-integration-test--still pane color)
    pane))

(ert-deftest portal-integration-a-placard-pane-shows-a-still-of-its-page ()
  :tags '(:gui)
  (skip-unless (fboundp 'portal-test-drawn-color))
  (portal-test--with-web
    (portal-open-url
     "data:text/html,<title>Red</title><body style='margin:0;background:rgb(255,0,0)'>")
    (portal-test--wait-for-page "Red")
    (let* ((target (portal-view-target))
           (buffer (current-buffer))
           (origin (selected-window))
           (pane (split-window-right)))
      (portal-view-sync)
      (should (eq (buffer-local-value 'portal-view--window buffer) origin))
      (portal-integration-test--still pane '(255 0 0))
      ;; The still is a picture: the page changes, and it stays as it was.
      (let ((first (portal-integration-test--still-image pane)))
        (portal--web-load
         target "data:text/html,<title>Blue</title><body style='margin:0;background:rgb(0,0,255)'>")
        (portal-test--wait-for-page "Blue" target)
        ;; A load that ends takes it again.
        (portal-terminal-test--wait
         (lambda () (not (eq (portal-integration-test--still-image pane) first))))
        (portal-integration-test--still pane '(0 0 255)))
      ;; The view comes to this pane, and the pane it left shows the still.
      (select-window pane)
      (portal-view-focus)
      (should (eq (buffer-local-value 'portal-view--window buffer) pane))
      (should-not (portal-integration-test--still-image pane))
      (portal-integration-test--still origin '(0 0 255))
      ;; Panes of another size each fit the picture to themselves: the pane
      ;; split in two, and the pane the split made.
      (let* ((whole (cdr (image-size (portal-integration-test--still-image origin) t)))
             (small (with-selected-window origin (split-window-below))))
        (portal-view-sync)
        (dolist (pane (list origin small))
          (portal-integration-test--still pane '(0 0 255))
          (should (< (cdr (image-size (portal-integration-test--still-image pane) t))
                     whole)))))))

(ert-deftest portal-integration-a-placard-pane-shows-a-still-of-its-terminal ()
  :tags '(:gui)
  (skip-unless (fboundp 'portal-test-drawn-color))
  (portal-terminal-test--session
    (let ((buffer (current-buffer))
          pane)
      ;; The whole terminal in one color, which its shell sees first; its
      ;; next frame shows it.
      (portal-terminal-test--paste "printf '\\033]11;#ff0000\\007'; clear" t)
      (portal-terminal-test--background-becomes portal-terminal-test--target "ff0000")
      ;; A split narrows the terminal, and the still is of the terminal as
      ;; narrow as it is now, not of the frame it showed before the split.
      (setq pane (split-window-right))
      (portal-view-sync)
      (should (eq (buffer-local-value 'portal-view--window buffer) (selected-window)))
      (portal-integration-test--still-fits pane)
      (delete-window pane)
      (portal-integration-test--still-of-a-new-pane '(255 0 0)))))

(ert-deftest portal-integration-a-pane-shows-a-still-above-its-drawings-text ()
  :tags '(:gui)
  (skip-unless (and (eq window-system 'ns) (fboundp 'portal-test-drawn-color)))
  (let ((directory (make-temp-file "portal-drawing-still-" t))
        document)
    (save-window-excursion
      (unwind-protect
          (let ((file (expand-file-name "drawing.excalidraw" directory)))
            ;; A drawing of one red rectangle, larger than any pane.
            (portal-excalidraw-gui--write
             file
             (list (list :id "red" :type "rectangle" :x -4000 :y -4000 :width 8000 :height 8000
                         :angle 0 :strokeColor "#ff0000" :backgroundColor "#ff0000"
                         :fillStyle "solid" :strokeWidth 1 :strokeStyle "solid" :roughness 0
                         :opacity 100 :groupIds [] :frameId :null :roundness :null :seed 1
                         :version 1 :versionNonce 1 :isDeleted :false :boundElements :null
                         :updated 1 :link :null :locked :false)))
            (delete-other-windows)
            (find-file file)
            (setq document (current-buffer))
            ;; A pane shows the drawing's buffer while its page still loads.
            ;; The page finishes loading before it has the drawing, and the
            ;; still from then is of an empty editor.
            (let ((pane (split-window-right)))
              (portal-view-sync)
              (should-not portal-excalidraw--ready)
              (portal-excalidraw--wait (lambda () portal-excalidraw--ready))
              ;; With the drawing on the canvas the pane shows it, though no
              ;; pane appeared and the view never moved.  The buffer holds
              ;; the drawing's text, and the still is above it.
              (portal-terminal-test--wait
               (lambda () (ignore-error ert-test-failed
                            (portal-integration-test--still pane '(255 0 0)))))
              (should-not portal-view--closed-text)
              (should (string-prefix-p "{" (buffer-string))))
            ;; A pane split from the view's shows the end of the text, where
            ;; point is; it goes to the start, where the still is.
            (delete-other-windows)
            (goto-char (point-max))
            (let ((pane (split-window-right)))
              (portal-view-sync)
              (portal-integration-test--still pane '(255 0 0))
              (should (= (window-start pane) (point-min)))))
        (when (buffer-live-p document)
          (with-current-buffer document
            (portal-excalidraw--close)
            (set-buffer-modified-p nil)
            (kill-buffer document)))
        (delete-directory directory t)))))

(defun portal-integration-test--read-pid (receipt)
  "Wait until RECEIPT holds a full PID line and return it as a number."
  (let (pid)
    (portal-terminal-test--wait
     (lambda ()
       (when (file-exists-p receipt)
         (with-temp-buffer
           (insert-file-contents receipt)
           (when (string-match "\\`\\([0-9]+\\)\n" (buffer-string))
             (setq pid (string-to-number (match-string 1 (buffer-string)))))))))
    pid))

(ert-deftest portal-integration-frame-deletion-hides-terminal-and-web-views ()
  :tags '(:gui)
  (skip-unless (eq window-system 'ns))
  (let ((frame (make-frame))
        (receipt (make-temp-name (expand-file-name "portal-frame-shell-" temporary-file-directory)))
        terminal-id terminal-buffer web-id web-buffer pid)
    (unwind-protect
        (progn
          (select-frame-set-input-focus frame)
          (sit-for 0.1)
          (portal-terminal)
          (setq terminal-id (portal-view-target) terminal-buffer (current-buffer))
          (portal-terminal-test--paste
           (format "echo $$ > %s" (shell-quote-argument receipt)) t terminal-id)
          (setq pid (portal-integration-test--read-pid receipt))
          (should (process-attributes pid))
          (select-window (split-window-right))
          (portal-open-url portal-integration-test--page)
          (setq web-id (portal-view-target) web-buffer (current-buffer))
          (portal-test--wait-for-page "Ready" web-id)
          (delete-frame frame)
          ;; Both views are hidden, not ended, and come back when shown.
          (should-not (plist-get (portal--inspect web-id) :visible))
          (should-not (plist-get (portal-terminal-test--state terminal-id) :visible))
          (sit-for 0.5)
          (should (process-attributes pid))
          (switch-to-buffer terminal-buffer)
          (portal-terminal-focus)
          (should (plist-get (portal-terminal-test--state terminal-id) :focused))
          (delete-file receipt)
          (portal-terminal-test--paste
           (format "echo $$ > %s" (shell-quote-argument receipt)) t terminal-id)
          (should (= pid (portal-integration-test--read-pid receipt)))
          ;; The command gives the keyboard back to Emacs, the shell still live.
          (call-interactively #'portal-terminal-unfocus)
          (should-not (plist-get (portal-terminal-test--state terminal-id) :focused))
          (should (plist-get (portal-terminal-test--state terminal-id) :ready))
          (switch-to-buffer web-buffer)
          (should (portal-test--shown web-id (selected-window)))
          (portal-test--wait-for-page "Ready" web-id))
      (when (frame-live-p frame) (delete-frame frame))
      (portal-terminal-close-all)
      (when (buffer-live-p terminal-buffer) (kill-buffer terminal-buffer))
      (when (buffer-live-p web-buffer) (kill-buffer web-buffer))
      (when (file-exists-p receipt) (delete-file receipt)))))

(provide 'portal-integration-tests)
;;; portal-integration-tests.el ends here
