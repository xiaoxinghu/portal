;;; portal-terminal-sidebar.el --- A side window listing every terminal -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;; `portal-terminal-sidebar' shows *Portal terminals* in a narrow side
;; window: a list of terminals, and how they are grouped and ordered.
;; What is listed, and in what groups, is a function's, as is what a row
;; says: by default every terminal, the blocks of each Rex session under
;; the session's heading, then Portal's own terminals, each row with its
;; program's icon and the mark of what the program is doing.  It is a
;; roster: a row keeps its place whatever its status.  It is drawn from
;; what Emacs holds, asking the server nothing, and drawn afresh as that
;; changes while a window shows it.

(require 'cl-lib)
(require 'seq)
(require 'portal-rex)
(require 'portal-terminal-choose)

(defconst portal-terminal-sidebar--name "*Portal terminals*"
  "The name of the sidebar's buffer.")

(defvar portal-terminal-sidebar-width 32
  "The total width of the sidebar of terminals, in columns, as last given.
The sidebar is shown at this width.  Resizing its side window, by its
edge or with \\[enlarge-window-horizontally], sets it, so the sidebar comes back at
the width it had, in any tab or frame.  With `savehist-mode' on, it
lasts across Emacs sessions.  A `window-width' in an entry of
`display-buffer-alist' for the sidebar wins over it.")

(defvar savehist-additional-variables)
(with-eval-after-load 'savehist
  (add-to-list 'savehist-additional-variables 'portal-terminal-sidebar-width))

(defcustom portal-terminal-sidebar-display-action
  '(display-buffer-in-side-window
    (side . left)
    (slot . 0)
    (preserve-size . (t . nil))
    (window-parameters . ((no-delete-other-windows . t))))
  "The action `portal-terminal-sidebar' shows the sidebar with.
It is the ACTION argument of `display-buffer': an entry for the buffer
*Portal terminals* in `display-buffer-alist' wins over it.  Its
`window-width' is `portal-terminal-sidebar-width' unless it names one.
The default is a side window on the left whose width balancing and frame
resizes leave alone, and which \\[delete-other-windows] keeps."
  :type display-buffer--action-custom-type
  :group 'portal-terminal)

