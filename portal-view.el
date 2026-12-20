;;; portal-view.el --- The shared Portal view lifecycle -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;; A buffer has at most one Portal view.  The view stays in the pane it is in
;; while that pane shows the buffer, whichever pane is selected, and moves only
;; when the pane goes, when the buffer is switched into the selected pane, or
;; when RET or a click takes it; other panes showing the buffer show its text,
;; a placard saying where the view is, and a dimmed still of the view.  It is
;; hidden, not ended, while no pane shows it (docs/adr/0001).  This file makes every native lifecycle call,
;; addressing each view by its native target, such as "terminal:1"
;; (docs/adr/0002).  It also owns the one pipe that carries every native
;; notification to Emacs, as records of the form "TYPE TARGET FIELD...".

(require 'cl-lib)
(require 'portal-build)

(declare-function pgtk-backend-display-class "pgtkfns.c" (&optional terminal))
(declare-function portal--open "portal-view" (kind options))
(declare-function portal--place "portal-view" (target edges title))
(declare-function portal--hide "portal-view" (target))
(declare-function portal--close "portal-view" (target))
(declare-function portal--inspect "portal-view" (target))
(declare-function portal--drawn "portal-view" ())
(declare-function portal--still "portal-view" (target background &optional opacity))
(declare-function portal--still-data "portal-view" (target))
(declare-function portal--channel "portal-view" (process))
(declare-function portal--input "portal-input" (target action &optional serial))

(defvar portal-view-load-hook nil "Hook run after the native module loads.")
(defvar portal-view-open-hook nil
  "Normal hook run in a buffer that has just taken a Portal view.
Whether `portal-view-open' opened the view or `portal-view-adopt' took
one already open: the buffer has its target and is among
`portal-view-buffers'.")
(defvar portal-view-close-hook nil
  "Normal hook run in a buffer whose Portal view has just closed.
The buffer has no target by then, and may be about to be killed.")
(defvar portal-view-moved-hook nil
  "Normal hook run in a buffer whose Portal view has moved to another pane.
It runs once `portal-view--window' is the new pane, or nil once the view
is hidden, whether the view moved with the windows or was taken to the
selected pane, as by `portal-view-focus'.")

(defvar portal-view-record-handlers nil
  "How to handle each type of native record, as (\"TYPE\" . FUNCTION).
The native module sends each record as a line \"TYPE TARGET FIELD...\".
FUNCTION is called with TARGET and each FIELD string as arguments, with
TARGET's buffer current.  It runs inside a process filter, so it must
never prompt; it queues commands through `unread-command-events'.
Records for unknown targets, or of types with no handler, are dropped.")

(defvar portal-view-feature-record-handlers nil
  "Handlers for records independent of a Portal view, as (TYPE . FUNCTION).
FUNCTION receives the record's remaining words, without selecting a buffer.
Like view handlers it runs in a process filter and only queues interactive
work for the command loop. Feature record types take precedence over views.")

(defvar portal-view--channel nil "The pipe process that receives native records.")
(defvar portal-view--pending "" "The start of a record whose end is still to come.")

(defvar portal-view--buffers nil "Buffers with a Portal view, in creation order.")
(defvar-local portal-view--target nil
  "This buffer's native target.
It is non-nil exactly while the buffer is in `portal-view--buffers'.")
(defvar-local portal-view--window nil "The window showing this buffer's view, or nil.")
(defvar-local portal-view--geometry nil
  "The placement last sent to the native view, or nil while it is hidden.
The form is (FRAME FRAME-PIXEL-HEIGHT EDGES).")
(defvar-local portal-view--shrunk nil
  "The view's placement before the minibuffer shrank its pane, or nil.
It is non-nil while the active minibuffer of the pane's frame covers
the bottom of the pane for a moment: see `portal-view-shrunk-hook'.")

(defvar portal-view-shrunk-hook nil
  "Hook run in a view's buffer as the minibuffer starts or stops shrinking it.
That is, its pane.  The minibuffer shrinks a pane while it is active in
the pane's frame, the frame keeps its size, and the pane, not selected
and at the frame's bottom, keeps its left, top and right edges and has
its bottom edge higher than before the minibuffer was used;
`portal-view-shrunk-p' says whether it does now.
The hook runs before the view is placed in the shrunk pane, and after
it is placed in the pane once the shrinking ends, as when the minibuffer
closes, or is left for the pane itself, or the frame or the windows'
layout change.  A view hidden meanwhile stays shrunk until it is placed
again.")
(defvar portal-view--live-windows nil
  "The live windows of every frame at the last `portal-view-sync'.
A selected pane among them that did not show a buffer then, and shows it
now, had the buffer switched into it; a pane not among them came from a
split, or a new frame, since.")
(defvar-local portal-view--showing nil
  "The windows that showed this buffer when its view was last placed.")
(defvar-local portal-view--veil nil
  "The overlay that hides the buffer's text in the pane that has its view.
It covers the whole buffer, displayed as nothing in `portal-view--window'
alone, and is deleted, kept for reuse, while the view is in no pane.")
(defvar-local portal-view--closed-text nil
  "What this buffer says once its view has closed, or nil.
It is non-nil exactly while the buffer's text is a placard, written by
`portal-view-placard'.")

(defcustom portal-view-stills t
  "Whether a pane that shows a view's buffer without the view shows a still.
A buffer's view is in one pane.  Any other pane showing the buffer shows
its text, a placard that says where the view is, and when this is
non-nil, a dimmed picture of the view under it, no larger than the view
and fitted to the pane.  A buffer with text of its own, a drawing's,
shows the still above that text, and the pane goes to the buffer's start
when its still first shows.  The still is a picture, not a second
view: it is taken when such a pane appears, when the view moves to
another pane and when the view's page finishes loading, a drawing's
when its app has drawn it, and stays as it is until the next of those.
Changes with `setopt' or Customize apply to open views.  Portal takes
stills on macOS only so far."
  :type 'boolean
  :set (lambda (symbol value)
         (set-default symbol value)
         (when (fboundp 'portal-view-sync) (portal-view-sync)))
  :group 'portal)

(defconst portal-view--still-opacity 0.45
  "How much of a view shows in its still, over the frame's background.
Dimmed, the still does not read as the view itself, nor a terminal's as
one that hangs.")
(defvar-local portal-view--still nil
  "This buffer's latest still, as (DATA WIDTH HEIGHT), or nil.
DATA is the PNG the module took, dimmed already.  WIDTH and HEIGHT are
the size of the view's pane then, in pixels: a still is shown no larger.")
(defvar-local portal-view--still-panes nil
  "The panes that show this buffer's still, as (WINDOW . OVERLAY).
They are the panes showing the buffer without its view, while the view
is in another.  Each overlay is empty, shows in its pane alone, and
displays the still, fitted to that pane, as an image.")
(defvar-local portal-view--stills-wanted nil
  "Non-nil while the module takes stills of this buffer's view.")
(defvar portal-view--stills-refused nil
  "Non-nil once the module has refused a still, as Linux's does.
It is not asked again.")

(defun portal-view--unsupported ()
  "Why this Emacs and its selected frame cannot run native views, or nil.
Problems that need another Emacs build come before those a frame fixes."
  (cond
   ((version< emacs-version "31.1")
    (format "Portal native views need Emacs 31.1 or newer; this is Emacs %s"
            emacs-version))
   ((not (memq system-type '(darwin gnu/linux)))
    (format "Portal native views run only on macOS and Linux; this Emacs runs on %s"
            system-type))
   ((not (fboundp 'module-load))
    "Portal native views need an Emacs built with dynamic modules (--with-modules)")
   ((eq system-type 'darwin)
    (cond
     ((not (featurep 'ns))
      "Portal native views need an Emacs built for the macOS graphical interface (--with-ns)")
     ((not (eq window-system 'ns))
      "Portal native views need a graphical Emacs frame; this frame is a text terminal")))
   ((not (featurep 'pgtk))
    "Portal native views need an Emacs built with pure GTK, for Wayland (--with-pgtk)")
   ((not (eq window-system 'pgtk))
    "Portal native views need a graphical Emacs frame; this frame is a text terminal")
   ;; GDK can put a pgtk frame on X11 or in a browser, where no view could go.
   ((not (equal (pgtk-backend-display-class) "GdkWaylandDisplay"))
    (format "Portal native views need a frame on Wayland; this frame's display is a %s"
            (pgtk-backend-display-class)))))

(defun portal-view--load ()
  "Load the native module and connect its record pipe, before any native view."
  (unless (featurep 'portal-native-module)
    (when-let* ((reason (portal-view--unsupported)))
      (user-error "%s" reason))
    (when (fboundp 'portal--bind)
      (user-error "Restart Emacs to replace the old Portal native modules"))
    (portal-build-load-module)
    (run-hooks 'portal-view-load-hook))
  ;; After a package upgrade reloads Portal's Lisp, check the loaded module.
  (portal-build-check-loaded-module)
  (unless (fboundp 'portal--web-load)
    (user-error "Restart Emacs to load the rebuilt Portal native module"))
  (unless (process-live-p portal-view--channel)
    (setq portal-view--pending ""
          portal-view--channel (make-pipe-process :name "portal-view-records" :noquery t
                                                  :coding 'utf-8-unix
                                                  :filter #'portal-view--receive))
    (portal--channel portal-view--channel)))

(defun portal-view--consume-lines (pending text receiver)
  "Deliver complete lines from PENDING and TEXT to RECEIVER; return the tail.
Pipes carry short records, independently of OS read boundaries.
RECEIVER must queue interactive work for the command loop, not run it here."
  (let ((input (concat pending text)) (start 0))
    (while (string-match "\n" input start)
      (let ((end (match-beginning 0)))
        (funcall receiver (substring input start end))
        (setq start (1+ end))))
    (substring input start)))

(defvar portal-view-records-hook nil
  "Normal hook run after native records are handled.
Records change what buffers know about their views outside any command:
a page a hosted app shows, a terminal's title or directory.  The hook runs
from a timer once the records' process filter has returned, so its
functions may prompt or wait for process output; several batches handled
before it runs share one run, and records handled while it runs earn one
more run after it returns, never a nested one.")

(defvar portal-view--records-hook-state nil
  "How `portal-view-records-hook' stands: nil, `scheduled', `running' or
`again', for records handled while it runs, which earn one more run after
it returns rather than a nested one.")

(defun portal-view--run-records-hook ()
  "Run `portal-view-records-hook' for the records handled since it last ran."
  (setq portal-view--records-hook-state 'running)
  (unwind-protect (run-hooks 'portal-view-records-hook)
    (if (eq portal-view--records-hook-state 'again)
        (progn (setq portal-view--records-hook-state 'scheduled)
               (run-at-time 0 nil #'portal-view--run-records-hook))
      (setq portal-view--records-hook-state nil))))

(defun portal-view--receive (_process text)
  "Dispatch each native record completed by TEXT, then schedule the hook.
A fragment that completes no record schedules nothing."
  (let (handled)
    (setq portal-view--pending
          (portal-view--consume-lines portal-view--pending text
                                      (lambda (record)
                                        (setq handled t)
                                        (portal-view--dispatch record))))
    (when handled
      (pcase portal-view--records-hook-state
        ('nil (setq portal-view--records-hook-state 'scheduled)
              (run-at-time 0 nil #'portal-view--run-records-hook))
        ('running (setq portal-view--records-hook-state 'again))))))

(defun portal-view--read-records ()
  "Handle the records already in the pipe, without waiting or running timers."
  (when (process-live-p portal-view--channel)
    (accept-process-output portal-view--channel 0 nil 1)))

(defun portal-view--dispatch (record)
  "Call RECORD's handler with its target's buffer current.
Errors are only reported: the records after this one must still arrive."
  (with-demoted-errors "Portal record: %S"
    (pcase-let* ((`(,type ,target . ,fields) (split-string record " "))
                 (feature-handler (cdr (assoc type portal-view-feature-record-handlers)))
                 (handler (cdr (assoc type portal-view-record-handlers))))
      (if feature-handler
          (apply feature-handler target fields)
        (when-let* ((buffer (and handler target (portal-view--target-buffer target))))
          (with-current-buffer buffer
            (apply handler target fields)))))))

(defun portal-view--target-buffer (target)
  "Return the live buffer whose view is TARGET, or nil."
  (cl-find target (portal-view-buffers) :test #'equal
           :key (lambda (buffer) (buffer-local-value 'portal-view--target buffer))))

(defun portal-view--with-frame-title (frame function)
  "Call FUNCTION with a unique title that FRAME carries during the call.
The native module finds FRAME's window by this title."
  (let ((title (frame-parameter frame 'title))
        (token (make-temp-name "portal-host-")))
    (unwind-protect
        (progn
          (set-frame-parameter frame 'title token)
          (funcall function token))
      (set-frame-parameter frame 'title title))))

(defun portal-view--hooks (install)
  "INSTALL the global hooks, or remove them when INSTALL is nil."
  (dolist (entry '((window-state-change-functions . portal-view-sync)
                   (window-selection-change-functions . portal-view-sync)
                   (delete-frame-functions . portal-view--frame-deleted)
                   (kill-emacs-hook . portal-view--close-all)))
    (if install
        (add-hook (car entry) (cdr entry))
      (remove-hook (car entry) (cdr entry))))
  (when (featurep 'pgtk)
    (if install
        (advice-add 'handle-focus-out :around #'portal-view--keep-frame-focus)
      (advice-remove 'handle-focus-out #'portal-view--keep-frame-focus))))

;; On pgtk a view takes the keyboard as a widget of the frame's window, and
;; GTK tells Emacs's own widget that it lost the keyboard: Emacs then
;; reports the frame unfocused, though its window has the keyboard still.
;; On macOS a frame is focused while its window is the key window, whatever
;; in it has the keyboard, and Portal keeps it so here: `frame-focus-state'
;; stays t, and neither `focus-out-hook' nor `after-focus-change-function'
;; runs, when a view of the frame takes the keyboard.  The module gives the
;; keyboard back to Emacs's widget before the window itself loses it, so a
;; focus-out that arrives while no view of the frame has the keyboard is
;; the real one, and is handled as ever.

(defun portal-view--keyboard-in-frame-p (frame)
  "Whether a Portal view placed in FRAME has the keyboard of FRAME's window.
A view keeps its window's keyboard while the window is without it, as
when another application is in front: `:active' says the window has it."
  (cl-some (lambda (buffer)
             (with-current-buffer buffer
               (and (eq frame (car portal-view--geometry))
                    (let ((state (ignore-errors (portal--inspect portal-view--target))))
                      (and (plist-get state :focused) (plist-get state :active))))))
           (portal-view-buffers)))

(defun portal-view--keep-frame-focus (handle event)
  "Call HANDLE, `handle-focus-out', with EVENT unless a view took the keyboard.
Around advice, in place while any Portal view is open on pgtk."
  (unless (portal-view--keyboard-in-frame-p (nth 1 event))
    (funcall handle event)))

(defun portal-view-open (kind options)
  "Open a Portal view of KIND for the current buffer and return its target.
KIND is a symbol, `terminal' or `web'.  OPTIONS is a plist for that kind.
The view appears in a pane showing the buffer, in any frame, and stays
in that pane while it shows the buffer: see `portal-view--sync-buffer'
for when it moves.  It is hidden while no pane shows the buffer, and ends
when the buffer is killed or changes major mode."
  (when portal-view--target (error "This buffer already has a Portal view"))
  (portal-view--load)
  (portal-view-adopt (portal--open (symbol-name kind) options)))

(defun portal-view-adopt (target)
  "Make the current buffer present the open Portal view TARGET, and return it.
TARGET is a view no buffer has yet, such as a window a web page opened.
From then on the view behaves as if `portal-view-open' had opened it.  If
the buffer cannot take it, as when it has a view already, it is closed."
  (when portal-view--target
    (portal--close target)
    (error "This buffer already has a Portal view"))
  (let (ready)
    (unwind-protect
        (progn
          (setq portal-view--target target)
          (unless portal-view--buffers (portal-view--hooks t))
          (setq portal-view--buffers (append portal-view--buffers (list (current-buffer))))
          (add-hook 'kill-buffer-hook #'portal-view-close 90 t)
          (add-hook 'change-major-mode-hook #'portal-view-close 90 t)
          (portal-view--sync-buffer (current-buffer))
          (setq ready t))
      (unless ready (portal-view-close)))
    (run-hooks 'portal-view-open-hook)
    target))

(defun portal-view-close ()
  "End the current buffer's Portal view, if it has one."
  (when-let* ((target portal-view--target))
    (setq portal-view--buffers (delq (current-buffer) portal-view--buffers)
          portal-view--target nil
          portal-view--window nil
          portal-view--geometry nil
          portal-view--showing nil)
    (remove-hook 'kill-buffer-hook #'portal-view-close t)
    (remove-hook 'change-major-mode-hook #'portal-view-close t)
    (when portal-view--veil
      (delete-overlay portal-view--veil)
      (setq portal-view--veil nil))
    ;; Closing ends the module's stills with the view.
    (setq portal-view--stills-wanted nil)
    (portal-view--sync-stills nil)
    (unless portal-view--buffers
      (portal-view--hooks nil)
      (setq portal-view--live-windows nil))
    (portal--close target)
    ;; The placard would say the view is in another pane.
    (when-let* ((text portal-view--closed-text))
      (setq portal-view--closed-text nil)
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert text "\n")))
    (run-hooks 'portal-view-close-hook)))

(defun portal-view-placard (noun closed)
  "Make the current buffer's text a placard for its view, a NOUN.
NOUN names what the view shows, such as \"terminal\" or \"page\".  The
view covers the text in the pane that has it, where the text is hidden
too, as a view may show what is behind it, so the placard is read in the
other panes showing the buffer: it says the view is in another pane
and how to bring it here, as a browser's picture in picture leaves a
placard where its video was.  Once the view closes, the text becomes
CLOSED, a sentence such as \"This terminal has ended.\"."
  (let ((inhibit-read-only t))
    (erase-buffer)
    (insert (format "This %s is showing in another pane.\nRET or a click brings it here.\n"
                    noun)))
  (setq portal-view--closed-text closed))

(defun portal-view-target (&optional window)
  "Return the target of the Portal view shown in WINDOW, or nil.
WINDOW defaults to the selected window.  Other windows showing the same
buffer show only its text, a placard, so they have no target; the
buffer's own view, wherever it is, is `portal-view--target' there."
  (let ((window (or window (selected-window))))
    (with-current-buffer (window-buffer window)
      (and (eq window portal-view--window) portal-view--target))))

(defun portal-view-buffers (&optional kind)
  "Return the buffers that have a Portal view, in creation order.
With KIND, a symbol such as `terminal', return only views of that kind."
  (let ((prefix (and kind (format "%s:" kind))))
    ;; Always a fresh list: closing a view while iterating edits the original.
    (cl-loop for buffer in portal-view--buffers
             when (and (buffer-live-p buffer)
                       (or (null prefix)
                           (string-prefix-p prefix (buffer-local-value 'portal-view--target buffer))))
             collect buffer)))

(defun portal-view--selected-pane ()
  "Return the selected pane: the selected window, or the minibuffer's origin.
While the active minibuffer is selected, the pane is the window it returns
to, so that a buffer previewed there, such as by Consult, shows its view."
  (let ((window (selected-window)))
    (or (and (eq window (active-minibuffer-window)) (minibuffer-selected-window))
        window)))

(defun portal-view-shrunk-p ()
  "Whether the minibuffer shrinks the pane of the current buffer's view.
See `portal-view-shrunk-hook'."
  (and portal-view--shrunk t))

(defun portal-view--minibuffer-active-p (frame)
  "Whether FRAME's minibuffer window is the active minibuffer's."
  (let ((minibuffer (and (frame-live-p frame) (minibuffer-window frame))))
    (and (window-live-p minibuffer) (minibuffer-window-active-p minibuffer))))

(defun portal-view--shrunk-by-minibuffer (base geometry window)
  "Whether GEOMETRY is BASE with only its bottom raised by the minibuffer.
BASE and GEOMETRY are placements, as `portal-view--geometry' has them;
WINDOW is the pane of GEOMETRY, which must not be the selected window
and must be at the bottom of its frame, just above the minibuffer: a
pane split, or grown into, from below has another window there."
  (and base geometry (not (eq window (selected-window)))
       (window-at-side-p window 'bottom)
       (eq (car base) (car geometry))
       (eql (nth 1 base) (nth 1 geometry))
       (let ((before (nth 2 base)) (after (nth 2 geometry)))
         (and (= (aref before 0) (aref after 0))
              (= (aref before 1) (aref after 1))
              (= (aref before 2) (aref after 2))
              (< (aref after 3) (aref before 3))))
       (portal-view--minibuffer-active-p (car geometry))))

(defun portal-view--sync-buffer (buffer)
  "Place BUFFER's view in its chosen window, or hide it when no window shows it.
The view stays in its window while that window shows BUFFER, whichever
window is selected.  It moves to the selected pane when BUFFER was
switched into it: the pane shows BUFFER now, was live at the last
`portal-view-sync' and did not show BUFFER then, as after
`switch-to-buffer' or a preview from the minibuffer.  A pane a split
made since never takes the view this way.  When its window goes or shows
another buffer, the view goes to the selected pane if that shows BUFFER,
else to the first window showing it, in any frame.  Placing the view in
another frame moves it there.  Nothing is sent when nothing moved.
`portal-view-focus' takes the view into the selected pane as well."
  (with-current-buffer buffer
    (let* ((windows (get-buffer-window-list buffer nil t))
           (selected (portal-view--selected-pane))
           (window (cond ((and (memq selected windows)
                               (memq selected portal-view--live-windows)
                               (not (memq selected portal-view--showing)))
                          selected)
                         ((memq portal-view--window windows) portal-view--window)
                         ((memq selected windows) selected)
                         (t (car windows))))
           (frame (and window (window-frame window)))
           (geometry (and window (list frame (frame-pixel-height frame)
                                       (vconcat (window-inside-pixel-edges window)))))
           (base (or portal-view--shrunk portal-view--geometry))
           ;; A view hidden while shrunk, as by a preview of another
           ;; buffer in its pane, stays so until it is placed again: its
           ;; grid while hidden is the shrunk pane's, which goes nowhere.
           (shrunk (and (if (and portal-view--shrunk (null geometry))
                            t
                          (portal-view--shrunk-by-minibuffer base geometry window))
                        base)))
      ;; Shrinking starts before the view is placed in the shrunk pane, and
      ;; ends after it is placed in the pane it has then.
      (when (and shrunk (not portal-view--shrunk))
        (setq portal-view--shrunk shrunk)
        (run-hooks 'portal-view-shrunk-hook))
      (unless (equal geometry portal-view--geometry)
        (if geometry
            (portal-view--with-frame-title
             frame (lambda (title)
                     (portal--place portal-view--target (nth 2 geometry) title)))
          (portal--hide portal-view--target))
        (portal-view--drawn-soon (or frame (car portal-view--geometry)))
        (setq portal-view--geometry geometry))
      (when (and portal-view--shrunk (not shrunk))
        (setq portal-view--shrunk nil)
        (run-hooks 'portal-view-shrunk-hook))
      (let ((moved (not (eq window portal-view--window))))
        (setq portal-view--window window
              portal-view--showing windows)
        (portal-view--veil window)
        (portal-view--sync-stills moved)
        (when moved (run-hooks 'portal-view-moved-hook))))))

(defvar portal-view--drawn-timer nil
  "The timer that tells the module Emacs has drawn its frames, or nil.")

(defun portal-view--drawn ()
  "Tell the module that Emacs has drawn the panes of the views it placed."
  (setq portal-view--drawn-timer nil)
  ;; A view placed by a command, not by redisplay, has its pane drawn now.
  (redisplay t)
  (portal--drawn))

(defun portal-view--drawn-soon (frame)
  "Have the module told once Emacs has drawn FRAME, where a view changed.
Emacs places a view while it lays its panes out, before it draws them.
On pgtk the module holds the frame's window back from the screen from
then until it hears that Emacs has drawn, so that the pane and the view
change in one frame; a timer says so, as timers run once redisplay is
done.  Elsewhere a window's views and Emacs's drawing reach the screen
together by themselves, and nothing is told."
  (when (and (frame-live-p frame) (eq (framep frame) 'pgtk)
             (not portal-view--drawn-timer))
    (setq portal-view--drawn-timer (run-at-time 0 nil #'portal-view--drawn))))

(defun portal-view--veil (window)
  "Hide the current buffer's text in WINDOW, the pane that has its view.
A view may show what is behind it, and the text behind it is Emacs's: a
placard, or a file such as a drawing's.  The text stays in every other
pane showing the buffer.  With WINDOW nil, the text is hidden nowhere."
  (let ((veil portal-view--veil))
    (cond
     ((null window) (when veil (delete-overlay veil)))
     (t
      (unless veil
        ;; Text inserted at its end, or into the emptied buffer, is hidden too.
        (setq veil (make-overlay 1 1 nil nil t)
              portal-view--veil veil)
        ;; Displayed as nothing, not `invisible': motion commands and the
        ;; command loop read `invisible' without regard to the overlay's
        ;; window, so it would stop point moving in the other panes.
        ;; `current-column' reads `display' so too, and says 0 there, but
        ;; a view's buffer is read-only: nothing is indented in it.
        (overlay-put veil 'display "")
        (overlay-put veil 'portal-view-veil t))
      (unless (eq (overlay-get veil 'window) window)
        (overlay-put veil 'window window))
      (let ((end (1+ (buffer-size))))
        (unless (and (eq (overlay-buffer veil) (current-buffer))
                     (eql (overlay-start veil) 1) (eql (overlay-end veil) end))
          (move-overlay veil 1 end (current-buffer))))))))

;; Stills.  The module takes the picture and dims it; Emacs shows it, as an
;; image in an overlay of each pane's own, so that panes of different sizes
;; each fit it, and scrolling, switching buffers and deleting panes need
;; nothing of the module.

(defun portal-view--sync-stills (moved)
  "Show the current buffer's still in each pane that shows it without its view.
Those panes are the ones of `portal-view--showing' other than the view's,
and none while the view is in no pane or `portal-view-stills' is nil.
Each gets an overlay of its own, fitted again when its size changes and
deleted with it.  A still is asked of the module when such a pane appears
and when the view MOVED, and besides that by `portal-view-retake-still'
alone; when the last of them goes, the module is told to take none and
the still is dropped."
  (let* ((panes (and portal-view-stills (not portal-view--stills-refused)
                     portal-view--target portal-view--window
                     (remq portal-view--window portal-view--showing)))
         (appeared (cl-remove-if (lambda (pane) (assq pane portal-view--still-panes)) panes)))
    (when (and panes (or appeared moved))
      (unless (portal-view--ask-for-still (window-frame (car panes)))
        (setq panes nil appeared nil)))
    (setq portal-view--still-panes
          (cl-remove-if (lambda (entry)
                          (unless (memq (car entry) panes)
                            (portal-view--fit-still (car entry) (cdr entry) t)
                            (delete-overlay (cdr entry))
                            t))
                        portal-view--still-panes))
    (dolist (pane appeared)
      (let* ((under portal-view--closed-text)
             (position (if under (1+ (buffer-size)) 1))
             ;; Under a placard it stays at the buffer's end, whatever the
             ;; buffer gets there; above other text, at its start.
             (overlay (make-overlay position position nil under under)))
        (overlay-put overlay 'window pane)
        (overlay-put overlay 'portal-view-still t)
        (push (cons pane overlay) portal-view--still-panes)))
    (if panes
        (dolist (entry portal-view--still-panes)
          (portal-view--fit-still (car entry) (cdr entry)))
      (when portal-view--stills-wanted
        (setq portal-view--stills-wanted nil)
        (ignore-errors (portal--still portal-view--target nil)))
      (setq portal-view--still nil))))

(defun portal-view-retake-still ()
  "Take the current buffer's still again, if any pane shows one.
For a view whose picture changes all at once without its page loading,
as a drawing's does when its app has drawn the document Emacs sent it:
the still taken when the page finished loading shows the app before
that.  It is not for following a view as it changes."
  (when (and portal-view--still-panes portal-view--stills-wanted)
    (portal-view--ask-for-still (window-frame (caar portal-view--still-panes)))))

(defun portal-view--ask-for-still (frame)
  "Ask the module for a still of the current buffer's view, now.
It is dimmed over FRAME's background, and arrives as a \"still\" record.
Return nil if the module refuses, as one that takes no stills does."
  (condition-case nil
      (progn
        (portal--still portal-view--target (portal-view--background frame)
                       portal-view--still-opacity)
        (setq portal-view--stills-wanted t))
    (error (setq portal-view--stills-refused t
                 portal-view--stills-wanted nil))))

(defun portal-view--background (frame)
  "Return FRAME's background color as an integer, #xRRGGBB.
A frame whose background has no color, a text terminal's, counts as
black or white by its `background-mode'."
  (pcase-let ((`(,red ,green ,blue)
               (or (when-let* ((color (face-background 'default frame t)))
                     (color-values color frame))
                   (if (eq (frame-parameter frame 'background-mode) 'dark)
                       '(0 0 0)
                     '(65535 65535 65535)))))
    (logior (ash (ash red -8) 16) (ash (ash green -8) 8) (ash blue -8))))

(defun portal-view--still-arrived (target)
  "Take the still the module has for TARGET, the current buffer's view.
Show it in every pane that shows the buffer without the view.  The
handler of the \"still\" record."
  (let ((data (portal--still-data target))
        (edges (nth 2 portal-view--geometry)))
    (when (and data edges portal-view--still-panes)
      (setq portal-view--still (list data (- (aref edges 2) (aref edges 0))
                                     (- (aref edges 3) (aref edges 1))))
      (dolist (entry portal-view--still-panes)
        (portal-view--fit-still (car entry) (cdr entry))))))

(setf (alist-get "still" portal-view-record-handlers nil nil #'equal)
      #'portal-view--still-arrived)

(defun portal-view--still-room (pane)
  "Return the room PANE has for the current buffer's still, or nil for none.
As (WIDTH . HEIGHT) in pixels: PANE's body below the placard's lines
and a line to spare, or for a buffer with text of its own, its body less
three lines, which that text keeps; and no more than the view's size
when the still was taken."
  (let* ((line (frame-char-height (window-frame pane)))
         (text (or (and portal-view--closed-text
                        (ignore-errors
                          (cdr (window-text-pixel-size pane 1 (max 1 (buffer-size))))))
                   (* 2 line)))
         (width (min (window-body-width pane t) (nth 1 portal-view--still)))
         (height (min (- (window-body-height pane t) text line) (nth 2 portal-view--still))))
    (and (> width 0) (>= height line) (cons width height))))

(defun portal-view--fit-still (pane overlay &optional remove)
  "Show the current buffer's still in OVERLAY, fitted to PANE, its pane.
Nothing changes while PANE's size and the still are what OVERLAY was
last fitted to.  Otherwise OVERLAY gets a new image, and the image it
had is flushed from the image cache, which keeps a decoded copy of each
size of each still until it evicts it.  The first image above a
buffer's own text brings PANE to the buffer's start.  With REMOVE, or
without a still or the room for one, OVERLAY shows nothing."
  (let ((fit (and (not remove) portal-view--still
                  (list (car portal-view--still)
                        (window-body-width pane t) (window-body-height pane t))))
        (old (overlay-get overlay 'portal-view-still-fit)))
    (unless (and (eq (car fit) (car old)) (equal (cdr fit) (cdr old)))
      (let* ((under portal-view--closed-text)
             (position (if under (1+ (buffer-size)) 1))
             (room (and fit (portal-view--still-room pane)))
             (image (and room (list 'image :type 'png :data (car fit) :scale 1
                                    :max-width (car room) :max-height (cdr room))))
             (text (and image (propertize " " 'display image))))
        (when-let* ((shown (overlay-get overlay 'portal-view-still-image)))
          (image-flush shown t))
        ;; A pane of a buffer with text of its own may show any part of it,
        ;; its end after a split of a drawing's pane: it goes to the start,
        ;; where the still is, the first time it has one to show.
        (when (and image (not under) (not (overlay-get overlay 'portal-view-still-seen)))
          (overlay-put overlay 'portal-view-still-seen t)
          (set-window-point pane (point-min))
          (set-window-start pane (point-min)))
        (unless (and (eql (overlay-start overlay) position) (eql (overlay-end overlay) position))
          (move-overlay overlay position position))
        (overlay-put overlay 'portal-view-still-fit fit)
        (overlay-put overlay 'portal-view-still-image image)
        (overlay-put overlay 'after-string (and under text))
        (overlay-put overlay 'before-string (and text (not under) (concat text "\n")))))))

(defun portal-view-sync (&optional _frame)
  "Place or hide each Portal view to match the windows showing its buffer.
Window change hooks call this with the frame that changed, but a change in
one frame can move a view out of another, so every view is synced.  Then
it records the live windows, against which the next sync tells a pane a
buffer was switched into from one a split made.  Call it directly where
the hooks do not run, such as in batch Emacs."
  (mapc #'portal-view--sync-buffer (portal-view-buffers))
  (setq portal-view--live-windows
        (and portal-view--buffers (window-list-1 nil 'nomini t))))

(defun portal-view-focus ()
  "Bring the current buffer's Portal view here and give it keyboard focus.
When the selected pane shows the buffer without its view, as a placard,
the view moves there first, from wherever it is."
  (unless portal-view--target (user-error "No Portal view in this buffer"))
  (redisplay t)
  (let ((pane (portal-view--selected-pane))
        (moved nil))
    (when (and (eq (window-buffer pane) (current-buffer))
               (not (eq pane portal-view--window)))
      (setq portal-view--window pane
            moved t))
    (portal-view--sync-buffer (current-buffer))
    (when moved (run-hooks 'portal-view-moved-hook)))
  (unless (portal--input portal-view--target "focus")
    (user-error "No visible Portal view to focus")))

(defun portal-view--frame-deleted (frame)
  "Hide the views in FRAME, which is being deleted, keeping their sessions.
The next sync places each one wherever its buffer is still shown."
  (dolist (buffer (portal-view-buffers))
    (with-current-buffer buffer
      (when (eq frame (car portal-view--geometry))
        (portal--hide portal-view--target)
        (setq portal-view--geometry nil
              portal-view--window nil)
        (portal-view--veil nil))
      (setq portal-view--showing (portal-view--outside frame portal-view--showing))
      (portal-view--sync-stills nil)))
  (setq portal-view--live-windows (portal-view--outside frame portal-view--live-windows)))

(defun portal-view--outside (frame windows)
  "Return the live WINDOWS that are not in FRAME."
  (cl-remove-if-not (lambda (window)
                      (and (window-live-p window) (not (eq (window-frame window) frame))))
                    windows))

(defun portal-view--close-all ()
  "End every Portal view, for Emacs shutdown."
  (dolist (buffer (portal-view-buffers))
    (with-current-buffer buffer (portal-view-close))))

(provide 'portal-view)
;;; portal-view.el ends here
