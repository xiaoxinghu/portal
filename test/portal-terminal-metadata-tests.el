;;; portal-terminal-metadata-tests.el --- Terminal names, projects and reports -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
(require 'ert)
(require 'portal-fake-native
         (expand-file-name "portal-fake-native"
                           (file-name-directory
                            (or load-file-name
                                (bound-and-true-p byte-compile-current-file)
                                buffer-file-name))))
(require 'portal-terminal)

;; Tests kill live shells without asking; the prompt has its own tests.
(setq portal-terminal-confirm-kill nil)

;; Real buffers, project detection and completion drive `portal-terminal.el'
;; against the fake native module, which sends the `terminal' records a real
;; terminal sends when its title, directory or process changes.  The GUI
;; suite checks that real shells send them.

(defvar portal-metadata-test--directory nil "This test's temporary directory.")

(defmacro portal-metadata-test--environment (&rest body)
  "Run BODY in one window, then kill its buffers and delete its directory.
The directory holds two projects both named app, one/app and two/app, and
a folder, loose, in no project."
  (declare (indent 0))
  `(let* ((portal-metadata-test--directory (file-truename (make-temp-file "portal-metadata-" t)))
          (context (frame-parameter nil 'portal-project-context))
          (initial-buffers (buffer-list)))
     (portal-fake-native-reset)
     (dolist (folder '("one/app/.git" "one/app/src" "two/app/.git" "loose"))
       (make-directory (portal-metadata-test--path folder) t))
     (save-window-excursion
       (unwind-protect
           (progn (delete-other-windows)
                  (switch-to-buffer (get-buffer-create "*scratch*"))
                  ,@body)
         (portal-terminal-quick-dismiss)
         (dolist (buffer (cl-set-difference (buffer-list) initial-buffers))
           (when (buffer-live-p buffer) (kill-buffer buffer)))
         (set-frame-parameter nil 'portal-project-context context)
         (delete-directory portal-metadata-test--directory t)))
     (should-not (portal-view-buffers))))

(defun portal-metadata-test--path (name)
  "Return NAME in this test's directory, as a directory name if it ends in /."
  (expand-file-name name portal-metadata-test--directory))

(defun portal-metadata-test--open (folder)
  "Start a terminal from a file buffer in FOLDER and return its buffer."
  (let ((default-directory (file-name-as-directory (portal-metadata-test--path folder))))
    (portal-terminal-new)
    (current-buffer)))

(defun portal-metadata-test--get (buffer key)
  "Return KEY of BUFFER's terminal metadata."
  (plist-get (portal-terminal-metadata buffer) key))

(defun portal-metadata-test--report (buffer &rest facts)
  "Have BUFFER's terminal report FACTS, such as :title, :pwd and :exited."
  (apply #'portal-fake-native-report (buffer-local-value 'portal-view--target buffer) facts))

(ert-deftest portal-terminal-metadata-names-and-projects ()
  (portal-metadata-test--environment
    (let* ((one (portal-metadata-test--path "one/app/"))
           (two (portal-metadata-test--path "two/app/"))
           (loose (portal-metadata-test--path "loose/"))
           (first (portal-metadata-test--open "one/app/src"))
           (second (portal-metadata-test--open "one/app"))
           (other (portal-metadata-test--open "two/app"))
           (outside (portal-metadata-test--open "loose")))
      ;; Several terminals in one project, and projects named alike, read apart.
      (should (equal (buffer-name first) "*terminal: app*"))
      (should (equal (buffer-name second) "*terminal: app*<2>"))
      (should (equal (buffer-name other) "*terminal: two/app*"))
      (should (equal (buffer-name outside)
                     (format "*terminal: %s*" (abbreviate-file-name (directory-file-name loose)))))
      (should (equal (portal-terminal-metadata first)
                     (list :name "*terminal: app*" :project one
                           :directory (portal-metadata-test--path "one/app/src/")
                           :title nil :program nil :progress nil :exited nil :quick nil :status nil)))
      (should (equal (portal-metadata-test--get other :project) two))
      (should-not (portal-metadata-test--get outside :project))
      (should (equal (buffer-local-value 'list-buffers-directory outside) loose))
      ;; Lookup uses the full root, never a name.
      (should (equal (portal-terminal-buffers one) (list first second)))
      (should (equal (portal-terminal-buffers two) (list other)))
      (should (equal (portal-terminal-buffers (portal-metadata-test--path "one/app"))
                     (list first second)))
      (should (equal (portal-terminal-buffers) (list first second other outside)))
      (with-current-buffer second (portal-terminal-rename "*terminal: two/app*<2>"))
      (should (equal (portal-terminal-buffers two) (list other)))
      (should (equal (portal-metadata-test--get second :name) "*terminal: two/app*<2>"))
      ;; A program's file name labels it; an explicit name is used as given.
      (let ((launched (portal-terminal-start one "/opt/tools/claude" '("implement"))))
        (should (equal (buffer-name launched) "*claude: one/app*"))
        (should (equal (portal-metadata-test--get launched :project) one)))
      (should (equal (buffer-name (portal-terminal-start two "claude" nil "*claude: fix-search*"))
                     "*claude: fix-search*"))
      ;; A resolver other than project.el, such as Projectile's, decides roots.
      (let ((portal-project-function (lambda (directory) (and (string-search "loose" directory) loose))))
        (should (equal (portal-metadata-test--get (portal-metadata-test--open "loose") :project)
                       loose))
        (should-not (portal-metadata-test--get (portal-metadata-test--open "one/app") :project))))))

(ert-deftest portal-terminal-metadata-follows-reports ()
  (portal-metadata-test--environment
    (let* ((one (portal-metadata-test--path "one/app/"))
           (src (portal-metadata-test--path "one/app/src/"))
           (terminal (portal-metadata-test--open "one/app"))
           (other (portal-metadata-test--open "two/app")))
      (portal-metadata-test--report terminal :title "vim notes.md" :pwd (directory-file-name src))
      (should (equal (portal-metadata-test--get terminal :title) "vim notes.md"))
      (should (equal (portal-metadata-test--get terminal :directory) src))
      (should (equal (buffer-local-value 'default-directory terminal) src))
      (should (equal (buffer-local-value 'list-buffers-directory terminal) src))
      ;; Titles never rename, even a buffer the user renamed, nor while hidden.
      (with-current-buffer terminal (portal-terminal-rename "server"))
      (switch-to-buffer other)
      (portal-view-sync)
      (should-not (plist-get (portal--inspect (buffer-local-value 'portal-view--target terminal))
                             :visible))
      (portal-metadata-test--report terminal :title "npm run dev" :progress "indeterminate"
                                    :program "/usr/local/bin/node")
      (should (equal (portal-metadata-test--get terminal :progress) "indeterminate"))
      (should (equal (portal-metadata-test--get terminal :title) "npm run dev"))
      (should (equal (portal-metadata-test--get terminal :program) "/usr/local/bin/node"))
      (should (equal (buffer-name terminal) "server"))
      ;; Back at a prompt the shell is the program; "" means none is known.
      (portal-metadata-test--report terminal :program "/bin/zsh")
      (should (equal (portal-metadata-test--get terminal :program) "/bin/zsh"))
      (portal-metadata-test--report terminal :program "")
      (should-not (portal-metadata-test--get terminal :program))
      ;; The assigned project stays wherever the shell goes.
      (portal-metadata-test--report terminal :pwd temporary-file-directory)
      (should (equal (portal-metadata-test--get terminal :directory)
                     (file-name-as-directory temporary-file-directory)))
      (should (equal (portal-metadata-test--get terminal :project) one))
      (should (equal (portal-terminal-buffers one) (list terminal)))
      ;; Reports that are not an existing local directory are ignored.
      (let ((file (portal-metadata-test--path "one/app/README")))
        (write-region "" nil file)
        (dolist (pwd (list "" "relative/dir" "~/" "/ssh:example.com:/tmp/" "/no/such/portal/dir"
                           file nil))
          (portal-metadata-test--report terminal :pwd pwd)
          (should (equal (portal-metadata-test--get terminal :directory)
                         (file-name-as-directory temporary-file-directory)))
          (should (equal (buffer-local-value 'default-directory terminal)
                         (file-name-as-directory temporary-file-directory)))))
      (portal-metadata-test--report terminal :title "")
      (should-not (portal-metadata-test--get terminal :title))
      ;; An exited program is not a closed buffer, and affects no other shell.
      (portal-metadata-test--report terminal :exited t)
      (should (eq (portal-metadata-test--get terminal :exited) t))
      (should (equal (buffer-local-value 'mode-line-process terminal)
                     '("" portal-input-mode-line-process (portal-terminal--exited ":exited"))))
      (should (memq terminal (portal-terminal-buffers)))
      (should-not (portal-metadata-test--get other :exited))
      (let ((target (buffer-local-value 'portal-view--target terminal)))
        (kill-buffer terminal)
        (should-not (portal-terminal-metadata terminal))
        (should-not (member target (portal-fake-native-targets))))
      (should (equal (portal-terminal-buffers) (list other)))
      (should (portal-metadata-test--get other :project))
      ;; Closing the shell but keeping the buffer ends its session too.
      (with-current-buffer other (portal-terminal-close))
      (should (buffer-live-p other))
      (should-not (portal-terminal-metadata other))
      (should-not (portal-terminal-buffers))
      ;; A buffer with another kind of view has no terminal either.
      (let ((web (get-buffer-create "*portal-metadata-web*")))
        (with-current-buffer web (portal-view-open 'web nil))
        (should (memq web (portal-view-buffers 'web)))
        (should-not (portal-terminal-metadata web))
        (kill-buffer web)))))

(ert-deftest portal-terminal-metadata-normalizes-unset-progress ()
  (portal-metadata-test--environment
    (let ((terminal (portal-metadata-test--open "one/app")))
      ;; Native terminals initially report the empty string, not nil.
      (portal-metadata-test--report terminal :progress "")
      (should-not (portal-metadata-test--get terminal :progress))
      (dolist (unset '(nil "" 42))
        (portal-metadata-test--report terminal :progress "indeterminate")
        (should (equal (portal-metadata-test--get terminal :progress) "indeterminate"))
        (portal-metadata-test--report terminal :progress unset)
        (should-not (portal-metadata-test--get terminal :progress)))
      ;; Explicit OSC removal is still a reported state.
      (portal-metadata-test--report terminal :progress "remove")
      (should (equal (portal-metadata-test--get terminal :progress) "remove")))))

(ert-deftest portal-terminal-metadata-reads-changes-made-while-opening ()
  (portal-metadata-test--environment
    ;; The native module drops a record sent before its target is open, so a
    ;; terminal whose program changes something while it opens sends none.
    (let* ((src (portal-metadata-test--path "one/app/src/"))
           (terminal
            (cl-letf* ((open (symbol-function 'portal--open))
                       ((symbol-function 'portal--open)
                        (lambda (kind options)
                          (let ((target (funcall open kind options)))
                            (puthash target
                                     (append (list :title "true" :pwd src :exited t)
                                             (gethash target portal-fake-native--views))
                                     portal-fake-native--views)
                            target))))
              (portal-metadata-test--open "one/app"))))
      (should (eq (portal-metadata-test--get terminal :exited) t))
      (should (equal (portal-metadata-test--get terminal :title) "true"))
      (should (equal (portal-metadata-test--get terminal :directory) src))
      (should (equal (buffer-local-value 'default-directory terminal) src)))))

(ert-deftest portal-terminal-metadata-reassigns-projects ()
  (portal-metadata-test--environment
    (let ((one (portal-metadata-test--path "one/app/"))
          (two (portal-metadata-test--path "two/app/"))
          (terminal (portal-metadata-test--open "one/app/src")))
      (with-current-buffer terminal
        (portal-terminal-set-project (portal-metadata-test--path "two/app/.git"))
        (should (equal (portal-metadata-test--get terminal :project) two))
        (should (equal (buffer-name) "*terminal: app*"))
        (should-not (portal-terminal-buffers one))
        (should (equal (portal-terminal-buffers two) (list terminal)))
        (should-error (portal-terminal-set-project (portal-metadata-test--path "loose"))
                      :type 'user-error)
        (should (equal (portal-metadata-test--get terminal :project) two))
        (portal-terminal-set-project nil)
        (should-not (portal-metadata-test--get terminal :project))
        (should (equal (portal-terminal-buffers) (list terminal)))
        ;; A new terminal started from a terminal starts where its shell is.
        (portal-metadata-test--report terminal :pwd (portal-metadata-test--path "one/app"))
        (portal-terminal-new)
        (should (equal (portal-metadata-test--get (current-buffer) :project) one))
        (should (equal (portal-metadata-test--get (current-buffer) :directory) one))))
    (should-error (with-temp-buffer (portal-terminal-set-project nil)) :type 'user-error)))

(defun portal-metadata-test--matches (query collection &optional styles)
  "Return COLLECTION's terminal completions of QUERY with completion STYLES.
By default, use Emacs's own styles and category defaults, with no packages.
The New entries, which carry no terminal, are left out."
  (let* ((completion-styles (or styles (default-toplevel-value 'completion-styles)))
         (completion-category-overrides nil)
         (matches (completion-all-completions query collection nil (length query))))
    (when (consp matches) (setcdr (last matches) nil))
    (seq-filter (lambda (match) (get-text-property 0 'portal-terminal match)) matches)))

(ert-deftest portal-terminal-metadata-completion-matches-context ()
  (portal-metadata-test--environment
    (let* ((server (portal-metadata-test--open "one/app"))
           (tests (portal-metadata-test--open "one/app/src"))
           (worktree (portal-metadata-test--open "two/app"))
           (outside (portal-metadata-test--open "loose"))
           (asked 0) answer)
      (with-current-buffer server (portal-terminal-rename "server"))
      (portal-metadata-test--report server :title "npm run dev")
      (portal-metadata-test--report tests :title "bun test" :exited t)
      (portal-metadata-test--report worktree :pwd (portal-metadata-test--path "two/app/.git"))
      (let ((quick (let ((default-directory (portal-metadata-test--path "one/app/")))
                     (portal-terminal-quick--show (file-truename default-directory))
                     (portal-terminal-quick-dismiss)
                     (portal-terminal-quick--buffer (file-truename default-directory)))))
        (cl-letf (((symbol-function 'completing-read)
                   (lambda (prompt collection &rest _)
                     (cl-incf asked)
                     (should (equal prompt "Terminal: "))
                     (let ((metadata (completion-metadata "" collection nil)))
                       (should (eq (completion-metadata-get metadata 'category) 'portal-terminal))
                       (let ((all (portal-metadata-test--matches "" collection))
                             (annotate (completion-metadata-get metadata 'annotation-function)))
                         ;; Quick terminals keep out of ordinary selection.
                         (should (= (length all) 4))
                         (should-not (cl-some (lambda (candidate) (string-search "portal-quick" candidate))
                                              all))
                         (should (equal (delq nil (mapcar annotate all)) '("  exited")))))
                     ;; Name, project, directory and title all match.
                     (dolist (case `(("server" ,server) ("npm" ,server) ("bun" ,tests)
                                     ("two/app" ,worktree) (".git" ,worktree) ("loose" ,outside)
                                     ("<2>" ,tests)))
                       (let ((matches (portal-metadata-test--matches (car case) collection)))
                         (should (= (length matches) 1))
                         (should (string-prefix-p (buffer-name (cadr case)) (car matches)))))
                     (should (= (length (portal-metadata-test--matches "one/app" collection)) 2))
                     (should (= (length (portal-metadata-test--matches "ser" collection '(basic))) 1))
                     (car (portal-metadata-test--matches answer collection)))))
          ;; The choice resolves to its buffer, whatever the names look like.
          (with-current-buffer outside (portal-terminal-rename "*terminal: app*"))
          (dolist (choice `(("bun" ,tests) ("npm" ,server) ("loose" ,outside)))
            (setq answer (car choice))
            (portal-terminal-choose)
            (should (eq (current-buffer) (cadr choice))))
          (should (= asked 3))
          (should (memq quick (portal-terminal-buffers (portal-metadata-test--path "one/app") t)))
          ;; A terminal closed during completion is reported, not guessed.
          (setq answer "npm")
          (cl-letf* ((read (symbol-function 'completing-read))
                     ((symbol-function 'completing-read)
                      (lambda (&rest arguments)
                        (prog1 (apply read arguments) (kill-buffer server)))))
            (should-error (portal-terminal-choose) :type 'user-error)))))))

(ert-deftest portal-terminal-metadata-quick-terminals-keep-their-identity ()
  (portal-metadata-test--environment
    (let ((root (portal-metadata-test--path "one/app/"))
          (loose (portal-metadata-test--path "loose/")))
      (switch-to-buffer (generate-new-buffer "metadata-source"))
      (setq buffer-file-name (portal-metadata-test--path "one/app/src/file.el")
            default-directory (portal-metadata-test--path "one/app/src/"))
      (portal-terminal-toggle)
      (let ((quick (current-buffer)))
        (should (equal (buffer-name) (format "*portal-quick:%s*" (abbreviate-file-name root))))
        (should (equal (portal-terminal-metadata)
                       (list :name (buffer-name) :project root :directory root
                             :title nil :program nil :progress nil :exited nil :quick t :status nil)))
        (should-error (portal-terminal-set-project loose) :type 'user-error)
        ;; Its shell's reports update it, but never its project or name.
        (portal-metadata-test--report quick :pwd loose :title "zsh")
        (should (equal (portal-metadata-test--get quick :directory) loose))
        (should (equal (portal-metadata-test--get quick :project) root))
        (should (equal (portal-terminal-quick--buffer root) quick))
        (should-not (portal-terminal-buffers))
        (should-not (portal-terminal-buffers root))
        (should (equal (portal-terminal-buffers root t) (list quick)))
        (portal-terminal-quick-dismiss))
      ;; Outside a project the quick terminal's directory stands in for its root.
      (setq buffer-file-name (portal-metadata-test--path "loose/file.el")
            default-directory loose)
      (portal-terminal-toggle)
      (should (equal (portal-metadata-test--get (current-buffer) :project) loose)))))

;; Commands that end reach `portal-terminal-command-functions' as the fake
;; native module sends them: kept only while Emacs asked for them, each
;; with a `command' record, as the core does.

(defun portal-metadata-test--command (buffer &rest command)
  "Have COMMAND, a plist as the native module gives one, end in BUFFER's terminal."
  (apply #'portal-fake-native-command (buffer-local-value 'portal-view--target buffer) command))

(defun portal-metadata-test--settle ()
  "Let the timer run the functions of the commands that ended."
  (let ((deadline (+ (float-time) 5)))
    (while (and portal-terminal--command-state (< (float-time) deadline))
      (accept-process-output nil 0.01))
    (should-not portal-terminal--command-state)))

(defun portal-metadata-test--listening (buffer)
  "Return what Emacs told the native module about BUFFER's commands, oldest first.
Each is t to keep them or nil to keep them no longer."
  (let ((target (buffer-local-value 'portal-view--target buffer)))
    (mapcar #'cadr (cl-remove-if-not (lambda (call) (equal (car call) target))
                                     (portal-fake-native-calls 'portal--terminal-command-events)))))

(ert-deftest portal-terminal-commands-run-the-hook-in-order ()
  (portal-metadata-test--environment
    (let* ((first (portal-metadata-test--open "one/app"))
           (second (portal-metadata-test--open "two/app"))
           (calls nil)
           (record (lambda (command) (push (cons (current-buffer) command) calls)))
           (titles (lambda () (mapcar (lambda (call) (plist-get (cdr call) :title))
                                      (reverse calls))))
           (local (lambda (command) (push (list 'local (plist-get command :title)) calls)))
           (debug-on-error nil))
      (unwind-protect
          (progn
            (add-hook 'portal-terminal-command-functions record)
            ;; In the terminal's buffer, with seconds and nil for what is
            ;; missing, in the order they ended, whichever terminal each
            ;; ended in: not one terminal's and then the other's.
            (portal-metadata-test--command first :exit 0 :nanoseconds 1500000000 :title "make")
            (portal-metadata-test--command second :nanoseconds 0 :title "")
            (portal-metadata-test--command first :exit 3 :nanoseconds 250000 :title "cc count.c")
            ;; Not from the process filter, which only queues, but from a
            ;; timer once it has returned.
            (should-not calls)
            (portal-metadata-test--settle)
            (should (equal (reverse calls)
                           (list (cons first '(:exit 0 :duration 1.5 :title "make"))
                                 (cons second '(:exit nil :duration 0.0 :title nil))
                                 (cons first '(:exit 3 :duration 0.00025 :title "cc count.c")))))
            ;; Several whose records Emacs read together: the first record
            ;; takes them all, and the others find none.
            (setq calls nil)
            (let ((records nil))
              (cl-letf (((symbol-function 'portal-fake-native-send)
                         (lambda (&rest reads) (setq records (append records reads)))))
                (portal-metadata-test--command first :exit 0 :nanoseconds 1 :title "a")
                (portal-metadata-test--command second :exit 0 :nanoseconds 1 :title "b")
                (portal-metadata-test--command first :exit 0 :nanoseconds 1 :title "c"))
              (portal-fake-native-send (string-join records)))
            (portal-metadata-test--settle)
            (should (equal (mapcar (lambda (call) (cons (car call) (plist-get (cdr call) :title)))
                                   (reverse calls))
                           (list (cons first "a") (cons second "b") (cons first "c"))))
            ;; A function may wait for process output, as a prompt would.
            ;; What ends meanwhile is run after what was already waiting,
            ;; by the same run, never inside the function.
            (setq calls nil)
            (let* ((depth 0) (deepest 0)
                   (reader (lambda (command)
                             (cl-incf depth)
                             (setq deepest (max deepest depth))
                             (when (equal (plist-get command :title) "first")
                               (portal-metadata-test--command
                                second :exit 0 :nanoseconds 1 :title "came meanwhile")
                               (accept-process-output nil 0.05))
                             (cl-decf depth))))
              (add-hook 'portal-terminal-command-functions reader)
              (unwind-protect
                  (progn
                    (portal-metadata-test--command first :exit 0 :nanoseconds 1 :title "first")
                    (portal-metadata-test--command first :exit 0 :nanoseconds 1 :title "waiting")
                    (portal-metadata-test--settle)
                    (should (equal (funcall titles) '("first" "waiting" "came meanwhile")))
                    (should (= deepest 1)))
                (remove-hook 'portal-terminal-command-functions reader)))
            ;; A function of one terminal's buffer hears only that terminal.
            (setq calls nil)
            (remove-hook 'portal-terminal-command-functions record)
            (with-current-buffer second
              (add-hook 'portal-terminal-command-functions local nil t))
            (portal-metadata-test--command first :exit 0 :nanoseconds 1 :title "elsewhere")
            (portal-metadata-test--command second :exit 0 :nanoseconds 1 :title "here")
            (portal-metadata-test--settle)
            (should (equal calls '((local "here"))))
            ;; A function that fails costs the others nothing: those after
            ;; it hear of the same command, its buffer's own and those for
            ;; every terminal, and all of them of the next.
            (setq calls nil)
            (let ((fragile (lambda (command)
                             (push (list 'fragile (plist-get command :title)) calls)
                             (when (equal (plist-get command :title) "bad") (error "No")))))
              (add-hook 'portal-terminal-command-functions record)
              (with-current-buffer second
                (add-hook 'portal-terminal-command-functions fragile nil t))
              (unwind-protect
                  (progn
                    (portal-metadata-test--command second :exit 0 :nanoseconds 1 :title "bad")
                    (portal-metadata-test--command second :exit 0 :nanoseconds 1 :title "good")
                    (portal-metadata-test--settle)
                    (should (equal (reverse calls)
                                   `((fragile "bad") (local "bad")
                                     (,second :exit 0 :duration 1e-09 :title "bad")
                                     (fragile "good") (local "good")
                                     (,second :exit 0 :duration 1e-09 :title "good")))))
                (remove-hook 'portal-terminal-command-functions record)
                (with-current-buffer second
                  (remove-hook 'portal-terminal-command-functions fragile t))))
            (with-current-buffer second
              (remove-hook 'portal-terminal-command-functions local t))
            ;; With `debug-on-error' the debugger comes first; continued
            ;; from, the error is reported as before and the rest goes on.
            (setq calls nil)
            (let* ((stops 0)
                   (fragile (lambda (command)
                              (when (equal (plist-get command :title) "bad") (error "No")))))
              (add-hook 'portal-terminal-command-functions record)
              (add-hook 'portal-terminal-command-functions fragile)
              (unwind-protect
                  (let ((debug-on-error t)
                        (debugger (lambda (&rest _) (cl-incf stops) nil)))
                    (portal-metadata-test--command second :exit 0 :nanoseconds 1 :title "bad")
                    (portal-metadata-test--command second :exit 0 :nanoseconds 1 :title "good")
                    (portal-metadata-test--settle)
                    (should (= stops 1))
                    (should (equal (funcall titles) '("bad" "good"))))
                (remove-hook 'portal-terminal-command-functions record)
                (remove-hook 'portal-terminal-command-functions fragile)))
            ;; Each function runs in the terminal's buffer, whatever buffer
            ;; the one before it left current.
            (setq calls nil)
            (let ((wanderer (lambda (_command) (set-buffer (get-buffer-create "*scratch*")))))
              (add-hook 'portal-terminal-command-functions record)
              (add-hook 'portal-terminal-command-functions wanderer)
              (unwind-protect
                  (progn
                    (portal-metadata-test--command second :exit 0 :nanoseconds 1 :title "here")
                    (portal-metadata-test--settle)
                    (should (equal (mapcar #'car calls) (list second))))
                (remove-hook 'portal-terminal-command-functions wanderer)
                (remove-hook 'portal-terminal-command-functions record)))
            ;; One that kills its terminal's buffer ends that terminal's
            ;; reports, for the functions after it too, and no other's.
            (setq calls nil)
            (let ((killer (lambda (command)
                            (when (equal (plist-get command :title) "last")
                              (kill-buffer (current-buffer)))))
                  (witness (lambda (command) (push (plist-get command :title) calls))))
              (add-hook 'portal-terminal-command-functions witness)
              (add-hook 'portal-terminal-command-functions killer)
              (unwind-protect
                  (progn
                    (portal-metadata-test--command second :exit 0 :nanoseconds 1 :title "first")
                    (portal-metadata-test--command second :exit 0 :nanoseconds 1 :title "last")
                    (portal-metadata-test--command second :exit 0 :nanoseconds 1 :title "late")
                    (portal-metadata-test--command first :exit 0 :nanoseconds 1 :title "other")
                    (portal-metadata-test--settle)
                    (should (equal (reverse calls) '("first" "other")))
                    (should-not (buffer-live-p second)))
                (remove-hook 'portal-terminal-command-functions killer)
                (remove-hook 'portal-terminal-command-functions witness))))
        (remove-hook 'portal-terminal-command-functions record)))))

(ert-deftest portal-terminal-commands-are-kept-only-while-the-hook-holds-a-function ()
  (portal-metadata-test--environment
    (let* ((first (portal-metadata-test--open "one/app"))
           (second (portal-metadata-test--open "two/app"))
           (calls nil)
           (record (lambda (command) (push (plist-get command :title) calls))))
      (unwind-protect
          (progn
            ;; Nobody listens: the native module is told nothing, and keeps none.
            (should-not (portal-fake-native-calls 'portal--terminal-command-events))
            (portal-metadata-test--command first :exit 0 :nanoseconds 1 :title "unheard")
            ;; The first function for every terminal asks for each, once;
            ;; the last one gone stops it.
            (add-hook 'portal-terminal-command-functions record)
            (add-hook 'portal-terminal-command-functions #'ignore)
            (should (equal (portal-metadata-test--listening first) '(t)))
            (should (equal (portal-metadata-test--listening second) '(t)))
            (portal-metadata-test--command first :exit 0 :nanoseconds 1 :title "heard")
            (portal-metadata-test--settle)
            (should (equal calls '("heard")))
            (remove-hook 'portal-terminal-command-functions #'ignore)
            (should (equal (portal-metadata-test--listening first) '(t)))
            (remove-hook 'portal-terminal-command-functions record)
            (should (equal (portal-metadata-test--listening first) '(t nil)))
            (should (equal (portal-metadata-test--listening second) '(t nil)))
            (let ((portal-terminal-command-functions (list record)))
              (should (equal (portal-metadata-test--listening first) '(t nil t))))
            (should (equal (portal-metadata-test--listening first) '(t nil t nil)))
            (should (equal (portal-metadata-test--listening second) '(t nil t nil)))
            ;; A function of one buffer asks for that terminal alone.
            (with-current-buffer second
              (add-hook 'portal-terminal-command-functions record nil t))
            (should (equal (portal-metadata-test--listening second) '(t nil t nil t)))
            (should (equal (portal-metadata-test--listening first) '(t nil t nil)))
            ;; So a command that ends in another terminal meanwhile is not
            ;; kept for a function that terminal's buffer gains before
            ;; Emacs reads, nor for one added for every terminal.
            (setq calls nil)
            (let ((records nil))
              (cl-letf (((symbol-function 'portal-fake-native-send)
                         (lambda (&rest reads) (setq records (append records reads)))))
                (portal-metadata-test--command first :exit 0 :nanoseconds 1 :title "too early")
                (portal-metadata-test--command second :exit 0 :nanoseconds 1 :title "asked for")
                (with-current-buffer first
                  (add-hook 'portal-terminal-command-functions record nil t))
                (add-hook 'portal-terminal-command-functions #'ignore)
                (portal-metadata-test--command first :exit 0 :nanoseconds 1 :title "in time"))
              (portal-fake-native-send (string-join records)))
            (portal-metadata-test--settle)
            (should (equal (reverse calls) '("asked for" "in time")))
            ;; Its own function gone, a terminal is still asked for while
            ;; one for every terminal is there, and no longer after.
            (with-current-buffer first
              (remove-hook 'portal-terminal-command-functions record t))
            (should (equal (portal-metadata-test--listening first) '(t nil t nil t)))
            (remove-hook 'portal-terminal-command-functions #'ignore)
            (should (equal (portal-metadata-test--listening first) '(t nil t nil t nil)))
            (should (equal (portal-metadata-test--listening second) '(t nil t nil t)))
            (with-current-buffer second
              (remove-hook 'portal-terminal-command-functions record t))
            (should (equal (portal-metadata-test--listening second) '(t nil t nil t nil)))
            ;; A buffer whose own value leaves out t runs no function for
            ;; every terminal, so its terminal is not asked for on their
            ;; account: a function it gains later hears of no command that
            ;; ended before.
            (with-current-buffer second
              (setq-local portal-terminal-command-functions nil))
            ;; From another buffer: where a hook's own value leaves out t,
            ;; `add-hook' changes that value even without LOCAL.
            (with-temp-buffer (add-hook 'portal-terminal-command-functions #'ignore))
            (should (equal (portal-metadata-test--listening first) '(t nil t nil t nil t)))
            (should (equal (portal-metadata-test--listening second) '(t nil t nil t nil)))
            (setq calls nil)
            (portal-metadata-test--command second :exit 0 :nanoseconds 1 :title "opted out")
            (with-current-buffer second
              (setq-local portal-terminal-command-functions (list record)))
            (should (equal (portal-metadata-test--listening second) '(t nil t nil t nil t)))
            (portal-metadata-test--command second :exit 0 :nanoseconds 1 :title "opted in")
            (portal-metadata-test--settle)
            (should (equal calls '("opted in")))
            ;; Its own value gone, it follows the default again.
            (with-current-buffer second
              (kill-local-variable 'portal-terminal-command-functions))
            (should (equal (portal-metadata-test--listening second) '(t nil t nil t nil t)))
            (with-temp-buffer (remove-hook 'portal-terminal-command-functions #'ignore))
            (should (equal (portal-metadata-test--listening second) '(t nil t nil t nil t nil)))
            (should (equal (portal-metadata-test--listening first) '(t nil t nil t nil t nil)))
            ;; A buffer killed with the only function, its own, ends the
            ;; asking with its view: a command that ends before anyone else
            ;; listens is not kept for whoever listens next.
            (with-current-buffer second
              (add-hook 'portal-terminal-command-functions record nil t))
            (kill-buffer second)
            (setq calls nil)
            (let ((records nil))
              (cl-letf (((symbol-function 'portal-fake-native-send)
                         (lambda (&rest reads) (setq records (append records reads)))))
                (portal-metadata-test--command first :exit 0 :nanoseconds 1 :title "nobody's")
                (add-hook 'portal-terminal-command-functions record))
              (portal-fake-native-send (string-join records)))
            (portal-metadata-test--settle)
            (should-not calls)
            ;; A terminal opened while a function for every terminal is
            ;; there is asked for from the start, as is one whose mode hook
            ;; adds its own.
            (let ((third (portal-metadata-test--open "loose")))
              (should (equal (portal-metadata-test--listening third) '(t)))
              (portal-metadata-test--command third :exit 0 :nanoseconds 1 :title "new")
              (portal-metadata-test--settle)
              (should (equal calls '("new")))
              (kill-buffer third))
            ;; However it was opened: a terminal another package opens with
            ;; `portal-view-open' is asked for as well, for a function for
            ;; every terminal or one its buffer already holds.
            (with-current-buffer (generate-new-buffer "direct")
              (portal-view-open 'terminal '(:directory "/"))
              (should (equal (portal-metadata-test--listening (current-buffer)) '(t)))
              (setq calls nil)
              (portal-metadata-test--command (current-buffer) :exit 0 :nanoseconds 1
                                             :title "direct")
              (portal-metadata-test--settle)
              (should (equal calls '("direct")))
              (kill-buffer))
            (remove-hook 'portal-terminal-command-functions record)
            (with-current-buffer (generate-new-buffer "direct")
              (add-hook 'portal-terminal-command-functions record nil t)
              (portal-view-open 'terminal '(:directory "/"))
              (should (equal (portal-metadata-test--listening (current-buffer)) '(t)))
              (kill-buffer))
            (with-current-buffer (generate-new-buffer "direct")
              (portal-view-open 'terminal '(:directory "/"))
              (should-not (portal-metadata-test--listening (current-buffer)))
              (kill-buffer))
            (setq calls nil)
            (let* ((portal-terminal-mode-hook
                    (list (lambda ()
                            (add-hook 'portal-terminal-command-functions record nil t))))
                   (fourth (portal-metadata-test--open "loose")))
              (should (equal (portal-metadata-test--listening fourth) '(t)))
              (portal-metadata-test--command fourth :exit 0 :nanoseconds 1 :title "mine")
              (portal-metadata-test--settle)
              (should (equal calls '("mine")))
              (kill-buffer fourth)))
        (remove-hook 'portal-terminal-command-functions record)
        (remove-hook 'portal-terminal-command-functions #'ignore)
        (portal-terminal--command-sync)))))

;;; portal-terminal-metadata-tests.el ends here
