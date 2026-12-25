;;; portal-web.el --- Web views -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;; A web buffer presents one web view, which follows the buffer as
;; `portal-view.el' describes.  Pages and previews each get their own buffer.
;; Hosted apps open at once, at about:blank, and load once the app host is
;; ready.  After that they keep their page while the app host stops or restarts.
;; A hosted app and its buffer exchange JSON messages over the bridge.
;; A Markdown preview follows links to other Markdown files itself, and hands
;; links to other local files to Emacs, which visits them in another pane.
;; Its view reports the pages it shows, and those links, over the bridge.
;; Every web view saves downloads in `portal-web-download-directory' and
;; reports how they go over the same queue, which Emacs reports in turn, as
;; it does for pages printed to PDF files.
;; On Linux, where WPE WebKit draws no dialog or menu, a page's questions
;; come over the same queue, and Emacs asks them in the minibuffer: its
;; script's dialogs, a <select>'s menu, its context menu, files to choose
;; and the use of a camera or microphone.

(require 'browse-url)
(require 'delsel)
(require 'json)
(require 'seq)
(require 'url-parse)
(require 'url-util)
(require 'portal-view)
(require 'portal-input)
(require 'portal-server)

(declare-function portal--web-load "portal-web" (target url))
(declare-function portal--web-send "portal-web" (target json))
(declare-function portal--web-receive "portal-web" (target))
(declare-function portal--web-go "portal-web" (target step))
(declare-function portal--web-appearance "portal-web" (appearance))
(declare-function portal--web-opacity "portal-web" (opacity))
(declare-function portal--inspect "portal-view" (target))
(declare-function portal--close "portal-view" (target))
(declare-function portal--web-download-directory "portal-web" (directory))
(declare-function portal--web-find "portal-web" (target text backward case-sensitive &optional action))
(declare-function portal--web-find-done "portal-web" (target))
(declare-function portal--web-zoom "portal-web" (host percent))
(declare-function portal--web-print "portal-web" (target &optional file))
(declare-function portal--web-answer "portal-web" (target question choice texts))
(declare-function portal--web-clipboard "portal-web" (text))

;; Bookmarks of web pages: `portal-web-bookmark.el' loads when first used,
;; however this file was loaded, as by an autoloaded command.
(autoload 'portal-web-bookmark-make-record "portal-web-bookmark")
(autoload 'portal-web-bookmark--suggestions "portal-web-bookmark")
(autoload 'portal-web-bookmark-set "portal-web-bookmark" nil t)
(autoload 'portal-web-bookmark-load "portal-web-bookmark" nil t)
(autoload 'portal-web-bookmark-open "portal-web-bookmark" nil t)
(defvar bookmark-make-record-function)

(defun portal-web--appearance-changed (_symbol value operation _where)
  "Check appearance VALUE and show every web view in it, on OPERATION `set'."
  (when (eq operation 'set)
    (unless (memq value '(nil light dark))
      (error "Web view appearance must be nil, `light' or `dark'"))
    (when (fboundp 'portal--web-appearance)
      (portal--web-appearance (and value (symbol-name value))))))

(defcustom portal-web-appearance nil
  "Whether web views, such as Markdown previews, look light or dark.
Nil follows the system's light or dark appearance as it changes, even when
Emacs frames force their own with the `ns-appearance' frame parameter.
`light' or `dark' keeps every web view so.  A page sees it as CSS's
prefers-color-scheme.  Changes with `setq', `setopt' or Customize, or with
`portal-web-set-appearance', apply to open web views without reloading."
  :type '(choice (const :tag "System appearance" nil)
                 (const :tag "Light" light)
                 (const :tag "Dark" dark))
  :group 'portal)
(add-variable-watcher 'portal-web-appearance #'portal-web--appearance-changed)

;;;###autoload
(defun portal-web-set-appearance (appearance)
  "Show every web view in APPEARANCE: `light', `dark', or nil for the system's.
This sets `portal-web-appearance'."
  (interactive
   (list (cdr (assoc (completing-read "Web view appearance: " '("system" "light" "dark") nil t)
                     '(("light" . light) ("dark" . dark))))))
  (setq portal-web-appearance appearance))

(defun portal-web--preview-opacity-changed (_symbol value operation _where)
  "Check opacity VALUE and show open previews at it, on OPERATION `set'."
  (when (eq operation 'set)
    (unless (and (numberp value) (<= 0 value 1))
      (error "Preview opacity must be a number from 0 to 1"))
    (when (fboundp 'portal--web-opacity)
      (portal--web-opacity value))))

(defcustom portal-web-preview-opacity 1
  "Opacity of the background of Markdown previews, from 0 to 1.
Below 1, a preview's page background is drawn at that opacity, so what
is behind the view shows through it; its text, code blocks, table
headers and pictures stay solid.  Emacs's text is hidden under the
view.  Other pages, Portal's own apps such as drawings included, keep
their background.  This is meant for a frame that is itself
see-through, such as a frosted one: in an ordinary frame, the preview
shows Emacs's background through its own, tinting it.  Changes with
`setq' or Customize apply to open and future previews without
reloading them."
  :type '(number :tag "Opacity, 0 to 1")
  :group 'portal)
(add-variable-watcher 'portal-web-preview-opacity #'portal-web--preview-opacity-changed)

(defcustom portal-web-inspectable t
  "Whether Safari's Web Inspector may attach to web views.
Non-nil lists each web view opened afterwards, hosted apps and previews
included, under Safari's Develop menu, in this Mac's Emacs entry, once
\"Show features for web developers\" is on in Safari's Advanced settings.
It only allows attaching: nothing opens until Safari's menu is used.
It needs macOS 13.3 or later; earlier versions ignore it."
  :type 'boolean
  :group 'portal)

(defun portal-web--download-directory-changed (_symbol value operation _where)
  "Save downloads in directory VALUE from now on, on OPERATION `set'."
  (when (eq operation 'set)
    (unless (stringp value)
      (error "The web download directory must be a directory name"))
    (when (fboundp 'portal--web-download-directory)
      (portal--web-download-directory (expand-file-name value)))))

(defcustom portal-web-download-directory "~/Downloads/"
  "Directory where web views save the files they download.
A download keeps the name the site suggests, numbered as in \"report (1).pdf\"
when a file there already has it.  Emacs says when each download starts,
finishes or fails.  Changes apply to downloads that start afterwards."
  :type 'directory
  :group 'portal)
(add-variable-watcher 'portal-web-download-directory #'portal-web--download-directory-changed)

(defvar-local portal-web--target nil "This buffer's web view target, or nil.")
(defvar-local portal-web--url nil
  "The URL this buffer's web view loaded last.
It is nil while a hosted app waits for the app host.")
(defvar-local portal-web--preview nil "The URL this buffer previews, in a `portal-render-html' buffer.")
(defvar-local portal-web--hosted-path nil "The app host path of this buffer's hosted app, or nil.")
(defvar-local portal-web--markdown nil "The Markdown file this preview shows, or nil.")
(defvar-local portal-web-bridge-function nil
  "Function called with each message this buffer's hosted app sends, in order.
Each message is a JSON object parsed into a plist.  The function runs with
the buffer current, inside a process filter, so it must never prompt; it
queues commands through `unread-command-events'.")
(defvar-local portal-web-window-action nil
  "How to show the buffer of a window this buffer's page opens.
A `display-buffer' action, used in place of the default, which shows it
in a pane other than this buffer's; nil for the default.  The new buffer's
`portal-web-opener' is this buffer while it is shown.")
(defvar-local portal-web-opener nil
  "The buffer whose page opened this window's page, or nil.
Set when the window gets this buffer; it stays when the opener is killed.")

(define-derived-mode portal-web-mode special-mode "Portal Web"
  "Major mode for a buffer presenting a web view.
RET or a click enters the page; `portal-input-escape-key' returns to Emacs.
A chord the page does not use reaches Emacs, which runs it in this buffer.
g or Command-R loads the page again, Command-L loads another URL or
searches the web, Command-T does so in a new buffer, and l and r or
Command-[ and Command-] go back and forward, whether Emacs or the page
owns the keyboard, unless the page uses those Command keys itself.
Command-D bookmarks the page, b or Command-Option-B loads a bookmarked
page here, and B or Command-Shift-B opens one in a new buffer;
`bookmark-jump' and the other bookmark commands open them too.  C-s or
Command-F finds text in the page, and Command-G and Command-Shift-G find
it again, in the prompt too, saying which match of how many it is; + or
Command-= zooms in, - or Command-- zooms out and 0 or
Command-0 resets, for every page from the same site.  Command-P prints the
page in the system's print panel.  The mode line's light is
lit while the page has the keyboard and dimmed while Emacs has it.
q hides the view while the page keeps running, and killing the buffer
closes it.  The page stays in its pane, whichever pane is selected.
Another pane showing this buffer says the page is elsewhere: RET or a
click there brings it to that pane, and switching to this buffer in a
pane brings it too.  The keys above work there as well, on the page
where it is."
  (setq-local cursor-type nil)
  (setq-local bookmark-make-record-function #'portal-web-bookmark-make-record)
  (portal-input-mode 1))
(keymap-set portal-web-mode-map "g" #'portal-web-reload)
(keymap-set portal-web-mode-map "l" #'portal-web-back)
(keymap-set portal-web-mode-map "r" #'portal-web-forward)
(keymap-set portal-web-mode-map "s-r" #'portal-web-reload)
(keymap-set portal-web-mode-map "s-l" #'portal-web-load-url)
(keymap-set portal-web-mode-map "s-t" #'portal-open-url)
(keymap-set portal-web-mode-map "s-d" #'portal-web-bookmark-set)
(keymap-set portal-web-mode-map "b" #'portal-web-bookmark-load)
(keymap-set portal-web-mode-map "M-s-b" #'portal-web-bookmark-load)
(keymap-set portal-web-mode-map "B" #'portal-web-bookmark-open)
(keymap-set portal-web-mode-map "s-B" #'portal-web-bookmark-open)
(keymap-set portal-web-mode-map "s-[" #'portal-web-back)
(keymap-set portal-web-mode-map "s-]" #'portal-web-forward)
;; Command-P and the File menu's Print items print the page, not its text.
;; Remapping applies to keys and menus, not to M-x.
(dolist (command '(ns-print-buffer print-buffer ps-print-buffer ps-print-buffer-with-faces))
  (keymap-set portal-web-mode-map (format "<remap> <%s>" command) #'portal-web-print))
(keymap-set portal-web-mode-map "C-s" #'portal-web-find)
(keymap-set portal-web-mode-map "C-r" #'portal-web-find-backward)
(keymap-set portal-web-mode-map "s-f" #'portal-web-find)
(keymap-set portal-web-mode-map "s-g" #'portal-web-find-next)
(keymap-set portal-web-mode-map "s-G" #'portal-web-find-previous)
(dolist (key '("+" "=" "s-+" "s-="))
  (keymap-set portal-web-mode-map key #'portal-web-zoom-in))
(dolist (key '("-" "s--"))
  (keymap-set portal-web-mode-map key #'portal-web-zoom-out))
(dolist (key '("0" "s-0"))
  (keymap-set portal-web-mode-map key #'portal-web-zoom-reset))

(defun portal-web--check-url (url)
  "Signal a user error unless URL is a URL a web view can load."
  (unless (and (stringp url)
               (string-match-p "\\`\\(?:https?://[^/[:space:]]+\\|file:///\\|data:\\|about:\\)" url))
    (user-error "Enter an absolute http, https, file, data or about URL")))

(defun portal-web-open (url)
  "Open a web view for the current buffer, load URL in it and return its target.
URL is an absolute http, https, file, data or about URL.
Once URL starts loading, this turns on `portal-input-mode', keeping the
buffer's major mode.  If the view cannot open or load URL, it is closed."
  (portal-web--check-url url)
  (portal-web--open url nil))

(defun portal-web-open-hosted (path)
  "Open a hosted web view for the current buffer and return its target.
The view opens at once, at about:blank, and loads PATH from the app host,
such as \"/hello\", as soon as the host is ready.  This starts the host if
needed; if it cannot start, the view stays at about:blank and
`portal-web-reload' tries again.
The view keeps no cookies or storage between Emacs sessions, and a page
outside the app host opens in the default browser instead."
  (portal-web--open-hosted path nil))

(defun portal-web--open-hosted (path options)
  "Open a hosted web view with OPTIONS that loads app host PATH.
See `portal-web-open-hosted'."
  (prog1 (portal-web--open "about:blank" (append (list :hosted t) options))
    (setq portal-web--hosted-path path)
    (portal-web--load-hosted)))

(defun portal-web--open (url options)
  "Open a web view with OPTIONS for the current buffer, and load URL in it.
The view starts in `portal-web-appearance', inspectable when
`portal-web-inspectable' says so, and saves downloads in
`portal-web-download-directory'."
  (portal-input--connect)
  (portal--web-download-directory (expand-file-name portal-web-download-directory))
  (let ((target (portal-view-open
                 'web (append (and portal-web-appearance
                                   (list :appearance (symbol-name portal-web-appearance)))
                              (and portal-web-inspectable (list :inspectable t))
                              options)))
        ready)
    (unwind-protect
        (progn
          (portal--web-load target url)
          (setq ready t))
      (unless ready (portal-view-close)))
    (setq portal-web--target target
          portal-web--url url)
    (portal-input-mode 1)
    (portal-web--share-clipboard)
    target))

;; The clipboard.  On Linux what a page copies comes as a "copied" message,
;; which goes in the kill ring and so on the clipboard; and a page pastes
;; what the module last learned the clipboard holds.  GTK in Emacs's own
;; process cannot read what Emacs itself put there, so Emacs tells the
;; pages what it holds when a web view opens and each time it takes it,
;; and when it loses it, as when another program clears it.
(defun portal-web--share-clipboard (&optional text)
  "Tell pages that Emacs's clipboard holds TEXT.
Without TEXT, tell them what it holds, if Emacs owns it."
  (when (fboundp 'portal--web-clipboard)
    (let ((text (or text
                    (and (gui-backend-selection-owner-p 'CLIPBOARD)
                         (gui-get-selection 'CLIPBOARD 'UTF8_STRING)))))
      (when (stringp text)
        (ignore-errors (portal--web-clipboard (substring-no-properties text)))))))

(cl-defmethod gui-backend-set-selection :after (selection value &context (window-system pgtk))
  "Tell pages what Emacs put on the clipboard, VALUE for SELECTION CLIPBOARD."
  (when (and (eq selection 'CLIPBOARD) (stringp value))
    (portal-web--share-clipboard value)))

(defvar pgtk-lost-selection-functions)

(defun portal-web--clipboard-lost (selection)
  "Tell pages that Emacs no longer holds SELECTION, when it is CLIPBOARD."
  (when (and (eq selection 'CLIPBOARD) (fboundp 'portal--web-clipboard))
    (ignore-errors (portal--web-clipboard nil))))

(add-hook 'pgtk-lost-selection-functions #'portal-web--clipboard-lost)

(defun portal-web-reload ()
  "Load this buffer's page again.
A hosted app loads from the app host, which starts first if needed.
A window that a page opened loads the page it shows."
  (interactive)
  (unless portal-web--target (user-error "No web view in this buffer"))
  (if portal-web--hosted-path
      (portal-web--load-hosted)
    (portal--web-load portal-web--target
                      (or portal-web--url
                          (plist-get (portal--inspect portal-web--target) :url)
                          (user-error "This window shows no page yet")))))

(defun portal-web-load-url (url)
  "Load URL in this buffer's web view, as a browser's address bar does.
Interactively, read it with `portal-web-read-url', starting from the page
on screen.  The buffer takes the page's name, and `portal-web-reload'
loads URL from then on.  A hosted app never leaves the app host, so its
buffer opens URL in a new buffer, as `portal-open-url' does."
  (interactive
   (progn
     (unless portal-web--target (user-error "No web view in this buffer"))
     (list (portal-web-read-url "Load URL or search: " (portal-web--current-url)))))
  (unless portal-web--target (user-error "No web view in this buffer"))
  (portal-web--check-url url)
  (if portal-web--hosted-path
      (portal-open-url url)
    (portal--web-load portal-web--target url)
    (setq portal-web--url url
          portal-web--preview nil)
    (let ((name (format "*portal: %s*" (portal-web--page-name url))))
      (unless (string-prefix-p name (buffer-name))
        (rename-buffer name t)))))

;; The omnibox: the minibuffer as a browser's address bar.

(defcustom portal-web-search-url "https://www.google.com/search?q=%s"
  "The URL that searches the web for what the address bar reads.
Its one %s becomes the words read, each percent-encoded, joined by +."
  :type 'string
  :group 'portal)

(defvar portal-web-omnibox-sources '(("Bookmark" . portal-web-bookmark--suggestions))
  "Where the address bar's suggestions come from, as (GROUP . FUNCTION).
FUNCTION returns a list of (STRING . URL) pairs, shown under the heading
GROUP in that order.  STRING is what completion matches, such as a page's
title and URL, and must be unique.")

(defun portal-web--current-url ()
  "Return the URL of this buffer's page, or nil when it has none."
  (and portal-web--target
       (or (plist-get (portal--inspect portal-web--target) :url) portal-web--url)))

(defun portal-web--address (input)
  "Return the URL that address bar INPUT names, or nil if INPUT is a search.
A URL with a scheme stands as typed.  A host, such as example.com,
localhost:3000 or 192.168.1.1, and a host with a path, such as
en.wikipedia.org/wiki/Emacs, gain https://, or http:// for localhost."
  (cond ((string-match-p "\\`[[:alpha:]][[:alnum:]+.-]*://\\|\\`\\(?:about\\|data\\|file\\):" input)
         input)
        ((string-match-p "\\`localhost\\(?:[:/]\\|\\'\\)" input)
         (concat "http://" (string-replace " " "%20" input)))
        ((string-match-p (concat "\\`[[:alnum:]_-]+\\(?:\\(?:\\.[[:alnum:]_-]+\\)+\\(?::[0-9]+\\)?"
                                 "\\|:[0-9]+\\)\\(?:[/?#].*\\)?\\'")
                         input)
         (concat "https://" (string-replace " " "%20" input)))))

(defun portal-web--search-url (input)
  "Return the URL that searches the web for the words in INPUT."
  (format portal-web-search-url (mapconcat #'url-hexify-string (split-string input) "+")))

(defun portal-web--resolve (input candidates)
  "Return the URL that address bar INPUT asks for, given CANDIDATES.
That is a chosen candidate's URL, the URL INPUT names, or a search."
  (let ((input (string-trim input)))
    (when (string-empty-p input) (user-error "Enter a URL or words to search for"))
    (or (cdr (assoc input candidates))
        (get-text-property 0 'portal-web-url input)
        (portal-web--address input)
        (portal-web--search-url input))))

(defun portal-web--select-input ()
  "Select the minibuffer's input, as a browser selects its address bar's URL.
Until another command deselects it, the next key decides what happens to it:
see `portal-web--selected-input-command'."
  (when (> (point-max) (minibuffer-prompt-end))
    ;; Without Transient Mark mode, the selection lasts as a shifted one does.
    (unless transient-mark-mode
      (setq-local transient-mark-mode (cons 'only nil)))
    (goto-char (point-max))
    (push-mark (minibuffer-prompt-end) t t)
    (add-hook 'pre-command-hook #'portal-web--selected-input-command nil t)))

(defun portal-web--selected-input-command ()
  "Apply the command about to run to the selected input, once.
Typing or yanking replaces it, and deleting or killing clears it, as in
`delete-selection-mode'.  Left and Right deselect it, with the cursor at
its start or end.  Any other command deselects it and runs as usual, so
RET with the input still selected loads it."
  (remove-hook 'pre-command-hook #'portal-web--selected-input-command t)
  (when (region-active-p)
    (cond ((and (symbolp this-command) (get this-command 'delete-selection))
           (let ((delete-selection-mode t))
             (delete-selection-pre-hook)))
          ((or (memq this-command '(delete-backward-char delete-forward-char delete-char
                                    backward-delete-char-untabify kill-line kill-whole-line))
               (member (this-command-keys-vector) '([?\d] [backspace] [deletechar] [delete])))
           (delete-region (region-beginning) (region-end))
           (setq this-command 'ignore))
          ((memq this-command '(left-char backward-char))
           (goto-char (region-beginning))
           (setq this-command 'ignore))
          ((memq this-command '(right-char forward-char))
           (goto-char (region-end))
           (setq this-command 'ignore)))
    (deactivate-mark)))

;; Match any part of a suggestion, its title or URL, without extra packages.
(add-to-list 'completion-category-defaults '(portal-web-url (styles basic substring)))

(defun portal-web-read-url (prompt &optional current)
  "Read a URL with PROMPT, as a browser's address bar does, and return it.
The minibuffer starts with CURRENT, the page on screen, selected: typing
replaces it, Backspace clears it, and Left or Right edits it.  RET with
it selected loads it again.  Suggestions from `portal-web-omnibox-sources',
such as bookmarks, match their title or URL.  A suggestion gives its URL;
otherwise input that looks like a URL gives that URL, and other input
searches the web with `portal-web-search-url'."
  (let* ((groups (mapcar (lambda (source)
                           (cons (car source) (funcall (cdr source))))
                         portal-web-omnibox-sources))
         (candidates (apply #'append (mapcar #'cdr groups)))
         (table (lambda (string predicate action)
                  (if (eq action 'metadata)
                      `(metadata
                        (category . portal-web-url)
                        (display-sort-function . identity)
                        (cycle-sort-function . identity)
                        (group-function
                         . ,(lambda (candidate transform)
                              (if transform
                                  candidate
                                (car (seq-find (lambda (group) (assoc candidate (cdr group)))
                                               groups))))))
                    (complete-with-action action candidates string predicate))))
         (input (minibuffer-with-setup-hook #'portal-web--select-input
                  (completing-read prompt table nil nil current nil current))))
    (portal-web--resolve input candidates)))

(defun portal-web--selected ()
  "Return the target of this buffer's web view, or signal a user error.
The view may be in another pane than the selected one, which then shows
the buffer's placard: commands act on the view where it is."
  (let ((target portal-view--target))
    (unless (and target (string-prefix-p "web:" target))
      (user-error "No web view in this buffer"))
    target))

(defun portal-web--go (step)
  "Move this buffer's web view through its history by STEP.
STEP is \"back\" or \"forward\"; with no page to go to, nothing changes."
  (portal--web-go (portal-web--selected) step))

(defun portal-web-back ()
  "Go back to the previous page in this web view's history."
  (interactive)
  (portal-web--go "back"))

(defun portal-web-forward ()
  "Go forward to the next page in this web view's history."
  (interactive)
  (portal-web--go "forward"))

;; Finding text in the page.  WebKit finds and highlights; Emacs keeps the
;; keyboard, and the minibuffer reads the text.  As in isearch, finding
;; starts from what is on screen and lights every match until a command
;; that is not a find command ends the find session.

(defvar portal-web-find-history nil "Texts found in web views, newest first.")
(defvar-local portal-web--finding nil "Latest find as (TOKEN . TEXT).")
(defvar portal-web--find-window nil
  "The pane whose web view `portal-web-find' reads text for, while it reads.")
(defvar portal-web--find-backward nil "Initial direction of the minibuffer search.")

(defvar portal-web-find-minibuffer-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map minibuffer-local-map)
    (keymap-set map "C-s" #'portal-web-find-next)
    (keymap-set map "C-r" #'portal-web-find-previous)
    (keymap-set map "s-g" #'portal-web-find-next)
    (keymap-set map "s-G" #'portal-web-find-previous)
    map)
  "Keys of the minibuffer that `portal-web-find' reads text in.")

(defun portal-web--case-sensitive (text)
  "Whether finding TEXT minds case, as isearch decides.
It does while `case-fold-search' is off, or when TEXT has an upper-case
letter and `search-upper-case' is on."
  (not (and case-fold-search
            (or (not search-upper-case) (isearch-no-upper-case-p text nil)))))

(defun portal-web--search (text backward &optional action)
  "Find TEXT in the web view, BACKWARD or forward.
ACTION is type, move or accept in a minibuffer search, nil outside one."
  (let* ((target (portal-web--selected))
         (token (portal--web-find target text backward (portal-web--case-sensitive text) action)))
    (portal-web--find-start (current-buffer) target)
    (setq portal-web--finding (cons token text))))

;; The find session: while it lasts, the page lights every match.  It
;; ends as isearch's does, on the first command in its buffer that is not
;; a find command, on C-g or Escape, and on a take, RET or a click that
;; gives the page the keyboard.  A new page has no lights, so it needs no
;; ending.  The selection stays where the last find left it, as point
;; stays where isearch left it.

(defvar portal-web--find-session nil
  "The find session, as (BUFFER . TARGET), while one lasts.")

(defconst portal-web--find-commands
  '(portal-web-find portal-web-find-backward portal-web-find-next portal-web-find-previous)
  "The commands that go on with a find session.")

(defconst portal-web--find-keeping
  '(portal-input--dispatch handle-switch-frame handle-select-window)
  "Commands that neither go on with a find session nor end it.
A chord the page hands Emacs counts as the command it runs, not as
`portal-input--dispatch', and moving focus between frames or
applications never changes a page.")

(defun portal-web--find-start (buffer target)
  "Start a find session in BUFFER for its view TARGET, or go on with it."
  (unless (equal portal-web--find-session (cons buffer target))
    (portal-web--find-end)
    (setq portal-web--find-session (cons buffer target))
    (add-hook 'pre-command-hook #'portal-web--find-command)))

(defun portal-web--find-end ()
  "End the find session, if one lasts: the page's matches go dark."
  (when-let* ((session portal-web--find-session))
    (when (buffer-live-p (car session))
      (with-current-buffer (car session) (setq portal-web--finding nil)))
    (setq portal-web--find-session nil)
    (remove-hook 'pre-command-hook #'portal-web--find-command)
    ;; A view that has closed has no lights left.
    (ignore-errors (portal--web-find-done (cdr session)))))

(defun portal-web--find-ends (command)
  "End the find session if COMMAND, about to run, ends it."
  (when-let* ((session portal-web--find-session))
    (unless (or (memq command portal-web--find-commands)
                (memq command portal-web--find-keeping)
                (and (buffer-live-p (car session))
                     (not (eq (current-buffer) (car session)))
                     (not (eq command 'portal-input--select))))
      (portal-web--find-end))))

(defun portal-web--find-command ()
  "End the find session if the command about to run ends it."
  (portal-web--find-ends this-command))
(add-hook 'portal-input--command-functions #'portal-web--find-ends)

(defun portal-web--typed (&rest _)
  "Find the minibuffer contents immediately, keeping the page's starting point."
  (when (window-live-p portal-web--find-window)
    (let ((text (minibuffer-contents-no-properties)))
      (if (string-empty-p text)
          (portal-web--find-end)
        (with-current-buffer (window-buffer portal-web--find-window)
          (portal-web--search text portal-web--find-backward 'type))))))

(defun portal-web--find-setup ()
  "Watch edits until this minibuffer exits, before Emacs clears it."
  (add-hook 'after-change-functions #'portal-web--typed nil t)
  (add-hook 'minibuffer-exit-hook
            (lambda () (remove-hook 'after-change-functions #'portal-web--typed t)) nil t))

(defun portal-web-find (&optional backward)
  "Find text in this buffer's page, reading it in the minibuffer.
Each edit finds the text from the same start.  RET keeps the match and
counts in full.  A failing search leaves the last match selected.
Start from what is on screen, as isearch starts from point:
after the page's selection while it is in view, else from the top of the
view, or with BACKWARD before the selection, else up from the bottom of
the view, wrapping around.  The page selects the match and lights every
match until a command that is not a find command, C-g or Escape, or RET
or a click into the page; the selection stays.  While reading,
\\<portal-web-find-minibuffer-map>\\[portal-web-find-next] or Command-G and \\[portal-web-find-previous] or Command-Shift-G move to the
next and previous match, and RET then stays on the match shown.  The echo
area says how many matches there are, which one this is when the page
can tell, as isearch's count does, and when finding wrapped around the
page.  Empty input finds the last text again.  Case matters as in
isearch: while `case-fold-search' is off, or when the text has an
upper-case letter.  The page never takes the keyboard, so Emacs keeps it
once the text is found."
  (interactive)
  (portal-web--selected)
  (let* ((last (car portal-web-find-history))
         (portal-web--find-window (selected-window))
         (portal-web--find-backward backward)
         (text (condition-case nil
                   (minibuffer-with-setup-hook #'portal-web--find-setup
                     (read-from-minibuffer (format-prompt (if backward "Find backward" "Find") last)
                                           nil portal-web-find-minibuffer-map nil
                                           'portal-web-find-history last))
                 ;; C-g or Escape ends the find session, as in isearch.
                 (quit (portal-web--find-end)
                       (signal 'quit nil)))))
    (when (string-empty-p text)
      (setq text (or last (user-error "Nothing to find"))))
    (portal-web--search text backward 'accept)))

(defun portal-web-find-backward ()
  "Find text before the selection in this buffer's page, as `portal-web-find' does."
  (interactive)
  (portal-web-find t))

(defun portal-web-find-next (&optional backward)
  "Move to the next match of the last text found in this buffer's page.
With BACKWARD, move to the previous one.  In `portal-web-find''s
minibuffer, find the text being read, or the last text if it is empty.
With no text found yet, read one as `portal-web-find' does."
  (interactive)
  (if (and portal-web--find-window (minibufferp))
      (let ((text (minibuffer-contents-no-properties)))
        (when (string-empty-p text)
          ;; Recalling history is one move, not an edit followed by a move.
          (let ((inhibit-modification-hooks t))
            (insert (setq text (or (car portal-web-find-history) (user-error "Nothing to find"))))))
        (with-current-buffer (window-buffer portal-web--find-window)
          (portal-web--search text backward 'move))
        (add-to-history 'portal-web-find-history text))
    (if-let* ((text (car portal-web-find-history)))
        (portal-web--search text backward)
      (portal-web-find backward))))

(defun portal-web-find-previous ()
  "Move to the previous match of the last text found.
This is `portal-web-find-next' going backward."
  (interactive)
  (portal-web-find-next t))

(defconst portal-web-find-max 1000 "The most matches a page counts on an explicit find.")

(defun portal-web--find-message (text found index count wrapped)
  "Describe a match of TEXT from the FOUND, INDEX, COUNT and WRAPPED fields.
COUNT is a decimal string, possibly capped with a trailing +, or -1."
  (cond
   ((not found) (format "No match for %S" text))
   ((equal count "-1") text)
   (t (concat (and (> index 0) wrapped "Wrapped ")
              (and (> index 0) (format "%d/" index))
              count " " text))))

(defun portal-web--say (text)
  "Show TEXT in the echo area, or beside `portal-web-find''s minibuffer."
  (let ((minibuffer (and portal-web--find-window (active-minibuffer-window))))
    (if minibuffer
        (with-current-buffer (window-buffer minibuffer) (minibuffer-message "%s" text))
      (message "%s" text))))

(setf (alist-get "found" portal-view-record-handlers nil nil #'equal)
      (lambda (_target found index count _page wrapped token)
        ;; A newer edit can overtake even a report already in the pipe.
        ;; Check again when the timer runs, outside the process filter.
        (let ((buffer (current-buffer)))
          (run-at-time
           0 nil
           (lambda ()
             (when (buffer-live-p buffer)
               (with-current-buffer buffer
                 (when (eql (car portal-web--finding) (string-to-number token))
                   (portal-web--say
                    (portal-web--find-message (cdr portal-web--finding) (equal found "1")
                                              (string-to-number index) count (equal wrapped "1")))))))))))

;; Zoom, remembered per site.

(defcustom portal-web-zoom-steps '(50 75 85 100 115 125 150 175 200 250 300)
  "The zoom levels, in percent, that the zoom commands step through.
`portal-web-zoom-in' and `portal-web-zoom-out' move to the next one.
Each is from 25 to 500, in increasing order."
  :type '(repeat integer) :group 'portal)

(defvar portal-web-zoom-levels nil
  "The zoom level of each site not at 100%, as (HOST . PERCENT).
Every page from HOST shows at PERCENT, in every web view, and each page
a view goes to shows at its own host's level.  HOST is in lower case, as
`url-host' has it, and \"\" stands for pages without a host, such as
local files.  The zoom commands set this.  With `savehist-mode' on, it is
kept from one Emacs session to the next.")
(defvar savehist-additional-variables)
(with-eval-after-load 'savehist
  (add-to-list 'savehist-additional-variables 'portal-web-zoom-levels))

(defun portal-web--send-zoom-levels ()
  "Give the native module every site's zoom level."
  (when (fboundp 'portal--web-zoom)
    (pcase-dolist (`(,host . ,percent) portal-web-zoom-levels)
      (with-demoted-errors "Portal web zoom: %S"
        (portal--web-zoom host percent)))))
(add-hook 'portal-view-load-hook #'portal-web--send-zoom-levels)

(defun portal-web--host (target)
  "Return the host of web view TARGET's page, as `portal-web-zoom-levels' has it."
  (let ((url (plist-get (portal--inspect target) :url)))
    (or (and url (url-host (url-generic-parse-url url))) "")))

(defun portal-web--zoom (choose)
  "Zoom this buffer's page's site to the level CHOOSE returns.
CHOOSE gets the site's level now, in percent."
  (let* ((target (portal-web--selected))
         (host (portal-web--host target))
         (others (seq-remove (lambda (entry) (equal (car entry) host)) portal-web-zoom-levels))
         (percent (funcall choose (alist-get host portal-web-zoom-levels 100 nil #'equal))))
    (portal--web-zoom host percent)
    (setq portal-web-zoom-levels (if (= percent 100) others (cons (cons host percent) others)))
    (message "Zoom %d%% for %s" percent (if (string-empty-p host) "local pages" host))))

(defun portal-web-zoom-in ()
  "Show every page from this page's site larger.
It moves to the next level in `portal-web-zoom-steps'."
  (interactive)
  (portal-web--zoom (lambda (current)
                      (or (seq-find (lambda (step) (> step current)) portal-web-zoom-steps)
                          current))))

(defun portal-web-zoom-out ()
  "Show every page from this page's site smaller.
It moves to the previous level in `portal-web-zoom-steps'."
  (interactive)
  (portal-web--zoom (lambda (current)
                      (or (seq-find (lambda (step) (< step current)) (reverse portal-web-zoom-steps))
                          current))))

(defun portal-web-zoom-reset ()
  "Show every page from this page's site at its own size again."
  (interactive)
  (portal-web--zoom (lambda (_current) 100)))

;; Printing.

(defun portal-web--pdf-name ()
  "Name a PDF of this buffer's page after its title, or its buffer."
  (let ((title (plist-get (portal--inspect portal-web--target) :title)))
    (concat (string-trim (replace-regexp-in-string
                          "[/:\0]+" "-" (if (and title (not (string-blank-p title)))
                                             title
                                           (string-remove-suffix
                                            "*" (string-remove-prefix "*portal: " (buffer-name))))))
            ".pdf")))

(defun portal-web-print ()
  "Print this buffer's page, as a browser does.
The system's print panel shows on the page's frame, to choose a printer
and settings, then print or cancel; its PDF menu saves a PDF too.  The
page must be on screen, and hiding it cancels the panel.  In a web
buffer, Command-P and the File menu's Print Buffer run this."
  (interactive)
  (unless portal-web--target (user-error "No web view in this buffer"))
  (portal--web-print portal-web--target))

(defun portal-web-print-to-pdf (file)
  "Print this buffer's page to FILE, a PDF, without a print panel.
The page is laid out on paper of the default size, in pages, as printing
it would be, and FILE is replaced.  The echo area says once FILE is
written, or why it could not be.  Interactively, read FILE, named after
the page's title; a directory gets that name."
  (interactive
   (progn (unless portal-web--target (user-error "No web view in this buffer"))
          (list (read-file-name "Print page to PDF: " nil nil nil (portal-web--pdf-name)))))
  (unless portal-web--target (user-error "No web view in this buffer"))
  (let ((file (expand-file-name file)))
    (when (file-directory-p file)
      (setq file (expand-file-name (portal-web--pdf-name) file)))
    (portal--web-print portal-web--target file)))

(defun portal-web--printed (message)
  "Say how printing to the file that bridge MESSAGE names ended."
  (let ((file (abbreviate-file-name (plist-get message :file))))
    (pcase (plist-get message :state)
      ("finished" (message "Printed the page to %s" file))
      ("failed" (message "Could not print the page to %s: %s" file (plist-get message :message))))))

(defun portal-web--find (variable value)
  "Return the web buffer whose buffer-local VARIABLE is VALUE, or nil."
  (seq-find (lambda (buffer) (equal (buffer-local-value variable buffer) value))
            (portal-view-buffers 'web)))

(defun portal-web--page-name (url)
  "Name URL's page: its host, its file name, or the URL itself."
  (let ((parsed (url-generic-parse-url url)))
    (pcase (url-type parsed)
      ((or "http" "https") (url-host parsed))
      ;; Decode as `browse-url-file-url' encodes.
      ("file" (file-name-nondirectory
               (decode-coding-string (url-unhex-string (url-filename parsed))
                                     (or file-name-coding-system
                                         default-file-name-coding-system))))
      ("data" "data")
      (_ url))))

(defun portal-web--start-buffer ()
  "Put the current buffer, new, in `portal-web-mode', with its placard."
  (portal-web-mode)
  (portal-view-placard "page" "This page is closed."))

(defun portal-web--create (name open &optional show)
  "Return a new web buffer called *portal: NAME*, whose view OPEN opens.
No pane shows the buffer yet, so its view stays hidden until one does,
as a hidden view does.  Then SHOW, if non-nil, is called with the
buffer, even when OPEN signals once the view is open, as when a hosted
app's host cannot start.  If the view cannot open, the buffer is killed."
  (let ((buffer (generate-new-buffer (format "*portal: %s*" name))))
    (unwind-protect
        (with-current-buffer buffer
          (portal-web--start-buffer)
          (funcall open))
      (if (and (buffer-live-p buffer) (buffer-local-value 'portal-web--target buffer))
          (when show (funcall show buffer))
        (kill-buffer buffer)))
    buffer))

(defun portal-web--visit (buffer name open)
  "Select web BUFFER and reload it, or, when BUFFER is nil, open a new one.
The new buffer is called *portal: NAME*, and OPEN opens its view.  If the
view cannot open, the new buffer is killed."
  (if buffer
      (progn (switch-to-buffer buffer) (portal-web-reload))
    (portal-web--create name open
                        (lambda (buffer)
                          (switch-to-buffer buffer)
                          ;; Place the view now rather than at the next redisplay.
                          (portal-view-sync)))
    (message "Web view opened. RET enters; %s returns to Emacs; q hides the view."
             portal-input-escape-key)))

;;;###autoload
(defun portal-open-url (url)
  "Open URL in a web view, in a new buffer named after its page.
Click the page or press RET to interact; `portal-input-escape-key'
returns control to Emacs.  HTTP(S), file, data and about
URLs are supported.  Interactively, read it with `portal-web-read-url',
starting from the page on screen in a web buffer, as a browser opens a tab."
  (interactive (list (portal-web-read-url "Open URL or search: " (portal-web--current-url))))
  (portal-web--check-url url)
  (portal-web--visit nil (portal-web--page-name url)
                     (lambda () (portal-web-open url))))

;;;###autoload
(defun portal-render-html (file-or-url)
  "Preview local HTML FILE-OR-URL, or a URL, in a web view.
Use the current buffer's file when its extension is .html or .htm;
otherwise prompt for a path or URL.  With a prefix argument, always prompt.
Local paths are relative to `default-directory'.  Only saved contents are
shown; unsaved edits are not included.  Relative assets can load from the
file's containing directory.  URLs supported by `portal-open-url' are accepted.
Previewing the same file or URL again reuses its buffer and reloads it."
  (interactive
   (list
    (if (and (not current-prefix-arg) buffer-file-name
             (let ((case-fold-search t))
               (string-match-p "\\.html?\\'" buffer-file-name)))
        buffer-file-name
      (read-string "Open HTML file or URL: "))))
  (unless (and (stringp file-or-url) (not (string-empty-p file-or-url)))
    (user-error "Enter a local HTML path or URL"))
  (let ((url (if (string-match-p "\\`[[:alpha:]][[:alnum:]+.-]*:" file-or-url)
                 file-or-url
               (let ((path (expand-file-name file-or-url)))
                 (when (file-remote-p path)
                   (user-error "Choose a local HTML file or an HTTP(S) URL"))
                 (unless (and (file-regular-p path) (file-readable-p path))
                   (user-error "Choose a readable regular file: %s" path))
                 (browse-url-file-url path)))))
    (portal-web--check-url url)
    (portal-web--visit (portal-web--find 'portal-web--preview url)
                       (portal-web--page-name url)
                       (lambda () (portal-web-open url)))
    (setq portal-web--preview url)))

;;;###autoload
(defun portal-hello ()
  "Open Hello World, starting the bundled app host on first use."
  (interactive)
  (portal-web--visit-hosted "/hello" "hello"))

;;;###autoload
(defun portal-about ()
  "Show Portal's versions and contact details, starting the app host if needed."
  (interactive)
  (portal-web--visit-hosted
   (format "/about?portal=%s&emacs=%s"
           (url-hexify-string (or (portal-build-version) "unknown"))
           (url-hexify-string emacs-version))
   "about"))

;;;###autoload
(defun portal-render-markdown (file)
  "Preview the saved contents of local Markdown FILE using the app host.
Use the current buffer's file when it has a Markdown mode or extension;
otherwise prompt for FILE.  With a prefix argument, always prompt.
Previewing the same file again reuses its buffer.  Press g in the preview
buffer to reread the file from disk.  Unsaved edits are not included.
A link to another Markdown file opens it in the same preview, and l and r
go back and forward.  A link to any other local file opens it in another
pane, as does `portal-render-open-in-emacs' for the file on screen;
`portal-render-return' comes back."
  (interactive
   (list
    (if (and (not current-prefix-arg) buffer-file-name
             (or (derived-mode-p 'markdown-mode 'gfm-mode 'markdown-ts-mode)
                 (let ((case-fold-search t))
                   (string-match-p "\\.\\(?:md\\|markdown\\|mdown\\|mkd\\|mkdn\\)\\'"
                                   buffer-file-name))))
        buffer-file-name
      (read-file-name "Preview Markdown file: " nil buffer-file-name t))))
  (let ((path (expand-file-name file)))
    (when (file-remote-p path)
      (user-error "Choose a local Markdown file"))
    (unless (and (file-regular-p path) (file-readable-p path))
      (user-error "Choose a readable regular file: %s" path))
    (portal-web--visit-hosted (portal-web--markdown-path path)
                              (file-name-nondirectory path)
                              (list :opacity portal-web-preview-opacity))
    (setq portal-web--markdown path)))

(defun portal-web--markdown-path (file)
  "Return the app host path that previews Markdown FILE."
  (concat "/markdown?path=" (url-hexify-string file)))

(defun portal-web--unhex (text)
  "Decode percent-encoded UTF-8 TEXT."
  (decode-coding-string (url-unhex-string text) 'utf-8))

(defun portal-web--queue (event &rest arguments)
  "Queue EVENT with ARGUMENTS as input, for its command to run in the command loop.
Visiting a file can prompt, which a process filter must never do."
  (setq unread-command-events (nconc unread-command-events (list (list event arguments)))))

(defun portal-web--page (url)
  "Note that this buffer's hosted app shows percent-encoded URL now.
A page of the same app becomes the app host path to load, so g reloads
the page on screen, even after the app host restarts with a new token.
A Markdown preview that shows another Markdown file takes that file's
identity, so previewing the file finds this buffer."
  (let* ((parsed (url-generic-parse-url url))
         (route (and (equal (url-type parsed) "http") (equal (url-host parsed) "127.0.0.1")
                     (string-match "\\`/[[:xdigit:]]+\\(/[^?#]*\\)\\([^#]*\\)" (url-filename parsed))
                     (list (match-string 1 (url-filename parsed))
                           (match-string 2 (url-filename parsed))))))
    (when (and route portal-web--hosted-path
               (equal (car route) (car (split-string portal-web--hosted-path "?"))))
      (setq portal-web--hosted-path (apply #'concat route)))
    (when (and portal-web--markdown
               (equal (url-type parsed) "http") (equal (url-host parsed) "127.0.0.1")
               (string-match "\\`/[[:xdigit:]]+/markdown\\?\\(?:[^#]*&\\)?path=\\([^&#]*\\)"
                             (url-filename parsed)))
      (let* ((file (portal-web--unhex (match-string 1 (url-filename parsed))))
             (name (format "*portal: %s*" (file-name-nondirectory file))))
        (setq portal-web--markdown file
              portal-web--hosted-path (portal-web--markdown-path file))
        (unless (string-prefix-p name (buffer-name))
          (rename-buffer name t))))))

(defun portal-web--display-elsewhere (buffer alist)
  "Display BUFFER in a window other than the selected one, reusing one if possible.
This is a `display-buffer' action function.  Rules in `display-buffer-alist'
come first, and ALIST keeps them free to use the selected window."
  (let ((alist (cons '(inhibit-same-window . t) alist)))
    (or (display-buffer-reuse-window buffer alist)
        (display-buffer-use-some-window buffer alist)
        (display-buffer-pop-up-window buffer alist))))

(defun portal-web--hand-off (file &optional line)
  "Visit FILE in a pane other than this hosted page's, at LINE if non-nil.
The page is a Markdown preview.  Select that pane with
Emacs owning the keyboard, and remember this page's buffer for
`portal-render-return' in both frames involved."
  (let ((preview (current-buffer))
        (origin (selected-window))
        (buffer (find-file-noselect file)))
    (portal-input--action "unfocus" portal-web--target)
    (setq portal-input--resume nil)
    (pop-to-buffer buffer '(portal-web--display-elsewhere))
    (when line
      (goto-char (point-min))
      (forward-line (1- line)))
    (dolist (frame (list (window-frame origin) (selected-frame)))
      (set-frame-parameter frame 'portal-render-return preview))))

(defun portal-web--from-view (target function)
  "Call FUNCTION with web view TARGET's buffer current, in the pane showing it.
With no such pane, FUNCTION runs in the selected pane."
  (when-let* ((buffer (portal-view--target-buffer target)))
    (when-let* ((window (portal-input--window target)))
      (select-window window))
    (set-buffer buffer)
    (funcall function)))

(defun portal-web--follow (event)
  "Visit the local file whose link EVENT's hosted page followed.
A fragment such as #L42 or #L42-L50 moves to line 42."
  (interactive "e")
  (pcase-let ((`(,target ,url) (cadr event)))
    (portal-web--from-view
     target
     (lambda ()
       (let* ((parsed (url-generic-parse-url url))
              (fragment (or (url-target parsed) "")))
         (portal-web--hand-off
          (portal-web--unhex (url-filename parsed))
          (and (string-match "\\`L\\([0-9]+\\)\\(?:-L[0-9]+\\)?\\'" fragment)
               (string-to-number (match-string 1 fragment)))))))))

(define-key global-map [portal-web-follow] #'portal-web--follow)

;; Questions a page asks the user, which a toolkit would draw: on Linux,
;; WPE WebKit draws none, and Emacs asks them in the minibuffer.  A question
;; waits until its page is shown in a pane and no minibuffer is active, and
;; the page waits on it; they are asked one at a time, oldest first.
(defvar portal-web--questions nil
  "Questions pages asked that Emacs has not, oldest first: (TARGET . MESSAGE).")

(defvar portal-web--asking nil "The question being asked now, or nil.")

(defun portal-web--question (target message)
  "Keep MESSAGE, a question TARGET's page asks, to ask when it can be.
A question of kind \"withdrawn\" says the page no longer waits on the
one of its number, as when WebKit closed a <select>'s menu: it goes unasked."
  (if (equal (plist-get message :kind) "withdrawn")
      (setq portal-web--questions
            (seq-remove (lambda (question)
                          (and (equal (car question) target)
                               (eql (plist-get (cdr question) :question)
                                    (plist-get message :question))))
                        portal-web--questions))
    (setq portal-web--questions (nconc portal-web--questions (list (cons target message))))
    (add-hook 'post-command-hook #'portal-web--questions-wake)
    (portal-web--queue 'portal-web-ask)))

(defun portal-web--askable ()
  "The oldest question that can be asked now, or nil.
Questions of views that have closed are dropped."
  (setq portal-web--questions
        (seq-filter (lambda (question) (portal-view--target-buffer (car question)))
                    portal-web--questions))
  (unless (or portal-web--asking (active-minibuffer-window) (> (minibuffer-depth) 0))
    (seq-find (lambda (question) (portal-input--window (car question)))
              portal-web--questions)))

(defun portal-web--questions-wake ()
  "Ask the next question once a command has shown its page or ended its minibuffer."
  (if (not portal-web--questions)
      (remove-hook 'post-command-hook #'portal-web--questions-wake)
    (when (and (portal-web--askable)
               (not (memq 'portal-web-ask (mapcar #'car-safe unread-command-events))))
      (portal-web--queue 'portal-web-ask))))

(defun portal-web--ask-next ()
  "Ask each question that can be asked now, oldest first."
  (interactive)
  (let (question)
    (while (setq question (portal-web--askable))
      (setq portal-web--questions (delq question portal-web--questions))
      (let ((portal-web--asking question))
        (portal-web--ask (car question) (cdr question))))))

(define-key global-map [portal-web-ask] #'portal-web--ask-next)

(defun portal-web--ask (target message)
  "Ask the user MESSAGE, a question TARGET's page waits on, and answer the page.
The pane showing the page is selected while Emacs asks, with the keyboard,
and the pane selected before is again after; a view that had the keyboard
gets it back.  Quitting answers as the page's own dismissal would: Cancel,
or no choice."
  (let* ((buffer (portal-view--target-buffer target))
         (window (portal-input--window target))
         (focused (and buffer (buffer-local-value 'portal-input--focused buffer)))
         (answer '(-1)))
    (when focused (portal-input--action "unfocus" target))
    (save-selected-window
      (when window (select-window window))
      (unwind-protect
          (setq answer (condition-case nil (portal-web--answer-of message)
                         (quit '(-1))))
        (when (fboundp 'portal--web-answer)
          (ignore-errors
            (portal--web-answer target (plist-get message :question) (car answer) (cdr answer))))
        (when (and focused (buffer-live-p buffer) (eq (window-buffer) buffer))
          (ignore-errors (portal-view-focus)))))))

(defun portal-web--speaker (message)
  "Who speaks in MESSAGE's dialog: its page's host, as browsers name it."
  (let ((host (plist-get message :host)))
    (if (seq-empty-p host) "This page" host)))

(defun portal-web--answer-of (message)
  "Ask the user MESSAGE's question; return (CHOICE . TEXTS) to answer it with.
CHOICE is the index chosen, 0 for a dialog's first button, or -1 for none;
TEXTS a vector of what was written or chosen besides, or nil."
  (let ((says (format "%s says: %s" (portal-web--speaker message)
                      (plist-get message :message))))
    (pcase (plist-get message :kind)
      ("alert" (read-char-from-minibuffer (concat says " (RET) ") '(?\r ?\n ?\s))
       '(0))
      ("confirm" (if (y-or-n-p (concat says " ")) '(0) '(-1)))
      ("prompt" (cons 0 (vector (read-string (concat says " ") (plist-get message :text)))))
      ("leave" (if (y-or-n-p "Leave this page? Changes you made may not be saved. ")
                   '(0) '(-1)))
      ("select" (list (portal-web--choose "Choose: " (plist-get message :items) t)))
      ("menu" (list (portal-web--choose "Page: " (plist-get message :items))))
      ("files" (portal-web--choose-files message))
      ("media" (portal-web--allow-media message))
      (_ '(-1)))))

(defun portal-web--label (item &optional group mnemonics)
  "ITEM's label as the minibuffer shows it, after GROUP's.
With MNEMONICS, the label is a menu's, whose underscores mark GTK's
mnemonics, as in _Back: they go, and a doubled one is one underscore."
  (let ((label (plist-get item :label)))
    (when mnemonics
      (setq label (replace-regexp-in-string
                   "_\\(_\\)?" (lambda (_match) (if (match-beginning 1) "_" ""))
                   label t t)))
    (if group (format "%s: %s" group label) label)))

(defun portal-web--choose (prompt items &optional option)
  "Choose one of ITEMS with PROMPT, in their order; return its index, or -1.
ITEMS are plists of :label and :enabled: a context menu's, whose labels
have mnemonics, or a <select>'s for OPTION, also with :group, :grouped
and :selected, where a group's label names its options and the selected
one is the default.  A checked item says so, and a label that another
has already is followed by its index, as often as it takes."
  (let ((choices nil) (group nil) (default nil) (index 0))
    (seq-doseq (item items)
      (if (eq (plist-get item :group) t)
          (setq group (portal-web--label item))
        (unless (eq (plist-get item :grouped) t) (setq group nil))
        (when (eq (plist-get item :enabled) t)
          (let ((label (portal-web--label item group (not option))))
            (when (eq (plist-get item :checked) t) (setq label (concat label " ✓")))
            (while (assoc label choices)
              (setq label (format "%s <%d>" label (1+ index))))
            (push (cons label index) choices)
            (when (and option (eq (plist-get item :selected) t)) (setq default label)))))
      (setq index (1+ index)))
    (setq choices (nreverse choices))
    (if (not choices)
        -1
      (let ((chosen (completing-read
                     (if default (format-prompt (string-trim-right prompt ": *") default) prompt)
                     (lambda (string predicate action)
                       (if (eq action 'metadata)
                           '(metadata (display-sort-function . identity)
                                      (cycle-sort-function . identity))
                         (complete-with-action action choices string predicate)))
                     nil t nil nil default)))
        (or (cdr (assoc chosen choices)) -1)))))

(defun portal-web--choose-files (message)
  "Choose files for MESSAGE's file chooser; return (0 . FILES), or (-1).
A chooser that takes several asks again until a directory is chosen,
as by RET with the minibuffer's directory unchanged."
  (let ((multiple (eq (plist-get message :multiple) t)) (files nil) (done nil))
    (while (not done)
      (let ((file (expand-file-name
                   (read-file-name (cond ((not multiple) "Choose a file: ")
                                         (files (format "Add a file (%d chosen; RET ends): "
                                                        (length files)))
                                         (t "Choose a file (several may be): "))
                                   nil nil t))))
        (if (file-directory-p file)
            (setq done t)
          (unless (member file files) (setq files (append files (list file))))
          (setq done (not multiple)))))
    (if files (cons 0 (vconcat files)) '(-1))))

(defun portal-web--allow-media (message)
  "Ask whether MESSAGE's page may use the devices it names; return (0) or (-1)."
  (let ((host (plist-get message :host))
        (what (pcase (list (plist-get message :camera) (plist-get message :microphone))
                ('(t t) "camera and microphone")
                (`(t ,_) "camera")
                (_ "microphone"))))
    (if (y-or-n-p (format "Allow %s to use your %s? It may use it again until Emacs quits. "
                          (if (seq-empty-p host) "this page" (format "“%s”" host))
                          what))
        '(0)
      '(-1))))

;; Windows that pages open, as window.open and links to target=_blank do.
(defun portal-web--opened (event)
  "Give the window that EVENT's page opened, a new web view, a buffer.
The buffer is named after the window's page, and renamed as the window
goes to other pages.  Its `portal-web-opener' is the opener's buffer.  It
is shown as the opener's `portal-web-window-action' says, or else in a
pane other than the opener's, as a Markdown preview shows files, and its
view gets the keyboard.  A buffer that cannot take the view closes it."
  (interactive "e")
  (pcase-let* ((`(,target ,opener) (cadr event))
               (state (portal--inspect target)))
    (when state ; Closed already, as when Emacs could not keep up.
      (let* ((buffer (generate-new-buffer
                      (format "*portal: %s*"
                              (portal-web--page-name (or (plist-get state :url) "about:blank")))))
             (from (portal-view--target-buffer opener))
             (action (or (and from (buffer-local-value 'portal-web-window-action from))
                         '(portal-web--display-elsewhere)))
             (show (lambda (buffer) (pop-to-buffer buffer action)))
             ready)
        (unwind-protect
            (progn
              (with-current-buffer buffer
                (portal-web--start-buffer)
                (setq portal-web--target (portal-view-adopt target)
                      portal-web-opener from))
              (if from
                  (portal-web--from-view opener (lambda () (funcall show buffer)))
                (funcall show buffer))
              (setq ready t))
          (unless ready
            (when (buffer-live-p buffer) (kill-buffer buffer))
            (when (portal--inspect target) (portal--close target))))
        (with-current-buffer buffer
          (ignore-error user-error (portal-view-focus)))))))

(defun portal-web--closed (event)
  "Kill the buffer of the window whose page closed it, as EVENT reports.
Each pane showing it goes back to what it showed before, as `quit-window'
does."
  (interactive "e")
  (when-let* ((buffer (portal-view--target-buffer (car (cadr event)))))
    (quit-windows-on buffer t)
    (when (buffer-live-p buffer) (kill-buffer buffer))))

(setf (alist-get "opened" portal-view-feature-record-handlers nil nil #'equal)
      (lambda (target opener) (portal-web--queue 'portal-web-opened target opener)))
(defun portal-web--renamed (target)
  "Name window TARGET's buffer, current, after the page it shows now.
Inspecting the view lets its next page send a new record."
  (when-let* ((url (plist-get (portal--inspect target) :url))
              (name (format "*portal: %s*" (portal-web--page-name url))))
    (unless (string-prefix-p name (buffer-name))
      (rename-buffer name t))))

(setf (alist-get "web" portal-view-record-handlers nil nil #'equal) #'portal-web--renamed)
;; A page may close its window before Emacs has given it a buffer, so this
;; queues, after the window's opening, whether or not the target has one.
(setf (alist-get "closed" portal-view-feature-record-handlers nil nil #'equal)
      (lambda (target) (portal-web--queue 'portal-web-closed target)))
(define-key global-map [portal-web-opened] #'portal-web--opened)
(define-key global-map [portal-web-closed] #'portal-web--closed)

;;;###autoload
(defun portal-render-open-in-emacs ()
  "Visit the Markdown file this preview shows, in another pane.
Emacs gets the keyboard, and `portal-render-return' comes back here."
  (interactive)
  (unless portal-web--markdown (user-error "This buffer is not a Markdown preview"))
  (portal-web--hand-off portal-web--markdown))

;;;###autoload
(defun portal-render-return ()
  "Return to the Markdown preview this frame last opened a file from.
Select a pane showing it, in this frame or any other, or show it again
if it is hidden, and give its view the keyboard.  The page stays as it was."
  (interactive)
  (let ((preview (frame-parameter nil 'portal-render-return)))
    (unless (memq preview (portal-view-buffers 'web))
      (user-error "No live Markdown preview to return to"))
    ;; A handoff can select another frame, leaving the preview shown in the first.
    (if-let* ((window (or (get-buffer-window preview) (get-buffer-window preview t))))
        (progn (select-frame-set-input-focus (window-frame window))
               (select-window window))
      (pop-to-buffer preview))
    (portal-view-focus)))

;; Hosted apps.
(defun portal-web-send (plist)
  "Send PLIST to the current buffer's hosted app, as a JSON object over the bridge.
The app receives it through `window.portalBridge.receive'."
  (portal--web-send portal-web--target (json-serialize plist)))

(defun portal-web--download (message)
  "Say how the download that bridge MESSAGE reports goes."
  (let ((file (plist-get message :file)))
    (pcase (plist-get message :state)
      ("started" (message "Downloading %s..." (abbreviate-file-name file)))
      ("finished" (message "Downloaded %s" (abbreviate-file-name file)))
      ("failed" (message "Could not download %s: %s"
                         (if (string-empty-p file)
                             (plist-get message :url)
                           (abbreviate-file-name file))
                         (plist-get message :message))))))

(defun portal-web--bridge (target)
  "Pass each message waiting on TARGET's bridge to `portal-web-bridge-function'.
The view's own messages are handled here instead: \"page\" reports each
page it commits, \"follow\" each click on a link to a local file,
\"download\" how each download goes and \"print\" how printing to a file
ended, in any web view, \"question\" what its page asks the user and
\"copied\" what it copied, which goes in the kill ring.
Receiving the messages lets the next ones send a new record."
  (mapc (lambda (message)
          (pcase (plist-get message :type)
            ("page" (portal-web--page (plist-get message :url)))
            ("follow" (portal-web--queue 'portal-web-follow target (plist-get message :url)))
            ("download" (portal-web--download message))
            ("print" (portal-web--printed message))
            ("question" (portal-web--question target message))
            ("copied" (kill-new (plist-get message :text)))
            (_ (when portal-web-bridge-function (funcall portal-web-bridge-function message)))))
        (json-parse-string (portal--web-receive target) :object-type 'plist)))

(setf (alist-get "bridge" portal-view-record-handlers nil nil #'equal) #'portal-web--bridge)

(defun portal-web--visit-hosted (path name &optional options)
  "Show the buffer for hosted app PATH, opening one called *portal: NAME*.
A new view opens with OPTIONS besides :hosted."
  (portal-web--visit (portal-web--find 'portal-web--hosted-path path) name
                     (lambda () (portal-web--open-hosted path options))))

(defun portal-web--load-hosted ()
  "Load this buffer's hosted app from the app host, starting the host if needed.
The view keeps its page until the host is ready."
  (setq portal-web--url nil)
  (portal-start-server)
  (when (portal-server-url) (portal-web--host-ready)))

(defun portal-web--host-ready ()
  "Load each hosted app that waits for the app host, which is now ready.
Hosted apps that have already loaded keep their page."
  (dolist (buffer (portal-view-buffers 'web))
    (with-current-buffer buffer
      (when (and portal-web--hosted-path (not portal-web--url))
        (setq portal-web--url (concat (portal-server-url) portal-web--hosted-path))
        (portal--web-load portal-web--target portal-web--url)))))

(add-hook 'portal-server-ready-hook #'portal-web--host-ready)
(portal-web--send-zoom-levels)

(provide 'portal-web)
;;; portal-web.el ends here
