;;; portal-terminal-tests.el --- Real native terminal checks -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'cl-lib)
(require 'ert)
(require 'json)
(require 'portal-terminal)

;; Tests kill live shells without asking; the prompt has its own tests.
(setq portal-terminal-confirm-kill nil)
(declare-function portal--terminal-text "portal-terminal" (target))
(declare-function portal--terminal-paste "portal-terminal" (target text &optional enter))
(declare-function portal--inspect "portal-view" (target))
(declare-function portal--close "portal-view" (target))
(declare-function portal-test-native-key "test-terminal-input" (code flags text &optional windowless))
(defvar global-text-scale-adjust--default-height)
(declare-function portal-test-native-post-key "test-terminal-input" (code flags text &optional windowless))

(defvar portal-terminal-test--target nil
  "The target of the terminal each test session starts with.")

(defun portal-terminal-test--state (&optional target)
  "Inspect TARGET, defaulting to the session's first terminal."
  (portal--inspect (or target portal-terminal-test--target)))

(defun portal-terminal-test--paste (text enter &optional target)
  "Paste TEXT into TARGET, pressing Enter if ENTER is non-nil."
  (portal--terminal-paste (or target portal-terminal-test--target) text enter))

(defun portal-terminal-test--text (&optional target)
  "Return TARGET's scrollback, defaulting to the session's first terminal."
  (portal--terminal-text (or target portal-terminal-test--target)))

(defconst portal-terminal-test--color-probe
  (expand-file-name "terminal-colors.py" (file-name-directory load-file-name)))

(defun portal-terminal-test--colors (id)
  "Query ID's actual colors and shell PID over its PTY."
  (let* ((directory (make-temp-file "portal-colors-" t))
         (receipt (expand-file-name "colors.json" directory)))
    (unwind-protect
        (progn
          (portal-terminal-test--paste
           (format "/usr/bin/python3 %s %s"
                   (shell-quote-argument portal-terminal-test--color-probe)
                   (shell-quote-argument receipt)) t id)
          (portal-terminal-test--wait (lambda () (file-exists-p receipt)))
          (with-temp-buffer
            (insert-file-contents receipt)
            (json-parse-buffer :object-type 'plist)))
      (delete-directory directory t))))

(defun portal-terminal-test--wait (predicate)
  "Wait for a real shell or native UI event, with a bounded timeout."
  (let ((deadline (+ (float-time) 10)))
    (while (and (not (funcall predicate)) (< (float-time) deadline))
      (accept-process-output nil 0.02)
      (redisplay t))
    (should (funcall predicate))))

(defmacro portal-terminal-test--session (&rest body)
  (declare (indent 0))
  `(progn
     (skip-unless (eq window-system 'ns))
     (save-window-excursion
       (unwind-protect
           (progn (delete-other-windows)
                  (select-frame-set-input-focus (selected-frame))
                  (sit-for 0.1)
                  (portal-terminal)
                  (let ((portal-terminal-test--target (portal-view-target))) ,@body))
         (portal-terminal-close-all)))))

(ert-deftest portal-terminal-start-uses-shell-startup ()
  :tags '(:gui)
  (skip-unless (eq window-system 'ns))
  ;; test/terminal-shell-startup.sh launches a fresh native process with these
  ;; dotfiles. Lisp-side setenv cannot change the native parent's environment.
  (skip-unless (getenv "PORTAL_TEST_SHELL_DIRECTORY"))
  (let* ((directory (file-truename (make-temp-file "portal-shell-launch-" t)))
         (receipt (expand-file-name "receipt.json" directory))
         (process-environment (copy-sequence process-environment))
         (exec-path '("/usr/bin" "/bin"))
         (arguments '("implement @tasks/space ' é.md" "$(touch SHOULD_NOT_EXIST)" "`pwd`"
                      "" "a\\b" "line\nnext")))
    (unwind-protect
        (save-window-excursion
          (setenv "PATH" "/usr/bin:/bin")
          (setenv "PORTAL_LISP_ONLY" "must-not-be-exported")
          (setenv "PORTAL_SHELL_PROFILE" "wrong")
          (setenv "PORTAL_SHELL_RC" "wrong")
          (should-not (executable-find "portal-startup-cli"))
          (dolist (program (list "portal-startup-cli"
                                 (expand-file-name "tools/portal ' é\\tool" (getenv "PORTAL_TEST_SHELL_DIRECTORY"))))
            (let ((buffer (portal-terminal-start directory program (cons receipt arguments))))
              (unwind-protect
                  (progn
                    (portal-terminal-test--wait (lambda () (file-exists-p receipt)))
                    (let ((result (with-temp-buffer
                                    (insert-file-contents receipt)
                                    (json-parse-buffer :object-type 'plist :array-type 'list :null-object nil))))
                      (should (equal (plist-get result :args) arguments))
                      (should (equal (plist-get result :cwd) directory))
                      (should (equal (plist-get result :profile) "login-loaded"))
                      (should (equal (plist-get result :rc) "interactive-loaded"))
                      (should-not (plist-get result :lisp))
                      (should (equal (plist-get result :term) "xterm-ghostty"))
                      (should (equal (plist-get result :inside) "portal-ghostty")))
                    (should-not (file-exists-p (expand-file-name "SHOULD_NOT_EXIST" directory))))
                (kill-buffer buffer)
                (when (file-exists-p receipt) (delete-file receipt))))))
      (delete-directory directory t))))

(ert-deftest portal-terminal-start-missing-program-is-reported-in-terminal ()
  :tags '(:gui)
  (skip-unless (eq window-system 'ns))
  (save-window-excursion
    (let* ((buffer (portal-terminal-start temporary-file-directory "portal-no-such-program-4817" nil))
           (target (buffer-local-value 'portal-view--target buffer)))
      (unwind-protect
          (portal-terminal-test--wait
           (lambda () (string-search "portal-no-such-program-4817" (portal--terminal-text target))))
        (kill-buffer buffer)))))

(ert-deftest portal-terminal-theme-live-and-new-sessions ()
  :tags '(:gui)
  (skip-unless (eq window-system 'ns))
  (let ((original portal-terminal-theme))
    (unwind-protect
        (progn
          (setq portal-terminal-theme "Dracula")
          (portal-terminal-test--session
            (should (member "Dracula" (portal-terminal-themes)))
            ;; One color tells the themes apart; Ghostty owns the rest.
            (let* ((first (portal-view-target))
                   (initial (portal-terminal-test--colors first)))
              (should (equal (plist-get initial :background) "282a36"))
              ;; Hide the first shell, then recolor both existing sessions.
              (portal-terminal-new)
              (let ((second (portal-view-target)))
                (should-not (plist-get (portal-terminal-test--state first) :visible))
                (setopt portal-terminal-theme "Alabaster")
                (dolist (id (list second first))
                  (let ((colors (portal-terminal-test--colors id)))
                    (should (equal (plist-get colors :background) "f7f7f7"))
                    ;; The first shell survives its recoloring.
                    (when (equal id first)
                      (should (equal (plist-get colors :pid) (plist-get initial :pid))))))
                ;; The native catalog refuses a name it lacks.
                (should-error (setq portal-terminal-theme "No such Portal theme"))
                (should (equal portal-terminal-theme "Alabaster"))
                ;; New shells use the same setting.
                (portal-terminal-new)
                (should (equal (plist-get (portal-terminal-test--colors (portal-view-target))
                                         :background) "f7f7f7"))
                (setq portal-terminal-theme nil)
                (should (member (plist-get (portal-terminal-test--colors first) :background)
                                '("f7f7f7" "212121")))))))
      (setq portal-terminal-theme original))))

;; A pair of themes follows the terminal's appearance, which is that of the
;; Emacs frame showing it: the frame's `ns-appearance' sets it here, as the
;; system's appearance would.  Alabaster's background is f7f7f7, Dracula's
;; 282a36.
(defun portal-terminal-test--background-becomes (target hex)
  "Wait until TARGET's shell sees HEX as its terminal's background."
  (let ((deadline (+ (float-time) 10)) seen)
    (while (and (not (equal (setq seen (plist-get (portal-terminal-test--colors target) :background))
                            hex))
                (< (float-time) deadline))
      (sit-for 0.1))
    (should (equal seen hex))))

(defmacro portal-terminal-test--appearance (appearance &rest body)
  "Run BODY with the selected frame in APPEARANCE, `light' or `dark'.
Restore the frame's appearance and `portal-terminal-theme' after."
  (declare (indent 1))
  `(let ((frame (selected-frame))
         (was (frame-parameter nil 'ns-appearance))
         (theme portal-terminal-theme))
     (unwind-protect
         (progn (set-frame-parameter frame 'ns-appearance ,appearance)
                (redisplay t)
                ,@body)
       (setq portal-terminal-theme theme)
       (set-frame-parameter frame 'ns-appearance was))))

(ert-deftest portal-terminal-theme-pair-follows-the-appearance ()
  :tags '(:gui)
  (skip-unless (eq window-system 'ns))
  (portal-terminal-test--appearance 'light
    (portal-terminal-test--session
      (let* ((first (portal-view-target))
             (first-buffer (current-buffer))
             (pid (plist-get (portal-terminal-test--colors first) :pid)))
        ;; A running terminal takes the pair, and shows its light theme.
        (setq portal-terminal-theme '("Alabaster" . "Dracula"))
        (portal-terminal-test--background-becomes first "f7f7f7")
        ;; It switches as the appearance does, without restarting its shell.
        (set-frame-parameter nil 'ns-appearance 'dark)
        (portal-terminal-test--background-becomes first "282a36")
        ;; A new terminal opens in the theme for the appearance.
        (portal-terminal-new)
        (portal-terminal-test--background-becomes (portal-view-target) "282a36")
        (switch-to-buffer first-buffer)
        (redisplay t)
        (should (equal (portal-view-target) first))
        (set-frame-parameter nil 'ns-appearance 'light)
        (portal-terminal-test--background-becomes first "f7f7f7")
        (should (equal (plist-get (portal-terminal-test--colors first) :pid) pid))
        ;; A single name stays fixed in both.
        (setq portal-terminal-theme "Dracula")
        (portal-terminal-test--background-becomes first "282a36")
        (set-frame-parameter nil 'ns-appearance 'dark)
        (redisplay t)
        (sit-for 0.3)
        (portal-terminal-test--background-becomes first "282a36")
        ;; An unknown name in a pair is refused, naming it, and changes nothing.
        (should (equal (cadr (should-error
                              (setq portal-terminal-theme '("Alabaster" . "No such Portal theme"))))
                       "Unknown terminal theme: No such Portal theme"))
        (should (equal portal-terminal-theme "Dracula"))
        (portal-terminal-test--background-becomes first "282a36")))))

(defun portal-terminal-test--pane-becomes (target hex)
  "Wait until fed terminal TARGET's pane has drawn HEX as its background."
  (let ((deadline (+ (float-time) 10)))
    (while (and (not (equal (plist-get (portal--inspect target) :pane-background) hex))
                (< (float-time) deadline))
      (accept-process-output nil 0.02)
      (redisplay t))
    (ert-info ((format "Wanted %s; %S, the frame %S" hex (portal--inspect target)
                       (frame-parameter nil 'ns-appearance)))
      (should (equal (plist-get (portal--inspect target) :pane-background) hex)))))

(ert-deftest portal-terminal-theme-pair-colors-a-fed-pane ()
  :tags '(:gui)
  (skip-unless (eq window-system 'ns))
  ;; A fed terminal, a Rex block's, fills its pane beside its grid with the
  ;; theme's background: that follows the appearance too.  It needs no
  ;; program to be fed for that.
  (portal-terminal-test--appearance 'light
    (let ((buffer (generate-new-buffer "*portal-fed-theme*")))
      (unwind-protect
          (save-window-excursion
            (delete-other-windows)
            (switch-to-buffer buffer)
            (redisplay t)
            (setq portal-terminal-theme '("Alabaster" . "Dracula"))
            (let ((target (portal-view-open 'terminal
                                            (append '(:fed t) (portal-terminal--theme-options)))))
              (redisplay t)
              (portal-terminal-test--pane-becomes target "f7f7f7")
              (set-frame-parameter nil 'ns-appearance 'dark)
              (portal-terminal-test--pane-becomes target "282a36")
              ;; A running fed terminal takes a new pair.
              (setq portal-terminal-theme '("Dracula" . "Alabaster"))
              (portal-terminal-test--pane-becomes target "f7f7f7")))
        (kill-buffer buffer)))))

(defun portal-terminal-test--opacity-p (target opacity)
  "Whether Ghostty draws TARGET's own background at OPACITY."
  (let ((shown (plist-get (portal-terminal-test--state target) :ghostty-opacity)))
    (and (numberp shown) (< (abs (- shown opacity)) 0.001))))

(ert-deftest portal-terminal-opacity-reaches-ghostty-and-hides-the-text ()
  :tags '(:gui)
  (skip-unless (eq window-system 'ns))
  (let ((original portal-terminal-opacity))
    (unwind-protect
        (portal-terminal-test--session
          (let ((first (portal-view-target)))
            ;; At 1, the default, Ghostty draws its background as ever.
            (should (portal-terminal-test--opacity-p first 1))
            ;; A running terminal takes a change, and keeps it through a
            ;; theme; Ghostty draws its own colors, so they are its to test.
            (setopt portal-terminal-opacity 0.85)
            (should (portal-terminal-test--opacity-p first 0.85))
            (let ((theme portal-terminal-theme))
              (unwind-protect (setopt portal-terminal-theme "Dracula")
                (setopt portal-terminal-theme theme)))
            (should (portal-terminal-test--opacity-p first 0.85))
            ;; A new terminal opens at it.
            (portal-terminal-new)
            (let ((buffer (current-buffer))
                  (pane (selected-window))
                  (other (split-window-right)))
              (should (portal-terminal-test--opacity-p (portal-view-target) 0.85))
              ;; Its placard is drawn in the other pane showing its buffer,
              ;; and nothing of it in the pane that has the view.
              (set-window-buffer other buffer)
              (redisplay t)
              (should (eq (buffer-local-value 'portal-view--window buffer) pane))
              (should (= (car (window-text-pixel-size pane)) 0))
              (should (> (car (window-text-pixel-size other)) 0)))
            (setopt portal-terminal-opacity 1)
            (should (portal-terminal-test--opacity-p first 1))))
      (setopt portal-terminal-opacity original))))

(defun portal-terminal-test--points-p (target points)
  "Whether TARGET's terminal shows its text at POINTS, to a hundredth."
  (let ((shown (plist-get (portal-terminal-test--state target) :points)))
    (and (numberp shown) (< (abs (- shown points)) 0.01))))

(ert-deftest portal-terminal-text-size-follows-emacs ()
  :tags '(:gui)
  (skip-unless (eq window-system 'ns))
  (let* ((frame (selected-frame))
         (height (face-attribute 'default :height frame))
         (other nil))
    (unwind-protect
        (portal-terminal-test--session
          (let* ((first (portal-view-target))
                 (first-buffer (current-buffer))
                 (pid (plist-get (portal-terminal-test--colors first) :pid)))
            ;; It opened at the size of Emacs text in this frame.
            (should (portal-terminal-test--points-p first (/ height 10.0)))
            ;; Two terminals side by side, each showing its grid.
            (portal-terminal-split-right)
            (let* ((second (portal-view-target))
                   (second-buffer (current-buffer))
                   (targets (list first second))
                   (columns nil))
              (portal-terminal-test--wait
               (lambda ()
                 (cl-every (lambda (id) (> (or (plist-get (portal-terminal-test--state id) :columns)
                                               0)
                                            0))
                           targets)))
              (setq columns (mapcar (lambda (id) (plist-get (portal-terminal-test--state id) :columns))
                                    targets))
              ;; The frame's font, as take-preset sets it, keeping the
              ;; frame's size, sizes both and reflows their grids to fewer
              ;; columns.
              (let ((frame-inhibit-implied-resize t))
                (set-face-attribute 'default frame :height 300))
              (portal-terminal-test--wait
               (lambda () (cl-every (lambda (id) (portal-terminal-test--points-p id 30)) targets)))
              (portal-terminal-test--wait
               (lambda ()
                 (cl-every (lambda (id before)
                             (< 0 (plist-get (portal-terminal-test--state id) :columns) before))
                           targets columns)))
              ;; The first shell survives it, and a theme keeps the size.
              (should (equal (plist-get (portal-terminal-test--colors first) :pid) pid))
              (let ((theme portal-terminal-theme))
                (unwind-protect
                    (progn
                      (setopt portal-terminal-theme "Dracula")
                      (should (portal-terminal-test--points-p first 30)))
                  (setopt portal-terminal-theme theme)))
              ;; Zooming one buffer zooms its terminal alone.
              (with-current-buffer second-buffer (text-scale-increase 1))
              (portal-terminal-test--wait (lambda () (portal-terminal-test--points-p second 36)))
              (should (portal-terminal-test--points-p first 30))
              ;; A terminal shown in another frame takes that frame's size.
              (setq other (make-frame))
              (set-face-attribute 'default other :height 140)
              (set-window-buffer (get-buffer-window first-buffer frame)
                                 (get-buffer-create "*scratch*"))
              (with-selected-frame other (switch-to-buffer first-buffer))
              (portal-terminal-test--wait (lambda () (portal-terminal-test--points-p first 14)))
              (should (portal-terminal-test--points-p second 36))
              ;; Emacs's command for every frame's font sizes every terminal.
              ;; It sets every frame to one height, a step above the
              ;; selected frame's.
              (let ((global-text-scale-adjust--default-height nil)
                    (last-command-event nil))
                (with-selected-frame frame (global-text-scale-adjust 1)))
              (let ((points (/ (face-attribute 'default :height frame) 10.0)))
                (should (> points 30))
                (should (= (face-attribute 'default :height other) (* points 10)))
                (portal-terminal-test--wait
                 (lambda () (and (portal-terminal-test--points-p first points)
                                 (portal-terminal-test--points-p second (* points 1.2)))))))))
      (when (frame-live-p other) (delete-frame other))
      ;; Keeping the frame's size, which the tests after this one expect.
      (let ((frame-inhibit-implied-resize t))
        (set-face-attribute 'default nil :height height)))))

(ert-deftest portal-terminal-real-shell-survives-hiding-and-resizes ()
  :tags '(:gui)
  (portal-terminal-test--session
    (let* ((terminal-buffer (current-buffer))
           (directory (make-temp-file "portal-terminal-test-" t))
           (receipt (expand-file-name "receipt" directory))
           (resumed (expand-file-name "resumed" directory))
           (initial (portal-terminal-test--state)))
      (unwind-protect
          (progn
            (should (plist-get initial :ready))
            (should (plist-get initial :visible))
            (should (plist-get initial :focused))
            (should (string-match-p "[Ll]ayer" (plist-get initial :layer)))
            (portal-terminal-test--paste
             (format "export PORTAL_TEST_VALUE=survived; printf '\\033[32mGHOSTTY_RENDER_OK\\033[0m\\n'; printf '%%s' \"$$\" > %s && /bin/mv %s %s"
                     (shell-quote-argument (concat receipt ".tmp"))
                     (shell-quote-argument (concat receipt ".tmp"))
                     (shell-quote-argument receipt)) t)
            (portal-terminal-test--wait (lambda () (file-exists-p receipt)))
            (should (string-match-p "GHOSTTY_RENDER_OK" (portal-terminal-test--text)))
            (let ((pid (with-temp-buffer
                         (insert-file-contents receipt)
                         (string-to-number (buffer-string)))))
              (should (process-attributes pid))
              ;; Hiding must leave the same shell alive and draining its PTY.
              (switch-to-buffer (get-buffer-create "*scratch*"))
              (redisplay t)
              (should-not (plist-get (portal-terminal-test--state) :visible))
              (portal-terminal-test--paste
               (format "printf '%%s:%%s' \"$$\" \"$PORTAL_TEST_VALUE\" > %s && /bin/mv %s %s"
                       (shell-quote-argument (concat resumed ".tmp"))
                       (shell-quote-argument (concat resumed ".tmp"))
                       (shell-quote-argument resumed)) t)
              (portal-terminal-test--wait (lambda () (file-exists-p resumed)))
              (should (equal (with-temp-buffer
                               (insert-file-contents resumed) (buffer-string))
                             (format "%s:survived" pid)))
              (switch-to-buffer terminal-buffer)
              (redisplay t)
              (should (plist-get (portal-terminal-test--state) :visible))
              ;; Splitting updates both the actual viewport and PTY dimensions.
              (let ((other (split-window-right)))
                (set-window-buffer other (get-buffer "*scratch*"))
                (redisplay t)
                (portal-terminal-test--wait
                 (lambda () (< (plist-get (portal-terminal-test--state) :columns)
                               (plist-get initial :columns))))
                (should (equal (plist-get (portal-terminal-test--state) :edges)
                               (window-inside-pixel-edges (selected-window)))))
              (portal-terminal-close)
              (should-not (portal-terminal-test--state))
              (portal-terminal-test--wait (lambda () (not (process-attributes pid))))))
        (delete-directory directory t)))))

(ert-deftest portal-terminal-stays-in-its-pane-until-taken ()
  :tags '(:gui)
  (skip-unless (fboundp 'portal-test-native-post-key))
  (portal-terminal-test--session
    (let ((origin (selected-window))
          (initial (progn (portal-terminal-test--wait
                           (lambda () (plist-get (portal-terminal-test--state) :ready)))
                          (plist-get (portal-terminal-test--state) :columns)))
          other columns)
      ;; Emacs has the keyboard, as it does to read C-w v and C-w l.
      (portal-input-unfocus)
      (setq other (split-window-right))
      (redisplay t)
      (portal-terminal-test--wait
       (lambda () (< (plist-get (portal-terminal-test--state) :columns) initial)))
      (setq columns (plist-get (portal-terminal-test--state) :columns))
      ;; Selecting the new pane leaves the terminal, its size and its pane.
      (select-window other)
      (redisplay t)
      (sit-for 0.3)
      (let ((state (portal-terminal-test--state)))
        (should (equal (plist-get state :edges) (window-inside-pixel-edges origin)))
        (should (equal (plist-get state :columns) columns))
        (should-not (plist-get state :focused)))
      (should-not (portal-view-target other))
      (should-not (portal-input--focused-p))
      (should (string-prefix-p "This terminal is showing in another pane.\n" (buffer-string)))
      ;; RET in that pane's placard brings the terminal and focuses it.
      (should (portal-test-native-post-key 36 0 "\r"))
      (let ((keys (with-timeout (3 (ert-fail "RET did not reach Emacs"))
                    (read-key-sequence-vector nil))))
        (should (memq (key-binding keys) '(portal-input-focus portal-terminal-focus)))
        (command-execute (key-binding keys)))
      (portal-terminal-test--wait
       (lambda () (plist-get (portal-terminal-test--state) :focused)))
      (should (equal (plist-get (portal-terminal-test--state) :edges)
                     (window-inside-pixel-edges other)))
      (should (equal (portal-view-target other) portal-terminal-test--target))
      (should-not (portal-view-target origin)))))

(ert-deftest portal-terminal-follows-its-buffer-into-another-frame ()
  :tags '(:gui)
  (skip-unless (fboundp 'portal-test-native-key))
  (portal-terminal-test--session
    (let* ((buffer (current-buffer))
           (directory (make-temp-file "portal-terminal-frames-" t))
           (before (expand-file-name "before" directory))
           (moved (expand-file-name "moved" directory))
           (returned (expand-file-name "returned" directory))
           (frame (make-frame))
           (pid (lambda (file) (with-temp-buffer (insert-file-contents file) (buffer-string)))))
      (unwind-protect
          (progn
            (portal-terminal-test--paste
             (format "seq -f 'PORTAL_LINE_%%g' 1 3000; printf '%%s' \"$$\" > %s"
                     (shell-quote-argument before)) t)
            (portal-terminal-test--wait (lambda () (file-exists-p before)))
            ;; Showing the buffer in the other frame's selected pane moves the view.
            (select-frame-set-input-focus frame)
            (switch-to-buffer buffer)
            (portal-terminal-focus)
            (should (plist-get (portal-terminal-test--state) :focused))
            (should (equal (plist-get (portal-terminal-test--state) :edges)
                           (window-inside-pixel-edges (frame-selected-window frame))))
            ;; Keys typed into the new frame reach the same shell.
            (portal-terminal-test--paste
             (format "printf '%%s' \"$$\" > %s" (shell-quote-argument moved)) nil)
            (should (portal-test-native-key 36 0 "\r"))
            (portal-terminal-test--wait (lambda () (file-exists-p moved)))
            (should (equal (funcall pid moved) (funcall pid before)))
            (let ((text (portal-terminal-test--text)))
              (should (string-match-p "^PORTAL_LINE_1$" text))
              (should (string-match-p "^PORTAL_LINE_3000$" text)))
            ;; Deleting that frame hides the view; the original frame still
            ;; shows the buffer, so the view returns there with its shell.
            (delete-frame frame)
            (select-frame-set-input-focus (window-frame (get-buffer-window buffer t)))
            (portal-terminal-focus)
            (should (plist-get (portal-terminal-test--state) :focused))
            (portal-terminal-test--paste
             (format "printf '%%s' \"$$\" > %s" (shell-quote-argument returned)) t)
            (portal-terminal-test--wait (lambda () (file-exists-p returned)))
            (should (equal (funcall pid returned) (funcall pid before)))
            (should (string-match-p "^PORTAL_LINE_3000$" (portal-terminal-test--text))))
        (when (frame-live-p frame) (delete-frame frame))
        (delete-directory directory t)))))

(ert-deftest portal-terminal-metadata-follows-a-real-shell ()
  :tags '(:gui)
  (portal-terminal-test--session
    (let* ((buffer (current-buffer))
           (project (plist-get (portal-terminal-metadata) :project))
           (directory (file-truename (make-temp-file "portal-metadata-" t)))
           (nested (expand-file-name "a b é" directory))
           (metadata (lambda (key) (plist-get (portal-terminal-metadata buffer) key))))
      (make-directory nested)
      (unwind-protect
          (progn
            ;; Shells report their directory as a percent-encoded file URL, as
            ;; Ghostty's shell integration does at each prompt.
            (portal-terminal-test--paste
             (format "cd %s && printf '\\033]7;file://%%s%%s\\007' \"$(hostname)\" %s"
                     (shell-quote-argument nested)
                     (shell-quote-argument (concat directory "/a%20b%20%C3%A9")))
             t)
            (portal-terminal-test--wait
             (lambda () (equal (funcall metadata :directory) (file-name-as-directory nested))))
            (should (equal (buffer-local-value 'default-directory buffer)
                           (file-name-as-directory nested)))
            (should (equal (funcall metadata :project) project))
            ;; Ghostty's bundled integration reports each prompt's directory.
            ;; It skips macOS's own /bin/bash, which is too old for it.
            (when (let ((shell (or (getenv "SHELL") "")))
                    (and (member (file-name-nondirectory shell) '("zsh" "bash"))
                         (not (equal shell "/bin/bash"))))
              (portal-terminal-test--paste "cd /usr/share" t)
              (portal-terminal-test--wait
               (lambda () (equal (funcall metadata :directory) "/usr/share/")))
              (should (equal (funcall metadata :project) project)))
            ;; A hidden terminal's title reaches Emacs without renaming it.
            (portal-terminal-rename "portal-metadata-smoke")
            (switch-to-buffer (get-buffer-create "*scratch*"))
            (redisplay t)
            (should-not (plist-get (portal-terminal-test--state) :visible))
            ;; At a prompt the shell is in the foreground.
            (should (funcall metadata :program))
            (portal-terminal-test--paste "printf '\\033]2;PORTAL hidden title\\007'; sleep 3" t)
            (portal-terminal-test--wait
             (lambda () (equal (funcall metadata :title) "PORTAL hidden title")))
            (should (equal (buffer-name buffer) "portal-metadata-smoke"))
            ;; The program running in the foreground is reported by its executable.
            (portal-terminal-test--wait
             (lambda () (string-suffix-p "/sleep" (or (funcall metadata :program) ""))))
            ;; The exit is reported when it happens, leaving the buffer, its
            ;; last output and the keyboard until a key returns it to Emacs.
            (switch-to-buffer buffer)
            (portal-terminal-focus)
            (when (fboundp 'portal-test-native-key)
              (should (portal-test-native-key 8 (ash 1 18) "\C-c"))
              (portal-terminal-test--wait
               (lambda () (not (string-suffix-p "/sleep" (or (funcall metadata :program) ""))))))
            (portal-terminal-test--paste "exit" t)
            (portal-terminal-test--wait (lambda () (funcall metadata :exited)))
            (should-not (funcall metadata :program))
            ;; Rendered, not inspected: a GUI Emacs formats mode lines.
            (should (equal (with-current-buffer buffer (format-mode-line mode-line-process))
                           " ● :exited"))
            (should (string-match-p "sleep 3" (portal-terminal-test--text)))
            (should (plist-get (portal-terminal-test--state) :focused))
            (when (fboundp 'portal-test-native-key)
              (should (portal-test-native-key 0 0 "a"))
              (portal-terminal-test--wait
               (lambda () (not (plist-get (portal-terminal-test--state) :focused)))))
            (should (memq buffer (portal-terminal-buffers)))
            ;; Killing it ends only its own session.
            (portal-terminal-new)
            (let ((other (portal-view-target)))
              (kill-buffer buffer)
              (should-not (portal-terminal-metadata buffer))
              (should (plist-get (portal-terminal-test--state other) :ready))
              (should-not (plist-get (portal-terminal-metadata) :exited))))
        (delete-directory directory t)))))

;; Commands that end.  Each test starts zsh on startup files of its own,
;; never yours: with Ghostty's shell integration loaded by its .zshrc, the
;; way Ghostty documents for a shell it did not start itself, or without.

(defmacro portal-terminal-test--command-shell (integration &rest body)
  "Run BODY in the buffer of a terminal on a disposable zsh.
With INTEGRATION non-nil, the shell loads Ghostty's shell integration.
BODY runs with `portal-terminal-test--target' bound to the terminal, once
its first prompt is drawn."
  (declare (indent 1))
  `(progn
     (skip-unless (eq window-system 'ns))
     (let ((directory (file-truename (make-temp-file "portal-commands-" t))))
       (save-window-excursion
         (unwind-protect
             (progn
               (write-region
                (concat "unset HISTFILE\nPS1='PORTAL-READY %# '\n"
                        (if ,integration
                            "source \"$GHOSTTY_RESOURCES_DIR/shell-integration/zsh/ghostty-integration\"\n"
                          ""))
                nil (expand-file-name ".zshrc" directory) nil 'silent)
               (delete-other-windows)
               (select-frame-set-input-focus (selected-frame))
               (sit-for 0.1)
               (let ((default-directory (file-name-as-directory directory)))
                 (portal-terminal--new
                  nil (format "/usr/bin/env ZDOTDIR=%s /bin/zsh -i"
                              (shell-quote-argument directory))))
               (let ((portal-terminal-test--target (portal-view-target)))
                 (portal-terminal-test--wait
                  (lambda () (string-search "PORTAL-READY" (portal-terminal-test--text))))
                 ,@body))
           (portal-terminal-close-all)
           (delete-directory directory t))))))

(defun portal-terminal-test--settle ()
  "Let reports that are on their way arrive."
  (let ((deadline (+ (float-time) 0.5)))
    (while (< (float-time) deadline)
      (accept-process-output nil 0.02))))

(ert-deftest portal-terminal-command-functions-follow-a-real-shell ()
  :tags '(:gui)
  (portal-terminal-test--command-shell t
    (let* ((buffer (current-buffer))
           (calls nil)
           (record (lambda (command) (push (cons (current-buffer) command) calls)))
           (ended (lambda (count)
                    (portal-terminal-test--wait (lambda () (>= (length calls) count)))
                    (portal-terminal-test--settle)
                    (should (= (length calls) count))
                    (reverse calls))))
      (unwind-protect
          (progn
            (add-hook 'portal-terminal-command-functions record)
            ;; A prompt drawn again without a command reports nothing.
            (portal-terminal-test--paste " " t)
            (portal-terminal-test--paste " " t)
            ;; Two fast commands, the second typed before the first ended,
            ;; give two calls, in order, in the terminal's buffer, each with
            ;; its title: the command.
            (portal-terminal-test--paste ": one" t)
            (portal-terminal-test--paste ": two" t)
            (let ((both (funcall ended 2)))
              (should (equal (mapcar #'car both) (list buffer buffer)))
              (should (equal (mapcar (lambda (call) (plist-get (cdr call) :title)) both)
                             '(": one" ": two")))
              (should (equal (mapcar (lambda (call) (plist-get (cdr call) :exit)) both) '(0 0)))
              (dolist (call both)
                (should (floatp (plist-get (cdr call) :duration)))
                (should (<= 0 (plist-get (cdr call) :duration) 5))))
            ;; A failing command gives its status, and a slow one its time.
            (portal-terminal-test--paste "sh -c 'sleep 0.5; exit 3'" t)
            (let ((failed (cdr (nth 2 (funcall ended 3)))))
              (should (equal (plist-get failed :exit) 3))
              (should (equal (plist-get failed :title) "sh -c 'sleep 0.5; exit 3'"))
              (should (< 0.4 (plist-get failed :duration) 5)))
            ;; A full-screen program gives one call, when it exits, and none
            ;; while it runs.  It sets no title, so the command is still it.
            (portal-terminal-test--paste "/usr/bin/vim -u NONE -c 'sleep 3' -c q" t)
            (portal-terminal-test--wait
             (lambda () (string-suffix-p "/vim" (or (plist-get (portal-terminal-metadata buffer)
                                                               :program)
                                                    ""))))
            (should (= (length calls) 3))
            (let ((editor (cdr (nth 3 (funcall ended 4)))))
              (should (equal (plist-get editor :exit) 0))
              (should (equal (plist-get editor :title) "/usr/bin/vim -u NONE -c 'sleep 3' -c q")))
            ;; A program that sets a title of its own ends under that one,
            ;; not the next prompt's, which Emacs already has by now.
            (portal-terminal-test--paste "printf '\\033]2;PORTAL own title\\007'" t)
            (let ((titled (cdr (nth 4 (funcall ended 5)))))
              (should (equal (plist-get titled :title) "PORTAL own title"))
              (should-not (equal (plist-get (portal-terminal-metadata buffer) :title)
                                 "PORTAL own title")))
            ;; What Ghostty makes of a status it cannot hold: 1 for one out
            ;; of range, and 0 for none.  Each of these marks its own end,
            ;; so the shell's mark after it finds no command and is not told.
            (portal-terminal-test--paste "printf '\\033]133;D;300\\007'" t)
            (should (equal (plist-get (cdr (nth 5 (funcall ended 6))) :exit) 1))
            (portal-terminal-test--paste "printf '\\033]133;D\\007'; false" t)
            (should (equal (plist-get (cdr (nth 6 (funcall ended 7))) :exit) 0))
            ;; With nothing on the hook Portal keeps nothing: a command that
            ;; ended meanwhile is not reported later.
            (remove-hook 'portal-terminal-command-functions record)
            (portal-terminal-test--paste "echo PORTAL-$((6*7))" t)
            (portal-terminal-test--wait
             (lambda () (string-search "PORTAL-42" (portal-terminal-test--text))))
            (portal-terminal-test--settle)
            (add-hook 'portal-terminal-command-functions record)
            (portal-terminal-test--paste ": heard" t)
            (should (equal (plist-get (cdr (nth 7 (funcall ended 8))) :title) ": heard")))
        (remove-hook 'portal-terminal-command-functions record)))))

(ert-deftest portal-terminal-command-functions-need-shell-integration ()
  :tags '(:gui)
  (portal-terminal-test--command-shell nil
    (let* ((calls nil)
           (record (lambda (command) (push command calls))))
      (unwind-protect
          (progn
            (add-hook 'portal-terminal-command-functions record)
            (portal-terminal-test--paste ": unmarked" t)
            (portal-terminal-test--paste "sh -c 'exit 3'" t)
            (portal-terminal-test--paste "echo PORTAL-$((6*7))" t)
            (portal-terminal-test--wait
             (lambda () (string-search "PORTAL-42" (portal-terminal-test--text))))
            (portal-terminal-test--settle)
            (should-not calls))
        (remove-hook 'portal-terminal-command-functions record)))))

(ert-deftest portal-terminal-native-keys-clipboard-and-focus ()
  :tags '(:gui)
  (skip-unless (fboundp 'portal-test-native-key))
  (portal-terminal-test--session
    (let ((clipboard (gui-get-selection 'CLIPBOARD 'STRING)))
      (unwind-protect
          (progn
            (select-frame-set-input-focus (selected-frame))
            (portal-terminal-focus)
            ;; Cmd-V and Return traverse AppKit and the native key handler.
            (gui-set-selection 'CLIPBOARD "printf '\\nPORTAL_KEYBOARD_OK\\n'")
            (should (portal-test-native-key 9 (ash 1 20) "v"))
            (should (portal-test-native-key 36 0 "\r"))
            (portal-terminal-test--wait
             (lambda () (string-match-p "^PORTAL_KEYBOARD_OK" (portal-terminal-test--text))))
            ;; The inspection selected the actual grid; Cmd-C must copy it.
            (should (portal-test-native-key 8 (ash 1 20) "c"))
            (should (string-match-p "PORTAL_KEYBOARD_OK"
                                    (gui-get-selection 'CLIPBOARD 'STRING)))
            (portal-terminal-test--paste "sleep 30" t)
            (accept-process-output nil 0.1)
            (should (portal-test-native-key 8 (ash 1 18) "\C-c"))
            (portal-terminal-test--paste "printf '\\nPORTAL_INTERRUPT_OK\\n'" t)
            (portal-terminal-test--wait
             (lambda () (string-match-p "^PORTAL_INTERRUPT_OK" (portal-terminal-test--text))))
            ;; Escape remains terminal input. Control-backtick returns focus.
            (should (portal-test-native-key 53 0 "\e"))
            (should (plist-get (portal-terminal-test--state) :focused))
            (should (portal-test-native-key 50 (ash 1 18) "`"))
            (should-not (plist-get (portal-terminal-test--state) :focused))
            (portal-terminal-focus)
            (should (plist-get (portal-terminal-test--state) :focused)))
        (gui-set-selection 'CLIPBOARD clipboard)))))

(ert-deftest portal-terminal-windowless-escape-restores-emacs-input ()
  :tags '(:gui)
  (skip-unless (fboundp 'portal-test-native-post-key))
  (portal-terminal-test--session
    (select-frame-set-input-focus (selected-frame))
    (portal-terminal-focus)
    ;; AppKit may route keys through the key window without event.window.
    (should (portal-test-native-key 50 (ash 1 18) "`" t))
    (should-not (plist-get (portal-terminal-test--state) :focused))
    ;; Pump the real Emacs event loop: checking firstResponder alone misses
    ;; broken handoffs that still prevent Emacs commands from receiving keys.
    (should (portal-test-native-post-key 7 (ash 1 18) "\C-x"))
    (should (portal-test-native-post-key 11 0 "b"))
    (let ((keys (with-timeout (2 (ert-fail "Emacs did not receive C-x b"))
                  (read-key-sequence-vector nil))))
      (should (equal keys (vconcat (kbd "C-x b"))))
      (should (eq (key-binding keys) #'switch-to-buffer)))))

(ert-deftest portal-terminal-focus-takes-the-key-window ()
  :tags '(:gui)
  (skip-unless (fboundp 'portal-test-native-key))
  (portal-terminal-test--session
    (let ((frame (selected-frame))
          (other (make-frame)))
      (unwind-protect
          (progn
            ;; Another Emacs window holds the keyboard while Emacs selects the
            ;; terminal's frame, as a child frame redirecting its focus does.
            (select-frame-set-input-focus other)
            (sit-for 0.1)
            (select-frame frame 'norecord)
            (portal-terminal-focus)
            (should (plist-get (portal-terminal-test--state) :focused))
            ;; The injector types into the key window, as the keyboard does.
            (should (portal-test-native-key 0 0 "printf '\\nPORTAL_KEY_WINDOW_OK\\n'"))
            (should (portal-test-native-key 36 0 "\r"))
            (portal-terminal-test--wait
             (lambda () (string-match-p "^PORTAL_KEY_WINDOW_OK" (portal-terminal-test--text)))))
        (delete-frame other)))))

(provide 'portal-terminal-tests)
(defvar portal-terminal-test--keys (make-sparse-keymap)
  "Emacs bindings the chord tests give every buffer, as a user's config does.")

(defmacro portal-terminal-test--with-keys (bindings &rest body)
  "Run BODY with BINDINGS, (KEY . COMMAND) pairs, active in every buffer."
  (declare (indent 1))
  `(let ((portal-terminal-test--keys (make-sparse-keymap)))
     (dolist (binding ,bindings)
       (keymap-set portal-terminal-test--keys (car binding) (cdr binding)))
     (let ((emulation-mode-map-alists
            (cons `((t . ,portal-terminal-test--keys)) emulation-mode-map-alists)))
       ,@body)))

(defun portal-terminal-test--chord (trigger &rest strokes)
  "Send TRIGGER, a Super chord, and STROKES through the real event channel.
The terminal does not use TRIGGER, so Emacs reads it, and STROKES after it."
  (select-frame-set-input-focus (selected-frame))
  (portal-terminal-focus)
  (should (apply #'portal-test-native-key trigger))
  ;; Deliver immediately, before Lisp processes the notification. This catches
  ;; races that slower, individually evaluated synthetic keys would conceal.
  (dolist (stroke strokes) (should (apply #'portal-test-native-key stroke)))
  (let* ((keys (with-timeout (3 (ert-fail "The chord did not wake Emacs"))
                 (read-key-sequence-vector nil)))
         (event (aref keys 0)))
    (ert-info ((format "Received keys: %S" keys))
      (should (eq (car-safe event) 'portal-input-key)))
    (should (eq (key-binding keys) #'portal-input--dispatch))
    (with-timeout (3 (ert-fail "The chord's command did not finish"))
      (portal-input--dispatch event))))

(defconst portal-terminal-test--super (ash 1 20))

;; One chord proves delivery; portal-view-tests.el runs the commands in batch.
(ert-deftest portal-terminal-chord-runs-an-emacs-command ()
  :tags '(:gui)
  (portal-terminal-test--with-keys '(("s-n" . portal-terminal-new))
    (portal-terminal-test--session
      (let ((first (current-buffer))
            (first-id (portal-view-target)))
        (portal-terminal-test--chord (list 45 portal-terminal-test--super "n"))
        (should-not (eq (current-buffer) first))
        (should (= (length (portal-view-buffers 'terminal)) 2))
        (should (plist-get (portal-terminal-test--state (portal-view-target)) :focused))
        (should-not (plist-get (portal-terminal-test--state first-id) :visible))))))

(ert-deftest portal-terminal-control-chords-reach-the-shell ()
  :tags '(:gui)
  ;; tmux's prefix is the shell's, and a Super chord never leaks into it.
  (portal-terminal-test--with-keys '(("s-j" . undefined))
    (portal-terminal-test--session
      (dolist (chord '((11 "\C-b" 2) (0 "\C-a" 1)))
        (portal-terminal-test--raw-byte
         (lambda ()
           (portal-terminal-test--chord (list 38 portal-terminal-test--super "j"))
           (should (plist-get (portal-terminal-test--state) :focused))
           (should (portal-test-native-key (nth 0 chord) (ash 1 18) (nth 1 chord) t)))
         (nth 2 chord))))))

(defvar portal-terminal-test--answer nil)
(defun portal-terminal-test--prompt ()
  (interactive)
  (setq portal-terminal-test--answer (read-string "Answer: ")))

(ert-deftest portal-terminal-chord-minibuffer-cancel-and-escape ()
  :tags '(:gui)
  (let ((map (make-sparse-keymap)))
    (keymap-set map "a" #'ignore)
    (portal-terminal-test--with-keys
        `(("s-e" . portal-terminal-test--prompt) ("s-x" . execute-extended-command)
          ("s-y" . ,map))
      (portal-terminal-test--session
        (let ((super portal-terminal-test--super))
          (setq portal-terminal-test--answer nil)
          (portal-terminal-test--chord (list 14 super "e") '(4 0 "h") '(34 0 "i") '(36 0 "\r"))
          (should (equal portal-terminal-test--answer "hi"))
          (should-not (active-minibuffer-window))
          (should (plist-get (portal-terminal-test--state) :focused))
          ;; M-x completes before returning input to the selected native app.
          (portal-terminal-test--chord
           (list 7 super "x") '(34 0 "i") '(5 0 "g") '(45 0 "n")
           '(31 0 "o") '(15 0 "r") '(14 0 "e") '(36 0 "\r"))
          (should-not (active-minibuffer-window))
          (should (plist-get (portal-terminal-test--state) :focused))
          ;; C-g cancels a sequence Emacs is reading.
          (portal-terminal-test--chord (list 16 super "y") (list 5 (ash 1 18) "\C-g"))
          (should (plist-get (portal-terminal-test--state) :focused))
          (portal-test-native-key 50 (ash 1 18) "`")
          (should-not (plist-get (portal-terminal-test--state) :focused))
          (portal-test-native-post-key 7 (ash 1 18) "\C-x")
          (portal-test-native-post-key 11 0 "b")
          (should (equal (with-timeout (3 (ert-fail "Detached editor did not receive C-x b"))
                           (read-key-sequence-vector nil))
                         (vconcat (kbd "C-x b")))))))))

(ert-deftest portal-terminal-chord-follows-native-pane-and-keeps-shells-independent ()
  :tags '(:gui)
  (portal-terminal-test--with-keys '(("s-n" . portal-terminal-new))
    (portal-terminal-test--session
      (let ((left (current-buffer))
            (left-id (portal-view-target))
            (left-window (selected-window))
            (directory (make-temp-file "portal-sessions-" t)))
        (unwind-protect
            (progn
              (portal-terminal-split-right)
              (let ((right (current-buffer))
                    (right-id (portal-view-target))
                    (left-file (expand-file-name "left" directory))
                    (right-file (expand-file-name "right" directory)))
                (portal-terminal-test--paste (format "echo $$ > %s" (shell-quote-argument left-file)) t left-id)
                (portal-terminal-test--paste (format "echo $$ > %s" (shell-quote-argument right-file)) t right-id)
                (portal-terminal-test--wait
                 (lambda () (and (file-exists-p left-file) (file-exists-p right-file))))
                (should-not
                 (equal (with-temp-buffer (insert-file-contents left-file) (buffer-string))
                        (with-temp-buffer (insert-file-contents right-file) (buffer-string))))
                ;; A click can focus a native pane without selecting its Emacs
                ;; window. The notification must carry the actual session ID.
                (should (portal--input left-id "focus"))
                (should (eq (current-buffer) right))
                (portal-test-native-key 45 portal-terminal-test--super "n" t)
                (let ((event (aref (with-timeout (3 (ert-fail "No clicked-pane chord"))
                                    (read-key-sequence-vector nil))
                                   0)))
                  (with-timeout (3 (ert-fail "Clicked-pane command stalled"))
                    (portal-input--dispatch event)))
                (should (eq (selected-window) left-window))
                (should-not (memq (current-buffer) (list left right)))
                (should (plist-get (portal-terminal-test--state right-id) :visible))
                (kill-buffer right)
                (should-not (portal-terminal-test--state right-id))
                (should (plist-get (portal-terminal-test--state left-id) :ready))))
          (delete-directory directory t))))))

;;; portal-terminal-tests.el ends here

(ert-deftest portal-terminal-quick-real-process-and-native-toggle ()
  :tags '(:gui)
  (skip-unless (and (eq window-system 'ns) (fboundp 'portal-test-native-key)))
  (let* ((directory (make-temp-file "portal-quick-native-" t))
         (receipt (expand-file-name "started" directory))
         (finished (expand-file-name "finished" directory))
         (resumed (expand-file-name "resumed" directory))
         (source (generate-new-buffer "quick-native-source"))
         (context (frame-parameter nil 'portal-project-context)))
    (save-window-excursion
      (unwind-protect
          (progn
            (delete-other-windows)
            (switch-to-buffer source)
            (setq buffer-file-name (expand-file-name "source.el" directory)
                  default-directory (file-name-as-directory directory))
            (select-frame-set-input-focus (selected-frame))
            (sit-for 0.1)
            (portal-terminal-toggle)
            (let ((id (portal-view-target)) (quick (current-buffer)))
              (portal-terminal-test--paste
               (format "export PORTAL_QUICK_VALUE=preserved; cd /; printf '%%s' \"$$\" > %s; sleep 1; printf 'done' > %s"
                       (shell-quote-argument receipt) (shell-quote-argument finished)) t id)
              (portal-terminal-test--wait (lambda () (file-exists-p receipt)))
              ;; A Super chord bound in Emacs toggles from inside the panel.
              (portal-terminal-test--with-keys '(("s-t" . portal-terminal-toggle))
                (portal-terminal-test--chord (list 17 portal-terminal-test--super "t")))
              (should (eq (current-buffer) source))
              (should-not (plist-get (portal-terminal-test--state id) :visible))
              (should-not (plist-get (portal-terminal-test--state id) :focused))
              (portal-terminal-test--wait (lambda () (file-exists-p finished)))
              (portal-terminal-toggle)
              (should (eq (current-buffer) quick))
              (should (equal (portal-view-target) id))
              (should (plist-get (portal-terminal-test--state id) :focused))
              (portal-terminal-test--paste
               (format "printf '%%s:%%s:%%s' \"$$\" \"$PORTAL_QUICK_VALUE\" \"$PWD\" > %s"
                       (shell-quote-argument resumed)) t id)
              (portal-terminal-test--wait (lambda () (file-exists-p resumed)))
              (should (equal (with-temp-buffer (insert-file-contents resumed) (buffer-string))
                             (concat (with-temp-buffer (insert-file-contents receipt) (buffer-string))
                                     ":preserved:/")))
              ;; Dismissing, from a chord too, keeps the shell.
              (portal-terminal-test--with-keys '(("s-w" . portal-terminal-quick-dismiss))
                (portal-terminal-test--chord (list 13 portal-terminal-test--super "w")))
              (should (eq (current-buffer) source))
              (should (plist-get (portal-terminal-test--state id) :ready))
              (should-not (portal-terminal-buffers))
              (kill-buffer quick)
              (should-not (portal-terminal-test--state id))))
        (portal-terminal-close-all)
        (kill-buffer source)
        (set-frame-parameter nil 'portal-project-context context)
        (delete-directory directory t)))))

(defmacro portal-terminal-test--native-maps (&rest body)
  (declare (indent 0))
  `(unwind-protect
       (let ((portal-terminal-native-map (make-sparse-keymap))
             (portal-terminal-quick-native-map (make-sparse-keymap))
             (portal-terminal--native-maps (cons (make-sparse-keymap) (make-sparse-keymap))))
         (portal-terminal-refresh-bindings)
         ,@body)
     (portal-terminal-refresh-bindings)))

(defun portal-terminal-test--native-binding (trigger &rest strokes)
  "Send TRIGGER and immediate follow-up STROKES through the native bridge."
  (select-frame-set-input-focus (selected-frame))
  (portal-terminal-focus)
  (should (apply #'portal-test-native-key trigger))
  (dolist (stroke strokes) (should (apply #'portal-test-native-key stroke)))
  (let* ((keys (with-timeout (3 (ert-fail "Native binding did not wake Emacs"))
                 (read-key-sequence-vector nil)))
         (event (aref keys 0)))
    (should (eq (car-safe event) 'portal-input-binding))
    (should (eq (key-binding keys) #'portal-input--dispatch))
    (with-timeout (3 (ert-fail "Native binding command did not finish"))
      (portal-input--dispatch event))))

(defun portal-terminal-test--raw-byte (sender expected)
  "Use a real raw-mode PTY to check that SENDER delivers exactly EXPECTED."
  (let* ((directory (make-temp-file "portal-native-byte-" t))
         (ready (expand-file-name "ready" directory))
         (receipt (expand-file-name "byte" directory)))
    (unwind-protect
        (progn
          (portal-terminal-test--paste
           (format "old=$(stty -g); stty -icanon -echo min 1 time 0; touch %s; dd bs=1 count=1 2>/dev/null | od -An -tu1 > %s; stty \"$old\""
                   (shell-quote-argument ready) (shell-quote-argument receipt)) t)
          (portal-terminal-test--wait (lambda () (file-exists-p ready)))
          (funcall sender)
          (portal-terminal-test--wait
           (lambda () (and (file-exists-p receipt)
                           (> (file-attribute-size (file-attributes receipt)) 0))))
          (should (= expected (with-temp-buffer (insert-file-contents receipt)
                                                 (string-to-number (buffer-string))))))
      (delete-directory directory t))))

(defun portal-terminal-test--binding-failure ()
  (interactive)
  (user-error "Deliberate native binding failure"))

(ert-deftest portal-terminal-bindings-live-rebind-prompt-error-and-unbind ()
  :tags '(:gui)
  (portal-terminal-test--native-maps
    (portal-terminal-test--session
      (let ((id (portal-view-target)))
        (portal-terminal-bind-key portal-terminal-native-map "C-]" #'ignore)
        (portal-terminal-test--native-binding (list 30 (ash 1 18) "\C-]" t))
        (should (plist-get (portal-terminal-test--state id) :focused))
        ;; Rebind a live session; rapid follow-ups must reach the minibuffer.
        (portal-terminal-bind-key portal-terminal-native-map "C-]" #'portal-terminal-test--prompt)
        (setq portal-terminal-test--answer nil)
        (portal-terminal-test--native-binding
         (list 30 (ash 1 18) "\C-]" t) '(4 0 "h") '(34 0 "i") '(36 0 "\r"))
        (should (equal portal-terminal-test--answer "hi"))
        (should (equal (portal-view-target) id))
        (should (plist-get (portal-terminal-test--state id) :focused))
        (portal-terminal-bind-key portal-terminal-native-map "C-]" #'portal-terminal-test--binding-failure)
        (portal-terminal-test--native-binding (list 30 (ash 1 18) "\C-]" t))
        (should-not (plist-get (portal-terminal-test--state id) :focused))
        ;; Unbinding restores the actual terminal control byte, not a Lisp stub.
        (portal-terminal-unbind-key portal-terminal-native-map "C-]")
        (portal-terminal-focus)
        (portal-terminal-test--raw-byte
         (lambda () (portal-test-native-key 30 (ash 1 18) "\C-]" t)) 29)))))

(ert-deftest portal-terminal-bindings-nested-prefix-cancel-and-literal ()
  :tags '(:gui)
  (portal-terminal-test--native-maps
    (portal-terminal-test--session
      (portal-terminal-bind-key portal-terminal-native-map "C-] x y" #'portal-terminal-test--prompt)
      (setq portal-terminal-test--answer nil)
      (portal-terminal-test--native-binding
       (list 30 (ash 1 18) "\C-]" t)
       '(7 0 "x") '(16 0 "y") '(0 0 "a") '(36 0 "\r"))
      (should (equal portal-terminal-test--answer "a"))
      (portal-terminal-test--raw-byte
       (lambda ()
         ;; Cancel and unknown suffixes must not leak into the PTY.
         (portal-terminal-test--native-binding
          (list 30 (ash 1 18) "\C-]" t) (list 5 (ash 1 18) "\C-g"))
         (portal-terminal-test--native-binding
          (list 30 (ash 1 18) "\C-]" t) '(6 0 "z"))
         ;; Repeating this custom prefix sends its own original native event.
         (portal-terminal-test--native-binding
          (list 30 (ash 1 18) "\C-]" t) (list 30 (ash 1 18) "\C-]")))
       29))))

(ert-deftest portal-terminal-bindings-quick-only-toggle-and-hidden-session-updates ()
  :tags '(:gui)
  (portal-terminal-test--native-maps
    (portal-terminal-test--session
      (let ((regular (current-buffer)) (regular-id (portal-view-target)))
        (portal-terminal-bind-key portal-terminal-quick-native-map "C-]" #'portal-terminal-toggle)
        ;; A quick-only binding must still reach an ordinary terminal's PTY.
        (portal-terminal-test--raw-byte
         (lambda () (portal-test-native-key 30 (ash 1 18) "\C-]" t)) 29)
        (portal-terminal-quick--show (file-name-as-directory temporary-file-directory))
        (let ((quick (current-buffer)) (id (portal-view-target)))
          (portal-terminal-quick-dismiss)
          (portal-terminal-bind-key portal-terminal-quick-native-map "s-`" #'portal-terminal-toggle)
          (portal-terminal-quick--show (file-name-as-directory temporary-file-directory))
          (should (equal (portal-view-target) id))
          (portal-terminal-test--native-binding (list 50 (ash 1 20) "`" t))
          (should (eq (current-buffer) regular))
          (should-not (plist-get (portal-terminal-test--state id) :visible))
          (should (plist-get (portal-terminal-test--state id) :ready))
          (should (plist-get (portal-terminal-test--state regular-id) :ready))
          (kill-buffer quick))))))

(ert-deftest portal-terminal-bindings-reach-a-new-session ()
  :tags '(:gui)
  (portal-terminal-test--native-maps
    (portal-terminal-bind-key portal-terminal-native-map "s-j" #'portal-terminal-test--prompt)
    (portal-terminal-test--session
      (setq portal-terminal-test--answer nil)
      (portal-terminal-test--native-binding
       (list 38 (ash 1 20) "j" t) '(0 0 "a") '(36 0 "\r"))
      (should (equal portal-terminal-test--answer "a"))
      (portal-terminal-new)
      (setq portal-terminal-test--answer nil)
      (portal-terminal-test--native-binding
       (list 38 (ash 1 20) "j" t) '(11 0 "b") '(36 0 "\r"))
      (should (equal portal-terminal-test--answer "b")))))

(ert-deftest portal-terminal-bindings-shifted-characters ()
  :tags '(:gui)
  (portal-terminal-test--native-maps
    (portal-terminal-test--session
      (dolist (binding '(("s-!" 18 "!") ("s-J" 38 "J")))
        (portal-terminal-bind-key portal-terminal-native-map (car binding)
                                  #'portal-terminal-test--prompt)
        (setq portal-terminal-test--answer nil)
        (portal-terminal-test--native-binding
         (list (cadr binding) (+ (ash 1 20) (ash 1 17)) (caddr binding))
         '(0 0 "a") '(36 0 "\r"))
        (should (equal portal-terminal-test--answer "a"))))))

(ert-deftest portal-terminal-native-scrollback ()
  :tags '(:gui)
  (portal-terminal-test--session
    (let ((target (portal-view-target)))
      (portal-terminal-test--paste
       "printf '\\033[2J\\033[H'; for i in {1..180}; do echo row-$i-haystack; done" t)
      (portal-terminal-test--wait
       (lambda () (> (plist-get (portal--inspect target) :offset) 100)))
      (portal--terminal-scroll target 0 nil)
      (portal-terminal-test--wait (lambda () (zerop (plist-get (portal--inspect target) :offset))))
      (let* ((state (portal--inspect target))
             (cols (plist-get state :columns))
             (text (portal--terminal-cells target cols 0 (1- (* cols (plist-get state :total))))))
        (should (string-match-p "row-1-haystack" text))
        (should (string-match-p "row-180-haystack" text))
        (portal--terminal-highlight target cols 0 3)
        (portal--terminal-highlight target cols 0 -1))
      (portal--terminal-find target "haystack")
      (portal-terminal-test--wait
       (lambda () (>= (plist-get (portal--inspect target) :search-total) 180)))
      (let ((index (plist-get (portal--inspect target) :search-index)))
        (portal--terminal-find-step target nil)
        (portal-terminal-test--wait
         (lambda () (/= index (plist-get (portal--inspect target) :search-index)))))
      (portal--terminal-find target ""))))

;; `portal-terminal-tail' on a real terminal.  Each step clears the screen
;; and its scrollback and ends in `read', so no prompt follows the text.
(ert-deftest portal-terminal-tail-reads-a-shown-and-a-hidden-terminal ()
  :tags '(:gui)
  (skip-unless (fboundp 'portal-test-native-key))
  (portal-terminal-test--session
    (let* ((terminal (current-buffer))
           (target (portal-view-target))
           (columns (plist-get (portal--inspect target) :columns))
           (long (+ (* 2 columns) 7))
           (clipboard (gui-get-selection 'CLIPBOARD 'STRING))
           (step (lambda (script)
                   (portal-terminal-test--paste
                    (format "printf '\\033[2J\\033[3J\\033[H'; %s; read -r _" script) t target)))
           (reads (lambda (lines text)
                    (portal-terminal-test--wait
                     (lambda () (equal (portal-terminal-tail lines terminal) text))))))
      (unwind-protect
          (progn
            ;; A short session: the rows under its text are blank.
            (funcall step "printf 'short one\\r\\n\\r\\nshort three\\r\\n'")
            (funcall reads 5 "short one\n\nshort three")
            (should (equal (portal-terminal-tail 1) "short three"))
            ;; A line longer than the terminal is wide is one line, of three rows.
            (portal-terminal-test--paste "next" t)
            (funcall step (format "printf '%%0%dd\\r\\nend\\r\\n' 0" long))
            (funcall reads 2 (concat (make-string long ?0) "\nend"))
            (should (equal (portal-terminal-tail 1) "end"))
            ;; Scrollback, with a selection, a scroll position and the
            ;; keyboard for the read to leave alone.
            (portal-terminal-test--paste "next" t)
            (funcall step "for i in $(seq 1 200); do echo row-$i; done")
            (funcall reads 3 "row-198\nrow-199\nrow-200")
            (should (string-search "row-1\n" (portal--terminal-text target)))
            (portal--terminal-scroll target 0 nil)
            (portal-terminal-test--wait
             (lambda () (zerop (plist-get (portal--inspect target) :offset))))
            (portal-terminal-focus)
            (should (plist-get (portal--inspect target) :focused))
            (should (equal (portal-terminal-tail 200)
                           (mapconcat (lambda (i) (format "row-%d" i)) (number-sequence 1 200) "\n")))
            (should (equal (portal-terminal-tail 3) "row-198\nrow-199\nrow-200"))
            (accept-process-output nil 0.2)
            (should (zerop (plist-get (portal--inspect target) :offset)))
            (should (plist-get (portal--inspect target) :focused))
            (gui-set-selection 'CLIPBOARD "nothing copied")
            (should (portal-test-native-key 8 (ash 1 20) "c"))
            (portal-terminal-test--wait
             (lambda () (let ((copied (gui-get-selection 'CLIPBOARD 'STRING)))
                          (and (string-search "row-1\n" copied)
                               (string-search "row-200" copied)))))
            ;; Hidden, it is read as it is by now: Portal is told of no
            ;; row that arrives while nothing draws.
            (portal-input-unfocus)
            (switch-to-buffer (get-buffer-create "*scratch*"))
            (redisplay t)
            (should-not (plist-get (portal--inspect target) :visible))
            (portal-terminal-test--paste "next" t target)
            (funcall step "for i in $(seq 1 300); do echo hidden-$i; done")
            (funcall reads 2 "hidden-299\nhidden-300")
            (should-not (plist-get (portal--inspect target) :visible)))
        (gui-set-selection 'CLIPBOARD clipboard)))))

(ert-deftest portal-terminal-copy-and-find-from-live-view ()
  :tags '(:gui)
  (portal-terminal-test--session
    (let ((target (portal-view-target))
          (kill-ring nil) (interprogram-cut-function nil)
          (portal-terminal-find-history nil))
      (portal-terminal-test--paste
       "printf '\\033[2J\\033[3J\\033[Halpha beta\\r\\nalpha gamma\\r\\n'; sleep 60" t)
      (portal-terminal-test--wait
       (lambda ()
         (let ((cols (plist-get (portal--inspect target) :columns)))
           (equal "alpha" (portal--terminal-cells target cols 0 4)))))
      ;; ERT's long progress message can take several rows. Let Ghostty
      ;; finish resizing before asking its search thread to track matches.
      (message nil)
      (redisplay t)
      (portal-terminal-test--wait
       (lambda ()
         (let ((state (portal--inspect target)))
           (= (plist-get state :rows) (plist-get state :total)))))
      (minibuffer-with-setup-hook
          (lambda () (setq unread-command-events (listify-key-sequence (kbd "alpha RET"))))
        (portal-terminal-test--chord (list 3 portal-terminal-test--super "f")))
      (should (equal portal-terminal--query "alpha"))
      (portal-terminal-test--wait (lambda () (equal portal-terminal--count "1/2")))
      (should (portal-input--action "focused" target))
      (portal-terminal-test--chord (list 5 portal-terminal-test--super "g"))
      (portal-terminal-test--wait (lambda () (equal portal-terminal--count "2/2")))
      (portal-input-unfocus)
      (portal-terminal-find-end)
      (execute-kbd-macro (kbd "M-< C-SPC M-f M-w"))
      (should (equal (car kill-ring) "alpha"))
      (should (eq (key-binding (kbd "RET")) #'portal-terminal-copy-return))
      (execute-kbd-macro (kbd "C-n C-a C-SPC C-e M-w"))
      (should (equal (car kill-ring) "alpha gamma"))
      (execute-kbd-macro (kbd "C-c C-c"))
      (should-not portal-terminal-copy-mode)
      (should (portal-input--action "focused" target)))))
