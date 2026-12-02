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
