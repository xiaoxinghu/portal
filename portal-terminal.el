;;; portal-terminal.el --- Native Ghostty terminals -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'cl-lib)
(require 'face-remap)
(require 'json)
(require 'seq)
(require 'subr-x)

(defgroup portal-terminal nil
  "Native Ghostty terminals in Emacs panes."
  :group 'terminals)

(require 'portal-input)
(require 'portal-project)

(declare-function portal--terminal-theme "portal-terminal" (theme &optional dark))
(declare-function portal--terminal-opacity "portal-terminal" (opacity))
(declare-function portal--terminal-text-size "portal-terminal" (target points))
(declare-function portal--terminal-themes "portal-terminal" ())
(declare-function portal--terminal-grid "portal-terminal" (target))
(declare-function portal--terminal-cells "portal-terminal" (target columns first last))
(declare-function portal--inspect "portal-view" (target))
(declare-function portal--terminal-command-events "portal-terminal" (target listen))
(declare-function portal--terminal-commands "portal-terminal" ())

(defvar-local portal-terminal--last-buffer nil)
(defvar-local portal-terminal--quick-root nil)

;; What Portal knows about each terminal, cached in its buffer.  The buffer
;; is the session: its name is the label, and killing it ends the shell.
(defvar-local portal-terminal--project nil
  "The canonical root of the project the terminal belongs to, or nil.
It is set when the terminal starts and by `portal-terminal-set-project',
never by the shell changing directory.")
(defvar-local portal-terminal--directory nil
  "The terminal's working directory: the last its shell reported, or its start.")
(defvar-local portal-terminal--title nil "The title its program set last, or nil.")
(defvar-local portal-terminal--described-title nil
  "The title its terminal last described, or nil.
A description takes the title only when this changes, as it takes the
program: a Rex block's is followed by Emacs too, shown or not.")
(defvar-local portal-terminal--named-by-portal nil
  "The name Portal gave this terminal's buffer, or nil if it was given one.
While the buffer keeps it, the terminal has no name of its own, and the
sidebar shows its title instead.")
(defvar-local portal-terminal--program nil
  "The executable of the process in the foreground of its terminal, or nil.
That is the shell at a prompt and the program while one runs.")
(defvar-local portal-terminal--described-program nil
  "The program its terminal last described, or nil.
A description takes the program only when this changes, so that one that
says the same again keeps a program learned since from elsewhere, as Rex
tells of a block's.")
(defvar-local portal-terminal--progress nil "The last OSC 9;4 progress state, or nil.")
(defvar-local portal-terminal--exited nil "Whether its program has exited.")
(defvar-local portal-terminal--status nil
  "What its program says it is doing, as `:status' in `portal-terminal-metadata'.
Only a Rex block's program can say: Rex keeps what it reports.")
(put 'portal-terminal--status 'permanent-local t)

(defvar-local portal-terminal--elsewhere nil
  "Non-nil in the buffer of a terminal whose program runs elsewhere.
Such a buffer, a Rex block's, is a terminal from the moment it is made,
before its view first opens, which happens once a window shows it.  The
value is a number that orders such buffers by when they were made.")
(put 'portal-terminal--elsewhere 'permanent-local t)

(defvar portal-terminal--changed-functions nil
  "Functions called with what a terminal described, in its buffer.
They run each time Portal caches a terminal's facts, after it has, with
the plist `portal--inspect' returned.  They also run when Portal learns
a terminal's program or title elsewhere, as from a Rex server for a
block, with a plist of `:program' or `:title' alone, and when a
terminal is assigned a project, with a plist of `:project' alone.")
(defvar portal-terminal--native-maps)
(declare-function portal-terminal-refresh-bindings "portal-terminal-bindings" ())
(declare-function portal-terminal-quick--display "portal-terminal-quick" (buffer))
(declare-function portal-terminal-quick--window "portal-terminal-quick" ())
(declare-function portal-terminal-quick-dismiss "portal-terminal-quick" ())
(declare-function portal-terminal-sidebar-buffers "portal-terminal-sidebar" ())

(defun portal-terminal--theme-names (theme)
  "Return THEME, a `portal-terminal-theme' value, as a list (LIGHT DARK).
LIGHT is nil for the default, and DARK nil for a single name."
  (cond ((null theme) (list nil nil))
        ((stringp theme) (list theme nil))
        ((and (consp theme) (stringp (car theme)) (stringp (cdr theme)))
         (list (car theme) (cdr theme)))
        (t (error "Terminal theme must be a theme name, a pair of them (LIGHT . DARK), or nil"))))

(defun portal-terminal--theme-options ()
  "Return the options that give a new terminal `portal-terminal-theme'."
  (pcase-let ((`(,light ,dark) (portal-terminal--theme-names portal-terminal-theme)))
    (list :theme light :dark-theme dark)))

(defun portal-terminal--theme-changed (_symbol value operation _where)
  "Validate and apply theme VALUE to running terminals on OPERATION."
  (when (eq operation 'set)
    (let ((names (portal-terminal--theme-names value)))
      (when (fboundp 'portal--terminal-theme)
        (apply #'portal--terminal-theme names)))))

(defcustom portal-terminal-theme nil
  "Color theme for all Portal terminals.
Use an exact, case-sensitive name from `portal-terminal-themes', such as
\"Dracula\", or a pair of them, light first, such as
\(\"Catppuccin Latte\" . \"Catppuccin Mocha\").  A pair shows its first
theme while a terminal's appearance is light and its second while it is
dark, and switches as the appearance does.  Nil does the same with
Alabaster and Afterglow.  A single name stays fixed in both.

A terminal's appearance is the system's: on macOS that of the Emacs frame
showing it, which is the system's unless the frame sets `ns-appearance';
on Linux the desktop's light or dark preference.

Changes with `setq' or Customize apply to running and future terminals
without restarting their shells.  May be set before loading Portal;
the names are validated when the native module is available."
  :type '(choice (const :tag "System appearance" nil)
                 (string :tag "One theme")
                 (cons :tag "A light and a dark theme"
                       (string :tag "Light") (string :tag "Dark")))
  :group 'portal-terminal)
(add-variable-watcher 'portal-terminal-theme #'portal-terminal--theme-changed)

(defun portal-terminal--opacity-changed (_symbol value operation _where)
  "Validate opacity VALUE and apply it to running terminals on OPERATION."
  (when (eq operation 'set)
    (unless (and (numberp value) (<= 0 value 1))
      (error "Terminal opacity must be a number from 0 to 1"))
    (when (fboundp 'portal--terminal-opacity)
      (portal--terminal-opacity value))))

(defcustom portal-terminal-opacity 1
  "Opacity of the background of all Portal terminals, from 0 to 1.
Below 1, the theme's background is drawn at that opacity, so what is
behind the terminal shows through it; its text, cursor and selection
stay solid, as do cells a program gives a background of its own, such
as a status line, colored output or a full-screen program's screen.
Emacs's text is hidden under the terminal.  This is meant for a frame
that is itself see-through, such as a frosted one: in an ordinary frame,
the terminal shows Emacs's background through its own, tinting it.
Changes with `setq' or Customize apply to running and future terminals."
  :type '(number :tag "Opacity, 0 to 1")
  :group 'portal-terminal)
(add-variable-watcher 'portal-terminal-opacity #'portal-terminal--opacity-changed)

(defun portal-terminal-themes ()
  "Return the available terminal theme names from the bundled catalog."
  (portal-view--load)
  (portal--terminal-themes))

;; A terminal's text is the size of Emacs text: that of its buffer's text in
;; the frame that shows its view.  Portal has no size of its own.
(defvar-local portal-terminal--points nil
  "The text size last sent to this buffer's terminal, in points, or nil.")

(defun portal-terminal--text-size (buffer frame)
  "Return the size of BUFFER's text in FRAME, in points.
That is the height of the `default' face in FRAME, times BUFFER's text
scale while `text-scale-mode' is on in it: the size Emacs would show the
buffer's own text at.  This is the size of a terminal's text, so the
base font, per frame or for all, and `text-scale-adjust' in a terminal's
buffer both size it."
  (* (/ (face-attribute 'default :height frame t) 10.0)
     (if (buffer-local-value 'text-scale-mode buffer)
         (expt (buffer-local-value 'text-scale-mode-step buffer)
               (buffer-local-value 'text-scale-mode-amount buffer))
       1)))

(defun portal-terminal--resize (buffer frame)
  "Size terminal BUFFER's text for FRAME, unless that is the size it has.
The native module clamps a size to what a terminal can show."
  (with-current-buffer buffer
    (let ((points (portal-terminal--text-size buffer frame)))
      (unless (equal points portal-terminal--points)
        ;; Recorded first, so that a terminal refusing a size reports it
        ;; once, not on every window change.
        (setq portal-terminal--points points)
        (portal--terminal-text-size portal-view--target points)))))

(defun portal-terminal--resize-shown (&optional _frame)
  "Size each shown terminal for the frame of the window that has its view.
This follows a change of the `default' face, which changes window sizes,
and a view moving to another frame.  It is on
`window-state-change-functions' while terminals exist, after
`portal-view-sync' has placed the views.  A hidden terminal keeps its
size until it is shown."
  (dolist (buffer (portal-view-buffers 'terminal))
    (let ((window (buffer-local-value 'portal-view--window buffer)))
      (when (window-live-p window)
        (portal-terminal--resize buffer (window-frame window))))))

(defun portal-terminal--text-scaled ()
  "Size this terminal for its buffer's new text scale, if its view is shown.
On `text-scale-mode-hook' in terminal buffers."
  (when (and portal-view--target (window-live-p portal-view--window))
    (portal-terminal--resize (current-buffer) (window-frame portal-view--window))))

(defun portal-terminal--view-closed ()
  "Stop following text sizes once no terminal is left.
On `portal-view-close-hook'."
  (unless (portal-view-buffers 'terminal)
    (remove-hook 'window-state-change-functions #'portal-terminal--resize-shown)))
(add-hook 'portal-view-close-hook #'portal-terminal--view-closed)

(defcustom portal-terminal-confirm-kill t
  "When killing a terminal's buffer, which ends its program, asks first.
t, the default, asks while the program may be busy: a Rex block whose
shell is at its prompt ends without a question, and anything else asks,
naming the program in the foreground when it is known.  Portal cannot
tell an idle shell of its own terminals from a busy one, so for them t
asks whenever the program runs.  `always' asks for every program that
runs, an idle one included.  nil never asks.

It applies however the buffer is killed: `kill-buffer', Ibuffer and other
buffer lists, Embark, `portal-terminal-kill-pane', and, for a Rex block,
`portal-terminal-close' and `portal-terminal-close-all'.  Emacs's own
query for a buffer's process never asks, as Ghostty's program is not an
Emacs process.  A terminal whose program has exited is killed without
asking.  Quitting Emacs asks nothing and ends no Rex block."
  :type '(choice (const :tag "When busy" t)
                 (const :tag "Always" always)
                 (const :tag "Never" nil))
  :group 'portal-terminal)

(define-derived-mode portal-terminal-mode special-mode "Ghostty"
  "A real native Ghostty surface occupies one pane showing this buffer.
RET or a click focuses Ghostty.  The shell gets typing and Control and
Meta chords; a Super chord reaches Emacs, which runs it in this buffer.
The terminal's text is the size of Emacs text in the frame that shows it,
and zooms with this buffer: `text-scale-adjust', on Command-= and
Command-- from inside Ghostty too, zooms this terminal alone.
`portal-input-escape-key' always returns focus to Emacs; customize it
to choose another key.  With Emacs in control, C-p and C-n move
a copy cursor, C-SPC sets its mark and M-w copies.  Command-F searches
even with Ghostty in control.  The mode line's
light is lit while Ghostty has the keyboard and dimmed while Emacs has
it, and :exited follows it once the program has exited.
The terminal stays in its pane, whichever pane is selected.  Another
pane showing this buffer says the terminal is elsewhere, and RET or a
click there brings it to that pane; switching to this buffer in a pane
brings it too.  \\[portal-terminal-close] ends the shell and keeps the buffer;
in a Rex block's buffer, it ends the block, which takes its buffer."
  (setq-local cursor-type nil)
  (add-hook 'text-scale-mode-hook #'portal-terminal--text-scaled nil t)
  (add-hook 'kill-buffer-hook #'portal-terminal--dismiss-quick nil t)
  (add-hook 'kill-buffer-query-functions #'portal-terminal--kill-query nil t)
  (portal-input-mode 1)
  ;; Who has the keyboard, then the program's exit, after the mode name, as
  ;; comint shows its process status there.  The "" first makes the list a
  ;; sequence; one that starts with a symbol is a conditional.
  (setq mode-line-process
        '("" portal-input-mode-line-process (portal-terminal--exited ":exited"))))
(keymap-set portal-terminal-mode-map "RET" #'portal-terminal-focus)
(keymap-set portal-terminal-mode-map "C-c C-k" #'portal-terminal-close)

(defun portal-terminal--waiting ()
  "Return the buffers of terminals whose programs run elsewhere, without views.
Each opens its view once a window shows it.  They come in the order they
were made."
  (sort (cl-remove-if-not (lambda (buffer)
                            (and (not (buffer-local-value 'portal-view--target buffer))
                                 (portal-terminal--p buffer)))
                          (buffer-list))
        :key (lambda (buffer) (buffer-local-value 'portal-terminal--elsewhere buffer))))

(defun portal-terminal--p (buffer)
  "Return non-nil if BUFFER is a live terminal's.
That is a buffer with a terminal view, or one whose program runs
elsewhere, which is a terminal before its view opens."
  (and (buffer-live-p buffer)
       (or (string-prefix-p "terminal:" (or (buffer-local-value 'portal-view--target buffer) ""))
           (and (buffer-local-value 'portal-terminal--elsewhere buffer)
                (provided-mode-derived-p (buffer-local-value 'major-mode buffer)
                                         'portal-terminal-mode)))
       t))

(defun portal-terminal-buffers (&optional project quick)
  "Return the live terminal buffers, in creation order.
That is the order their views opened in, then the terminals whose
programs run elsewhere, such as Rex blocks, that have no view yet.
With PROJECT, a project root, return only the terminals assigned to it,
wherever their shells are now.  Quick terminals, which belong to their
project too, are included only when QUICK is non-nil."
  (unless (and project (file-remote-p project)) ; Terminals belong to local roots.
    (let ((root (and project (file-name-as-directory (file-truename project)))))
      (cl-remove-if-not
       (lambda (buffer)
         (with-current-buffer buffer
           (and (or quick (not portal-terminal--quick-root))
                (or (null project) (equal portal-terminal--project root)))))
       (append (portal-view-buffers 'terminal) (portal-terminal--waiting))))))

(defun portal-terminal-metadata (&optional buffer)
  "Return what Portal knows about terminal BUFFER, or nil if it has no shell.
BUFFER defaults to the current buffer.  The plist holds its label, the
buffer's `:name'; its `:project' root, or nil; its working `:directory',
or nil until known; its `:title', as its program last set it, or nil; its
`:program', the executable in the foreground of its terminal, the shell
at a prompt, or nil; whether its program `:exited'; its `:progress'
state, or nil; whether it is a `:quick' terminal; and its `:status',
what its program says it is doing, or nil.  Only facts are reported: a
live shell may be idle or busy, a title may name anything, and a program
is noted within about a second of starting.

A terminal whose program runs elsewhere, a Rex block, has a buffer
before its view first opens: until then, Portal knows only its name,
project, directory, title, program and status.  Its `:program' is the
foreground process as Rex labels it, and its `:directory' the last one
its program reported, or until one is, the foreground process's; these
and its `:title' are known for every block, shown or not, once the
server has answered.  Its
`:project' is the one it was started in from Emacs, or assigned, never
taken from its directory.

Only a Rex block has a `:status', from what its program reports to Rex,
as Claude Code does: a plist of `:state', `blocked', `error', `done' or
`working'; `:kind', why it is blocked, such as \"permission\" or
\"question\", or nil; `:message', the program's one line, or nil;
`:app', the program that reported, such as \"claude-code\", or nil;
`:time', when Emacs heard of it, as `float-time' gives it;
`:waiting', non-nil when the block waits for you, as it does while it is
blocked, done or failed, until its program reports again or the block
ends; and `:seen', non-nil once its buffer has been in the pane in use
since the report arrived, which changes nothing else.  The status is nil
for a program that is idle or says nothing.
`portal-rex-status-functions' runs as it changes."
  (let ((buffer (or buffer (current-buffer))))
    ;; A buffer has a target exactly while it has a view, so this costs the
    ;; same however many views there are, unlike `portal-view-buffers'.
    (when (portal-terminal--p buffer)
      (with-current-buffer buffer
        (list :name (buffer-name) :project portal-terminal--project
              :directory portal-terminal--directory :title portal-terminal--title
              :program portal-terminal--program :progress portal-terminal--progress
              :exited portal-terminal--exited :quick (and portal-terminal--quick-root t)
              :status portal-terminal--status)))))

;; Reading a terminal's text.  A row number counts from the oldest row the
;; terminal keeps, its scrollback included, as a copy cursor's cell does.
(defconst portal-terminal--far-row (1- (ash 1 31))
  "A row past the end of any screen, which Ghostty reads as its last row.")

(defun portal-terminal--rows (target columns first &optional last)
  "Return the text of TARGET's rows FIRST through LAST, at width COLUMNS.
LAST defaults to the last row of the screen as it is when Ghostty reads,
whatever Portal was last told of its size.  One call is one read, of
the screen at one moment.  Ghostty joins soft-wrapped rows, writes a
newline for each other row that a row with text follows, and nothing
for the blank rows after the last text."
  (portal--terminal-cells target columns (* first columns)
                          (+ (* (or last portal-terminal--far-row) columns) columns -1)))

(defun portal-terminal--one-line-p (target columns row)
  "Return non-nil if TARGET's text from ROW on is one line or none.
That holds from the row its last line of text starts in, and for no row
before it.  A read of the rows near ROW says so when a second line is
among them, and only otherwise is the text read to the end of the
screen, however far that is."
  (not (or (string-search "\n" (portal-terminal--rows
                                target columns row (min portal-terminal--far-row (+ row 64))))
           (string-search "\n" (portal-terminal--rows target columns row)))))

(defun portal-terminal--last-line (target columns hint)
  "Return the row of TARGET that its last line of text starts in.
That is row 0 for a screen without text.  It is the first row that
`portal-terminal--one-line-p' holds for, so the search needs no count
of the rows: it starts at HINT, a guess, doubles its step away from it
and halves back.  Each answer was right when it was read, so on a
screen that changes meanwhile the row is still one of the screen's."
  (let ((row (min (max hint 0) portal-terminal--far-row))
        (low -1) (high nil) (step 1))
    (if (portal-terminal--one-line-p target columns row)
        (progn
          (setq high row)
          (while (and (> high 0) (= low -1))
            (let ((probe (max 0 (- high step))))
              (if (portal-terminal--one-line-p target columns probe)
                  (setq high probe step (* 2 step))
                (setq low probe)))))
      (setq low row)
      (while (not high)
        (let ((probe (min portal-terminal--far-row (+ low step))))
          (if (portal-terminal--one-line-p target columns probe)
              (setq high probe)
            (setq low probe step (* 2 step))))))
    (while (> (- high low) 1)
      (let ((middle (+ low (/ (- high low) 2))))
        (if (portal-terminal--one-line-p target columns middle)
            (setq high middle)
          (setq low middle))))
    high))

(defun portal-terminal--last-lines (text lines)
  "Return the last LINES lines of TEXT, or nil if no line comes before them."
  (let ((start (length text)))
    (while (and start (> lines 0))
      (setq start (cl-position ?\n text :from-end t :end start)
            lines (1- lines)))
    (and start (substring text (1+ start)))))

(defun portal-terminal--trimmed (text)
  "Return TEXT without the blanks that end its lines or the lines that end it.
Each run of blanks is passed over once: a line may be a run as long
as the scrollback, with text after it."
  (with-temp-buffer
    (insert text)
    (goto-char (point-min))
    (while (not (eobp))
      (end-of-line)
      (delete-region (point) (progn (skip-chars-backward " \t") (point)))
      (forward-line 1))
    (skip-chars-backward "\n")
    (buffer-substring (point-min) (point))))

(defun portal-terminal--tail (target lines)
  "Return the last LINES lines of TARGET's text, or nil if TARGET is gone.
The text is one read's, from a row before those lines to the end of
the screen.  A read that holds no line before them may start within
the first of them, so the next starts twice as far back."
  (pcase (ignore-errors (portal--terminal-grid target))
    ('nil nil)
    ((and `(,columns ,height ,top ,total) (guard (> columns 0)))
     (let ((line (portal-terminal--last-line target columns (1- (max (+ top height) total))))
           (span lines) start text tail)
       (while (progn
                (setq start (max 0 (- line span))
                      text (portal-terminal--trimmed
                            (portal-terminal--rows target columns start))
                      tail (portal-terminal--last-lines text lines))
                (not (or tail (zerop start))))
         (setq span (* 2 span)))
       (or tail text)))
    (_ "")))

(defun portal-terminal-tail (lines &optional buffer)
  "Return the last LINES lines of the text of terminal BUFFER, or nil.
BUFFER defaults to the current buffer.  The lines end at the last one
with text, not at the bottom of the screen, so a short session reads
back as its text and not as the blank rows under it; they reach into
the scrollback, and are fewer when the terminal holds fewer.  A line
is a row, or the rows of one soft-wrapped line joined, so it may be
longer than the terminal is wide, and a blank row among the lines is
an empty line.  The blanks that end a line are left out.  A terminal
with no text gives \"\".

The terminal may be shown or hidden, one of Portal's own or a Rex
block.  Reading changes nothing: not the selection, the scroll
position or who has the keyboard.  The text is the screen's at one
moment of the call, as Ghostty holds it, so the newest output is in it
even when Portal's own count of the rows trails the screen, and what
arrives during the call cannot mix two states of the screen.  With a
full-screen program running it is that program's screen.

Return nil when BUFFER has no terminal to read: it is not a terminal's
buffer, its view has not opened yet, as a Rex block's has not until a
window first shows it, or its view has closed, which takes its program.
A terminal whose program exited keeps its last text while its view
stays."
  (cl-check-type lines (integer 1 *))
  (let* ((buffer (or buffer (current-buffer)))
         (target (and (buffer-live-p buffer)
                      (buffer-local-value 'portal-view--target buffer))))
    (when (string-prefix-p "terminal:" (or target ""))
      ;; A resize between the grid and a read fails the read: once is chance.
      (condition-case nil
          (portal-terminal--tail target lines)
        (error (portal-terminal--tail target lines))))))

(defun portal-terminal--program-name (program)
  "Return a short display name for foreground PROGRAM, or nil.
Usually the file name of PROGRAM; for versioned installers whose
executable is named by version under `<name>/versions/<version>' (as
Claude Code's native installer does), return `<name>'."
  (when (and (stringp program) (not (string-empty-p program)))
    (if (string-match "/\\([^/]+\\)/versions/[0-9][0-9A-Za-z._+-]*\\'" program)
        (match-string 1 program)
      (file-name-nondirectory program))))

(defun portal-terminal--local-directory (path)
  "Return PATH as a directory name if a report of it can be trusted, else nil.
The terminal engine passes on only reports from this host.  PATH must be
absolute, not remote syntax, and an existing directory, checked with file
name handlers disabled so that a report never starts TRAMP."
  (and (stringp path) (string-prefix-p "/" path)
       (not (file-remote-p path))
       (let ((file-name-handler-alist nil))
         (file-directory-p path))
       (file-name-as-directory path)))

(defun portal-terminal--changed (target)
  "Cache what TARGET's terminal reports now: title, directory, program, exit.
The native module sends the next record once this has inspected TARGET.
A trusted directory also becomes the buffer's `default-directory', for
ordinary file commands, and `list-buffers-directory', for buffer lists."
  (when-let* ((state (portal--inspect target)))
    (let ((title (plist-get state :title))
          (program (plist-get state :program))
          (progress (plist-get state :progress))
          (directory (portal-terminal--local-directory (plist-get state :pwd))))
      (setq program (and (stringp program) (not (string-empty-p program)) program))
      (unless (equal program portal-terminal--described-program)
        (setq portal-terminal--described-program program
              portal-terminal--program program))
      (setq title (and (stringp title) (not (string-empty-p title)) title))
      (unless (equal title portal-terminal--described-title)
        (setq portal-terminal--described-title title
              portal-terminal--title title))
      (setq portal-terminal--progress
            (and (stringp progress) (not (string-empty-p progress)) progress))
      (when directory
        (setq portal-terminal--directory directory
              default-directory directory
              list-buffers-directory directory))
      (unless (eq portal-terminal--exited (plist-get state :exited))
        (setq portal-terminal--exited (plist-get state :exited))
        (force-mode-line-update))
      (run-hook-with-args 'portal-terminal--changed-functions state))))

(setf (alist-get "terminal" portal-view-record-handlers nil nil #'equal)
      #'portal-terminal--changed)

;; Commands that end.  Ghostty reports each command its shell's integration
;; marks; the native module keeps them for Emacs only while a function is on
;; the hook, so a terminal nobody follows costs nothing.

(defvar portal-terminal-command-functions nil
  "Abnormal hook run when a command ends in a terminal.
Each function is called with one argument, a plist, in the buffer of the
terminal the command ran in, once for each command, in the order they
ended:

`:exit'      the command's exit status, an integer from 0 to 255, or nil
             if Ghostty reports none.  The Ghostty that Portal ships
             always reports one: 0 when the shell gave no status, and 1
             for a status outside 0 to 255.
`:duration'  how long the command took, in seconds, a float, as Ghostty
             timed it from its start to its end.
`:title'     the terminal's title when the command ended, or nil if it
             had none.  It is a title, not a command line: with
             Ghostty's shell integration for zsh it is the first line
             of the command, unless the program set a title of its own.

Only a terminal whose shell runs Ghostty's shell integration reports
commands: it marks where a command's output starts and where it ends
\(OSC 133 C and D).  Ghostty loads it by itself into the shells it
knows, zsh among them.  A prompt drawn again without a command reports
nothing.  Nothing is reported for a Rex block, whose output can be
replayed, nor on Linux yet.  The hook carries no output: read the
terminal's text for that.

Add functions with `add-hook', for every terminal or, with its LOCAL
argument, in one terminal's buffer.  Portal asks a terminal for its
commands only while a function would hear of them, one for every
terminal or one of that terminal's buffer: a command that ended in a
terminal nobody listened to is never reported, whoever listens later.
The functions run from a timer, once Emacs has read from the native
module, so they may prompt or wait for process output; a command that
ends meanwhile waits its turn.  An error in one is shown as a message:
the other functions still hear of that command, and of later ones.")

(defvar-local portal-terminal--command-heard nil
  "The target whose commands the native module was told to keep for this buffer.
It is, while a function of `portal-terminal-command-functions' would run
for a command that ends in the buffer's terminal; nil otherwise.")
(defvar portal-terminal--command-queue nil
  "Commands taken from the native module and not yet run, oldest first.")
(defvar portal-terminal--command-tail nil
  "The last cons of `portal-terminal--command-queue' while it is not empty.")
(defvar portal-terminal--command-state nil
  "How the run of `portal-terminal-command-functions' stands.
nil, `scheduled' once a timer is to run them, or `running'.")

(defun portal-terminal--hook-functions-p (value)
  "Return t if VALUE, the value of a hook, holds a function."
  (and (if (and (listp value) (not (functionp value)))
           (cl-some (lambda (function) (not (eq function t))) value)
         t)
       t))

(defun portal-terminal--command-wanted-p (local value default)
  "Return t if a hook function would run where the hook's value is VALUE.
VALUE is a buffer's own value if LOCAL, and counts only then; DEFAULT is
the default value, whose functions run too unless VALUE leaves out t."
  (if local
      (or (portal-terminal--hook-functions-p value)
          (and (listp value) (not (functionp value)) (memq t value)
               (portal-terminal--hook-functions-p default)))
    (portal-terminal--hook-functions-p default)))

(defun portal-terminal--command-sync (&optional change)
  "Have the native module keep the commands some function wants, no others.
Those of each terminal for which a function of
`portal-terminal-command-functions' would run: one of its buffer's own
value, or one of the default value unless the buffer's own leaves out t.
The module keeps a command only if it was asked for its terminal's when
the command ended, so a function added later never hears of one that
ended in a terminal nobody listened to.  CHANGE is (WHERE BOUND VALUE)
for a change the hook is about to see: its default for a nil WHERE, or
its value in the buffer WHERE, becomes VALUE if BOUND and is no more
otherwise."
  (when (fboundp 'portal--terminal-command-events)
    (let ((default (if (and change (null (car change)))
                       (and (nth 1 change) (nth 2 change))
                     (and (default-boundp 'portal-terminal-command-functions)
                          (default-value 'portal-terminal-command-functions)))))
      (dolist (buffer (portal-view-buffers 'terminal))
        (let* ((target (buffer-local-value 'portal-view--target buffer))
               (changing (and change (eq buffer (car change))))
               (local (if changing
                          (nth 1 change)
                        (local-variable-p 'portal-terminal-command-functions buffer)))
               (value (cond (changing (nth 2 change))
                            (local (buffer-local-value 'portal-terminal-command-functions
                                                       buffer))))
               (heard (and (portal-terminal--command-wanted-p local value default) target)))
          (unless (equal heard (buffer-local-value 'portal-terminal--command-heard buffer))
            ;; This runs where the hook is set: a failure must not stop that.
            (with-demoted-errors "Portal terminal commands: %S"
              (portal--terminal-command-events target (and heard t))
              (with-current-buffer buffer
                (setq portal-terminal--command-heard heard)))))))))

(defun portal-terminal--command-functions-changed (_symbol value operation where)
  "Follow `portal-terminal-command-functions' taking VALUE in WHERE on OPERATION."
  (unless (eq operation 'defvaralias)
    (portal-terminal--command-sync (list where (not (eq operation 'makunbound)) value))))
(add-variable-watcher 'portal-terminal-command-functions
                      #'portal-terminal--command-functions-changed)

(defun portal-terminal--commands (&rest _)
  "Take the commands that ended, and have a timer run their functions.
On the native module's `command' record.  Every command that waits is
taken, whichever terminal it ended in, so that the functions hear those
of several terminals in the order they ended.  This is a process filter,
which only queues: `portal-terminal--run-commands' runs the functions
once it has returned."
  (when-let* ((taken (portal--terminal-commands)))
    ;; At the queue's end, without walking a long queue for every record.
    (if portal-terminal--command-queue
        (setcdr portal-terminal--command-tail taken)
      (setq portal-terminal--command-queue taken))
    (setq portal-terminal--command-tail (last taken)))
  (when (and portal-terminal--command-queue (null portal-terminal--command-state))
    (setq portal-terminal--command-state 'scheduled)
    (run-at-time 0 nil #'portal-terminal--run-commands)))

(defun portal-terminal--run-commands ()
  "Run `portal-terminal-command-functions' for each command taken, oldest first.
Each function in the command's terminal's buffer, whatever buffer the one
before it left current, and none once that buffer is dead.  One command
at a time: commands taken while a function waits, as for process output,
wait behind those taken before, and are run by this call too.  An error
in a function is only reported, after the debugger if `debug-on-error'
asks for it, so that the other functions and the later commands are run."
  (setq portal-terminal--command-state 'running)
  (unwind-protect
      (while portal-terminal--command-queue
        (let ((command (pop portal-terminal--command-queue)))
          ;; The terminal may have closed since, as by an earlier function.
          (when-let* ((buffer (portal-view--target-buffer (plist-get command :target))))
            (let* ((title (plist-get command :title))
                   (ended (list :exit (plist-get command :exit)
                                :duration (/ (plist-get command :nanoseconds) 1e9)
                                :title (and (stringp title) (not (string-empty-p title))
                                            title))))
              ;; The hook's value is the buffer's; so is each call.
              (with-current-buffer buffer
                (run-hook-wrapped
                 'portal-terminal-command-functions
                 (lambda (function)
                   (when (buffer-live-p buffer)
                     (with-current-buffer buffer
                       (with-demoted-errors "Portal terminal command: %S"
                         (funcall function ended))))
                   nil)))))))
    (setq portal-terminal--command-state nil)
    ;; Left by a function that exited some other way: a later run has them.
    (when portal-terminal--command-queue
      (setq portal-terminal--command-state 'scheduled)
      (run-at-time 0 nil #'portal-terminal--run-commands))))

(setf (alist-get "command" portal-view-record-handlers nil nil #'equal)
      #'portal-terminal--commands)

;; A view that opens is a terminal to listen to or not, however it was
;; opened: the hook may hold a function already, for every terminal or, from
;; its mode's hook, for this buffer, and the module may have loaded since.
(add-hook 'portal-view-open-hook #'portal-terminal--command-sync)

(defun portal-terminal--command-closed ()
  "Forget that the native module kept commands for the current buffer.
On `portal-view-close-hook': the module stops by itself when a view closes."
  (setq portal-terminal--command-heard nil))
(add-hook 'portal-view-close-hook #'portal-terminal--command-closed)

(defun portal-terminal--project-names (roots)
  "Return an alist from each of ROOTS to a short name that tells it apart.
A root's name is its last directory component, extended with parent
components while another of ROOTS ends the same way."
  (let ((parts (mapcar (lambda (root)
                         (cons root (reverse (split-string (abbreviate-file-name
                                                            (directory-file-name root))
                                                           "/" t))))
                       (delete-dups (copy-sequence roots)))))
    (mapcar
     (lambda (entry)
       (let ((depth 1))
         (while (and (< depth (length (cdr entry)))
                     (cl-some (lambda (other)
                                (and (not (eq other entry))
                                     (equal (take depth (cdr other)) (take depth (cdr entry)))))
                              parts))
           (cl-incf depth))
         (cons (car entry)
               (if (cdr entry) (string-join (reverse (take depth (cdr entry))) "/") (car entry)))))
     parts)))

(defun portal-terminal--default-name (label project directory)
  "Return a new terminal's buffer name, for LABEL in PROJECT or DIRECTORY.
PROJECT is named apart from the other terminals' projects; without one,
the abbreviated DIRECTORY stands in for it."
  (format "*%s: %s*" label
          (if project
              (alist-get project
                         (portal-terminal--project-names
                          (cons project (delq nil (mapcar (lambda (buffer)
                                                            (buffer-local-value
                                                             'portal-terminal--project buffer))
                                                          (portal-view-buffers 'terminal)))))
                         nil nil #'equal)
            (abbreviate-file-name (directory-file-name directory)))))

(defun portal-terminal--connect ()
  "Connect shared input and refresh terminal-specific native bindings."
  (portal-input--connect)
  (portal-terminal-refresh-bindings))

;;;###autoload
(defun portal-terminal (&optional new)
  "Open or return to a native Ghostty terminal in the selected pane.
With prefix argument NEW, always start a new shell.  Hidden shells persist."
  (interactive "P")
  (let ((buffer (car (portal-terminal-buffers))))
    (if (and buffer (not new))
        (progn (portal-terminal--switch buffer) (portal-terminal-focus))
      (portal-terminal-new))))

;;;###autoload
(defun portal-terminal-new ()
  "Create an independent native terminal in the selected Emacs pane."
  (interactive)
  (when (window-parameter nil 'portal-terminal-quick)
    (user-error "Dismiss the quick terminal before opening an ordinary terminal"))
  (portal-terminal--new))

(defun portal-terminal--new (&optional quick-root command name elsewhere argv label)
  "Create a terminal, optionally for QUICK-ROOT or with startup COMMAND.
NAME names its buffer; without it, the name holds LABEL, by default
\"terminal\", and the terminal's project.  ELSEWHERE displays it with
`pop-to-buffer'.  ARGV is a JSON array of a program and literal arguments to
run through the user's shell, instead of COMMAND.  The terminal belongs to
QUICK-ROOT, or to the project of `default-directory', where it starts."
  (when (file-remote-p default-directory)
    (user-error "Start in a local directory; run ssh inside the terminal for remote shells"))
  (portal-terminal--connect)
  (let* ((directory (expand-file-name default-directory))
         (project (or quick-root (portal-project-root directory)))
         (previous (current-buffer))
         (buffer (generate-new-buffer
                  (cond (quick-root (format "*portal-quick:%s*" (abbreviate-file-name quick-root)))
                        (name)
                        (t (portal-terminal--default-name (or label "terminal") project directory)))))
         ready)
    (unwind-protect
        (progn
          (with-current-buffer buffer
            (portal-terminal-mode)
            (setq default-directory directory
                  list-buffers-directory directory
                  portal-terminal--directory directory
                  portal-terminal--project project
                  portal-terminal--quick-root quick-root
                  portal-terminal--named-by-portal (and (not quick-root) (not name)
                                                        (buffer-name))
                  portal-terminal--last-buffer previous)
            (portal-view-placard "terminal" "This terminal has ended."))
          (if quick-root
              (portal-terminal-quick--display buffer)
            (if elsewhere
                (pop-to-buffer buffer)
              (switch-to-buffer buffer)))
          (redisplay t)
          (with-current-buffer buffer
            ;; It opens at the size for the frame showing it, so it never
            ;; shows another size first.
            (setq portal-terminal--points
                  (portal-terminal--text-size
                   buffer (window-frame (or (get-buffer-window buffer t) (selected-window)))))
            ;; A change made while the view opened sent no record, having no
            ;; target yet, so read the facts once; later changes send records.
            (portal-terminal--changed
             (portal-view-open 'terminal
                               (append (list :directory directory
                                             :command command
                                             :argv argv)
                                       (portal-terminal--theme-options)
                                       (list :opacity portal-terminal-opacity
                                             :points portal-terminal--points
                                             :quick (and quick-root t)))))
            (add-hook 'window-state-change-functions #'portal-terminal--resize-shown 90)
            (portal-terminal-focus))
          (setq ready t))
      (unless ready
        (let ((portal-terminal-confirm-kill nil)) (kill-buffer buffer))))
    buffer))

(defun portal-terminal-start (directory program arguments &optional name)
  "Start PROGRAM with ARGUMENTS in DIRECTORY in a new terminal.
Show it with `pop-to-buffer' and return its buffer, leaving window placement
to Emacs's display rules.  NAME optionally names the buffer; by default,
the name holds PROGRAM's file name and DIRECTORY's project.  Arguments are
literal strings.  The native terminal starts the user's interactive login
shell, which loads its startup files and resolves PROGRAM on its PATH.
Lisp-side `process-environment' changes are not exported to the terminal.
A missing program is reported by the shell inside the terminal."
  (unless (and (stringp directory) (file-name-absolute-p directory)
               (not (file-remote-p directory)) (file-directory-p directory))
    (user-error "Choose an existing local terminal directory"))
  (unless (and (stringp program) (> (length program) 0) (sequencep arguments)
               (seq-every-p (lambda (s) (and (stringp s) (not (string-search "\0" s)))) arguments)
               (not (string-search "\0" program)))
    (user-error "Terminal program and arguments must be strings without NUL"))
  (let* ((default-directory (file-name-as-directory directory))
         (configuration (current-window-configuration)))
    (condition-case err
        (portal-terminal--new
         nil nil name t (json-serialize (vconcat (list program) arguments))
         (file-name-nondirectory program))
      (error (set-window-configuration configuration)
             (portal-view-sync)
             (signal (car err) (cdr err))))))

;;;###autoload
(defun portal-terminal-focus ()
  "Give this buffer's native terminal keyboard focus."
  (interactive)
  ;; A terminal whose program runs elsewhere opens its view once a window
  ;; shows it, which Emacs runs at redisplay.
  (when (and portal-terminal--elsewhere (not portal-view--target)
             (get-buffer-window (current-buffer) t))
    (redisplay t))
  (unless (memq (current-buffer) (portal-view-buffers 'terminal))
    (user-error "No terminal in this buffer"))
  (portal-view-focus))

(defalias 'portal-terminal-unfocus #'portal-input-unfocus)

(defvar-local portal-terminal--closer nil
  "A function that ends this terminal in place of closing its view, or nil.
Called with no argument in the terminal's buffer.  A Rex block's buffer
ends its block this way, by killing the buffer, which asks first as
`portal-terminal-confirm-kill' says.")
(put 'portal-terminal--closer 'permanent-local t)

;;;###autoload
(defun portal-terminal-close ()
  "End this buffer's native shell.  Other terminal sessions keep running.
The buffer stays, saying that the terminal has ended.  In the buffer of
a Rex block, end the block instead, which kills the buffer: it asks
first as killing the buffer does, by `portal-terminal-confirm-kill'."
  (interactive)
  (portal-terminal--dismiss-quick)
  (if portal-terminal--closer
      (funcall portal-terminal--closer)
    (portal-view-close)))

(defun portal-terminal--kill-query ()
  "Ask before this terminal's buffer is killed with its program running.
Return non-nil to kill it.  See `portal-terminal-confirm-kill'.  A
terminal whose program runs elsewhere, a Rex block's, asks in its own
way, as only its server can say whether it is busy."
  (or (not portal-terminal-confirm-kill)
      portal-terminal--elsewhere
      (not (portal-terminal-metadata))
      portal-terminal--exited
      (y-or-n-p (format "Kill terminal %s and its running shell? " (buffer-name)))))

(defun portal-terminal--dismiss-quick ()
  "Dismiss the quick panel when it shows this buffer."
  (when-let* ((window (get-buffer-window (current-buffer))))
    (when (and portal-terminal--quick-root (eq window (portal-terminal-quick--window)))
      (save-current-buffer (portal-terminal-quick-dismiss)))))

(defun portal-terminal-close-all ()
  "End every terminal whose view is open: Portal's shells and Rex blocks.
Each Rex block among them ends as killing its buffer ends it, asking
first, by name, about each that may be busy; one kept keeps its buffer.
Rex blocks never shown in Emacs are left alone.  Quitting Emacs needs
none of this, and ends no Rex block."
  (interactive)
  (dolist (buffer (portal-view-buffers 'terminal))
    (when (buffer-live-p buffer)
      (with-current-buffer buffer (portal-terminal-close)))))


(defun portal-terminal--switch (buffer)
  "Select terminal BUFFER and remember the previously selected terminal."
  (when (window-parameter nil 'portal-terminal-quick)
    (user-error "Dismiss the quick terminal before switching ordinary terminals"))
  (let ((previous (current-buffer)))
    (switch-to-buffer buffer)
    (unless (eq previous buffer) (setq portal-terminal--last-buffer previous))))

(defun portal-terminal--in-order ()
  "Return the terminals' buffers in the order of the sidebar of terminals.
That is `portal-terminal-sidebar-buffers': by default each Rex session's
blocks, the sessions in their server's order and a session's blocks in
the order their buffers were made, then Portal's own terminals in the
order they were made; quick terminals are left out.  With entries of
your own, the terminals in them.  It is the same whether the sidebar is
shown or not, and `portal-terminal-next', `-previous' and
`-select-index' walk it.
Without Rex loaded there are no blocks, and it is `portal-terminal-buffers'."
  (if (featurep 'portal-rex)
      (progn (require 'portal-terminal-sidebar) (portal-terminal-sidebar-buffers))
    (portal-terminal-buffers)))

(defun portal-terminal-next (&optional previous)
  "Select the next terminal in the sidebar's order, or PREVIOUS when non-nil.
After the last comes the first.  From a buffer that is not one of them,
the next is the first and the previous the last.  The order is
`portal-terminal--in-order'."
  (interactive)
  (let* ((buffers (or (portal-terminal--in-order) (user-error "No terminal buffers")))
         (index (cl-position (current-buffer) buffers)))
    (portal-terminal--switch
     (nth (cond (index (mod (+ index (if previous -1 1)) (length buffers)))
                (previous (1- (length buffers)))
                (t 0))
          buffers))))
(defun portal-terminal-previous ()
  "Select the previous terminal in the sidebar's order; before the first, the last."
  (interactive) (portal-terminal-next t))
(defun portal-terminal-last ()
  "Select the last terminal used in this pane."
  (interactive)
  (unless (memq portal-terminal--last-buffer (portal-terminal-buffers))
    (user-error "No previous terminal"))
  (portal-terminal--switch portal-terminal--last-buffer))
(defun portal-terminal-select-index ()
  "Select terminal 0 through 9 in the sidebar's order, by the digit of the key
that ran this command, such as s-1.  Terminal 0 is the sidebar's first
row, folded or not; the order is `portal-terminal--in-order'."
  (interactive)
  (let ((buffer (nth (- (event-basic-type last-command-event) ?0) (portal-terminal--in-order))))
    (unless buffer (user-error "No terminal at that index"))
    (portal-terminal--switch buffer)))
(defvar-local portal-terminal--renamer nil
  "A function that renames this terminal in place of renaming its buffer, or nil.
Called with no argument, it returns the name to start from; called with
a name, it gives the terminal that name.  A Rex block's buffer renames
its block this way, and its buffer's name follows the block's.")
(put 'portal-terminal--renamer 'permanent-local t)

(defun portal-terminal-rename (name)
  "Rename the current terminal buffer to NAME.
Portal never renames it again: titles and directory changes leave it.
In the buffer of a Rex block, NAME is the block's new label instead, on
its server, and the buffer's name follows it."
  (interactive (list (read-string "Terminal name: " (if portal-terminal--renamer
                                                        (funcall portal-terminal--renamer)
                                                      (buffer-name)))))
  (when portal-terminal--quick-root
    (user-error "Quick terminals are named by their project"))
  (if portal-terminal--renamer
      (funcall portal-terminal--renamer name)
    (rename-buffer name t)))
(defun portal-terminal-set-project (directory)
  "Assign this terminal to the project containing DIRECTORY.
The assignment lasts until the next one: the shell changing directory
does not change it.  With a nil DIRECTORY, or interactively with a prefix
argument, the terminal belongs to no project.  Its name stays as it is."
  (interactive
   (list (unless current-prefix-arg
           (read-directory-name "Project containing: " portal-terminal--directory nil t))))
  (unless (portal-terminal--p (current-buffer))
    (user-error "No terminal in this buffer"))
  (when portal-terminal--quick-root
    (user-error "Quick terminals belong to the project they were opened for"))
  (setq portal-terminal--project
        (and directory (or (portal-project-root directory)
                           (user-error "No project contains %s" directory))))
  (run-hook-with-args 'portal-terminal--changed-functions (list :project portal-terminal--project))
  (message "Terminal project: %s"
           (if portal-terminal--project (abbreviate-file-name portal-terminal--project) "none")))
(defun portal-terminal--split (side)
  "Split toward SIDE and start a new independent shell there."
  (let ((configuration (current-window-configuration)))
    (condition-case err
        (progn (select-window (split-window nil nil side)) (portal-terminal-new))
      (error (set-window-configuration configuration) (signal (car err) (cdr err))))))
(defun portal-terminal-split-below ()
  "Split the pane top/bottom and start a shell in the bottom pane."
  (interactive) (portal-terminal--split 'below))
(defun portal-terminal-split-right ()
  "Split the pane left/right and start a shell in the right pane."
  (interactive) (portal-terminal--split 'right))
(defun portal-terminal-kill-pane ()
  "End this shell and remove its Emacs pane when possible.
Whether to ask first follows `portal-terminal-confirm-kill'."
  (interactive)
  (let ((window (selected-window)))
    (when (and (kill-buffer (current-buffer)) (window-live-p window) (not (one-window-p t)))
      (delete-window window))))
(defun portal-terminal-zoom ()
  "Toggle the selected pane between its layout and a full-frame view."
  (interactive)
  (let ((configuration (frame-parameter nil 'portal-terminal-zoom)))
    (if configuration
        (progn (set-frame-parameter nil 'portal-terminal-zoom nil)
               (set-window-configuration configuration))
      (set-frame-parameter nil 'portal-terminal-zoom (current-window-configuration))
      (delete-other-windows))))

(provide 'portal-terminal)
(require 'portal-terminal-bindings)
(require 'portal-terminal-copy)
(require 'portal-terminal-quick)
(require 'portal-terminal-choose)
;;; portal-terminal.el ends here
