;;; portal-terminal-sidebar-tests.el --- The sidebar of terminals -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
(require 'ert)
(require 'portal-fake-native
         (expand-file-name "portal-fake-native"
                           (file-name-directory
                            (or load-file-name
                                (bound-and-true-p byte-compile-current-file)
                                buffer-file-name))))
(require 'portal-terminal)
(require 'portal-terminal-sidebar)

;; The sidebar with Portal's own terminals, against the fake native module:
;; its rows, its window, its keys and its width.  Rex sessions and blocks,
;; folding and updates from a server's events are in test/portal-rex-tests.el,
;; against the fake Rex server.  Batch Emacs does not redisplay, so a test
;; runs what redisplay would, `window-size-change-functions', itself, and
;; flushes any scheduled redraw timer directly.

(defvar portal-sidebar-test--directory nil "This test's temporary directory.")

(defmacro portal-sidebar-test--environment (&rest body)
  "Run BODY in one window, from a file buffer in project one/app.
The directory holds projects one/app and two/app.  Kill every buffer BODY
made, the sidebar's too, and delete the directory, afterwards.  The
sidebar's width and folds are as they were."
  (declare (indent 0))
  `(let* ((portal-sidebar-test--directory (file-truename (make-temp-file "portal-sidebar-" t)))
          (context (frame-parameter nil 'portal-project-context))
          (initial-buffers (buffer-list))
          (portal-terminal-confirm-kill nil)
          (portal-terminal-sidebar-width 32)
          (portal-terminal-sidebar--folded nil)
          (display-buffer-alist nil))
     (portal-fake-native-reset)
     (dolist (folder '("one/app/.git" "two/app/.git"))
       (make-directory (portal-sidebar-test--path folder) t))
     (save-window-excursion
       (unwind-protect
           (progn (delete-other-windows)
                  (switch-to-buffer (get-buffer-create "sidebar-file.el"))
                  (setq buffer-file-name (portal-sidebar-test--path "one/app/file.el")
                        default-directory (file-name-directory buffer-file-name))
                  (portal-project--remember)
                  ,@body)
         (portal-terminal-quick-dismiss)
         (dolist (buffer (cl-set-difference (buffer-list) initial-buffers))
           (when (buffer-live-p buffer) (kill-buffer buffer)))
         (set-frame-parameter nil 'portal-project-context context)
         (delete-directory portal-sidebar-test--directory t)))
     (should-not (portal-view-buffers))
     ;; Killed, the sidebar follows nothing.
     (should-not (memq #'portal-terminal-sidebar--schedule portal-rex-status-functions))
     (should-not (memq #'portal-terminal-sidebar--buffers-changed buffer-list-update-hook))))

(defun portal-sidebar-test--path (name)
  "Return NAME in this test's directory."
  (expand-file-name name portal-sidebar-test--directory))

(defun portal-sidebar-test--open (folder &optional name)
  "Start a terminal in FOLDER, named NAME if given, and return its buffer.
It is shown in the selected window."
  (let ((default-directory (file-name-as-directory (portal-sidebar-test--path folder))))
    (portal-terminal-new)
    (when name (portal-terminal-rename name))
    (current-buffer)))

(defun portal-sidebar-test--lines ()
  "Return the sidebar's lines, as plain text with trailing spaces left out."
  (with-current-buffer portal-terminal-sidebar--name
    (mapcar #'string-trim-right
            (split-string (buffer-substring-no-properties (point-min) (point-max)) "\n" t))))

(defun portal-sidebar-test--rows ()
  "Return the sidebar's lines trimmed, each run of spaces in them one space."
  (mapcar (lambda (line) (replace-regexp-in-string " +" " " (string-trim line)))
          (portal-sidebar-test--lines)))

(defun portal-sidebar-test--window ()
  "Return the window of the selected frame that shows the sidebar, or nil."
  (get-buffer-window portal-terminal-sidebar--name))

(defun portal-sidebar-test--on (text)
  "Move point in the sidebar, and its window's, to the line that holds TEXT."
  (with-current-buffer portal-terminal-sidebar--name
    (goto-char (point-min))
    (search-forward text)
    (beginning-of-line)
    (when-let* ((window (portal-sidebar-test--window)))
      (set-window-point window (point)))))

(defun portal-sidebar-test--status (buffer state &rest status)
  "Give terminal BUFFER the STATE a Rex block's program reports, with STATUS.
STATUS holds the other keys of `:status' in `portal-terminal-metadata'."
  (with-current-buffer buffer
    (setq portal-terminal--status
          (append (list :state state) status
                  (list :time (float-time) :waiting (not (eq state 'working)))))))

(defun portal-sidebar-test--resized ()
  "Run what redisplay runs for the sidebar's window after a resize."
  (let ((window (portal-sidebar-test--window)))
    (with-current-buffer (window-buffer window)
      (run-hook-with-args 'window-size-change-functions window))))

(defun portal-sidebar-test--settle ()
  "Run the sidebar's pending redraw timer, if one is scheduled."
  (when (timerp portal-terminal-sidebar--timer)
    (let ((timer portal-terminal-sidebar--timer))
      (cancel-timer timer)
      (apply (timer--function timer) (timer--args timer)))))

(ert-deftest portal-terminal-sidebar-lists-portal-terminals-at-the-root ()
  (portal-sidebar-test--environment
    (let* ((file (current-buffer))
           (first (portal-sidebar-test--open "one/app"))
           (second (portal-sidebar-test--open "two/app" "server")))
      (portal-fake-native-report (buffer-local-value 'portal-view--target first)
                                 :program "/bin/zsh")
      ;; A quick terminal is left out.
      (switch-to-buffer file)
      (portal-terminal-toggle)
      (portal-terminal-quick-dismiss)
      (should (equal (funcall portal-terminal-sidebar-entries-function) (list first second)))
      (should (equal (portal-terminal-sidebar-buffers) (list first second)))
      (portal-terminal-sidebar)
      ;; No Rex connection: no heading, the terminals in the order they
      ;; were made, named without the asterisks.  Batch Emacs has no font
      ;; for an icon, so the program's initial is in its place and its
      ;; name at the right.
      (let ((lines (portal-sidebar-test--lines)))
        (should (equal (portal-sidebar-test--rows) '("Z terminal: app zsh" "server")))
        (should (string-prefix-p " Z  terminal: app" (car lines)))
        (should (string-prefix-p "    server" (cadr lines)))
        ;; Drawn to the window's width, less a column, where the name
        ;; ends while the row has no status.
        (should (= (string-width (car lines))
                   (1- (window-max-chars-per-line (portal-sidebar-test--window))))))
      (with-current-buffer portal-terminal-sidebar--name
        (goto-char (point-min))
        (should (eq (get-text-property (+ (point) 1) 'face) 'portal-terminal-sidebar-program))
        (should (eq (get-text-property (+ (point) 4) 'face) 'portal-terminal-sidebar-terminal))
        (should (eq (get-text-property (- (line-end-position) 1) 'face)
                    'portal-terminal-sidebar-program))
        (should mode-line-format)
        (should-not (portal-terminal-sidebar--mode-line-status))
        (should (equal (substring-no-properties (portal-terminal-sidebar--mode-line-count)) " 2 ")))
      ;; With none, it says so.
      (kill-buffer first)
      (kill-buffer second)
      (portal-sidebar-test--settle)
      (should (equal (portal-sidebar-test--lines) '(" No terminals")))
      (with-current-buffer portal-terminal-sidebar--name
        (should (equal (substring-no-properties (portal-terminal-sidebar--mode-line-count)) " 0 "))))))

(ert-deftest portal-terminal-sidebar-shows-the-title-of-a-terminal-nobody-named ()
  (portal-sidebar-test--environment
    (let* ((file (current-buffer))
           (plain (portal-sidebar-test--open "one/app"))
           (named (portal-sidebar-test--open "two/app" "server"))
           (title (lambda (buffer text)
                    (portal-fake-native-report (buffer-local-value 'portal-view--target buffer)
                                               :title text)
                    (portal-sidebar-test--settle))))
      (switch-to-buffer file)
      (portal-terminal-sidebar)
      (should (equal (portal-sidebar-test--rows) '("terminal: app" "server")))
      ;; A title its program sets shows for the terminal with the name
      ;; Portal gave it, on one line; a name given wins.
      (funcall title plain "Fix the\nflaky test")
      (funcall title named "π - workspace")
      (should (equal (portal-sidebar-test--rows) '("Fix the flaky test" "server")))
      ;; Its buffer keeps its name.
      (should (equal (buffer-name plain) "*terminal: app*"))
      ;; A title that changes shows; one cleared gives the name back.
      (funcall title plain "Review the patch")
      (should (equal (portal-sidebar-test--rows) '("Review the patch" "server")))
      (funcall title plain "")
      (should (equal (portal-sidebar-test--rows) '("terminal: app" "server")))
      ;; Named by hand, by any rename, it shows its name.
      (funcall title plain "Review the patch")
      (with-current-buffer plain (rename-buffer "review"))
      (portal-sidebar-test--settle)
      (should (equal (portal-sidebar-test--rows) '("review" "server"))))))

(ert-deftest portal-terminal-sidebar-marks-each-state ()
  (portal-sidebar-test--environment
    (let ((blocked (portal-sidebar-test--open "one/app" "asking"))
          (bare (portal-sidebar-test--open "one/app" "permission"))
          (failed (portal-sidebar-test--open "one/app" "failed"))
          (done (portal-sidebar-test--open "one/app" "done"))
          (working (portal-sidebar-test--open "one/app" "working"))
          (idle (portal-sidebar-test--open "one/app" "shell")))
      (ignore idle)
      (portal-sidebar-test--status blocked 'blocked :kind "question" :app "claude-code"
                                   :message (concat "Clean up the task now? " (make-string 80 ?x)))
      (portal-sidebar-test--status bare 'blocked :kind "permission")
      (portal-sidebar-test--status failed 'error :app "codex" :message "API error")
      (portal-sidebar-test--status done 'done :app "claude-code" :message "Finished")
      (portal-sidebar-test--status working 'working :app "claude-code" :message "Reading slides.ts")
      (portal-terminal-sidebar)
      (let ((lines (portal-sidebar-test--lines)))
        ;; A row ends with its mark.  A blocked or failed one has its
        ;; message on a second line, cut to the window; one without a
        ;; message, why it is blocked.  A done or working row has its mark
        ;; alone.  The app is the program.
        (should (equal (portal-sidebar-test--rows)
                       (list "C asking claude-code ●"
                             (string-trim
                              (truncate-string-to-width
                               (concat "    Clean up the task now? " (make-string 80 ?x))
                               (1- (window-max-chars-per-line (portal-sidebar-test--window)))
                               nil nil t))
                             "permission ●"
                             "permission"
                             "C failed codex ✗"
                             "API error"
                             "C done claude-code ✓"
                             "C working claude-code ⋯"
                             "shell")))
        (should (string-suffix-p "…" (nth 1 lines)))
        ;; The message starts under the name.
        (should (string-prefix-p "    Clean" (nth 1 lines))))
      ;; The marks, each the last character of its row, and the messages
      ;; in the status faces.
      (with-current-buffer portal-terminal-sidebar--name
        (goto-char (point-min))
        (pcase-dolist (`(,face . ,message)
                       '((portal-terminal-status-blocked) (portal-terminal-status-blocked . t)
                         (portal-terminal-status-blocked) (portal-terminal-status-blocked . t)
                         (portal-terminal-status-error) (portal-terminal-status-error . t)
                         (portal-terminal-status-done) (portal-terminal-status-working)
                         (nil)))
          (should (eq (get-text-property (if message
                                             (progn (skip-chars-forward " ") (point))
                                           (1- (line-end-position)))
                                         'face)
                      face))
          (forward-line 1))
        ;; A working row's name carries `portal-terminal-sidebar-working'; others do not.
        (goto-char (point-min))
        (forward-line 7)
        (should (memq 'portal-terminal-sidebar-working
                      (ensure-list (get-text-property (+ (line-beginning-position) 4) 'face))))
        (forward-line 1)
        (should-not (memq 'portal-terminal-sidebar-working
                          (ensure-list (get-text-property (+ (line-beginning-position) 4) 'face)))))
      ;; Seen, a finished row keeps its place, its mark and its message,
      ;; dimmed: it still waits, and does not look like an idle shell.
      (portal-sidebar-test--status failed 'error :app "codex" :message "API error" :seen t)
      (portal-sidebar-test--status done 'done :app "claude-code" :message "Finished" :seen t)
      (portal-sidebar-test--status blocked 'blocked :kind "permission" :seen t)
      (portal-terminal-sidebar--schedule)
      (portal-sidebar-test--settle)
      (should (equal (seq-drop (portal-sidebar-test--rows) 2)
                     '("permission ●" "permission" "C failed codex ✗" "API error"
                       "C done claude-code ✓" "C working claude-code ⋯" "shell")))
      (with-current-buffer portal-terminal-sidebar--name
        (goto-char (point-min))
        (pcase-dolist (`(,face . ,message)
                       '((portal-terminal-status-blocked) (portal-terminal-status-blocked . t)
                         (portal-terminal-status-blocked) (portal-terminal-status-blocked . t)
                         (portal-terminal-status-seen) (portal-terminal-status-seen . t)
                         (portal-terminal-status-seen)))
          (should (eq (get-text-property (if message
                                             (progn (skip-chars-forward " ") (point))
                                           (1- (line-end-position)))
                                         'face)
                      face))
          (forward-line 1))))))

(defmacro portal-sidebar-test--with-fonts (fonts &rest body)
  "Run BODY on a frame whose fonts for characters are FONTS.
FONTS is an alist of a character and the name of the font that draws it,
as `face-font' gives it; a character not in it has no font."
  (declare (indent 1))
  `(cl-letf (((symbol-function 'face-font)
              (lambda (_face &optional _frame character) (alist-get character ,fonts))))
     ,@body))

(ert-deftest portal-terminal-sidebar-starts-a-row-with-its-programs-icon ()
  (portal-sidebar-test--environment
    (let* ((nerd "-*-JetBrainsMono Nerd Font-regular-normal-normal-*-13-*-*-*-m-0-iso10646-1")
           (portal-terminal-sidebar-program-icons
            '(("claude-code" . "\uEC82") ("zsh" . "\uE6B9") ("codex" . "\uEC81") ("pi" . "π")
              ("fish" . "\uE000")))
           (programs '(("agent" . "/opt/bin/claude") ("shell" . "/bin/zsh")
                       ("other" . "/opt/bin/codex") ("letter" . "/opt/bin/pi")
                       ("fishy" . "/opt/bin/fish") ("gravity" . "/opt/bin/agy") ("new")))
           (buffers (mapcar (lambda (entry)
                              (let ((buffer (portal-sidebar-test--open "one/app" (car entry))))
                                (when (cdr entry)
                                  (portal-fake-native-report
                                   (buffer-local-value 'portal-view--target buffer)
                                   :program (cdr entry)))
                                buffer))
                            programs)))
      (portal-sidebar-test--status (car buffers) 'working :app "claude-code")
      (portal-sidebar-test--status (nth 5 buffers) 'blocked :kind "question" :message "Which?")
      ;; A Nerd Font draws Claude's and zsh's icons.  Another font draws
      ;; the private-use character that is OpenAI's there, and a plain
      ;; font the letter; no font draws fish's.
      (portal-sidebar-test--with-fonts
          `((#xEC82 . ,nerd) (#xE6B9 . "-*-Hack NFM-regular-normal-normal-*-13-*-*-*-m-0-iso10646-1")
            (#xEC81 . "-*-Hannotate TC-regular-normal-normal-*-13-*-*-*-p-0-iso10646-1")
            (?π . "-*-Menlo-regular-normal-normal-*-13-*-*-*-m-0-iso10646-1"))
        (portal-terminal-sidebar)
        ;; A program with an icon starts with it, by its app or its file's
        ;; name, and has no name at the right.  One whose icon the frame
        ;; does not draw as meant, or without one, starts with its initial
        ;; and keeps its name, before the mark.  A terminal whose program
        ;; is not known has neither.
        (should (equal (portal-sidebar-test--rows)
                       '("\uEC82 agent ⋯" "\uE6B9 shell" "C other codex" "π letter"
                         "F fishy fish" "A gravity agy ●" "Which?" "new")))
        ;; The names start in one column, two after the icon's.
        (dolist (line (portal-sidebar-test--lines))
          (should (string-match-p "\\` .  [^ ]" line)))
        ;; Program icons take their face from `portal-terminal-sidebar-program-faces';
        ;; unlisted icons stay default and fallback initials keep `portal-terminal-sidebar-program'.
        (with-current-buffer portal-terminal-sidebar--name
          (goto-char (point-min))
          (should (equal (get-text-property (1+ (line-beginning-position)) 'face)
                         (cdr (assoc "claude-code" portal-terminal-sidebar-program-faces))))
          (forward-line 1)
          (should-not (get-text-property (1+ (line-beginning-position)) 'face))
          (forward-line 1)
          (should (eq (get-text-property (1+ (line-beginning-position)) 'face)
                      'portal-terminal-sidebar-program)))
        ;; A name ends its row until a mark does.
        (let ((lines (portal-sidebar-test--lines)))
          (should (= (string-width (nth 2 lines)) (string-width (nth 5 lines))))
          (should (string-suffix-p " codex" (nth 2 lines)))
          (should (string-suffix-p " agy ●" (nth 5 lines))))
        ;; Any font is trusted once the option matches it.
        (let ((portal-terminal-sidebar-icon-fonts "Hannotate"))
          (with-current-buffer portal-terminal-sidebar--name (revert-buffer))
          (should (equal (seq-take (portal-sidebar-test--rows) 3)
                         '("C agent claude-code ⋯" "Z shell zsh" "\uEC81 other"))))))))

(ert-deftest portal-terminal-sidebar-names-versioned-installers-and-antigravity ()
  ;; Native installers that put version-numbered binaries under
  ;; `<name>/versions/<version>' (like Claude Code) resolve to `<name>',
  ;; and Antigravity has default icons and faces under both `antigravity'
  ;; and `agy'.
  (portal-sidebar-test--environment
    (let* ((nerd "-*-JetBrainsMono Nerd Font-regular-normal-normal-*-13-*-*-*-m-0-iso10646-1")
           (claude (portal-sidebar-test--open "one/app" "claude"))
           (agy (portal-sidebar-test--open "one/app" "agy"))
           (antigravity (portal-sidebar-test--open "one/app" "antigravity")))
      (portal-fake-native-report (buffer-local-value 'portal-view--target claude)
                                 :program "/Users/test/.local/share/claude/versions/2.1.333")
      (portal-fake-native-report (buffer-local-value 'portal-view--target agy)
                                 :program "/opt/bin/agy")
      (portal-fake-native-report (buffer-local-value 'portal-view--target antigravity)
                                 :program "/Users/test/.local/share/mise/installs/antigravity-cli/1.5.13/antigravity")
      (should (equal (portal-terminal-sidebar--program claude) "claude"))
      (should (equal (portal-terminal-sidebar--program agy) "agy"))
      (should (equal (portal-terminal-sidebar--program antigravity) "antigravity"))
      (portal-sidebar-test--with-fonts `((#xEC82 . ,nerd) (#xEC21 . ,nerd))
        (portal-terminal-sidebar)
        (should (equal (portal-sidebar-test--rows)
                       '("\uEC82 claude" "\uEC21 agy" "\uEC21 antigravity")))
        (with-current-buffer portal-terminal-sidebar--name
          (goto-char (point-min))
          (should (equal (get-text-property (1+ (line-beginning-position)) 'face)
                         (cdr (assoc "claude" portal-terminal-sidebar-program-faces))))
          (forward-line 1)
          (should (equal (get-text-property (1+ (line-beginning-position)) 'face)
                         (cdr (assoc "agy" portal-terminal-sidebar-program-faces))))
          (forward-line 1)
          (should (equal (get-text-property (1+ (line-beginning-position)) 'face)
                         (cdr (assoc "antigravity" portal-terminal-sidebar-program-faces)))))))))

(ert-deftest portal-terminal-sidebar-uses-an-icon-only-where-every-frame-draws-it ()
  ;; The sidebar is one buffer on every frame that shows it: an icon one
  ;; of them has no Nerd Font for is used on none.
  (let ((portal-terminal-sidebar-program-icons '(("claude" . "\uEC82") ("zsh" . "\uE6B9")))
        (nerd "-*-Hack Nerd Font-regular-normal-normal-*-13-*-*-*-m-0-iso10646-1"))
    (cl-letf (((symbol-function 'face-font)
               (lambda (_face &optional frame character)
                 (cond ((eq frame 'nerd) nerd)
                       ((eq character #xE6B9) nerd)
                       (t "-*-Hannotate TC-regular-normal-normal-*-13-*-*-*-p-0-iso10646-1")))))
      (should (equal (portal-terminal-sidebar--icons '(nerd))
                     portal-terminal-sidebar-program-icons))
      (should (equal (portal-terminal-sidebar--icons '(nerd other)) '(("zsh" . "\uE6B9"))))
      (should (equal (portal-terminal-sidebar--icons '(other nerd)) '(("zsh" . "\uE6B9")))))))

(ert-deftest portal-terminal-sidebar-draws-afresh-for-another-frame ()
  ;; A window of another frame comes to show the sidebar, as a tab
  ;; restored there does, with nothing else changed: what redisplay runs
  ;; then draws it afresh, without the icon that frame has no font for.
  (portal-sidebar-test--environment
    (let* ((portal-terminal-sidebar-program-icons '(("zsh" . "\uE6B9")))
           (file (current-buffer))
           (terminal (portal-sidebar-test--open "one/app" "shell"))
           (frames (list (selected-frame))))
      (portal-fake-native-report (buffer-local-value 'portal-view--target terminal)
                                 :program "/bin/zsh")
      (switch-to-buffer file)
      (cl-letf (((symbol-function 'face-font)
                 (lambda (_face &optional frame _character)
                   (and (framep frame)
                        "-*-Hack Nerd Font-regular-normal-normal-*-13-*-*-*-m-0-iso10646-1")))
                ((symbol-function 'portal-terminal-sidebar--frames) (lambda () frames)))
        (portal-terminal-sidebar)
        (should (equal (portal-sidebar-test--rows) '("\uE6B9 shell")))
        (run-hook-with-args 'window-buffer-change-functions (selected-frame))
        (portal-sidebar-test--settle)
        (should (equal (portal-sidebar-test--rows) '("\uE6B9 shell")))
        (setq frames (list (selected-frame) 'plain))
        (run-hook-with-args 'window-buffer-change-functions (selected-frame))
        (portal-sidebar-test--settle)
        (should (equal (portal-sidebar-test--rows) '("Z shell zsh")))
        ;; That frame's window gone, the icon is back.
        (setq frames (list (selected-frame)))
        (run-hook-with-args 'window-buffer-change-functions (selected-frame))
        (portal-sidebar-test--settle)
        (should (equal (portal-sidebar-test--rows) '("\uE6B9 shell")))))))

(ert-deftest portal-terminal-sidebar-keeps-the-mark-on-a-narrow-row ()
  ;; On a line too narrow for the name, the program and the mark, the
  ;; program is left out and the mark stays at the right.
  (should (equal (portal-terminal-sidebar--line "   " "linux-web-view" nil "claude-code" 22 "●")
                 "   linux-web-view    ●"))
  (should (equal (portal-terminal-sidebar--line "   " "linux-web-view" nil "claude-code" 34 "●")
                 "   linux-web-view    claude-code ●"))
  (should (equal (portal-terminal-sidebar--line "   " "linux-web-view-page" nil "claude-code" 33 "●")
                 "   linux-web-view-… claude-code ●"))
  ;; A blank mark's place is kept before the program, which ends the
  ;; line: the name is cut the same with a mark and without.
  (should (equal (portal-terminal-sidebar--line "   " "linux-web-view-page" nil "claude-code" 33 " ")
                 "   linux-web-view-…   claude-code"))
  (should (equal (portal-terminal-sidebar--line "   " "linux-web-view" nil "claude-code" 22 " ")
                 "   linux-web-view     ")))

(ert-deftest portal-terminal-sidebar-shows-and-hides-beside-the-selection ()
  (portal-sidebar-test--environment
    (let* ((terminal (portal-sidebar-test--open "one/app"))
           (main (selected-window)))
      ;; Shown on the left, 32 columns, without selecting it.
      (portal-terminal-sidebar)
      (let ((window (portal-sidebar-test--window)))
        (should window)
        (should (eq (selected-window) main))
        (should (eq (window-parameter window 'window-side) 'left))
        (should (= (window-total-width window) 32))
        (should (window-parameter window 'no-delete-other-windows))
        (should (window-preserved-size window t))
        (should (eq (car (window-edges window)) 0))
        ;; C-x 1 keeps it.
        (delete-other-windows)
        (should (window-live-p window))
        ;; Point stays where it was through a hide and a show.
        (portal-sidebar-test--on "terminal")
        (with-current-buffer portal-terminal-sidebar--name
          (forward-char 2)
          (set-window-point window (point))))
      (let ((point (with-current-buffer portal-terminal-sidebar--name (point))))
        (portal-terminal-sidebar)
        (should-not (portal-sidebar-test--window))
        (should (eq (selected-window) main))
        (should (eq (window-buffer main) terminal))
        (portal-terminal-sidebar)
        (should (eq (selected-window) main))
        (should (= (window-point (portal-sidebar-test--window)) point)))
      ;; Selecting it shows it first if need be.
      (portal-terminal-sidebar)
      (portal-terminal-sidebar-select)
      (should (eq (window-buffer) (get-buffer portal-terminal-sidebar--name)))
      (portal-terminal-sidebar-select)
      (should (eq (window-buffer) (get-buffer portal-terminal-sidebar--name)))
      ;; From the sidebar itself, the toggle hides it.
      (portal-terminal-sidebar)
      (should-not (portal-sidebar-test--window))
      (should (window-live-p main))
      ;; The user's own rule wins.
      (let ((display-buffer-alist
             `((,(regexp-quote portal-terminal-sidebar--name) display-buffer-in-side-window
                (side . right) (window-width . 40)))))
        (portal-terminal-sidebar)
        (should (eq (window-parameter (portal-sidebar-test--window) 'window-side) 'right))
        (should (= (window-total-width (portal-sidebar-test--window)) 40))
        (portal-terminal-sidebar)))))

(ert-deftest portal-terminal-sidebar-keeps-the-width-given ()
  (portal-sidebar-test--environment
    (portal-fake-native-report (buffer-local-value 'portal-view--target
                                                   (portal-sidebar-test--open "one/app"))
                               :program "/bin/zsh")
    (split-window-right)
    (portal-terminal-sidebar)
    (portal-sidebar-test--resized)
    (should (= portal-terminal-sidebar-width 32))
    ;; C-x } in the sidebar, as a drag on its edge does.
    (with-selected-window (portal-sidebar-test--window)
      (enlarge-window-horizontally 6))
    (portal-sidebar-test--resized)
    (should (= portal-terminal-sidebar-width 38))
    ;; Balancing leaves it, as a preserved width.
    (balance-windows)
    (should (= (window-total-width (portal-sidebar-test--window)) 38))
    ;; Drawn afresh to the new width.
    (portal-sidebar-test--settle)
    (should (= (string-width (car (with-current-buffer portal-terminal-sidebar--name
                                    (split-string (buffer-string) "\n"))))
               (1- (window-max-chars-per-line (portal-sidebar-test--window)))))
    ;; Hidden and shown again, it comes back at that width.
    (portal-terminal-sidebar)
    (portal-terminal-sidebar)
    (should (= (window-total-width (portal-sidebar-test--window)) 38))
    (balance-windows)
    (should (= (window-total-width (portal-sidebar-test--window)) 38))
    ;; With savehist, it lasts across Emacs sessions.
    (require 'savehist)
    (should (memq 'portal-terminal-sidebar-width savehist-additional-variables))))

(ert-deftest portal-terminal-sidebar-visits-from-the-side-window ()
  (portal-sidebar-test--environment
    (let* ((file (current-buffer))
           (first (portal-sidebar-test--open "one/app" "first"))
           (second (portal-sidebar-test--open "two/app" "second"))
           (main (selected-window)))
      (switch-to-buffer file)
      (portal-terminal-sidebar-select)
      (let ((sidebar (selected-window)))
        ;; RET: in the window used last, selected.
        (portal-sidebar-test--on "first")
        (call-interactively (keymap-lookup portal-terminal-sidebar-mode-map "RET"))
        (should (eq (selected-window) main))
        (should (eq (window-buffer main) first))
        (should (eq (window-buffer sidebar) (get-buffer portal-terminal-sidebar--name)))
        ;; C-o: shown there, and the sidebar stays selected.
        (select-window sidebar)
        (portal-sidebar-test--on "second")
        (call-interactively (keymap-lookup portal-terminal-sidebar-mode-map "C-o"))
        (should (eq (selected-window) sidebar))
        (should (eq (window-buffer main) second))
        ;; o: in another window, selected.
        (portal-sidebar-test--on "first")
        (call-interactively (keymap-lookup portal-terminal-sidebar-mode-map "o"))
        (should-not (memq (selected-window) (list main sidebar)))
        (should (eq (window-buffer) first))
        (should (eq (window-buffer main) second))
        ;; c: one of Portal's own, from a row at the root, in the window used last.
        (select-window sidebar)
        (let ((used (get-mru-window nil nil t)))
          (call-interactively (keymap-lookup portal-terminal-sidebar-mode-map "c"))
          (should (eq (selected-window) used))
          (should (portal-terminal-metadata (window-buffer used)))
          (should-not (memq (window-buffer used) (list first second))))
        ;; On no row, nothing is visited.
        (select-window sidebar)
        (goto-char (point-max))
        (should-error (portal-terminal-sidebar-visit) :type 'user-error)
        (should-error (portal-terminal-sidebar-toggle-fold) :type 'user-error)))))

(ert-deftest portal-terminal-sidebar-kills-only-the-row-at-point ()
  (portal-sidebar-test--environment
    (let* ((main (selected-window))
           (target (portal-sidebar-test--open "one/app" "target"))
           (other (portal-sidebar-test--open "two/app" "other"))
           (portal-terminal-sidebar-entries-function
            (lambda () `((group (:label "Group") ,@(portal-terminal-buffers))))))
      (portal-terminal-sidebar-select)
      (let ((sidebar (selected-window))
            (kill-row (key-binding "D")))
        (portal-sidebar-test--on "Group")
        (should-error (call-interactively kill-row) :type 'user-error)
        (portal-sidebar-test--on "target")
        (portal-terminal-sidebar--post-command)
        (should (eq (window-buffer main) target))
        ;; A refused kill leaves both the row and its terminal alive.
        (with-current-buffer target (add-hook 'kill-buffer-query-functions #'ignore nil t))
        (call-interactively kill-row)
        (should (buffer-live-p target))
        (with-current-buffer target (remove-hook 'kill-buffer-query-functions #'ignore t))
        (portal-terminal-sidebar--post-command)
        (should (eq (window-buffer main) target))
        (call-interactively kill-row)
        (should-not (buffer-live-p target))
        (should (eq (selected-window) sidebar))
        (should (eq (window-buffer main) other))
        (portal-sidebar-test--settle)
        (should (equal (portal-sidebar-test--rows) '("Group" "other")))))))

(ert-deftest portal-terminal-sidebar-highlights-the-terminal-in-use ()
  (portal-sidebar-test--environment
    (let* ((first (portal-sidebar-test--open "one/app" "first"))
           (second (portal-sidebar-test--open "two/app" "second"))
           (main (selected-window))
           (highlighted (lambda ()
                          (with-current-buffer portal-terminal-sidebar--name
                            (let ((overlay portal-terminal-sidebar--overlay))
                              (and (overlay-buffer overlay)
                                   (get-text-property (overlay-start overlay)
                                                      'portal-terminal-sidebar-item)))))))
      (portal-terminal-sidebar)
      (should (eq (funcall highlighted) second))
      ;; It follows the selected window, without a redraw.
      (let ((drawn portal-terminal-sidebar--drawn-at))
        (switch-to-buffer first)
        (run-hook-with-args 'window-buffer-change-functions (selected-frame))
        (should (eq (funcall highlighted) first))
        (let ((other (split-window)))
          (select-window other)
          (switch-to-buffer second)
          (run-hook-with-args 'window-selection-change-functions (selected-frame))
          (should (eq (funcall highlighted) second))
          ;; From the sidebar itself, that of the window used last.
          (select-window main)
          (portal-terminal-sidebar-select)
          (run-hook-with-args 'window-selection-change-functions (selected-frame))
          (should (eq (funcall highlighted) first))
          ;; A buffer that is no terminal highlights nothing.
          (select-window other)
          (switch-to-buffer "sidebar-file.el")
          (run-hook-with-args 'window-buffer-change-functions (selected-frame))
          (should-not (funcall highlighted)))
        (should (= portal-terminal-sidebar--drawn-at drawn))))))

(ert-deftest portal-terminal-sidebar-follows-terminals-with-no-key-pressed ()
  (portal-sidebar-test--environment
    (let ((file (current-buffer))
          (first (portal-sidebar-test--open "one/app" "first")))
      (switch-to-buffer file)
      (portal-terminal-sidebar)
      (should (equal (portal-sidebar-test--rows) '("first")))
      ;; A terminal starts, gets a program, is renamed and ends.
      (let ((second (portal-sidebar-test--open "two/app" "second")))
        (switch-to-buffer file)
        (portal-sidebar-test--settle)
        (should (equal (portal-sidebar-test--rows) '("first" "second")))
        (portal-sidebar-test--on "second")
        (portal-fake-native-report (buffer-local-value 'portal-view--target second)
                                   :program "/opt/bin/claude")
        (portal-sidebar-test--settle)
        (should (equal (portal-sidebar-test--rows) '("first" "C second claude")))
        (with-current-buffer second (portal-terminal-rename "api"))
        (portal-sidebar-test--settle)
        (should (equal (portal-sidebar-test--rows) '("first" "C api claude")))
        ;; Point stayed on its row.
        (with-current-buffer portal-terminal-sidebar--name
          (should (eq (get-text-property (window-point (portal-sidebar-test--window))
                                         'portal-terminal-sidebar-item)
                      second)))
        (kill-buffer first)
        (portal-sidebar-test--settle)
        (should (equal (length (portal-sidebar-test--lines)) 1)))
      ;; Hidden, it is not drawn; shown again, it is drawn first.
      (portal-terminal-sidebar)
      (let ((drawn portal-terminal-sidebar--drawn-at))
        (portal-sidebar-test--open "one/app" "third")
        (switch-to-buffer file)
        (portal-sidebar-test--settle)
        (should (= portal-terminal-sidebar--drawn-at drawn)))
      (portal-terminal-sidebar)
      (should (member "third" (portal-sidebar-test--rows))))))

(ert-deftest portal-terminal-sidebar-shown-again-by-a-tab-draws-what-it-missed ()
  (portal-sidebar-test--environment
    (let ((file (current-buffer)))
      (portal-sidebar-test--open "one/app" "first")
      (switch-to-buffer file)
      (portal-terminal-sidebar)
      (let ((with (current-window-configuration)))
        ;; Another tab, without it: a terminal starts there.
        (delete-other-windows (get-buffer-window file))
        (let ((ignore-window-parameters t)) (delete-other-windows))
        (should-not (portal-sidebar-test--window))
        (portal-sidebar-test--open "two/app" "second")
        (switch-to-buffer file)
        (portal-sidebar-test--settle)
        (should (equal (portal-sidebar-test--rows) '("first")))
        ;; Back in the first tab, its window shows the sidebar again,
        ;; without the toggle: what redisplay runs then draws it.
        (set-window-configuration with)
        (should (portal-sidebar-test--window))
        (run-hook-with-args 'window-buffer-change-functions (selected-frame))
        (portal-sidebar-test--settle)
        (should (equal (portal-sidebar-test--rows) '("first" "second")))))))

(ert-deftest portal-terminal-sidebar-hovers-each-row-separately ()
  (portal-sidebar-test--environment
    (let ((blocked (portal-sidebar-test--open "one/app" "asking"))
          (plain (portal-sidebar-test--open "two/app" "shell")))
      (portal-sidebar-test--status blocked 'blocked :kind "question" :message "Proceed?")
      (portal-terminal-sidebar)
      (with-current-buffer portal-terminal-sidebar--name
        (let* ((width (1- (window-max-chars-per-line (portal-sidebar-test--window))))
               (blocked-start (portal-terminal-sidebar--find blocked))
               (plain-start (portal-terminal-sidebar--find plain))
               (blocked-line1-end (save-excursion (goto-char blocked-start) (line-end-position)))
               (plain-end (save-excursion (goto-char plain-start) (line-end-position))))
          ;; Both lines of a blocked row share one hover stretch, stopping before its final newline.
          (should (eq (get-text-property blocked-start 'mouse-face) 'portal-terminal-sidebar-hover))
          (should (eq (get-text-property blocked-line1-end 'mouse-face) 'portal-terminal-sidebar-hover))
          (should (eq (get-text-property (- plain-start 2) 'mouse-face) 'portal-terminal-sidebar-hover))
          (should-not (get-text-property (1- plain-start) 'mouse-face))
          ;; The next row is its own hover stretch, padded to the full row width, excluding its newline.
          (should (= (- plain-end plain-start) width))
          (should (eq (get-text-property plain-start 'mouse-face) 'portal-terminal-sidebar-hover))
          (should (eq (get-text-property (1- plain-end) 'mouse-face) 'portal-terminal-sidebar-hover))
          (should-not (get-text-property plain-end 'mouse-face)))))))

(ert-deftest portal-terminal-sidebar-marks-active-row-with-bar-and-no-background ()
  (portal-sidebar-test--environment
    (let ((blocked (portal-sidebar-test--open "one/app" "asking"))
          (plain (portal-sidebar-test--open "two/app" "shell")))
      (portal-sidebar-test--status blocked 'blocked :kind "question" :message "Proceed?")
      ;; Active face uses bold text, not a background color that clashes with hover.
      (should (eq (face-attribute 'portal-terminal-sidebar-current :background nil t) 'unspecified))
      (should (eq (face-attribute 'portal-terminal-sidebar-current :weight nil t) 'bold))
      (portal-terminal-sidebar)
      ;; Single-line active row gets one bar overlay (fallback glyph in batch).
      (with-current-buffer portal-terminal-sidebar--name
        (should (= (length portal-terminal-sidebar--bar-overlays) 1))
        (should (equal (overlay-get (car portal-terminal-sidebar--bar-overlays) 'display) "▎")))
      ;; Two-line active row gets a bar overlay on each of its two lines.
      (switch-to-buffer blocked)
      (run-hook-with-args 'window-buffer-change-functions (selected-frame))
      (with-current-buffer portal-terminal-sidebar--name
        (should (= (length portal-terminal-sidebar--bar-overlays) 2)))
      ;; With fringe support, each line gets a left-fringe bitmap before-string.
      (cl-letf (((symbol-function 'portal-terminal-sidebar--fringe-p) (lambda () t)))
        (with-current-buffer portal-terminal-sidebar--name
          (portal-terminal-sidebar--highlight)
          (should (= (length portal-terminal-sidebar--bar-overlays) 2))
          (dolist (ov portal-terminal-sidebar--bar-overlays)
            (let ((before (overlay-get ov 'before-string)))
              (should (equal (get-text-property 0 'display before)
                             '(left-fringe portal-terminal-sidebar-current-bar
                                           portal-terminal-sidebar-current-indicator)))))))
      ;; A non-terminal buffer removes all bar overlays.
      (switch-to-buffer "sidebar-file.el")
      (run-hook-with-args 'window-buffer-change-functions (selected-frame))
      (with-current-buffer portal-terminal-sidebar--name
        (should-not portal-terminal-sidebar--bar-overlays)))))

(ert-deftest portal-terminal-sidebar-sets-up-evil-keys-optionally ()
  (let (initial bindings)
    (cl-letf (((symbol-function 'evil-set-initial-state)
               (lambda (mode state) (setq initial (cons mode state))))
              ((symbol-function 'evil-define-key*)
               (lambda (state map &rest pairs)
                 (setq bindings (list state map pairs)))))
      (let ((portal-terminal-sidebar-evil-keys nil))
        (portal-terminal-sidebar--setup-evil)
        (should-not initial)
        (should-not bindings))
      (let ((portal-terminal-sidebar-evil-keys t))
        (portal-terminal-sidebar--setup-evil)
        (should (equal initial '(portal-terminal-sidebar-mode . normal)))
        (should (eq (car bindings) 'normal))
        (should (eq (cadr bindings) portal-terminal-sidebar-mode-map))
        (let ((pairs (caddr bindings)))
          (should (eq (plist-get pairs (kbd "RET") #'equal) #'portal-terminal-sidebar-visit))
          (should (eq (plist-get pairs (kbd "TAB") #'equal) #'portal-terminal-sidebar-toggle-fold))
          (should (eq (plist-get pairs (kbd "<mouse-2>") #'equal) #'portal-terminal-sidebar-click))
          (should (eq (plist-get pairs "o" #'equal) #'portal-terminal-sidebar-visit-other-window))
          (should (eq (plist-get pairs (kbd "C-o") #'equal) #'portal-terminal-sidebar-display))
          (should (eq (plist-get pairs "c" #'equal) #'portal-terminal-sidebar-new))
          (dolist (binding '(("r" . portal-terminal-sidebar-rename)
                             ("d" . portal-terminal-sidebar-dired)
                             ("W" . portal-terminal-sidebar-copy-directory)
                             ("v" . portal-terminal-sidebar-toggle-preview)
                             ("j" . portal-terminal-sidebar-next)
                             ("k" . portal-terminal-sidebar-previous)
                             ("gg" . portal-terminal-sidebar-first)
                             ("G" . portal-terminal-sidebar-last)
                             ("h" . portal-terminal-sidebar-collapse)
                             ("l" . portal-terminal-sidebar-expand)
                             ("za" . portal-terminal-sidebar-toggle-fold)
                             ("zM" . portal-terminal-sidebar-collapse-all)
                             ("zR" . portal-terminal-sidebar-expand-all)
                             ("<down>" . portal-terminal-sidebar-next)
                             ("<up>" . portal-terminal-sidebar-previous)
                             ("<left>" . portal-terminal-sidebar-collapse)
                             ("<right>" . portal-terminal-sidebar-expand)))
            (should (eq (plist-get pairs (kbd (car binding)) #'equal) (cdr binding))))
          ;; Search, its repeats and the user's leader stay Evil's.
          (dolist (key '("/" "?" "n" "N" "SPC"))
            (should-not (plist-member pairs (kbd key) #'equal)))
          (should (eq (plist-get pairs "D" #'equal) #'portal-terminal-sidebar-kill))
          (should (eq (plist-get pairs "gr" #'equal) #'revert-buffer))
          (should (eq (plist-get pairs "q" #'equal) #'portal-terminal-sidebar-quit)))))))

(ert-deftest portal-terminal-sidebar-highlights-item-at-point-while-selected ()
  (portal-sidebar-test--environment
    (let* ((blocked (portal-sidebar-test--open "one/app" "asking"))
           (plain (portal-sidebar-test--open "two/app" "shell"))
           (main (selected-window)))
      (portal-sidebar-test--status blocked 'blocked :kind "question" :message "Proceed?")
      (portal-terminal-sidebar)
      ;; Unselected sidebar shows no cursor highlight.
      (with-current-buffer portal-terminal-sidebar--name
        (should-not (and (overlayp portal-terminal-sidebar--cursor-overlay)
                         (overlay-buffer portal-terminal-sidebar--cursor-overlay))))
      ;; Selected sidebar highlights the full clickable item under point, matching hover.
      (portal-terminal-sidebar-select)
      (let ((sidebar (selected-window)))
        (with-current-buffer portal-terminal-sidebar--name
          (let* ((blocked-start (portal-terminal-sidebar--find blocked))
                 (plain-start (portal-terminal-sidebar--find plain))
                 (plain-end (save-excursion (goto-char plain-start) (line-end-position))))
            ;; Line 1 of a two-line blocked row highlights both lines, stopping before the final newline.
            (goto-char blocked-start)
            (set-window-point sidebar (point))
            (portal-terminal-sidebar--post-command)
            (should (eq (overlay-buffer portal-terminal-sidebar--cursor-overlay) (current-buffer)))
            (should (eq (overlay-get portal-terminal-sidebar--cursor-overlay 'window) sidebar))
            (should (= (overlay-start portal-terminal-sidebar--cursor-overlay) blocked-start))
            (should (= (overlay-end portal-terminal-sidebar--cursor-overlay) (1- plain-start)))
            ;; Line 2 of the same blocked row highlights the same two-line span.
            (forward-line 1)
            (set-window-point sidebar (point))
            (portal-terminal-sidebar--post-command)
            (should (= (overlay-start portal-terminal-sidebar--cursor-overlay) blocked-start))
            (should (= (overlay-end portal-terminal-sidebar--cursor-overlay) (1- plain-start)))
            ;; Moving to a single-line row highlights just that row.
            (goto-char plain-start)
            (set-window-point sidebar (point))
            (portal-terminal-sidebar--post-command)
            (should (= (overlay-start portal-terminal-sidebar--cursor-overlay) plain-start))
            (should (= (overlay-end portal-terminal-sidebar--cursor-overlay) plain-end))
            ;; Past the last item, there is no cursor highlight.
            (goto-char (point-max))
            (set-window-point sidebar (point))
            (portal-terminal-sidebar--post-command)
            (should-not (overlay-buffer portal-terminal-sidebar--cursor-overlay))))
        ;; Leaving the sidebar clears the cursor highlight.
        (portal-sidebar-test--on "shell")
        (with-current-buffer portal-terminal-sidebar--name
          (portal-terminal-sidebar--post-command)
          (should (overlay-buffer portal-terminal-sidebar--cursor-overlay)))
        (select-window main)
        (run-hook-with-args 'window-selection-change-functions (selected-frame))
        (with-current-buffer portal-terminal-sidebar--name
          (should-not (overlay-buffer portal-terminal-sidebar--cursor-overlay)))))))

(ert-deftest portal-terminal-sidebar-previews-and-restores-original-buffer ()
  (portal-sidebar-test--environment
    (let* ((file (current-buffer))
           (first (portal-sidebar-test--open "one/app" "first"))
           (second (portal-sidebar-test--open "two/app" "second"))
           (main (selected-window)))
      (switch-to-buffer file)
      (insert "line one\nline two\n")
      (goto-char 6)
      (set-window-point main 6)
      (portal-terminal-sidebar-select)
      (let ((sidebar (selected-window)))
        ;; Moving point immediately previews the terminal under point in main.
        (portal-sidebar-test--on "first")
        (portal-terminal-sidebar--post-command)
        (should (eq (selected-window) sidebar))
        (should (eq (window-buffer main) first))
        ;; Active-row bar stays on the original buffer (none for a file buffer), not the preview.
        (with-current-buffer portal-terminal-sidebar--name
          (should-not (overlay-buffer portal-terminal-sidebar--overlay)))
        (portal-sidebar-test--on "second")
        (portal-terminal-sidebar--post-command)
        (should (eq (window-buffer main) second))
        ;; Moving off rows restores the original buffer and point.
        (goto-char (point-max))
        (set-window-point sidebar (point))
        (portal-terminal-sidebar--post-command)
        (should (eq (window-buffer main) file))
        (should (= (window-point main) 6))
        ;; Leaving the sidebar without visiting restores the original buffer.
        (portal-sidebar-test--on "first")
        (portal-terminal-sidebar--post-command)
        (should (eq (window-buffer main) first))
        (select-window main)
        (run-hook-with-args 'window-selection-change-functions (selected-frame))
        (should (eq (window-buffer main) file))
        (should (= (window-point main) 6))
        ;; Pressing q restores the original buffer too.
        (portal-terminal-sidebar-select)
        (portal-sidebar-test--on "second")
        (portal-terminal-sidebar--post-command)
        (should (eq (window-buffer main) second))
        (call-interactively (keymap-lookup portal-terminal-sidebar-mode-map "q"))
        (should-not (portal-sidebar-test--window))
        (should (eq (window-buffer main) file))
        ;; Visiting with RET commits the chosen terminal and keeps it.
        (portal-terminal-sidebar-select)
        (portal-sidebar-test--on "first")
        (portal-terminal-sidebar--post-command)
        (should (eq (window-buffer main) first))
        (call-interactively (keymap-lookup portal-terminal-sidebar-mode-map "RET"))
        (run-hook-with-args 'window-selection-change-functions (selected-frame))
        (should (eq (selected-window) main))
        (should (eq (window-buffer main) first))
        ;; Leaving after previewing second from first restores first, keeping its active mark while previewing.
        (portal-terminal-sidebar-select)
        (run-hook-with-args 'window-selection-change-functions (selected-frame))
        (portal-sidebar-test--on "second")
        (portal-terminal-sidebar--post-command)
        (should (eq (window-buffer main) second))
        (with-current-buffer portal-terminal-sidebar--name
          (should (eq (get-text-property (overlay-start portal-terminal-sidebar--overlay)
                                         'portal-terminal-sidebar-item)
                      first)))
        ;; C-o commits the displayed terminal so leaving afterwards keeps it.
        (call-interactively (keymap-lookup portal-terminal-sidebar-mode-map "C-o"))
        (portal-terminal-sidebar--post-command)
        (select-window main)
        (run-hook-with-args 'window-selection-change-functions (selected-frame))
        (should (eq (window-buffer main) second))
        ;; Opening in another window restores main to second and opens first in the new window.
        (portal-terminal-sidebar-select)
        (run-hook-with-args 'window-selection-change-functions (selected-frame))
        (portal-sidebar-test--on "first")
        (portal-terminal-sidebar--post-command)
        (should (eq (window-buffer main) first))
        (call-interactively (keymap-lookup portal-terminal-sidebar-mode-map "o"))
        (should (eq (window-buffer) first))
        (should (eq (window-buffer main) second))
        ;; A terminal already visible in another split does not replace main with a placard.
        (let ((other (selected-window)))
          (select-window main)
          (portal-terminal-sidebar-select)
          (run-hook-with-args 'window-selection-change-functions (selected-frame))
          (portal-sidebar-test--on "first")
          (portal-terminal-sidebar--post-command)
          (should (eq (window-buffer main) second))
          (should (eq (window-buffer other) first))
          (delete-window other))
        ;; Disabling preview leaves main untouched as point moves.
        (let ((portal-terminal-sidebar-preview nil))
          (select-window main)
          (run-hook-with-args 'window-selection-change-functions (selected-frame))
          (portal-terminal-sidebar-select)
          (run-hook-with-args 'window-selection-change-functions (selected-frame))
          (portal-sidebar-test--on "first")
          (portal-terminal-sidebar--post-command)
          (should (eq (window-buffer main) second)))))))

(ert-deftest portal-terminal-sidebar-click-visits-clicked-row ()
  (portal-sidebar-test--environment
    (let* ((file (current-buffer))
           (first (portal-sidebar-test--open "one/app" "first"))
           (second (portal-sidebar-test--open "two/app" "second"))
           (main (selected-window)))
      (switch-to-buffer file)
      (portal-terminal-sidebar)
      (let* ((sidebar (portal-sidebar-test--window))
             (pos (with-current-buffer portal-terminal-sidebar--name
                    (portal-terminal-sidebar--find second)))
             (event (list 'mouse-2 (list sidebar pos '(0 . 0) 0 nil pos '(0 . 0) nil '(0 . 0) '(0 . 0)))))
        ;; A selection-change hook during down-mouse-1 must not swap main's buffer
        ;; (which would swallow window-buffer-change-functions for an unshown Rex block).
        (select-window sidebar)
        (set-window-point sidebar pos)
        (run-hook-with-args 'window-selection-change-functions (selected-frame))
        (should (eq (window-buffer main) file))
        (select-window main)
        (portal-terminal-sidebar-click event)
        (should (eq (selected-window) main))
        (should (eq (window-buffer main) second))
        (ignore first)))))
;;; A sidebar of one's own

(ert-deftest portal-terminal-sidebar-draws-the-entries-and-rows-given ()
  (portal-sidebar-test--environment
    (let* ((file (current-buffer))
           (main (selected-window))
           (a (portal-sidebar-test--open "one/app" "a"))
           (b (portal-sidebar-test--open "one/app" "b"))
           (c (portal-sidebar-test--open "two/app" "c"))
           (d (portal-sidebar-test--open "two/app" "d"))
           (before nil)
           (portal-terminal-sidebar-entries-function
            (lambda ()
              `(,@before
                (agents (:label "Agents" :folded t) ,d ,b)
                (work (:label ,(propertize "Work" 'face 'bold))
                      (inner (:label "Inner") ,a)
                      (empty (:label "Empty")))
                ,c)))
           (portal-terminal-sidebar-row-function
            (lambda (buffer)
              (list :icon "**" :label (upcase (portal-terminal-sidebar--label buffer))
                    :note "note" :mark "!"
                    :detail (and (eq buffer a) "second line")))))
      (switch-to-buffer file)
      (portal-terminal-sidebar)
      ;; The groups and rows the functions return: one starting folded,
      ;; with its count; a nested group and an empty one; a terminal under
      ;; no heading.  Each row's parts in their places, the icon column
      ;; as wide as the widest icon.
      (should (equal (portal-sidebar-test--rows)
                     '("Agents 2" "Work" "Inner" "** A note !" "second line" "Empty" "** C note !")))
      (let ((lines (portal-sidebar-test--lines)))
        (should (string-prefix-p "   Inner" (nth 2 lines)))
        (should (string-prefix-p "    **  A" (nth 3 lines)))
        (should (string-prefix-p "        second" (nth 4 lines)))
        (should (string-prefix-p " **  C" (nth 6 lines))))
      (with-current-buffer portal-terminal-sidebar--name
        (goto-char (point-min))
        (forward-line 1)
        (should (eq (get-text-property (1+ (point)) 'face) 'bold)))
      ;; The walk is the functions' order, folded or not.
      (should (equal (portal-terminal-sidebar-buffers) (list d b a c)))
      (switch-to-buffer d)
      (portal-terminal-next)
      (should (eq (current-buffer) b))
      (portal-terminal-next)
      (should (eq (current-buffer) a))
      (portal-terminal-previous)
      (portal-terminal-previous)
      (portal-terminal-previous)
      (should (eq (current-buffer) c))
      ;; What is at point: a group's key, a terminal's buffer, or nothing.
      (with-current-buffer portal-terminal-sidebar--name
        (portal-sidebar-test--on "Work")
        (should (eq (portal-terminal-sidebar-entry-at-point) 'work))
        (portal-sidebar-test--on "**  A")
        (should (eq (portal-terminal-sidebar-entry-at-point) a))
        (goto-char (point-max))
        (should-not (portal-terminal-sidebar-entry-at-point)))
      (should-not (portal-terminal-sidebar-entry-at-point))
      ;; TAB opens the group that starts folded, and it stays open through
      ;; a draw though its heading still says folded.
      (portal-sidebar-test--on "Agents")
      (with-current-buffer portal-terminal-sidebar--name
        (call-interactively (keymap-lookup portal-terminal-sidebar-mode-map "TAB"))
        (revert-buffer))
      (should (equal (seq-take (portal-sidebar-test--rows) 3) '("Agents" "** D note !" "** B note !")))
      ;; Point stays on its row across a draw that moves it.
      (portal-sidebar-test--on "**  A")
      (setq before `((new (:label "New"))))
      (portal-terminal-sidebar-refresh)
      (portal-sidebar-test--settle)
      (should (equal (car (portal-sidebar-test--rows)) "New"))
      (with-current-buffer portal-terminal-sidebar--name
        (should (eq (get-text-property (window-point (portal-sidebar-test--window))
                                       'portal-terminal-sidebar-item)
                    a)))
      ;; A nested group folds by its path; the terminal in use, folded
      ;; away, marks the heading that hides it.
      (portal-sidebar-test--on "Work")
      (with-current-buffer portal-terminal-sidebar--name
        (call-interactively (keymap-lookup portal-terminal-sidebar-mode-map "TAB")))
      (should (equal (portal-sidebar-test--rows)
                     '("New" "Agents" "** D note !" "** B note !" "Work 1" "** C note !")))
      (with-current-buffer portal-terminal-sidebar--name
        (should (equal (cdr (assoc '(work) portal-terminal-sidebar--folded)) 'folded))
        (should-not (assoc '(work inner) portal-terminal-sidebar--folded)))
      (select-window main)
      (switch-to-buffer a)
      (run-hook-with-args 'window-buffer-change-functions (selected-frame))
      (with-current-buffer portal-terminal-sidebar--name
        (should (eq (get-text-property (overlay-start portal-terminal-sidebar--overlay)
                                       'portal-terminal-sidebar-item)
                    'work)))
      ;; c on a heading of the entries' own starts a terminal as on its
      ;; first row: here one of Portal's own.
      (switch-to-buffer file)
      (portal-terminal-sidebar-select)
      (portal-sidebar-test--on "Agents")
      (let ((terminals (portal-terminal-buffers)))
        (call-interactively (keymap-lookup portal-terminal-sidebar-mode-map "c"))
        (should (eq (selected-window) main))
        (should (= (length (portal-terminal-buffers)) (1+ (length terminals))))
        (should-not (memq (window-buffer main) terminals))))))

(ert-deftest portal-terminal-sidebar-says-what-it-could-not-draw ()
  (portal-sidebar-test--environment
    (let* ((file (current-buffer))
           (a (portal-sidebar-test--open "one/app" "a"))
           (b (portal-sidebar-test--open "two/app" "b"))
           (other (get-buffer-create "x"))
           (entries nil)
           (portal-terminal-sidebar-entries-function (lambda () (funcall entries)))
           (portal-terminal-sidebar-row-function
            (lambda (buffer)
              (cond ((eq buffer b) (error "No row"))
                    (t (portal-terminal-sidebar-default-row buffer))))))
      (switch-to-buffer file)
      ;; What is no entry is said in its place; the rest is drawn.  A row
      ;; whose function signals has its label, and what went wrong under it.
      (setq entries (lambda () `(42 ,a (g (:label "G") ,other ,b) (g (:label "Again")) (h "H"))))
      (portal-terminal-sidebar)
      (should (equal (portal-sidebar-test--rows)
                     '("Not an entry: 42" "a" "G" "Not a terminal: x" "b"
                       "Row function: No row" "Another group with the key g"
                       "Not an entry: (h \"H\")")))
      (should (equal (portal-terminal-sidebar-buffers) (list a b)))
      (with-current-buffer portal-terminal-sidebar--name
        (goto-char (point-min))
        (should (eq (get-text-property (1+ (point)) 'face) 'error))
        (should-not (portal-terminal-sidebar-entry-at-point)))
      ;; A row function that gives what is no row.
      (let ((portal-terminal-sidebar-row-function (lambda (_buffer) '(:label 7))))
        (with-current-buffer portal-terminal-sidebar--name (revert-buffer))
        (should (member "Row function: :label is…" (portal-sidebar-test--rows)))
        (should (equal (plist-get (portal-terminal-sidebar--row a) :detail)
                       "Row function: :label is not a string: 7")))
      ;; An entries function that signals, from the timer as from a key:
      ;; the sidebar says so, and the walk signals it.
      (setq entries (lambda () (error "Lost")))
      (portal-terminal-sidebar-refresh)
      (portal-sidebar-test--settle)
      (should (equal (portal-sidebar-test--rows) '("Entries function: Lost")))
      (should-error (portal-terminal-next))
      (setq entries (lambda () 'nonsense))
      (with-current-buffer portal-terminal-sidebar--name (revert-buffer))
      (should (string-prefix-p "Not a list of entries: " (car (portal-sidebar-test--rows))))
      (with-current-buffer portal-terminal-sidebar--name
        (should (equal (get-text-property (point-min) 'help-echo)
                       "Not a list of entries: nonsense"))))))

;; Entries may choose terminals by what Portal follows, and a row may say
;; it with a face alone: either change draws the sidebar afresh.
(ert-deftest portal-terminal-sidebar-follows-what-its-functions-read ()
  (portal-sidebar-test--environment
    (let* ((file (current-buffer))
           (agent (portal-sidebar-test--open "one/app" "agent"))
           (shell (portal-sidebar-test--open "two/app" "shell"))
           (portal-terminal-sidebar-entries-function
            (lambda ()
              (seq-filter (lambda (buffer)
                            (equal (plist-get (portal-terminal-metadata buffer) :program)
                                   "/opt/bin/claude"))
                          (portal-terminal-buffers))))
           (portal-terminal-sidebar-row-function
            (lambda (buffer)
              (list :label (propertize "row" 'face
                                       (if (plist-get (portal-terminal-metadata buffer) :title)
                                           'bold
                                         'italic))))))
      (ignore shell)
      (switch-to-buffer file)
      (portal-terminal-sidebar)
      (should (equal (portal-sidebar-test--lines) '(" No terminals")))
      ;; A program the entries choose by starts in a terminal they left
      ;; out, after one of the same name they do not choose.
      (portal-fake-native-report (buffer-local-value 'portal-view--target agent)
                                 :program "/usr/bin/claude")
      (portal-sidebar-test--settle)
      (should (equal (portal-sidebar-test--lines) '(" No terminals")))
      (portal-fake-native-report (buffer-local-value 'portal-view--target agent)
                                 :program "/opt/bin/claude")
      (portal-sidebar-test--settle)
      (should (equal (portal-sidebar-test--rows) '("row")))
      (let ((face (lambda ()
                    (with-current-buffer portal-terminal-sidebar--name
                      (goto-char (point-min))
                      (search-forward "row")
                      (get-text-property (match-beginning 0) 'face)))))
        (should (eq (funcall face) 'italic))
        ;; The row's text stays the same; only its face changes.
        (portal-fake-native-report (buffer-local-value 'portal-view--target agent)
                                   :title "Working")
        (portal-sidebar-test--settle)
        (should (eq (funcall face) 'bold))))))

(defconst portal-sidebar-test--guide
  (expand-file-name "../docs/terminals.md"
                    (file-name-directory (or load-file-name
                                             (bound-and-true-p byte-compile-current-file)
                                             buffer-file-name)))
  "The terminal guide, whose examples the tests run.")

(defun portal-sidebar-test--example (name)
  "Return the terminal guide's example NAME as one form, for `eval'.
An example is the Emacs Lisp block after a line \"<!-- example: NAME -->\"."
  (with-temp-buffer
    (insert-file-contents portal-sidebar-test--guide)
    (unless (re-search-forward
             (format "^<!-- example: %s -->\n```elisp\n" (regexp-quote name)) nil t)
      (error "docs/terminals.md has no example %s" name))
    (let ((start (point)))
      (re-search-forward "^```$")
      (car (read-from-string (concat "(progn\n" (buffer-substring-no-properties
                                                  start (match-beginning 0))
                                     ")"))))))

(ert-deftest portal-terminal-sidebar-runs-the-guides-example ()
  (portal-sidebar-test--environment
    (let ((portal-terminal-sidebar-entries-function portal-terminal-sidebar-entries-function)
          (portal-terminal-sidebar-row-function portal-terminal-sidebar-row-function)
          (timers timer-list)
          (file (current-buffer)))
      (dolist (folder '("web/site/.git" "loose"))
        (make-directory (portal-sidebar-test--path folder) t))
      (unwind-protect
          (let* ((api (portal-sidebar-test--open "one/app" "api"))
                 (page (portal-sidebar-test--open "web/site" "page"))
                 (agent (portal-sidebar-test--open "one/app" "agent"))
                 (shell (portal-sidebar-test--open "loose" "shell")))
            (with-current-buffer shell (portal-terminal-set-project nil))
            (portal-sidebar-test--status agent 'working :app "claude-code")
            (with-current-buffer agent
              (setq portal-terminal--status
                    (plist-put portal-terminal--status :time (- (float-time) 125))))
            (switch-to-buffer file)
            (eval (portal-sidebar-test--example "sidebar-by-project") t)
            (portal-terminal-sidebar)
            ;; By project, in the order the terminals were made, the one of
            ;; no project after; the agent's row says how long ago it reported.
            (should (equal (portal-sidebar-test--rows)
                           '("app" "api" "C agent 2m ⋯" "site" "page" "shell")))
            (should (equal (portal-terminal-sidebar-buffers) (list api agent page shell)))
            ;; A terminal given another project moves there, with no key
            ;; pressed, and a project goes where its first terminal is.
            (with-current-buffer api
              (portal-terminal-set-project (portal-sidebar-test--path "web/site")))
            (portal-sidebar-test--settle)
            (should (equal (portal-sidebar-test--rows)
                           '("site" "api" "page" "app" "C agent 2m ⋯" "shell")))
            ;; The guide refreshes it each minute.
            (should (cl-some (lambda (timer)
                               (and (eq (timer--function timer) #'portal-terminal-sidebar-refresh)
                                    (equal (timer--repeat-delay timer) 60)))
                             timer-list)))
        (dolist (timer (cl-set-difference timer-list timers))
          (when (eq (timer--function timer) #'portal-terminal-sidebar-refresh)
            (cancel-timer timer)))))))

(ert-deftest portal-terminal-sidebar-puts-a-note-at-the-right-of-the-second-line ()
  (portal-sidebar-test--environment
    (let ((portal-terminal-sidebar-row-function portal-terminal-sidebar-row-function)
          (file (current-buffer))
          (asking (portal-sidebar-test--open "one/app" "asking"))
          (working (portal-sidebar-test--open "one/app" "working"))
          (shell (portal-sidebar-test--open "one/app" "shell")))
      (portal-sidebar-test--status asking 'blocked :app "claude-code" :kind "permission")
      (portal-sidebar-test--status working 'working :app "claude-code")
      (cl-letf (((symbol-function 'portal-rex-session-label)
                 (lambda (&optional buffer) (and (not (eq buffer shell)) "portal"))))
        (switch-to-buffer file)
        (eval (portal-sidebar-test--example "sidebar-row-session-line") t)
        (portal-terminal-sidebar)
        ;; The session under each block's label; what a waiting program
        ;; waits for at the right of that line, under the mark; a working
        ;; one, and a terminal with neither, keep one line or a bare one.
        (should (equal (portal-sidebar-test--rows)
                       '("C asking claude-code ●" "portal permission"
                         "C working claude-code ⋯" "portal" "shell")))
        (let ((lines (portal-sidebar-test--lines)))
          (should (= (string-width (nth 0 lines)) (string-width (nth 1 lines))))
          (should (string-prefix-p "    portal" (nth 1 lines))))
        (with-current-buffer portal-terminal-sidebar--name
          (goto-char (point-min))
          (search-forward "permission")
          (should (eq (get-text-property (match-beginning 0) 'face)
                      (portal-terminal--status-face
                       (buffer-local-value 'portal-terminal--status asking))))
          (search-backward "portal")
          (should (eq (get-text-property (point) 'face) 'shadow))
          ;; Both lines are the one terminal's.
          (should (eq (get-text-property (point) 'portal-terminal-sidebar-item) asking)))
        ;; Too narrow for both, the note goes and the session stays.
        (should (equal (portal-terminal-sidebar--line "    " "portal" nil "permission" 16)
                       "    portal      "))
        (should (equal (portal-terminal-sidebar--line "    " "portal" nil "permission" 22)
                       "    portal  permission"))))))

(ert-deftest portal-terminal-sidebar-mode-line-counts-statuses-and-total ()
  (portal-sidebar-test--environment
    (let ((blocked (portal-sidebar-test--open "one/app" "asking"))
          (failed (portal-sidebar-test--open "one/app" "failed"))
          (done (portal-sidebar-test--open "one/app" "done"))
          (working (portal-sidebar-test--open "one/app" "working"))
          (idle (portal-sidebar-test--open "one/app" "shell")))
      (ignore idle)
      (portal-sidebar-test--status blocked 'blocked :app "claude-code")
      (portal-sidebar-test--status failed 'error :app "codex" :seen nil)
      (portal-sidebar-test--status done 'done :app "claude-code" :seen t)
      (portal-sidebar-test--status working 'working :app "claude-code")
      (portal-terminal-sidebar)
      (with-current-buffer portal-terminal-sidebar--name
        (let ((status (portal-terminal-sidebar--mode-line-status))
              (count (portal-terminal-sidebar--mode-line-count)))
          (should (equal (substring-no-properties status) "● 1  ✗ 1  ✓ 1  ⋯ 1"))
          (should (eq (get-text-property 0 'face status) 'portal-terminal-status-blocked))
          (should (eq (get-text-property (string-match "✗" status) 'face status)
                      'portal-terminal-status-error))
          (should (eq (get-text-property (string-match "✓" status) 'face status)
                      'portal-terminal-status-seen))
          (should (eq (get-text-property (string-match "⋯" status) 'face status)
                      'portal-terminal-status-working))
          (should (eq (lookup-key (get-text-property 0 'local-map status) [mode-line mouse-1])
                      #'portal-terminal-sidebar--click-waiting))
          (should (string-match-p "mouse-1: next waiting terminal"
                                  (get-text-property 0 'help-echo status)))
          (should (equal (substring-no-properties count) " 5 "))
          (should (eq (get-text-property 0 'face count) 'shadow))
          (should (equal (get-text-property 0 'help-echo count) "5 terminals")))
        ;; A mark omitted from `portal-terminal-status-marks' falls back to its word.
        (let ((portal-terminal-status-marks '((working . "⋯"))))
          (should (equal (substring-no-properties (portal-terminal-sidebar--mode-line-status))
                         "blocked 1  failed 1  done 1  ⋯ 1"))))
      ;; Once failed is seen too, its count dims to `portal-terminal-status-seen'.
      (portal-sidebar-test--status failed 'error :app "codex" :seen t)
      (with-current-buffer portal-terminal-sidebar--name
        (portal-terminal-sidebar--refresh)
        (let ((status (portal-terminal-sidebar--mode-line-status)))
          (should (eq (get-text-property (string-match "✗" status) 'face status)
                      'portal-terminal-status-seen))))
      ;; With only working and idle terminals, nothing is clickable to jump to waiting.
      (dolist (buffer (list blocked failed done))
        (with-current-buffer buffer (setq portal-terminal--status nil)))
      (with-current-buffer portal-terminal-sidebar--name
        (portal-terminal-sidebar--refresh)
        (let ((status (portal-terminal-sidebar--mode-line-status)))
          (should (equal (substring-no-properties status) "⋯ 1"))
          (should-not (get-text-property 0 'local-map status))
          (should (equal (get-text-property 0 'help-echo status) "1 working"))))
      ;; Custom `portal-terminal-sidebar-entries-function' controls what is counted,
      ;; folded groups included.
      (let ((portal-terminal-sidebar-entries-function
             (lambda ()
               `((grp (:label "Folded" :folded t) ,working ,idle)))))
        (with-current-buffer portal-terminal-sidebar--name
          (portal-terminal-sidebar--refresh)
          (should (equal (substring-no-properties (portal-terminal-sidebar--mode-line-status))
                         "⋯ 1"))
          (should (equal (substring-no-properties (portal-terminal-sidebar--mode-line-count))
                         " 2 ")))))))

(ert-deftest portal-terminal-sidebar-mode-line-can-be-disabled ()
  (portal-sidebar-test--environment
    (portal-sidebar-test--open "one/app" "shell")
    (let ((portal-terminal-sidebar-mode-line nil))
      (portal-terminal-sidebar)
      (with-current-buffer portal-terminal-sidebar--name
        (should-not mode-line-format)))
    ;; Customizing it live toggles the open sidebar's mode line.
    (let ((orig portal-terminal-sidebar-mode-line))
      (unwind-protect
          (progn
            (setopt portal-terminal-sidebar-mode-line t)
            (with-current-buffer portal-terminal-sidebar--name
              (should mode-line-format)
              (should (equal (substring-no-properties (portal-terminal-sidebar--mode-line-count))
                             " 1 ")))
            (setopt portal-terminal-sidebar-mode-line nil)
            (with-current-buffer portal-terminal-sidebar--name
              (should-not mode-line-format)))
        (setopt portal-terminal-sidebar-mode-line orig)))))

(ert-deftest portal-terminal-sidebar-mode-line-click-leaves-sidebar ()
  (portal-sidebar-test--environment
    (let* ((file (current-buffer))
           (main (selected-window))
           (term (portal-sidebar-test--open "one/app" "agent"))
           (called nil))
      (portal-sidebar-test--status term 'blocked :app "claude-code")
      (switch-to-buffer file)
      (portal-terminal-sidebar-select)
      (portal-sidebar-test--on "agent")
      (with-current-buffer portal-terminal-sidebar--name
        (portal-terminal-sidebar--post-command))
      ;; Preview is active in the main window while the sidebar is selected.
      (should (eq (window-buffer main) term))
      (cl-letf (((symbol-function 'portal-rex-next-waiting)
                 (lambda ()
                   (interactive)
                   (setq called (list (selected-window) (window-buffer main))))))
        (portal-terminal-sidebar--click-waiting))
      (should (equal called (list main file))))))

(ert-deftest portal-terminal-sidebar-mode-line-integrates-with-doom-modeline ()
  (portal-sidebar-test--environment
    (let* ((term (portal-sidebar-test--open "one/app" "agent"))
           (defined nil)
           (set-key nil)
           (orig-featurep (symbol-function 'featurep)))
      (portal-sidebar-test--status term 'blocked :app "claude-code")
      (dlet ((doom-modeline-mode t))
        (cl-letf (((symbol-function 'featurep)
                   (lambda (feature &optional subfeature)
                     (or (eq feature 'doom-modeline)
                         (funcall orig-featurep feature subfeature))))
                  ((symbol-function 'doom-modeline)
                   (lambda (key) (and (eq key 'portal-terminal-sidebar) defined)))
                  ((symbol-function 'doom-modeline-def-modeline)
                   (lambda (name lhs rhs) (setq defined (list name lhs rhs))))
                  ((symbol-function 'doom-modeline-set-modeline)
                   (lambda (key &optional _default)
                     (setq set-key key)
                     (setq mode-line-format (list "%e" key))))
                  ((symbol-function 'doom-modeline-face)
                   (lambda (&optional face inactive) (list :dm face inactive)))
                  ((symbol-function 'eval)
                   (let ((orig-eval (symbol-function 'eval)))
                     (lambda (form &optional lexical)
                       (if (and (eq (car-safe form) 'progn)
                                (eq (car-safe (cadr form)) 'doom-modeline-def-segment))
                           nil
                         (funcall orig-eval form lexical))))))
          (portal-terminal-sidebar)
          (should (equal defined
                         '(portal-terminal-sidebar
                           (bar " " portal-terminal-sidebar-status)
                           (portal-terminal-sidebar-count))))
          (should (eq set-key 'portal-terminal-sidebar))
          (with-current-buffer portal-terminal-sidebar--name
            (should (equal mode-line-format '("%e" portal-terminal-sidebar)))
            (let ((status (portal-terminal-sidebar--mode-line-status))
                  (count (portal-terminal-sidebar--mode-line-count)))
              (should (equal (get-text-property 0 'face status)
                             '(:dm portal-terminal-status-blocked portal-terminal-status-blocked)))
              (should (equal (get-text-property 0 'face count)
                             '(:dm doom-modeline-buffer-minor-mode nil))))
            ;; Turning doom-modeline-mode off restores the plain mode-line format.
            (setq doom-modeline-mode nil)
            (portal-terminal-sidebar--apply-mode-line)
            (should (memq 'mode-line-format-right-align mode-line-format))
            ;; Disabling `portal-terminal-sidebar-mode-line' hides it even when
            ;; `doom-modeline-mode' is back on.
            (setq doom-modeline-mode t)
            (let ((portal-terminal-sidebar-mode-line nil))
              (portal-terminal-sidebar--apply-mode-line)
              (should-not mode-line-format))))))))

(ert-deftest portal-terminal-sidebar-navigation-skips-details-and-diagnostics ()
  (portal-sidebar-test--environment
    (let* ((first (portal-sidebar-test--open "one/app" "first"))
           (second (portal-sidebar-test--open "one/app" "second"))
           (third (portal-sidebar-test--open "one/app" "third"))
           (portal-terminal-sidebar-entries-function
            (lambda () `((title (:label "Title" :fixed t)
                                (group (:label "Group") ,first ,second))
                         invalid ,third))))
      (portal-sidebar-test--status first 'blocked :message "Question?")
      (portal-sidebar-test--status third 'error :message "Failed")
      (portal-terminal-sidebar-select)
      (portal-terminal-sidebar-first)
      (should (eq (portal-terminal-sidebar-entry-at-point) 'title))
      (portal-terminal-sidebar-next 2)
      (should (eq (portal-terminal-sidebar-entry-at-point) first))
      (forward-line 1)
      (portal-terminal-sidebar-next)
      (should (eq (portal-terminal-sidebar-entry-at-point) second))
      (portal-terminal-sidebar-next)
      (should (eq (portal-terminal-sidebar-entry-at-point) third))
      (portal-terminal-sidebar-next 100)
      (should (= (point) (portal-terminal-sidebar--find third)))
      (forward-line 1)
      (portal-terminal-sidebar-previous)
      (should (eq (portal-terminal-sidebar-entry-at-point) second))
      (portal-terminal-sidebar-next -1)
      (should (= (point) (portal-terminal-sidebar--find first)))
      (forward-line 1)
      (portal-terminal-sidebar-previous)
      (should (eq (portal-terminal-sidebar-entry-at-point) 'group))
      (portal-terminal-sidebar-previous 100)
      (should (eq (portal-terminal-sidebar-entry-at-point) 'title))
      (portal-terminal-sidebar-last)
      (should (= (point) (portal-terminal-sidebar--find third)))
      (goto-char (point-max))
      (portal-terminal-sidebar-previous)
      (should (= (point) (portal-terminal-sidebar--find third)))
      (portal-terminal-sidebar-first)
      (portal-terminal-sidebar-next 0)
      (should (= (point) (point-min))))))

(ert-deftest portal-terminal-sidebar-navigation-on-an-empty-list ()
  (portal-sidebar-test--environment
    (portal-terminal-sidebar-select)
    (dolist (command '(portal-terminal-sidebar-first portal-terminal-sidebar-last
                       portal-terminal-sidebar-next portal-terminal-sidebar-previous
                       portal-terminal-sidebar-collapse portal-terminal-sidebar-expand
                       portal-terminal-sidebar-collapse-all portal-terminal-sidebar-expand-all))
      (call-interactively command))
    (should (equal (portal-sidebar-test--rows) '("No terminals")))))

(ert-deftest portal-terminal-sidebar-directional-and-recursive-folding ()
  (portal-sidebar-test--environment
    (let* ((first (portal-sidebar-test--open "one/app" "first"))
           (second (portal-sidebar-test--open "one/app" "second"))
           (portal-terminal-sidebar-entries-function
            (lambda () `((title (:label "Title" :fixed t)
                                (outer (:label "Outer")
                                       (inner (:label "Inner") ,first)
                                       ,second)
                                (empty (:label "Empty")))))))
      (portal-terminal-sidebar-select)
      (portal-sidebar-test--on "first")
      (portal-terminal-sidebar-collapse)
      (should (eq (portal-terminal-sidebar-entry-at-point) 'inner))
      (should (member "first" (portal-sidebar-test--rows)))
      (portal-terminal-sidebar-collapse)
      (should-not (member "first" (portal-sidebar-test--rows)))
      (portal-terminal-sidebar-expand)
      (should (eq (portal-terminal-sidebar-entry-at-point) 'inner))
      (portal-terminal-sidebar-expand)
      (should (eq (portal-terminal-sidebar-entry-at-point) first))
      ;; TAB from a row folds its group and point lands on that heading.
      (call-interactively (keymap-lookup portal-terminal-sidebar-mode-map "TAB"))
      (should (eq (portal-terminal-sidebar-entry-at-point) 'inner))
      (portal-terminal-sidebar-collapse)
      (should (eq (portal-terminal-sidebar-entry-at-point) 'outer))
      (portal-terminal-sidebar-expand)
      (should (eq (portal-terminal-sidebar-entry-at-point) 'inner))
      (portal-terminal-sidebar-collapse-all)
      (should (equal (portal-sidebar-test--rows) '("Title" "Outer 2" "Empty")))
      (should (eq (portal-terminal-sidebar-entry-at-point) 'outer))
      ;; Expanding just Outer still leaves Inner folded.
      (portal-terminal-sidebar-expand)
      (should (equal (portal-sidebar-test--rows) '("Title" "Outer" "Inner 1" "second" "Empty")))
      (portal-terminal-sidebar-collapse)
      (portal-terminal-sidebar-expand-all)
      (should (equal (portal-sidebar-test--rows) '("Title" "Outer" "Inner" "first" "second" "Empty")))
      (portal-sidebar-test--on "Empty")
      (portal-terminal-sidebar-expand)
      (should (eq (portal-terminal-sidebar-entry-at-point) 'empty))
      (portal-terminal-sidebar-first)
      (should-error (portal-terminal-sidebar-toggle-fold) :type 'user-error)
      (portal-terminal-sidebar-expand)
      (should (eq (portal-terminal-sidebar-entry-at-point) 'outer))
      (portal-sidebar-test--on "second")
      (portal-terminal-sidebar-expand)
      (should (eq (portal-terminal-sidebar-entry-at-point) second)))))

(ert-deftest portal-terminal-sidebar-rename-targets-the-row-not-the-sidebar ()
  (portal-sidebar-test--environment
    (let ((terminal (portal-sidebar-test--open "one/app" "before")))
      (portal-terminal-sidebar-select)
      (portal-sidebar-test--on "before")
      (let ((sidebar (selected-window)))
        (cl-letf (((symbol-function 'read-string)
                   (lambda (_prompt initial &rest _)
                     (should (equal initial "before"))
                     "after")))
          (call-interactively (keymap-lookup portal-terminal-sidebar-mode-map "r")))
        (should (eq (selected-window) sidebar))
        (should (equal (buffer-name) portal-terminal-sidebar--name))
        (should (equal (buffer-name terminal) "after"))
        (should (equal (portal-sidebar-test--rows) '("after")))
        (should (eq (portal-terminal-sidebar-entry-at-point) terminal))
        ;; Aborting the prompt leaves the name and selection intact.
        (cl-letf (((symbol-function 'read-string) (lambda (&rest _) (signal 'quit nil))))
          (should (eq (condition-case nil (portal-terminal-sidebar-rename) (quit 'cancelled))
                      'cancelled)))
        (should (equal (buffer-name terminal) "after"))
        (should (eq (selected-window) sidebar))
        (let ((portal-terminal-sidebar-entries-function
               (lambda () `((custom (:label "Custom") ,terminal)
                            ((session . "missing") (:label "Gone"))
                            (server (:label "Server" :fixed t))))))
          (portal-terminal-sidebar--refresh)
          (dolist (name '("Custom" "Gone" "Server"))
            (portal-sidebar-test--on name)
            (should-error (portal-terminal-sidebar-rename) :type 'user-error)))))))

(ert-deftest portal-terminal-sidebar-directory-actions-and-preview-toggle ()
  (portal-sidebar-test--environment
    (let* ((file (current-buffer))
           (main (selected-window))
           (terminal (portal-sidebar-test--open "two/app" "shell"))
           (kill-ring nil)
           (kill-ring-yank-pointer nil))
      (switch-to-buffer file)
      (portal-terminal-sidebar-select)
      (portal-sidebar-test--on "shell")
      (portal-terminal-sidebar--post-command)
      (should (eq (window-buffer main) terminal))
      (let ((sidebar (selected-window))
            (default-preview (default-value 'portal-terminal-sidebar-preview)))
        (call-interactively (keymap-lookup portal-terminal-sidebar-mode-map "v"))
        (should-not portal-terminal-sidebar-preview)
        (should (eq (window-buffer main) file))
        (should (eq (default-value 'portal-terminal-sidebar-preview) default-preview))
        (call-interactively (keymap-lookup portal-terminal-sidebar-mode-map "v"))
        (should (eq (window-buffer main) terminal))
        (call-interactively (keymap-lookup portal-terminal-sidebar-mode-map "W"))
        (should (equal (current-kill 0) (file-name-as-directory (portal-sidebar-test--path "two/app"))))
        (should (eq (selected-window) sidebar))
        (call-interactively (keymap-lookup portal-terminal-sidebar-mode-map "d"))
        (should (eq (selected-window) main))
        (should (derived-mode-p 'dired-mode))
        (should (equal default-directory (current-kill 0)))
        (portal-terminal-sidebar-select)
        (should-not portal-terminal-sidebar--preview)
        ;; Unknown directories and non-row lines must not act on the sidebar's directory.
        (with-current-buffer terminal (setq portal-terminal--directory nil))
        (should-error (portal-terminal-sidebar-copy-directory) :type 'user-error)
        (should-error (portal-terminal-sidebar-dired) :type 'user-error)
        (goto-char (point-max))
        (should-error (portal-terminal-sidebar-copy-directory) :type 'user-error)))))

(ert-deftest portal-terminal-sidebar-default-keys-are-customizable ()
  (portal-sidebar-test--environment
    (let ((portal-terminal-sidebar-mode-map (copy-keymap portal-terminal-sidebar-mode-map)))
      (portal-terminal-sidebar-select)
      (dolist (binding '(("n" . portal-terminal-sidebar-next)
                         ("p" . portal-terminal-sidebar-previous)
                         ("<down>" . portal-terminal-sidebar-next)
                         ("<up>" . portal-terminal-sidebar-previous)
                         ("M-<" . portal-terminal-sidebar-first)
                         ("M->" . portal-terminal-sidebar-last)
                         ("<left>" . portal-terminal-sidebar-collapse)
                         ("<right>" . portal-terminal-sidebar-expand)
                         ("r" . portal-terminal-sidebar-rename)
                         ("d" . portal-terminal-sidebar-dired)
                         ("W" . portal-terminal-sidebar-copy-directory)
                         ("v" . portal-terminal-sidebar-toggle-preview)
                         ("g" . revert-buffer)
                         ("C-h m" . describe-mode)))
        (should (eq (key-binding (kbd (car binding))) (cdr binding))))
      (keymap-unset portal-terminal-sidebar-mode-map "r")
      (keymap-set portal-terminal-sidebar-mode-map "R" #'portal-terminal-sidebar-rename)
      (keymap-set portal-terminal-sidebar-mode-map "D" #'ignore)
      ;; Neither entering the mode again nor refreshing reinstalls defaults.
      (portal-terminal-sidebar-mode)
      (portal-terminal-sidebar--refresh)
      (should-not (eq (key-binding "r") #'portal-terminal-sidebar-rename))
      (should (eq (key-binding "R") #'portal-terminal-sidebar-rename))
      (should (eq (key-binding "D") #'ignore)))))

(ert-deftest portal-terminal-sidebar-evil-normal-keys-and-customization ()
  ;; CTest supplies a pinned Evil; a standalone run without it still runs
  ;; the ordinary map and setup-contract tests above.
  (skip-unless (require 'evil nil t))
  (let ((was-enabled (bound-and-true-p evil-mode))
        (portal-terminal-sidebar-mode-map (copy-keymap portal-terminal-sidebar-mode-map)))
    (unwind-protect
        (progn
          (evil-mode 1)
          (portal-sidebar-test--environment
            (let ((first (portal-sidebar-test--open "one/app" "first"))
                  (second (portal-sidebar-test--open "one/app" "second"))
                  (third (portal-sidebar-test--open "one/app" "third")))
              (portal-sidebar-test--status first 'blocked :message "Question?")
              (portal-terminal-sidebar-select)
              (should (eq (bound-and-true-p evil-state) 'normal))
              (dolist (binding '(("r" . portal-terminal-sidebar-rename)
                                 ("d" . portal-terminal-sidebar-dired)
                                 ("W" . portal-terminal-sidebar-copy-directory)
                                 ("v" . portal-terminal-sidebar-toggle-preview)
                                 ("za" . portal-terminal-sidebar-toggle-fold)
                                 ("zM" . portal-terminal-sidebar-collapse-all)
                                 ("zR" . portal-terminal-sidebar-expand-all)
                                 ("h" . portal-terminal-sidebar-collapse)
                                 ("l" . portal-terminal-sidebar-expand)
                                 ("gr" . revert-buffer)
                                 ("/" . evil-search-forward)
                                 ("?" . evil-search-backward)
                                 ("n" . evil-search-next)
                                 ("N" . evil-search-previous)))
                (should (eq (key-binding (kbd (car binding))) (cdr binding))))
              ;; Counts are real Evil counts, not just direct function arguments.
              (execute-kbd-macro "gg2j")
              (should (eq (portal-terminal-sidebar-entry-at-point) third))
              (execute-kbd-macro "k")
              (should (eq (portal-terminal-sidebar-entry-at-point) second))
              (execute-kbd-macro "gg")
              (should (eq (portal-terminal-sidebar-entry-at-point) first))
              (execute-kbd-macro "G")
              (should (eq (portal-terminal-sidebar-entry-at-point) third))
              ;; Normal-state customizations survive reopening and redraws.
              (evil-define-key 'normal portal-terminal-sidebar-mode-map
                "r" #'undefined "R" #'portal-terminal-sidebar-rename
                "D" #'undefined "X" #'portal-terminal-sidebar-kill)
              (portal-terminal-sidebar-mode)
              (portal-terminal-sidebar--refresh)
              (should (eq (key-binding "r") #'undefined))
              (should (eq (key-binding "R") #'portal-terminal-sidebar-rename))
              (should (eq (key-binding "D") #'undefined))
              (should (eq (key-binding "X") #'portal-terminal-sidebar-kill)))))
      (unless was-enabled (evil-mode -1)))))

(provide 'portal-terminal-sidebar-tests)
;;; portal-terminal-sidebar-tests.el ends here