(defface portal-terminal-sidebar-server '((t :inherit (bold underline)))
  "Face of a Rex server's heading, shown when more than one is connected."
  :group 'portal-terminal)

(defface portal-terminal-sidebar-session '((t :inherit bold))
  "Face of the heading of a Rex session with blocks."
  :group 'portal-terminal)

(defface portal-terminal-sidebar-empty-session
  '((t :inherit (shadow portal-terminal-sidebar-session)))
  "Face of the heading of a Rex session without blocks."
  :group 'portal-terminal)

(defface portal-terminal-sidebar-terminal '((t :inherit default))
  "Face of the name of one of Portal's own terminals, whose programs Emacs runs."
  :group 'portal-terminal)

(defface portal-terminal-sidebar-program '((t :inherit shadow))
  "Face of a program's name and initial on a row, and of a folded session's count."
  :group 'portal-terminal)

(defface portal-terminal-sidebar-working '((t :inherit italic))
  "Face of the name of a terminal whose program is working."
  :group 'portal-terminal)

(defface portal-terminal-sidebar-current '((t :inherit bold))
  "Face of the row of the terminal in use."
  :group 'portal-terminal)

(defface portal-terminal-sidebar-current-indicator
  '((t :inherit mode-line-emphasis :slant normal))
  "Face of the left-edge bar marking the row of the terminal in use."
  :group 'portal-terminal)

(defface portal-terminal-sidebar-hover '((t :inherit highlight :extend nil))
  "Face of a clickable row or heading under the mouse pointer."
  :group 'portal-terminal)

(defface portal-terminal-sidebar-cursor '((t :inherit portal-terminal-sidebar-hover))
  "Face of the clickable row or heading at point while the sidebar is selected."
  :group 'portal-terminal)

(defcustom portal-terminal-sidebar-preview t
  "Non-nil previews the terminal under point in the main window.
While the sidebar is selected, moving point to a terminal row displays
it in the window used last without selecting it.  Visiting a terminal
keeps it; leaving the sidebar or moving to a heading restores the buffer
that window originally showed.  `portal-terminal-sidebar-toggle-preview'
overrides this option locally in the sidebar buffer."
  :type 'boolean
  :group 'portal-terminal)

(defcustom portal-terminal-sidebar-program-icons
  '(("claude" . "\uEC82") ("claude-code" . "\uEC82") ; nf-cod-claude
    ("codex" . "\uEC81")                             ; nf-cod-openai
    ("copilot" . "\uEC1E")                           ; nf-cod-copilot
    ("antigravity" . "\uEC21") ("agy" . "\uEC21")    ; nf-cod-sparkle_filled
    ("pi" . "\U000F03FF")                            ; nf-md-pi
    ("zsh" . "\uEA85")                               ; nf-cod-terminal
    ("bash" . "\uEBCA")                              ; nf-cod-terminal_bash
    ("fish" . "\U000F023A")                          ; nf-md-fish
    ("tmux" . "\uEBC8")                              ; nf-cod-terminal_tmux
    ("nvim" . "\uE6AE")                              ; nf-custom-neovim
    ("vim" . "\uE62B")                               ; nf-custom-vim
    ("emacs" . "\uE632"))                            ; nf-custom-emacs
  "The icon at the left of a row of the sidebar of terminals, by program.
A program is named as the row names it: the app that reports its status,
such as \"claude-code\", else the file name of the program in the
terminal's foreground.  The icon is a string.  It is used only when
every frame that shows the sidebar draws it as meant: each of its
characters has a font there, and a private-use character, as an icon
font's are, a font that `portal-terminal-sidebar-icon-fonts' matches.
A program whose icon is not used, or that has none, has its initial in
the icon's place and its name at the right of its row.  The icons here
are Nerd Fonts': Claude's and OpenAI's came with 3.5."
  :type '(alist :key-type string :value-type string)
  :group 'portal-terminal)

(defcustom portal-terminal-sidebar-program-faces
  '(("claude" . (:foreground "#D97757"))
    ("claude-code" . (:foreground "#D97757"))
    ("codex" . (:foreground "#10A37F"))
    ("copilot" . (:foreground "#8A50D8"))
    ("antigravity" . (:foreground "#4285F4"))
    ("agy" . (:foreground "#4285F4"))
    ("tmux" . (:foreground "#1BB91F"))
    ("nvim" . (:foreground "#57A143"))
    ("vim" . (:foreground "#019733"))
    ("emacs" . (:foreground "#7F5AB6")))
  "The face of a program's icon in the sidebar, by program.
Each value is a face name or a face attribute plist such as
\(:foreground \"#D97757\").  Programs not listed, or mapped to nil, use
the default face.  Only applied when the program is drawn with an icon
from `portal-terminal-sidebar-program-icons'; fallback initials keep
`portal-terminal-sidebar-program'."
  :type '(alist :key-type string
                :value-type (choice (const :tag "Default" nil)
                                    face
                                    (plist :tag "Face attributes"
                                           :key-type symbol :value-type sexp)))
  :group 'portal-terminal)

(defcustom portal-terminal-sidebar-icon-fonts "Nerd Font\\| NF[MP]?-"
  "Regexp matching the names of the fonts whose private-use characters are icons.
Matched, with case, against the name of the font that draws a character
of `portal-terminal-sidebar-program-icons', as `face-font' gives it.
Any font may draw a private-use character, as something else: only a
font this matches is taken to draw the icon meant.  The default matches
the Nerd Fonts' names."
  :type 'regexp
  :group 'portal-terminal)

(defcustom portal-terminal-sidebar-evil-keys t
  "Non-nil starts the sidebar in Evil's normal state with keys for it.
Set it before Evil or this file loads; nil leaves Evil untouched."
  :type 'boolean
  :group 'portal-terminal)

(defcustom portal-terminal-sidebar-mode-line t
  "Non-nil shows a mode line at the bottom of the sidebar of terminals.
The mode line shows the count of terminals in each status on the left
and the total number of terminals in the sidebar on the right.  When
`doom-modeline-mode' is active, it uses a `doom-modeline' layout with
its `bar' segment so its height aligns with the main window's mode
line.  Set to nil to hide the sidebar's mode line."
  :type 'boolean
  :set (lambda (symbol value)
         (set-default symbol value)
         (when (fboundp 'portal-terminal-sidebar--apply-mode-line)
           (portal-terminal-sidebar--apply-mode-line)))
  :group 'portal-terminal)

(when (fboundp 'define-fringe-bitmap)
  (define-fringe-bitmap 'portal-terminal-sidebar-current-bar
    [224] nil nil '(center repeated)))

;;; The entries

(defcustom portal-terminal-sidebar-entries-function #'portal-terminal-sidebar-default-entries
  "The function that returns the sidebar's whole content, in order.
It takes no argument, and returns a list of entries.  An entry is a
terminal's buffer, which is a row, or a group, (KEY HEADING . ENTRIES):
a heading, with ENTRIES, a list of entries again, under it.  So a
nested group, an empty one and a terminal under no heading are all the
one shape.  KEY is anything but nil or a buffer, compared with `equal',
and unique among its siblings; with the keys of the groups above it,
from the top down, it is the group's path, which names it from one draw
to the next: a fold, and point on its heading, go by it.

HEADING is a plist.  `:label' is the heading's text, a string, its faces
kept.  `:folded', non-nil, starts the group folded: its entries left
out, its heading ending with how many terminals it has and the mark of
the most urgent.  Once `portal-terminal-sidebar-toggle-fold' has folded
or opened a group, it stays so whatever `:folded' says, until Emacs
ends; until then, it is as `:folded' says at each draw.  `:fixed',
non-nil, makes the heading a title, which neither folds nor takes a
click, and `:cut' `start' cuts a label too long for the sidebar at its
start, keeping its end.

The sidebar is drawn afresh when Portal sees a change, as its Rex
sessions and its terminals change; a function that reads something
else calls `portal-terminal-sidebar-refresh' when that changes.  It must
not call `portal-terminal-sidebar-buffers' without an argument, which
calls it.  When it signals, or returns what is not an entry, the
sidebar says so in place of what it could not draw.  The default,
`portal-terminal-sidebar-default-entries', groups the blocks of Rex by
session."
  :type 'function
  :group 'portal-terminal)

(defun portal-terminal-sidebar-default-entries ()
  "Return the sidebar's entries as Portal groups them.
Each Rex session is a group, (session . ID) its key, its blocks under it
in the order they were made, and the sessions in the order their server
holds them, empty ones included.  With more than one server connected,
each server's sessions are under a title, (server . SOCKET) its key,
the servers oldest first; a connection that has not had its sessions
yet has none.  Portal's own terminals, whose programs Emacs runs,
follow in the order they were made.  Quick terminals are left out."
  (let ((servers (cl-loop for connection in portal-rex--connections
                          when (portal-rex-connection-sessions connection)
                          collect (cons connection (portal-terminal-sidebar--sessions connection)))))
    (append (if (cdr servers)
                (cl-loop for (connection . sessions) in servers
                         collect `((server . ,(portal-rex-connection-socket connection))
                                   (:label ,(propertize (portal-rex--named connection)
                                                        'face 'portal-terminal-sidebar-server)
                                    :fixed t :cut start)
                                   ,@sessions))
              (cdar servers))
            (cl-remove-if (lambda (buffer) (buffer-local-value 'portal-rex-block-connection buffer))
                          (portal-terminal-buffers)))))

(defun portal-terminal-sidebar--sessions (connection)
  "Return CONNECTION's sessions as groups of the sidebar, in its order."
  (cl-loop for session across (portal-rex-connection-sessions connection)
           for id = (plist-get session :session_id)
           for label = (plist-get session :label)
           for blocks = (portal-terminal-sidebar--blocks connection id)
           collect `((session . ,id)
                     (:label ,(propertize (if (and label (not (string-empty-p label))) label id)
                                          'face (if blocks
                                                    'portal-terminal-sidebar-session
                                                  'portal-terminal-sidebar-empty-session)))
                     ,@blocks)))

(defun portal-terminal-sidebar--blocks (connection session-id)
  "Return the buffers of CONNECTION's blocks in SESSION-ID, oldest first."
  (sort (portal-rex-buffers connection session-id)
        :key (lambda (buffer) (or (buffer-local-value 'portal-terminal--elsewhere buffer) 0))))

(defun portal-terminal-sidebar--entries ()
  "Return (ENTRIES . PROBLEM), from `portal-terminal-sidebar-entries-function'.
PROBLEM is nil, or says why there are no entries: the function signaled,
or gave what is not a list."
  (condition-case err
      (let ((entries (funcall portal-terminal-sidebar-entries-function)))
        (if (proper-list-p entries)
            (list entries)
          (cons nil (format "Not a list of entries: %s" (portal-terminal-sidebar--printed entries)))))
    (error (cons nil (format "Entries function: %s" (error-message-string err))))))

(defun portal-terminal-sidebar--printed (value)
  "Return VALUE printed short, for saying what was wrong with it."
  (let ((print-length 4) (print-level 2))
    (truncate-string-to-width (format "%S" value) 60 nil nil t)))

(defun portal-terminal-sidebar--kind (entry)
  "Return what ENTRY is: `terminal', `group', or a string saying it is neither."
  (cond ((and (bufferp entry) (portal-terminal--p entry)) 'terminal)
        ((bufferp entry) (if (buffer-live-p entry)
                             (format "Not a terminal: %s" (buffer-name entry))
                           "A killed buffer"))
        ((and (consp entry) (car entry) (not (bufferp (car entry)))
              (consp (cdr entry)) (plistp (cadr entry))
              (stringp (plist-get (cadr entry) :label))
              (proper-list-p (cddr entry)))
         'group)
        (t (format "Not an entry: %s" (portal-terminal-sidebar--printed entry)))))

(cl-defun portal-terminal-sidebar-buffers (&optional (entries nil given))
  "Return the terminals' buffers in the sidebar's order, folded or not.
They are the terminals of ENTRIES, in order, or when ENTRIES is not
given, of what `portal-terminal-sidebar-entries-function' returns.
`portal-terminal-next', `-previous' and `-select-index' walk them.
What is no entry is left out; when the function signals, so does this."
  (unless given
    (pcase-let ((`(,value . ,problem) (portal-terminal-sidebar--entries)))
      (when problem (error "%s" problem))
      (setq entries value)))
  (let (terminals)
    (dolist (entry entries)
      (pcase (portal-terminal-sidebar--kind entry)
        ('terminal (push entry terminals))
        ('group (setq terminals (append (reverse (portal-terminal-sidebar-buffers (cddr entry)))
                                        terminals)))))
    (nreverse terminals)))

;;; Drawing

(defvar portal-terminal-sidebar--folded nil
  "The groups folded or opened by hand in the sidebar, as (PATH . STATE).
PATH is a group's path and STATE `folded' or `unfolded': it wins over
the group's `:folded', which says how a group not here is drawn.")

(defvar-local portal-terminal-sidebar--drawn nil
  "The terminals there were when the sidebar was last drawn, folded ones too.
Each is (BUFFER NAME ROW PROJECT DIRECTORY PROGRAM): its buffer's name,
the parts of its row, nil for a terminal not listed, and its project,
directory and program then.")

(defvar-local portal-terminal-sidebar--mode-line-stats nil
  "The status and terminal counts shown in the sidebar's mode line.
A plist of `:total', `:blocked', `:error', `:error-unseen', `:done',
`:done-unseen' and `:working', updated when the sidebar draws.")

(defvar-local portal-terminal-sidebar--hidden nil
  "The terminals folded away when the sidebar was last drawn.
Each is (BUFFER . PATH), PATH that of the heading that hides it.")

(defvar portal-terminal-sidebar--usable-icons nil
  "The icons the sidebar was last drawn with.
They are as `portal-terminal-sidebar--icons' gives them, and
`portal-terminal-sidebar-default-row' takes a program's icon from them.")

(defvar-local portal-terminal-sidebar--drawn-width nil
  "The width, in columns, the sidebar's text was last drawn to.")

(defvar-local portal-terminal-sidebar--drawn-frames nil
  "The frames with a window showing the sidebar when it was last drawn.
Its icons are the ones each of them draws.")

(defvar portal-terminal-sidebar--drawn-at 0
  "When the sidebar was last drawn, as `float-time' gives it.")

(defvar portal-terminal-sidebar--missed nil
  "Non-nil when the sidebar was not drawn for a change, as no window showed it.
A window that shows it again draws it, such as one of a tab restored.")

(defvar-local portal-terminal-sidebar--overlay nil
  "The overlay that styles the row of the terminal in use.")

(defvar-local portal-terminal-sidebar--bar-overlays nil
  "The overlays drawing the left-edge bar on each line of the terminal in use.")

(defvar-local portal-terminal-sidebar--cursor-overlay nil
  "The overlay highlighting the clickable item at point while selected.")

(defvar-local portal-terminal-sidebar--preview nil
  "State of an active preview while the sidebar is selected, or nil.
When non-nil, a plist (:window WINDOW :buffer BUFFER :point POS
:start START :hscroll HSCROLL :shown BUFFER-OR-NIL).")

(defun portal-terminal-sidebar--program (buffer)
  "Return what names the program of terminal BUFFER on its row, or nil.
That is the app its status reports, else the name of the program
in its foreground."
  (let ((program (buffer-local-value 'portal-terminal--program buffer)))
    (or (plist-get (buffer-local-value 'portal-terminal--status buffer) :app)
        (portal-terminal--program-name program))))

(defun portal-terminal-sidebar--icons (frames)
  "Return the icons every frame of FRAMES draws as meant.
They are the entries of `portal-terminal-sidebar-program-icons' whose
every character has a font on each frame, a private-use one a font that
`portal-terminal-sidebar-icon-fonts' matches.  The sidebar is one
buffer, the same text on every frame that shows it."
  (let ((case-fold-search nil))
    (seq-filter
     (lambda (entry)
       (and (not (string-empty-p (cdr entry)))
            (seq-every-p
             (lambda (char)
               (seq-every-p
                (lambda (frame)
                  (when-let* ((font (face-font 'default frame char)))
                    (or (not (eq (get-char-code-property char 'general-category) 'Co))
                        (string-match-p portal-terminal-sidebar-icon-fonts font))))
                frames))
             (cdr entry))))
     portal-terminal-sidebar-program-icons)))

(defun portal-terminal-sidebar--frames ()
  "Return the frames with a window showing the sidebar, the current buffer."
  (delete-dups (mapcar #'window-frame (get-buffer-window-list nil 'nomini t))))

(defconst portal-terminal-sidebar--block-default-label
  "\\`\\(?:shell\\|Block [0-9a-f]\\{8\\}\\)?\\'"
  "What a block's label is when nobody named it.
Rex labels a new block `shell', and one whose label was cleared `Block'
and the last eight hex digits of its ID.")

(defun portal-terminal-sidebar--named-p (buffer)
  "Return non-nil if terminal BUFFER has a name someone gave it.
A block has when its label is not one Rex gives by default; a terminal
of Portal's own, when its buffer's name is not the one Portal gave it."
  (if (buffer-local-value 'portal-rex-block-connection buffer)
      (let ((label (buffer-local-value 'portal-rex--block-label buffer))
            (case-fold-search nil))
        (not (or (null label)
                 (string-match-p portal-terminal-sidebar--block-default-label label))))
    (not (equal (buffer-name buffer)
                (buffer-local-value 'portal-terminal--named-by-portal buffer)))))

(defun portal-terminal-sidebar--title (buffer)
  "Return the title terminal BUFFER's program set, on one line, or nil."
  (when-let* ((title (buffer-local-value 'portal-terminal--title buffer))
              (line (string-trim (replace-regexp-in-string "[[:cntrl:]]+" " " title)))
              ((not (string-empty-p line))))
    line))

(defun portal-terminal-sidebar--label (buffer)
  "Return the name of terminal BUFFER's row.
The name someone gave it, a block's label or its buffer's; without one,
the title its program set; without that, the name it was given by
default.  A buffer's name is shown without its asterisks."
  (let ((label (buffer-local-value 'portal-rex--block-label buffer)))
    (or (and (not (portal-terminal-sidebar--named-p buffer))
             (portal-terminal-sidebar--title buffer))
        (if (and label (not (string-empty-p label)))
            label
          (replace-regexp-in-string "\\`\\*\\|\\*\\(<[0-9]+>\\)?\\'" "\\1" (buffer-name buffer))))))


(defun portal-terminal-sidebar--mark (status)
  "Return STATUS's mark in its face, padded to the width of every mark.
Without a status or a mark for it, spaces."
  (let* ((width (apply #'max 1 (mapcar (lambda (entry) (string-width (cdr entry)))
                                       portal-terminal-status-marks)))
         (mark (and status (alist-get (plist-get status :state) portal-terminal-status-marks))))
    (concat (and mark (propertize mark 'face (portal-terminal--status-face status)))
            (make-string (- width (if mark (string-width mark) 0)) ?\s))))

(defun portal-terminal-sidebar--urgent (buffers)
  "Return the most urgent status of BUFFERS' terminals, or nil."
  (car (sort (delq nil (mapcar (lambda (buffer) (buffer-local-value 'portal-terminal--status buffer))
                               buffers))
             :key (lambda (status)
                    (cl-position (plist-get status :state) portal-rex--states :key #'cdr)))))

(defun portal-terminal-sidebar--line (prefix text face right width &optional end start)
  "Return a line WIDTH columns wide: PREFIX, TEXT, then RIGHT and END.
TEXT is in FACE when it is non-nil, and keeps its own faces otherwise.
With START non-nil, a TEXT too long is cut at its start, not its end.
RIGHT and END, a space between them, end at the right, and TEXT is cut
short to leave them room.  A blank END is the place of a status's mark
without one: RIGHT ends the line then, the place kept before it, so TEXT
is cut the same with a mark and without.  On a line too narrow for all
three, RIGHT is left out; END never is.  A line is padded with spaces to
WIDTH so hover and clicks span the full row."
  (let* ((room (lambda (tail)
                 (- width (string-width prefix) (if tail (1+ (string-width tail)) 0))))
         (tail (cond ((not (and right end)) (or right end))
                     ((string-blank-p end) (concat end " " right))
                     (t (concat right " " end)))))
    (when (and right (< (funcall room tail) 6))
      (setq tail end))
    (let* ((text (portal-terminal-sidebar--cut (if face (propertize text 'face face) text)
                                               (max (funcall room tail) 1) start))
           (pad (max 0 (- width (string-width prefix) (string-width text)
                          (if tail (string-width tail) 0)))))
      (concat prefix text
              (when (> pad 0) (make-string pad ?\s))
              tail))))

(defun portal-terminal-sidebar--cut (text width &optional start)
  "Return TEXT cut to WIDTH columns, an ellipsis at its end in the face before it.
With START non-nil, it is cut at its start instead, the ellipsis first:
a server is told apart by the end of its socket's name."
  (cond ((<= (string-width text) width) text)
        (start
         (let* ((ellipsis (truncate-string-ellipsis))
                (room (- width (string-width ellipsis)))
                (start (length text)))
           (while (and (> start 0) (<= (string-width text (1- start)) room))
             (cl-decf start))
           (concat (propertize ellipsis 'face (get-text-property (min start (1- (length text)))
                                                                 'face text))
                   (substring text start))))
        (t
         (let* ((cut (truncate-string-to-width text width nil nil t))
                (ellipsis (length (truncate-string-ellipsis)))
                (before (- (length cut) ellipsis 1)))
           (when (>= before 0)
             (put-text-property (1+ before) (length cut)
                                'face (get-text-property before 'face cut) cut))
           cut))))

(defun portal-terminal-sidebar--insert (lines clickable &rest properties)
  "Insert LINES, each followed by a newline, with PROPERTIES on all of them.
When CLICKABLE is non-nil, put `mouse-face' on the item up to, but not
including, its final newline so consecutive items hover separately."
  (let ((start (point)))
    (dolist (line lines)
      (insert line "\n"))
    (add-text-properties start (point) properties)
    (when clickable
      (put-text-property start (1- (point)) 'mouse-face 'portal-terminal-sidebar-hover))))

;;; A row

(defcustom portal-terminal-sidebar-row-function #'portal-terminal-sidebar-default-row
  "The function that returns what a terminal's row in the sidebar says.
It is called with the terminal's buffer, and returns a plist of the
row's parts, each a string, its faces kept, or nil: `:icon', in a column
at the left as wide as the widest icon; `:label'; `:note', at the right,
left out on a row too narrow for it; `:mark', at the right end, never
left out; `:detail', a second line, under the label; and
`:detail-note', at the right of the second line, under the mark, left
out first on a line too narrow for it.  The row is
drawn afresh when Portal sees a change, as when a terminal's status or
program changes, and when the function gives other parts for a terminal
that has changed; one that shows what changes alone, as the time does,
calls `portal-terminal-sidebar-refresh'.  When it signals, or returns
what is not such a plist, the row says so on its second line.  The
default, `portal-terminal-sidebar-default-row', is the one to call to
change one part."
  :type 'function
  :group 'portal-terminal)

(defconst portal-terminal-sidebar--parts '(:icon :label :note :mark :detail :detail-note)
  "The parts of a row.")

(defun portal-terminal-sidebar-default-row (buffer)
  "Return the parts of terminal BUFFER's row as Portal draws it.
`:icon' is its program's icon, when every frame that shows the sidebar
draws it, else the program's initial; `:label' the name someone gave the
terminal, a block's label or its buffer's, else its title, else the name
it was given by default; `:note' the program's name when it has no icon;
`:mark' the mark of its status, spaces without one, so a label is cut
the same as a status comes and goes; and `:detail', for a blocked or failed
terminal, what its program said.  See `portal-terminal-sidebar-row-function'."
  (let* ((status (buffer-local-value 'portal-terminal--status buffer))
         (state (plist-get status :state))
         (program (portal-terminal-sidebar--program buffer))
         (icon (and program (cdr (assoc program portal-terminal-sidebar--usable-icons))))
         (icon-face (and icon (cdr (assoc program portal-terminal-sidebar-program-faces))))
         (label (portal-terminal-sidebar--label buffer))
         (faces (delq nil (list (and (eq state 'working) 'portal-terminal-sidebar-working)
                                (and (not (buffer-local-value 'portal-rex-block-connection buffer))
                                     'portal-terminal-sidebar-terminal)))))
    (list :icon (cond ((and icon icon-face) (propertize icon 'face icon-face))
                      (icon)
                      (program (propertize (upcase (truncate-string-to-width program 1))
                                           'face 'portal-terminal-sidebar-program)))
          :label (if faces (propertize label 'face (if (cdr faces) faces (car faces))) label)
          :note (and program (not icon) (propertize program 'face 'portal-terminal-sidebar-program))
          :mark (portal-terminal-sidebar--mark status)
          :detail (and (memq state '(blocked error))
                       (propertize (or (plist-get status :message)
                                       (portal-terminal--status-word status))
                                   'face (portal-terminal--status-face status))))))

(defun portal-terminal-sidebar--row (buffer)
  "Return the parts of terminal BUFFER's row, from its row function.
That is `portal-terminal-sidebar-row-function'.
When the function signals, or gives what is not a row, they say so:
BUFFER's label, and on the second line what went wrong."
  (let* ((problem nil)
         (row (condition-case err
                  (funcall portal-terminal-sidebar-row-function buffer)
                (error (setq problem (error-message-string err))))))
    (unless problem
      (setq problem
            (if (not (plistp row))
                (format "Not a row: %s" (portal-terminal-sidebar--printed row))
              (cl-loop for part in portal-terminal-sidebar--parts
                       for value = (plist-get row part)
                       thereis (and value (not (stringp value))
                                    (format "%s is not a string: %s"
                                            part (portal-terminal-sidebar--printed value)))))))
    (if problem
        (list :label (portal-terminal-sidebar--label buffer)
              :detail (propertize (concat "Row function: " problem) 'face 'error))
      (cl-loop for part in portal-terminal-sidebar--parts
               nconc (list part (plist-get row part))))))

(defun portal-terminal-sidebar--insert-row (buffer row indent icon-width width path)
  "Insert the row of terminal BUFFER, whose parts are ROW.
INDENT comes before its icon, which is padded to ICON-WIDTH columns, and
it is WIDTH columns wide.  PATH is that of the group it is in."
  (let* ((icon (truncate-string-to-width (or (plist-get row :icon) "") icon-width))
         (prefix (concat indent icon (make-string (- icon-width (string-width icon)) ?\s) "  "))
         (detail (plist-get row :detail))
         (detail-note (plist-get row :detail-note))
         (lines (list (portal-terminal-sidebar--line
                       prefix (or (plist-get row :label) "") nil
                       (plist-get row :note) width (plist-get row :mark)))))
    (when (or detail detail-note)
      (setq lines (append lines (list (portal-terminal-sidebar--line
                                       (make-string (string-width prefix) ?\s)
                                       (string-replace "\n" " " (or detail "")) nil
                                       detail-note width)))))
    (portal-terminal-sidebar--insert
     lines t
     'portal-terminal-sidebar-item buffer
     'portal-terminal-sidebar-path path)))

(defun portal-terminal-sidebar--insert-heading (key heading path terminals folded indent width)
  "Insert the heading of the group KEY, whose plist is HEADING and path PATH.
TERMINALS are the terminals under it, and FOLDED is non-nil when its
entries are left out: then it ends with how many terminals there are
and the mark of the most urgent, where a row's mark is.  INDENT comes
before it, and it is WIDTH columns wide."
  (let ((fixed (plist-get heading :fixed)))
    (portal-terminal-sidebar--insert
     (list (portal-terminal-sidebar--line
            indent (plist-get heading :label) nil
            (and folded (propertize (number-to-string (length terminals))
                                    'face 'portal-terminal-sidebar-program))
            width
            (and folded (portal-terminal-sidebar--mark
                         (portal-terminal-sidebar--urgent terminals)))
            (eq (plist-get heading :cut) 'start)))
     (not fixed)
     'portal-terminal-sidebar-item key
     'portal-terminal-sidebar-heading (cond (fixed 'fixed) (folded 'folded) (t 'open))
     'portal-terminal-sidebar-path path
     'portal-terminal-sidebar-first (car terminals))))

(defun portal-terminal-sidebar--insert-problem (indent text width)
  "Insert a line saying TEXT, what went wrong, WIDTH columns wide.
INDENT comes before it."
  (portal-terminal-sidebar--insert
   (list (portal-terminal-sidebar--line indent (string-replace "\n" " " text) 'error nil width))
   nil 'help-echo text))

(defun portal-terminal-sidebar--folded-p (path heading children)
  "Return non-nil when the group at PATH, HEADING its plist, is drawn folded.
A fold toggled by hand wins; until there is one, HEADING's `:folded'
says.  A title never folds, nor does a group with nothing under it."
  (and children
       (not (plist-get heading :fixed))
       (pcase (alist-get path portal-terminal-sidebar--folded nil nil #'equal)
         ('folded t)
         ('unfolded nil)
         (_ (plist-get heading :folded)))
       t))

(defun portal-terminal-sidebar--insert-entries (entries depth path hidden rows icon-width width)
  "Insert ENTRIES, DEPTH groups deep, in the group whose path is PATH.
PATH is the keys of the groups they are in, from the top down.  HIDDEN
is the path of a folded heading they are under, or nil: then nothing is
inserted, and their terminals are noted as hidden by it.  ROWS are the
terminals' rows, (BUFFER . PARTS); ICON-WIDTH the width of the icons'
column and WIDTH that of a line."
  (let ((row-indent (make-string (max 1 (* 2 depth)) ?\s))
        keys)
    (dolist (entry entries)
      (pcase (portal-terminal-sidebar--kind entry)
        ('terminal
         (if hidden
             (push (cons entry hidden) portal-terminal-sidebar--hidden)
           (portal-terminal-sidebar--insert-row
            entry (cdr (assq entry rows)) row-indent icon-width width path)))
        ('group
         (pcase-let* ((`(,key ,heading . ,children) entry)
                      (path (append path (list key)))
                      (folded (portal-terminal-sidebar--folded-p path heading children)))
           (cond ((member key keys)
                  (unless hidden
                    (portal-terminal-sidebar--insert-problem
                     row-indent (format "Another group with the key %s"
                                        (portal-terminal-sidebar--printed key))
                     width)))
                 (t
                  (push key keys)
                  (unless hidden
                    (portal-terminal-sidebar--insert-heading
                     key heading path (portal-terminal-sidebar-buffers children) folded
                     (make-string (1+ (* 2 depth)) ?\s) width))
                  (portal-terminal-sidebar--insert-entries
                   children (1+ depth) path (or hidden (and folded path))
                   rows icon-width width)))))
        (problem
         (unless hidden
           (portal-terminal-sidebar--insert-problem row-indent problem width)))))))

(defun portal-terminal-sidebar--width ()
  "Return the width to draw the sidebar's text to, in columns.
That of the narrowest window showing it, less a column at the right."
  (let ((windows (get-buffer-window-list (current-buffer) 'nomini t)))
    (max 8 (1- (if windows
                   (apply #'min (mapcar #'window-max-chars-per-line windows))
                 (- portal-terminal-sidebar-width 2))))))

(defun portal-terminal-sidebar--draw ()
  "Draw the sidebar afresh in the current buffer."
  (let* ((inhibit-read-only t)
         (width (portal-terminal-sidebar--width))
         (frames (portal-terminal-sidebar--frames))
         (icons (setq portal-terminal-sidebar--usable-icons
                      (portal-terminal-sidebar--icons (or frames (list (selected-frame))))))
         (entries (portal-terminal-sidebar--entries))
         (rows (mapcar (lambda (buffer) (cons buffer (portal-terminal-sidebar--row buffer)))
                       (delete-dups (portal-terminal-sidebar-buffers (car entries)))))
         (icon-width (apply #'max 1 (append (mapcar (lambda (entry) (string-width (cdr entry))) icons)
                                            (mapcar (lambda (row)
                                                      (string-width (or (plist-get (cdr row) :icon) "")))
                                                    rows)))))
    (erase-buffer)
    (setq portal-terminal-sidebar--hidden nil)
    (when (cdr entries)
      (portal-terminal-sidebar--insert-problem " " (cdr entries) width))
    (portal-terminal-sidebar--insert-entries (car entries) 0 nil nil rows icon-width width)
    (when (bobp)
      (insert (propertize " No terminals\n" 'face 'shadow)))
    (setq portal-terminal-sidebar--drawn
          (mapcar (lambda (buffer)
                    (cons buffer (portal-terminal-sidebar--facts buffer (cdr (assq buffer rows)))))
                  (delete-dups (append (mapcar #'car rows) (portal-terminal-buffers))))
          portal-terminal-sidebar--mode-line-stats
          (portal-terminal-sidebar--stats (mapcar #'car rows))
          portal-terminal-sidebar--drawn-width width
          portal-terminal-sidebar--drawn-frames frames
          portal-terminal-sidebar--drawn-at (float-time)
          portal-terminal-sidebar--missed nil)
    (force-mode-line-update)))

(defun portal-terminal-sidebar--facts (buffer row)
  "Return what the sidebar notes of terminal BUFFER as it draws it, ROW its row.
That is (NAME ROW PROJECT DIRECTORY PROGRAM): a change to any of them,
a face of the row's too, draws the sidebar afresh.  The program is noted
for a terminal the entries left out, which they may list by it."
  (with-current-buffer buffer
    (list (buffer-name) row portal-terminal--project portal-terminal--directory
          portal-terminal--program)))

(defun portal-terminal-sidebar--find (item)
  "Return where ITEM's lines start in the sidebar, or nil."
  (let ((position (point-min)))
    (while (and position (< position (point-max))
                (not (equal (get-text-property position 'portal-terminal-sidebar-item) item)))
      (setq position (next-single-property-change position 'portal-terminal-sidebar-item)))
    (and position (< position (point-max)) position)))

(defun portal-terminal-sidebar--find-heading (path)
  "Return where the heading of the group whose path is PATH starts, or nil."
  (save-excursion
    (goto-char (point-min))
    (cl-loop until (eobp)
             when (and (get-text-property (point) 'portal-terminal-sidebar-heading)
                       (equal (get-text-property (point) 'portal-terminal-sidebar-path) path))
             return (point)
             do (forward-line 1))))

(defun portal-terminal-sidebar--find-item (item path)
  "Return where ITEM's lines start, or nil.
ITEM is a terminal's buffer, or the key of the heading at PATH."
  (cond ((bufferp item) (portal-terminal-sidebar--find item))
        (item (portal-terminal-sidebar--find-heading path))))

(defun portal-terminal-sidebar--place (position)
  "Return what POSITION is on, to find it again after a redraw.
That is (ITEM PATH OFFSET LINE COLUMN): the row or heading there, the
path of the heading or of the row's group, which of the item's lines it
is, the line's number and the column."
  (save-excursion
    (goto-char position)
    (let* ((item (get-text-property (line-beginning-position) 'portal-terminal-sidebar-item))
           (path (get-text-property (line-beginning-position) 'portal-terminal-sidebar-path))
           (start (portal-terminal-sidebar--find-item item path)))
      (list item path
            (if start (1- (count-lines start (line-end-position))) 0)
            (line-number-at-pos)
            (current-column)))))

(defun portal-terminal-sidebar--go-to (place)
  "Move to PLACE, as `portal-terminal-sidebar--place' gave it, and return point.
An item folded away gives the heading that hides it, and an item gone
the line of the same number."
  (pcase-let* ((`(,item ,path ,offset ,line ,column) place)
               (start (or (portal-terminal-sidebar--find-item item path)
                          (cl-loop for end downfrom (length path) to 1
                                   thereis (portal-terminal-sidebar--find-heading
                                            (seq-take path end))))))
    (if (not start)
        (progn (goto-char (point-min))
               (forward-line (1- line)))
      (goto-char start)
      (when (equal (get-text-property start 'portal-terminal-sidebar-item) item)
        (dotimes (_ offset)
          (when (equal (get-text-property (line-beginning-position 2) 'portal-terminal-sidebar-item)
                       item)
            (forward-line 1)))))
    (move-to-column column)
    (point)))

(defun portal-terminal-sidebar--refresh (&optional buffer)
  "Draw the sidebar in BUFFER, by default the current buffer, afresh.
Point stays on its row in each window that shows it."
  (with-current-buffer (or buffer (current-buffer))
    (let ((places (mapcar (lambda (window)
                            (cons window (portal-terminal-sidebar--place (window-point window))))
                          (get-buffer-window-list nil nil t)))
          (here (portal-terminal-sidebar--place (point))))
      (portal-terminal-sidebar--draw)
      (pcase-dolist (`(,window . ,place) places)
        (set-window-point window (portal-terminal-sidebar--go-to place)))
      (portal-terminal-sidebar--go-to here)
      (portal-terminal-sidebar--highlight)
      (portal-terminal-sidebar--highlight-cursor)
      (when (eq (window-buffer (portal-view--selected-pane)) (current-buffer))
        (portal-terminal-sidebar--preview-update)))))

;;; The terminal in use, cursor highlight and preview

(defun portal-terminal-sidebar--in-use ()
  "Return the buffer of the terminal in use, as the sidebar highlights it.
That of the selected window, or, while the sidebar is selected, of the
window used last (its original buffer while previewing)."
  (let ((window (portal-view--selected-pane))
        (sidebar (get-buffer portal-terminal-sidebar--name)))
    (if (and sidebar (eq (window-buffer window) sidebar))
        (let ((preview (buffer-local-value 'portal-terminal-sidebar--preview sidebar)))
          (if (and preview (buffer-live-p (plist-get preview :buffer)))
              (plist-get preview :buffer)
            (when-let* ((last (get-mru-window nil nil t)))
              (window-buffer last))))
      (and window (window-buffer window)))))

(defun portal-terminal-sidebar--fringe-p ()
  "Return non-nil when the sidebar can draw its bar in the left fringe."
  (and (fboundp 'fringe-bitmap-p)
       (fringe-bitmap-p 'portal-terminal-sidebar-current-bar)
       (let* ((window (get-buffer-window (current-buffer) t))
              (frame (if window (window-frame window) (selected-frame)))
              (width (or (and window (car (window-fringes window)))
                         (frame-parameter frame 'left-fringe))))
         (and (display-graphic-p frame)
              (or (null width) (> width 0))))))

(defun portal-terminal-sidebar--make-bars (start end)
  "Draw the left-edge indicator bar on every line from START to END."
  (let ((fringe (portal-terminal-sidebar--fringe-p))
        (pos start)
        bars)
    (save-excursion
      (while (< pos end)
        (goto-char pos)
        (if fringe
            (let ((ov (make-overlay pos pos)))
              (overlay-put ov 'before-string
                           (propertize " " 'display
                                       '(left-fringe portal-terminal-sidebar-current-bar
                                                     portal-terminal-sidebar-current-indicator)))
              (push ov bars))
          (when (eq (char-after pos) ?\s)
            (let ((ov (make-overlay pos (1+ pos))))
              (overlay-put ov 'display
                           (propertize "▎" 'face 'portal-terminal-sidebar-current-indicator))
              (overlay-put ov 'evaporate t)
              (push ov bars))))
        (forward-line 1)
        (setq pos (point))))
    (nreverse bars)))

(defun portal-terminal-sidebar--highlight ()
  "Mark the row of the terminal in use in the current buffer, the sidebar.
A row folded away marks the heading that hides it."
  (mapc #'delete-overlay portal-terminal-sidebar--bar-overlays)
  (setq portal-terminal-sidebar--bar-overlays nil)
  (let* ((buffer (portal-terminal-sidebar--in-use))
         (start (and buffer
                     (or (portal-terminal-sidebar--find buffer)
                         (when-let* ((path (alist-get buffer portal-terminal-sidebar--hidden)))
                           (portal-terminal-sidebar--find-heading path))))))
    (unless (overlayp portal-terminal-sidebar--overlay)
      (setq portal-terminal-sidebar--overlay (make-overlay (point-min) (point-min)))
      (overlay-put portal-terminal-sidebar--overlay 'face 'portal-terminal-sidebar-current)
      (overlay-put portal-terminal-sidebar--overlay 'priority -50))
    (if start
        (let ((end (or (next-single-property-change start 'portal-terminal-sidebar-item)
                       (point-max))))
          (move-overlay portal-terminal-sidebar--overlay start end)
          (setq portal-terminal-sidebar--bar-overlays
                (portal-terminal-sidebar--make-bars start end)))
      (delete-overlay portal-terminal-sidebar--overlay))))

(defun portal-terminal-sidebar--item-bounds (&optional position)
  "Return (START . END) of the clickable item at POSITION, or nil.
END stops before the item's final newline, matching its hover stretch."
  (save-excursion
    (when position (goto-char position))
    (let* ((pos (line-beginning-position))
           (item (and (< pos (point-max))
                      (get-text-property pos 'mouse-face)
                      (get-text-property pos 'portal-terminal-sidebar-item))))
      (when item
        (let* ((start (if (and (> pos (point-min))
                               (equal (get-text-property (1- pos) 'portal-terminal-sidebar-item)
                                      item))
                          (or (previous-single-property-change pos 'portal-terminal-sidebar-item)
                              (point-min))
                        pos))
               (end (or (next-single-property-change start 'portal-terminal-sidebar-item)
                        (point-max))))
          (when (> end start)
            (cons start (if (eq (char-before end) ?\n) (1- end) end))))))))

(defun portal-terminal-sidebar--highlight-cursor ()
  "Highlight the clickable item at point while the sidebar is selected."
  (unless (overlayp portal-terminal-sidebar--cursor-overlay)
    (setq portal-terminal-sidebar--cursor-overlay (make-overlay (point-min) (point-min)))
    (overlay-put portal-terminal-sidebar--cursor-overlay 'face 'portal-terminal-sidebar-cursor)
    (overlay-put portal-terminal-sidebar--cursor-overlay 'priority -25))
  (let* ((selected (portal-view--selected-pane))
         (bounds (and (window-live-p selected)
                      (eq (window-buffer selected) (current-buffer))
                      (portal-terminal-sidebar--item-bounds (window-point selected)))))
    (if bounds
        (progn
          (overlay-put portal-terminal-sidebar--cursor-overlay 'window selected)
          (move-overlay portal-terminal-sidebar--cursor-overlay (car bounds) (cdr bounds)))
      (delete-overlay portal-terminal-sidebar--cursor-overlay))))

(defun portal-terminal-sidebar--preview-target ()
  "Return the window the sidebar previews terminals in, or nil.
That is the window used last on this frame, if it is neither dedicated
nor a side window nor showing the sidebar."
  (let* ((sidebar (get-buffer portal-terminal-sidebar--name))
         (window (get-mru-window nil nil t)))
    (and window
         (not (eq (window-buffer window) sidebar))
         (not (window-dedicated-p window))
         (not (window-parameter window 'window-side))
         window)))

(defun portal-terminal-sidebar--preview-restore-window (preview)
  "Restore PREVIEW's window to its original buffer and scroll state.
Does nothing if the window is no longer showing PREVIEW's shown buffer."
  (let ((window (plist-get preview :window))
        (orig (plist-get preview :buffer))
        (shown (plist-get preview :shown)))
    (when (and shown (window-live-p window) (buffer-live-p orig)
               (eq (window-buffer window) shown))
      (set-window-buffer window orig)
      (set-window-start window (plist-get preview :start) t)
      (set-window-point window (plist-get preview :point))
      (set-window-hscroll window (plist-get preview :hscroll)))
    (plist-put preview :shown nil)))

(defun portal-terminal-sidebar--preview-restore ()
  "End any active preview in the sidebar and restore the original buffer."
  (when portal-terminal-sidebar--preview
    (let ((preview portal-terminal-sidebar--preview))
      (setq portal-terminal-sidebar--preview nil)
      (portal-terminal-sidebar--preview-restore-window preview))))

(defun portal-terminal-sidebar--preview-update ()
  "Preview the terminal at point in the main window, if preview is enabled.
Moving onto a heading or a terminal already shown in another window
restores the original buffer."
  (if (not portal-terminal-sidebar-preview)
      (portal-terminal-sidebar--preview-restore)
    (let ((selected (portal-view--selected-pane)))
      (when (and (window-live-p selected)
                 (eq (window-buffer selected) (current-buffer)))
        (unless (and portal-terminal-sidebar--preview
                     (window-live-p (plist-get portal-terminal-sidebar--preview :window)))
          (setq portal-terminal-sidebar--preview nil)
          (when-let* ((target (portal-terminal-sidebar--preview-target)))
            (setq portal-terminal-sidebar--preview
                  (list :window target
                        :buffer (window-buffer target)
                        :point (window-point target)
                        :start (window-start target)
                        :hscroll (window-hscroll target)
                        :shown nil))))
        (when-let* ((preview portal-terminal-sidebar--preview)
                    (target (plist-get preview :window))
                    ((window-live-p target)))
          (let* ((orig (plist-get preview :buffer))
                 (item (save-excursion
                         (goto-char (window-point selected))
                         (portal-terminal-sidebar--at 'portal-terminal-sidebar-item)))
                 (buffer (and (bufferp item) (portal-terminal-metadata item) item))
                 (existing (and buffer (get-buffer-window buffer t))))
            (if (and buffer
                     (not (eq buffer orig))
                     (or (null existing) (eq existing target)))
                (progn
                  (unless (eq (window-buffer target) buffer)
                    (set-window-buffer target buffer))
                  (plist-put preview :shown buffer))
              (portal-terminal-sidebar--preview-restore-window preview))))))))

(defun portal-terminal-sidebar--post-command ()
  "Update the cursor highlight and preview after a command in the sidebar."
  (portal-terminal-sidebar--highlight-cursor)
  (portal-terminal-sidebar--preview-update))

(defun portal-terminal-sidebar--selection-changed (&rest _)
  "Move the sidebar's highlights and end preview when leaving the sidebar.
On `window-selection-change-functions' while the sidebar's buffer lives.
Preview updates run from `post-command-hook', not here: changing a
window's buffer inside `window-selection-change-functions' skips
`window-buffer-change-functions', which Rex uses to show a block's view,
and would also preview while a mouse click is held down."
  (when-let* ((sidebar (get-buffer portal-terminal-sidebar--name)))
    (with-current-buffer sidebar
      (unless (eq (window-buffer (portal-view--selected-pane)) sidebar)
        (portal-terminal-sidebar--preview-restore))
      (portal-terminal-sidebar--highlight)
      (portal-terminal-sidebar--highlight-cursor))))

(defun portal-terminal-sidebar--windows-changed (&rest _)
  "Follow windows that changed buffers, or came, as a tab's do when it is restored.
The highlight moves to the terminal now in use.  A sidebar shown again
after missing a change is drawn afresh, and so is one that other frames
show than when it was drawn: its icons are those each of them draws.  On
`window-buffer-change-functions' while the sidebar's buffer lives."
  (portal-terminal-sidebar--selection-changed)
  (when (or portal-terminal-sidebar--missed
            (when-let* ((sidebar (get-buffer portal-terminal-sidebar--name)))
              (with-current-buffer sidebar
                (cl-set-exclusive-or (portal-terminal-sidebar--frames)
                                     portal-terminal-sidebar--drawn-frames))))
    (portal-terminal-sidebar--schedule)))

;;; When it is drawn

(defvar portal-terminal-sidebar--timer nil
  "The timer that will draw the sidebar afresh, or nil.")

(defun portal-terminal-sidebar--schedule (&rest _)
  "Draw the sidebar afresh soon, if a window shows it.
It is drawn at most once in a tenth of a second.  With no window showing
it, it is drawn once one does."
  (when-let* ((sidebar (get-buffer portal-terminal-sidebar--name))
              ((not (timerp portal-terminal-sidebar--timer))))
    (if (not (get-buffer-window sidebar t))
        (setq portal-terminal-sidebar--missed t)
      (setq portal-terminal-sidebar--timer
            (run-at-time (max 0 (- (+ portal-terminal-sidebar--drawn-at 0.1) (float-time)))
                         nil #'portal-terminal-sidebar--redraw)))))

(defun portal-terminal-sidebar--redraw ()
  "Draw the sidebar afresh if a window still shows it."
  (setq portal-terminal-sidebar--timer nil)
  (when-let* ((sidebar (get-buffer portal-terminal-sidebar--name)))
    (if (get-buffer-window sidebar t)
        (portal-terminal-sidebar--refresh sidebar)
      (setq portal-terminal-sidebar--missed t))))

(defun portal-terminal-sidebar--drawn-entry (buffer)
  "Return BUFFER's entry in what the sidebar was last drawn with, or nil."
  (when-let* ((sidebar (get-buffer portal-terminal-sidebar--name)))
    (assq buffer (buffer-local-value 'portal-terminal-sidebar--drawn sidebar))))

(defun portal-terminal-sidebar-refresh (&rest _)
  "Draw the sidebar afresh soon, as a change Portal follows does.
For a sidebar whose entries or rows show what Portal does not follow,
such as the time: call it when that changes, from a timer or a hook.
It is drawn at most once in a tenth of a second, and only while a
window shows it; hidden, it is drawn when it is shown again."
  (portal-terminal-sidebar--schedule))

(defun portal-terminal-sidebar--terminal-changed (_state)
  "Draw the sidebar afresh if this terminal is new to it or its row changed.
So it does for a new project, directory or program, which its entries
may group or choose by.  On `portal-terminal--changed-functions', which
also runs as a terminal starts."
  (unless portal-terminal--quick-root
    (let ((entry (portal-terminal-sidebar--drawn-entry (current-buffer))))
      (unless (and entry
                   (equal-including-properties (cdr entry)
                          (portal-terminal-sidebar--facts
                           (current-buffer)
                           (and (nth 2 entry) (portal-terminal-sidebar--row (current-buffer))))))
        (portal-terminal-sidebar--schedule)))))

(defun portal-terminal-sidebar--view-closed ()
  "Draw the sidebar afresh if this buffer's view was a terminal it lists.
On `portal-view-close-hook': a terminal of Portal's own has ended, or a
block's program is not known any more."
  (when (portal-terminal-sidebar--drawn-entry (current-buffer))
    (portal-terminal-sidebar--schedule)))

(defun portal-terminal-sidebar--buffers-changed ()
  "Draw the sidebar afresh if a terminal it lists was renamed or killed.
On `buffer-list-update-hook'."
  (when-let* ((sidebar (get-buffer portal-terminal-sidebar--name)))
    (when (cl-some (lambda (entry) (not (equal (buffer-name (car entry)) (nth 1 entry))))
                   (buffer-local-value 'portal-terminal-sidebar--drawn sidebar))
      (portal-terminal-sidebar--schedule))))

(defun portal-terminal-sidebar--resized (window)
  "Keep the width WINDOW, a window showing the sidebar, has now.
A side window's width becomes `portal-terminal-sidebar-width', and is
preserved again: a resize does not update a preserved width, nor does
`enlarge-window' leave it preserved.  The text is drawn afresh for a
new width.  On the sidebar's `window-size-change-functions'."
  (when (window-parameter window 'window-side)
    (setq portal-terminal-sidebar-width (window-total-width window))
    (window-preserve-size window t t))
  (with-current-buffer (window-buffer window)
    (unless (eql (portal-terminal-sidebar--width) portal-terminal-sidebar--drawn-width)
      (portal-terminal-sidebar--schedule))))

(defconst portal-terminal-sidebar--hooks
  '((portal-rex-status-functions . portal-terminal-sidebar--schedule)
    (portal-rex-sessions-changed-functions . portal-terminal-sidebar--schedule)
    (portal-terminal--changed-functions . portal-terminal-sidebar--terminal-changed)
    (portal-view-close-hook . portal-terminal-sidebar--view-closed)
    (buffer-list-update-hook . portal-terminal-sidebar--buffers-changed)
    (window-selection-change-functions . portal-terminal-sidebar--selection-changed)
    (window-buffer-change-functions . portal-terminal-sidebar--windows-changed))
  "The hooks the sidebar follows while its buffer lives, and its function on each.")

(defun portal-terminal-sidebar--follow (install)
  "INSTALL the sidebar's functions on the hooks it follows, or remove them."
  (pcase-dolist (`(,hook . ,function) portal-terminal-sidebar--hooks)
    (if install
        (add-hook hook function (when (eq hook 'window-selection-change-functions) -10))
      (remove-hook hook function))))

(defun portal-terminal-sidebar--stop ()
  "Follow nothing more, as the sidebar's buffer goes or changes its mode.
On its `kill-buffer-hook' and `change-major-mode-hook'."
  (portal-terminal-sidebar--preview-restore)
  (when (timerp portal-terminal-sidebar--timer)
    (cancel-timer portal-terminal-sidebar--timer))
  (setq portal-terminal-sidebar--timer nil)
  (portal-terminal-sidebar--follow nil))

;;; Commands on a row

(defun portal-terminal-sidebar--at (property)
  "Return PROPERTY of the line at point."
  (get-text-property (line-beginning-position) property))

(defun portal-terminal-sidebar-entry-at-point ()
  "Return the entry on the sidebar's line at point, or nil.
That is the terminal's buffer of a row, or the KEY of a group's heading,
as `portal-terminal-sidebar-entries-function' gave them: for a command
of your own, bound in `portal-terminal-sidebar-mode-map'.  On a line
that is neither, or outside the sidebar, nil."
  (and (derived-mode-p 'portal-terminal-sidebar-mode)
       (portal-terminal-sidebar--at 'portal-terminal-sidebar-item)))

(defun portal-terminal-sidebar--terminal ()
  "Return the live terminal's buffer on the current line, or signal a user error."
  (let ((buffer (portal-terminal-sidebar--at 'portal-terminal-sidebar-item)))
    (unless (bufferp buffer) (user-error "No terminal on this line"))
    (unless (portal-terminal-metadata buffer) (user-error "That terminal has closed"))
    buffer))

(defun portal-terminal-sidebar--item-starts ()
  "Return the starts of visible items, including headings, in order.
Detail lines, blank lines and diagnostics are not separate items."
  (save-excursion
    (goto-char (point-min))
    (let (previous starts)
      (while (not (eobp))
        (let* ((item (portal-terminal-sidebar-entry-at-point))
               (identity (and item (list item (portal-terminal-sidebar--at
                                              'portal-terminal-sidebar-path)))))
          (when (and identity (not (equal identity previous)))
            (push (point) starts))
          (setq previous identity))
        (forward-line 1))
      (nreverse starts))))

(defun portal-terminal-sidebar-next (&optional count)
  "Move COUNT items forward, stopping at the last item.
COUNT defaults to one; negative counts move backward."
  (interactive "p" portal-terminal-sidebar-mode)
  (let* ((starts (portal-terminal-sidebar--item-starts))
         (line (line-beginning-position))
         (here (if (portal-terminal-sidebar-entry-at-point)
                   (or (car (last (seq-filter (lambda (pos) (<= pos line)) starts))) line)
                 line))
         (count (or count 1))
         (candidates (if (< count 0)
                         (reverse (seq-filter (lambda (pos) (< pos here)) starts))
                       (seq-filter (lambda (pos) (> pos here)) starts))))
    (when (and starts (/= count 0))
      (goto-char (or (nth (1- (abs count)) candidates)
                     (car (last candidates))
                     (if (< count 0) (car starts) (car (last starts))))))))

(defun portal-terminal-sidebar-previous (&optional count)
  "Move COUNT items backward, stopping at the first item."
  (interactive "p" portal-terminal-sidebar-mode)
  (portal-terminal-sidebar-next (- (or count 1))))

(defun portal-terminal-sidebar-first ()
  "Move to the first visible item."
  (interactive nil portal-terminal-sidebar-mode)
  (when-let* ((position (car (portal-terminal-sidebar--item-starts))))
    (goto-char position)))

(defun portal-terminal-sidebar-last ()
  "Move to the last visible item, not its detail or the final blank line."
  (interactive nil portal-terminal-sidebar-mode)
  (when-let* ((position (car (last (portal-terminal-sidebar--item-starts)))))
    (goto-char position)))

(defun portal-terminal-sidebar--leave ()
  "Select the window used last, from a side or dedicated window.
Return the window that was selected."
  (prog1 (selected-window)
    (when (or (window-dedicated-p) (window-parameter nil 'window-side))
      (when-let* ((window (get-mru-window nil nil t)))
        (select-window window)))))

(defun portal-terminal-sidebar-visit ()
  "Select the terminal on the current line, or fold the group on it.
The terminal opens as the pickers open one: from the side window, in
the window used last."
  (interactive nil portal-terminal-sidebar-mode)
  (if (memq (portal-terminal-sidebar--at 'portal-terminal-sidebar-heading) '(open folded))
      (portal-terminal-sidebar-toggle-fold)
    (let ((buffer (portal-terminal-sidebar--terminal)))
      (portal-terminal-sidebar--preview-restore)
      (portal-terminal-sidebar--leave)
      (portal-terminal--visit buffer))))

(defun portal-terminal-sidebar-click (event)
  "Visit the terminal clicked on, or fold the group, as \\`RET' does.
EVENT is the click."
  (interactive "e" portal-terminal-sidebar-mode)
  (mouse-set-point event)
  (portal-terminal-sidebar-visit))

(defun portal-terminal-sidebar-visit-other-window ()
  "Select the terminal on the current line in another window."
  (interactive nil portal-terminal-sidebar-mode)
  (let ((buffer (portal-terminal-sidebar--terminal)))
    (portal-terminal-sidebar--preview-restore)
    (portal-terminal-sidebar--leave)
    (switch-to-buffer-other-window buffer)))

(defun portal-terminal-sidebar-display ()
  "Show the terminal on the current line, and stay in the sidebar.
From the side window it is shown in the window used last, as \\`RET'
shows it, without selecting it."
  (interactive nil portal-terminal-sidebar-mode)
  (let* ((buffer (portal-terminal-sidebar--terminal))
         (sidebar (progn
                    (portal-terminal-sidebar--preview-restore)
                    (portal-terminal-sidebar--leave))))
    (if (eq (selected-window) sidebar)
        (display-buffer buffer t)
      (unwind-protect (portal-terminal--visit buffer)
        (select-window sidebar)))))

(defun portal-terminal-sidebar-rename ()
  "Rename the terminal or Rex session at point, staying in the sidebar.
A terminal uses `portal-terminal-rename', so a Rex block is relabelled
on its server.  Custom groups and server titles cannot be renamed."
  (interactive nil portal-terminal-sidebar-mode)
  (let ((entry (portal-terminal-sidebar-entry-at-point)))
    (if (not (portal-terminal-sidebar--at 'portal-terminal-sidebar-heading))
        (with-current-buffer (portal-terminal-sidebar--terminal)
          (call-interactively #'portal-terminal-rename))
      (unless (and (eq (car-safe entry) 'session)
                   (not (eq (portal-terminal-sidebar--at 'portal-terminal-sidebar-heading) 'fixed)))
        (user-error "This heading cannot be renamed"))
      (let* ((id (cdr entry))
             (connection (or (portal-terminal-sidebar--session-connection id)
                             (user-error "That Rex session is no longer connected")))
             (label (read-string "Session name: " (portal-rex--session-label connection id))))
        (portal-rex-session-rename connection id label))))
  (portal-terminal-sidebar--refresh))

(defun portal-terminal-sidebar-move-block ()
  "Move the Rex block at point to another session, staying in the sidebar."
  (interactive nil portal-terminal-sidebar-mode)
  (with-current-buffer (portal-terminal-sidebar--terminal)
    (call-interactively #'portal-rex-move-block))
  (portal-terminal-sidebar--refresh))

(defun portal-terminal-sidebar--directory ()
  "Return the directory of the terminal at point, or say why it is unknown."
  (or (plist-get (portal-terminal-metadata (portal-terminal-sidebar--terminal)) :directory)
      (user-error "Its directory is not known until it is shown")))

(defun portal-terminal-sidebar-dired ()
  "Open Dired in the directory of the terminal at point, outside the sidebar."
  (interactive nil portal-terminal-sidebar-mode)
  (let ((directory (portal-terminal-sidebar--directory)))
    (portal-terminal-sidebar--preview-restore)
    (portal-terminal-sidebar--leave)
    (dired directory)))

(defun portal-terminal-sidebar-copy-directory ()
  "Copy the directory of the terminal at point to the kill ring."
  (interactive nil portal-terminal-sidebar-mode)
  (let ((directory (portal-terminal-sidebar--directory)))
    (kill-new directory)
    (message "Copied %s" directory)))

(defun portal-terminal-sidebar-toggle-preview ()
  "Toggle automatic preview for this sidebar buffer.
Turning it off restores the buffer that was shown before previewing.
The default for a new sidebar buffer is `portal-terminal-sidebar-preview'."
  (interactive nil portal-terminal-sidebar-mode)
  (setq-local portal-terminal-sidebar-preview (not portal-terminal-sidebar-preview))
  (portal-terminal-sidebar--preview-update)
  (message "Terminal preview %s" (if portal-terminal-sidebar-preview "on" "off")))

(defun portal-terminal-sidebar-kill ()
  "End the terminal on the current row, staying in the sidebar.
Killing its buffer ends the local terminal or Rex block, asking first
as `portal-terminal-confirm-kill' specifies."
  (interactive nil portal-terminal-sidebar-mode)
  (let ((buffer (portal-terminal-sidebar--terminal)))
    (portal-terminal-sidebar--preview-restore)
    (kill-buffer buffer)))

(defun portal-terminal-sidebar-quit ()
  "Hide the sidebar, restoring any previewed buffer in the main window."
  (interactive nil portal-terminal-sidebar-mode)
  (portal-terminal-sidebar--preview-restore)
  (quit-window))

(defun portal-terminal-sidebar-toggle-fold ()
  "Fold or unfold the group at point, or the terminal's containing group.
A folded group's entries are left out, and its heading shows how many
terminals it has and the mark of the most urgent.  The group stays as
it is toggled, by its path, whatever its heading's `:folded' says, until
Emacs ends."
  (interactive nil portal-terminal-sidebar-mode)
  (let* ((path (portal-terminal-sidebar--at 'portal-terminal-sidebar-path))
         (heading (and path (portal-terminal-sidebar--find-heading path)))
         (state (and heading (get-text-property heading 'portal-terminal-sidebar-heading))))
    (unless (memq state '(open folded))
      (user-error "Not in a foldable group"))
    (setf (alist-get path portal-terminal-sidebar--folded nil nil #'equal)
          (if (eq state 'folded) 'unfolded 'folded))
    (portal-terminal-sidebar--refresh)))

(defun portal-terminal-sidebar-collapse ()
  "Collapse an open group, or move to the parent heading.
On a terminal row, move to its containing group without folding it."
  (interactive nil portal-terminal-sidebar-mode)
  (let ((state (portal-terminal-sidebar--at 'portal-terminal-sidebar-heading))
        (path (portal-terminal-sidebar--at 'portal-terminal-sidebar-path)))
    (if (eq state 'open)
        (portal-terminal-sidebar-toggle-fold)
      (when-let* ((parent (if state (butlast path) path))
                  (position (portal-terminal-sidebar--find-heading parent)))
        (goto-char position)))))

(defun portal-terminal-sidebar-expand ()
  "Expand a folded group, or move to its first visible child.
On a terminal or an empty group, do nothing."
  (interactive nil portal-terminal-sidebar-mode)
  (let ((state (portal-terminal-sidebar--at 'portal-terminal-sidebar-heading))
        (path (portal-terminal-sidebar--at 'portal-terminal-sidebar-path)))
    (cond ((eq state 'folded) (portal-terminal-sidebar-toggle-fold))
          (state
           (let* ((here (point))
                  (next (seq-find (lambda (pos) (> pos here))
                                  (portal-terminal-sidebar--item-starts)))
                  (child-path (and next (get-text-property next 'portal-terminal-sidebar-path))))
             (when (and next (equal path (seq-take child-path (length path))))
               (goto-char next)))))))

(defun portal-terminal-sidebar--fold-all (state)
  "Set every foldable group, hidden ones too, to STATE, and redraw."
  (pcase-let ((`(,entries . ,problem) (portal-terminal-sidebar--entries)))
    (when problem (user-error "%s" problem))
    (cl-labels ((walk (entries path)
                 (dolist (entry entries)
                   (when (eq (portal-terminal-sidebar--kind entry) 'group)
                     (pcase-let* ((`(,key ,heading . ,children) entry)
                                  (path (append path (list key))))
                       (unless (plist-get heading :fixed)
                         (setf (alist-get path portal-terminal-sidebar--folded nil nil #'equal) state))
                       (walk children path))))))
      (walk entries nil)))
  (portal-terminal-sidebar--refresh))

(defun portal-terminal-sidebar-collapse-all ()
  "Collapse every foldable group, including nested groups."
  (interactive nil portal-terminal-sidebar-mode)
  (portal-terminal-sidebar--fold-all 'folded))

(defun portal-terminal-sidebar-expand-all ()
  "Expand every foldable group, including groups hidden under a fold."
  (interactive nil portal-terminal-sidebar-mode)
  (portal-terminal-sidebar--fold-all 'unfolded))

(defun portal-terminal-sidebar--session-connection (id)
  "Return the connection to the Rex server that has the session ID, or nil."
  (seq-find (lambda (connection)
              (seq-find (lambda (session) (equal (plist-get session :session_id) id))
                        (portal-rex-connection-sessions connection)))
            portal-rex--connections))

(defun portal-terminal-sidebar-new ()
  "Start a terminal beside the current line's, in the window used last.
On a Rex block's row, it is a block of the same session; on a row of
one of Portal's own terminals, or on no row, one of Portal's own.  On a
heading whose key is (session . ID), as the default entries' are, it is
a block of that Rex session.  On another heading, a group of the
entries' own, it is as on the first row under it, folded or not, and
one of Portal's own when there is none; on a title, the heading of a
server, it says it cannot.  The terminal starts in the directory of the
buffer of the window used last: a command of your own, bound in its
place, can choose otherwise with `portal-terminal-sidebar-entry-at-point'."
  (interactive nil portal-terminal-sidebar-mode)
  (let* ((entry (portal-terminal-sidebar--at 'portal-terminal-sidebar-item))
         (heading (portal-terminal-sidebar--at 'portal-terminal-sidebar-heading))
         (session-id (and heading (eq (car-safe entry) 'session) (cdr entry)))
         (connection (and session-id (portal-terminal-sidebar--session-connection session-id)))
         (row (if heading (portal-terminal-sidebar--at 'portal-terminal-sidebar-first) entry)))
    (unless connection
      (when (eq heading 'fixed)
        (user-error "Not in a session: start a terminal from a session's heading"))
      (when (buffer-live-p row)
        (setq connection (buffer-local-value 'portal-rex-block-connection row)
              session-id (buffer-local-value 'portal-rex-session-id row))))
    (portal-terminal-sidebar--preview-restore)
    (portal-terminal-sidebar--leave)
    (if connection
        (portal-rex-new-terminal connection session-id)
      (portal-terminal-new))))

(defvar-keymap portal-terminal-sidebar-mode-map
  :doc "Default keys in the sidebar of terminals.
Customize with `keymap-set' or `keymap-unset' after loading this file.
Evil normal-state overrides are set once when Evil and this file have
loaded; customize those with `evil-define-key' after both have loaded."
  "RET" #'portal-terminal-sidebar-visit
  "TAB" #'portal-terminal-sidebar-toggle-fold
  "o" #'portal-terminal-sidebar-visit-other-window
  "C-o" #'portal-terminal-sidebar-display
  "c" #'portal-terminal-sidebar-new
  "r" #'portal-terminal-sidebar-rename
  "m" #'portal-terminal-sidebar-move-block
  "d" #'portal-terminal-sidebar-dired
  "W" #'portal-terminal-sidebar-copy-directory
  "v" #'portal-terminal-sidebar-toggle-preview
  "D" #'portal-terminal-sidebar-kill
  "q" #'portal-terminal-sidebar-quit
  "n" #'portal-terminal-sidebar-next
  "p" #'portal-terminal-sidebar-previous
  "<down>" #'portal-terminal-sidebar-next
  "<up>" #'portal-terminal-sidebar-previous
  "M-<" #'portal-terminal-sidebar-first
  "M->" #'portal-terminal-sidebar-last
  "<left>" #'portal-terminal-sidebar-collapse
  "<right>" #'portal-terminal-sidebar-expand
  "<mouse-2>" #'portal-terminal-sidebar-click
  "<follow-link>" 'mouse-face)

(declare-function evil-set-initial-state "evil-core" (mode state))
(declare-function evil-define-key* "evil-core" (state keymap key def &rest bindings))

(defun portal-terminal-sidebar--setup-evil ()
  "Bind the sidebar's Evil normal-state keys, unless disabled.
Does nothing when `portal-terminal-sidebar-evil-keys' is nil."
  (when portal-terminal-sidebar-evil-keys
    (evil-set-initial-state 'portal-terminal-sidebar-mode 'normal)
    (evil-define-key* 'normal portal-terminal-sidebar-mode-map
      (kbd "RET") #'portal-terminal-sidebar-visit
      (kbd "TAB") #'portal-terminal-sidebar-toggle-fold
      (kbd "<mouse-2>") #'portal-terminal-sidebar-click
      "o" #'portal-terminal-sidebar-visit-other-window
      (kbd "C-o") #'portal-terminal-sidebar-display
      "c" #'portal-terminal-sidebar-new
      "r" #'portal-terminal-sidebar-rename
      "m" #'portal-terminal-sidebar-move-block
      "d" #'portal-terminal-sidebar-dired
      "W" #'portal-terminal-sidebar-copy-directory
      "v" #'portal-terminal-sidebar-toggle-preview
      "j" #'portal-terminal-sidebar-next
      "k" #'portal-terminal-sidebar-previous
      (kbd "<down>") #'portal-terminal-sidebar-next
      (kbd "<up>") #'portal-terminal-sidebar-previous
      "gg" #'portal-terminal-sidebar-first
      "G" #'portal-terminal-sidebar-last
      "h" #'portal-terminal-sidebar-collapse
      "l" #'portal-terminal-sidebar-expand
      (kbd "<left>") #'portal-terminal-sidebar-collapse
      (kbd "<right>") #'portal-terminal-sidebar-expand
      "za" #'portal-terminal-sidebar-toggle-fold
      "zM" #'portal-terminal-sidebar-collapse-all
      "zR" #'portal-terminal-sidebar-expand-all
      "D" #'portal-terminal-sidebar-kill
      "gr" #'revert-buffer
      "q" #'portal-terminal-sidebar-quit)))

(with-eval-after-load 'evil
  (portal-terminal-sidebar--setup-evil))

;;; Mode line

(defun portal-terminal-sidebar--stats (buffers)
  "Return the mode line's status and total counts for terminal BUFFERS."
  (let ((blocked 0) (err 0) (err-unseen 0)
        (done 0) (done-unseen 0) (working 0))
    (dolist (buffer buffers)
      (when-let* ((status (buffer-local-value 'portal-terminal--status buffer)))
        (pcase (plist-get status :state)
          ('blocked (cl-incf blocked))
          ('error (cl-incf err)
                  (unless (plist-get status :seen) (cl-incf err-unseen)))
          ('done (cl-incf done)
                 (unless (plist-get status :seen) (cl-incf done-unseen)))
          ('working (cl-incf working)))))
    (list :total (length buffers)
          :blocked blocked
          :error err :error-unseen err-unseen
          :done done :done-unseen done-unseen
          :working working)))

(defun portal-terminal-sidebar--click-waiting ()
  "Visit the next waiting Rex block from a click on the sidebar's mode line."
  (interactive)
  (when-let* ((sidebar (get-buffer portal-terminal-sidebar--name)))
    (with-current-buffer sidebar
      (portal-terminal-sidebar--preview-restore)))
  (when (eq (window-buffer (selected-window))
            (get-buffer portal-terminal-sidebar--name))
    (portal-terminal-sidebar--leave))
  (call-interactively #'portal-rex-next-waiting))

(defvar portal-terminal-sidebar--mode-line-waiting-map
  (let ((map (make-sparse-keymap)))
    (define-key map [mode-line mouse-1] #'portal-terminal-sidebar--click-waiting)
    map)
  "The keymap of the sidebar mode line's waiting status counts.")

(defvar doom-modeline-mode)
(declare-function doom-modeline "doom-modeline-core" (key))
(declare-function doom-modeline-def-modeline "doom-modeline-core" (name lhs &optional rhs))
(declare-function doom-modeline-face "doom-modeline-core" (&optional face inactive-face))
(declare-function doom-modeline-set-modeline "doom-modeline-core" (key &optional default))

(defun portal-terminal-sidebar--doom-modeline-active-p ()
  "Return non-nil when `doom-modeline-mode' is loaded and enabled."
  (and (featurep 'doom-modeline) (bound-and-true-p doom-modeline-mode)))

(defun portal-terminal-sidebar--mode-line-status ()
  "Return the sidebar mode line's left segment: non-zero status counts, or nil."
  (let* ((stats portal-terminal-sidebar--mode-line-stats)
         (use-dm (and (portal-terminal-sidebar--doom-modeline-active-p)
                      (fboundp 'doom-modeline-face)))
         (blocked (or (plist-get stats :blocked) 0))
         (err (or (plist-get stats :error) 0))
         (err-unseen (or (plist-get stats :error-unseen) 0))
         (done (or (plist-get stats :done) 0))
         (done-unseen (or (plist-get stats :done-unseen) 0))
         (working (or (plist-get stats :working) 0))
         (items `((blocked ,blocked portal-terminal-status-blocked "blocked")
                  (error ,err
                         ,(if (> err-unseen 0)
                              'portal-terminal-status-error
                            'portal-terminal-status-seen)
                         "failed")
                  (done ,done
                        ,(if (> done-unseen 0)
                             'portal-terminal-status-done
                           'portal-terminal-status-seen)
                        "done")
                  (working ,working portal-terminal-status-working "working")))
         parts tips)
    (dolist (item items)
      (pcase-let ((`(,state ,count ,face ,word) item))
        (when (> count 0)
          (let* ((mark (alist-get state portal-terminal-status-marks))
                 (label (if (and mark (not (string-empty-p mark)))
                            (format "%s %d" mark count)
                          (format "%s %d" word count)))
                 (ml-face (if use-dm (doom-modeline-face face face) face)))
            (push (propertize label 'face ml-face) parts)
            (push (format "%d %s" count word) tips)))))
    (when parts
      (let* ((text (string-join (nreverse parts) "  "))
             (waiting (+ blocked err done))
             (tip (concat (string-join (nreverse tips) ", ")
                          (when (> waiting 0)
                            "\nmouse-1: next waiting terminal"))))
        (if (> waiting 0)
            (propertize text
                        'help-echo tip
                        'mouse-face 'mode-line-highlight
                        'local-map portal-terminal-sidebar--mode-line-waiting-map)
          (propertize text 'help-echo tip))))))

(defun portal-terminal-sidebar--mode-line-count ()
  "Return the sidebar mode line's right segment: the total terminal count."
  (let* ((total (or (plist-get portal-terminal-sidebar--mode-line-stats :total) 0))
         (face (if (and (portal-terminal-sidebar--doom-modeline-active-p)
                        (fboundp 'doom-modeline-face))
                   (doom-modeline-face 'doom-modeline-buffer-minor-mode)
                 'shadow)))
    (propertize (format " %d " total)
                'face face
                'help-echo (format "%d terminal%s" total (if (= total 1) "" "s")))))

(defun portal-terminal-sidebar--register-doom-modeline ()
  "Register the sidebar's segments and modeline with `doom-modeline'."
  (unless (doom-modeline 'portal-terminal-sidebar)
    ;; `doom-modeline-def-segment' is a macro in an optional package, so
    ;; evaluate its forms at runtime once `doom-modeline' is loaded.
    (eval '(progn
             (doom-modeline-def-segment portal-terminal-sidebar-status
               "Status counts for the Portal terminal sidebar."
               (portal-terminal-sidebar--mode-line-status))
             (doom-modeline-def-segment portal-terminal-sidebar-count
               "Total terminal count for the Portal terminal sidebar."
               (portal-terminal-sidebar--mode-line-count)))
          t)
    (doom-modeline-def-modeline 'portal-terminal-sidebar
      '(bar " " portal-terminal-sidebar-status)
      '(portal-terminal-sidebar-count))))

(defun portal-terminal-sidebar--setup-mode-line ()
  "Set `mode-line-format' in the sidebar buffer."
  (cond
   ((not portal-terminal-sidebar-mode-line)
    (setq mode-line-format nil))
   ((portal-terminal-sidebar--doom-modeline-active-p)
    (portal-terminal-sidebar--register-doom-modeline)
    (doom-modeline-set-modeline 'portal-terminal-sidebar))
   (t
    (setq mode-line-format
          '(" "
            (:eval (portal-terminal-sidebar--mode-line-status))
            mode-line-format-right-align
            (:eval (portal-terminal-sidebar--mode-line-count)))))))

(defun portal-terminal-sidebar--apply-mode-line (&rest _)
  "Update the sidebar buffer's mode line if the buffer exists."
  (when-let* ((buffer (get-buffer portal-terminal-sidebar--name)))
    (with-current-buffer buffer
      (when (derived-mode-p 'portal-terminal-sidebar-mode)
        (portal-terminal-sidebar--setup-mode-line)
        (force-mode-line-update)))))

(with-eval-after-load 'doom-modeline
  (add-hook 'doom-modeline-mode-hook #'portal-terminal-sidebar--apply-mode-line)
  (portal-terminal-sidebar--apply-mode-line))

(define-derived-mode portal-terminal-sidebar-mode special-mode "Terminals"
  "The sidebar of terminals: a list of terminals, in groups.
By default every terminal is listed, grouped by Rex session: each
session has a heading, in the server's order, and its blocks under it
in the order they were made; Portal's own terminals follow, with no
heading.  A row starts with its program's icon and its name, and ends
with the mark of what its program is doing; a program without an icon
has its initial there and its name at the right.  A blocked or failed
row has a second line with what its program said.  Rows keep their
places whatever their status.  `portal-terminal-sidebar-entries-function'
and `portal-terminal-sidebar-row-function' change what is listed, how,
and what a row says.
The row of the terminal in use is highlighted.  The sidebar is drawn
afresh as the terminals change while a window shows it, and by \\[revert-buffer].

\\{portal-terminal-sidebar-mode-map}"
  :group 'portal-terminal
  :interactive nil
  (setq truncate-lines t)
  (portal-terminal-sidebar--setup-mode-line)
  (setq-local revert-buffer-function (lambda (&rest _) (portal-terminal-sidebar--refresh)))
  (add-hook 'post-command-hook #'portal-terminal-sidebar--post-command nil t)
  (add-hook 'window-size-change-functions #'portal-terminal-sidebar--resized nil t)
  (add-hook 'kill-buffer-hook #'portal-terminal-sidebar--stop nil t)
  (add-hook 'change-major-mode-hook #'portal-terminal-sidebar--stop nil t)
  (portal-terminal-sidebar--follow t))

;;; Showing it

(defun portal-terminal-sidebar--buffer ()
  "Return the sidebar's buffer, made if need be."
  (let ((buffer (get-buffer-create portal-terminal-sidebar--name)))
    (with-current-buffer buffer
      (unless (derived-mode-p 'portal-terminal-sidebar-mode)
        (portal-terminal-sidebar-mode)))
    buffer))

(defun portal-terminal-sidebar--windows ()
  "Return the windows of the selected frame that show the sidebar."
  (when-let* ((buffer (get-buffer portal-terminal-sidebar--name)))
    (get-buffer-window-list buffer 'nomini)))

(defun portal-terminal-sidebar--action ()
  "Return the action that shows the sidebar, its width as last given."
  (pcase-let ((`(,functions . ,alist) portal-terminal-sidebar-display-action))
    (if (assq 'window-width alist)
        portal-terminal-sidebar-display-action
      (cons functions (append alist `((window-width . ,portal-terminal-sidebar-width)))))))

(defun portal-terminal-sidebar--show ()
  "Show the sidebar, drawn afresh, without selecting it, and return its window."
  (let* ((buffer (portal-terminal-sidebar--buffer))
         (window (or (display-buffer buffer (portal-terminal-sidebar--action))
                     (user-error "Cannot show the sidebar of terminals"))))
    (portal-terminal-sidebar--refresh buffer)
    window))

;;;###autoload
(defun portal-terminal-sidebar ()
  "Show the sidebar of terminals, or hide it if the selected frame shows it.
The selected window stays selected.  The sidebar lists the terminals
`portal-terminal-sidebar-entries-function' gives, by default every
terminal, the blocks of each Rex session under its heading, then
Portal's own terminals, and keeps itself current;
`portal-terminal-sidebar-select' selects it.  It is shown with
`portal-terminal-sidebar-display-action', by default a side window on
the left, `portal-terminal-sidebar-width' columns wide."
  (interactive)
  (if-let* ((windows (portal-terminal-sidebar--windows)))
      (let ((selected (selected-window)))
        (when-let* ((buffer (get-buffer portal-terminal-sidebar--name)))
          (with-current-buffer buffer
            (portal-terminal-sidebar--preview-restore)))
        (dolist (window windows)
          (if (window-parameter window 'window-side)
              (delete-window window)
            (quit-restore-window window)))
        (when (window-live-p selected)
          (select-window selected 'norecord)))
    (portal-terminal-sidebar--show))
  nil)

;;;###autoload
(defun portal-terminal-sidebar-select ()
  "Select the sidebar of terminals, showing it first if the frame does not.
See `portal-terminal-sidebar'."
  (interactive)
  (select-window (or (car (portal-terminal-sidebar--windows))
                     (portal-terminal-sidebar--show))))

(provide 'portal-terminal-sidebar)
;;; portal-terminal-sidebar.el ends here
