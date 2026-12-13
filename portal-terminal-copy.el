;;; portal-terminal-copy.el --- Navigate the live Ghostty grid -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'portal-terminal)
(require 'browse-url)
(require 'subr-x)

(declare-function portal--terminal-grid "portal-terminal" (target))
(declare-function portal--terminal-cells "portal-terminal" (target columns first last))
(declare-function portal--terminal-highlight "portal-terminal" (target columns anchor point))
(declare-function portal--terminal-scroll "portal-terminal" (target row prompt))
(declare-function portal--terminal-find "portal-terminal" (target query))
(declare-function portal--terminal-find-step "portal-terminal" (target backward))
(declare-function evil-normalize-keymaps "evil-core" (&optional state))
(declare-function evil-define-key* "evil-core" (state keymap key def &rest bindings))

;; A cell number is row * columns + column, counting from the oldest
;; retained row. No text is kept between commands.
(defvar-local portal-terminal--cell nil)
(defvar-local portal-terminal--columns nil)
;; C-e and M-f can reach the position just past a full row. Keep the
;; cursor on its last cell while the region includes that final glyph.
(defvar-local portal-terminal--after nil)
(defvar-local portal-terminal--anchor nil)
(defvar-local portal-terminal--selection nil)
(defvar-local portal-terminal--query nil)
(defvar portal-terminal-find-history nil)
(defvar portal-terminal-copy-mode)

(defun portal-terminal--shown ()
  (unless (derived-mode-p 'portal-terminal-mode)
    (user-error "This command needs a Portal terminal"))
  (or (portal-view-target) (user-error "Bring the terminal here with RET first")))

(defun portal-terminal--grid ()
  (pcase-let ((`(,cols ,rows ,top ,total) (portal--terminal-grid (portal-terminal--shown))))
    ;; A scrollbar update can trail the resize that changed ROWS.
    (setq total (max (+ top rows) total))
    (unless (and (> cols 0) (> rows 0)) (user-error "Terminal grid is not ready"))
    (when (and portal-terminal--cell
               (or (/= cols portal-terminal--columns)
                   (>= portal-terminal--cell (* total cols))
                   (> (or portal-terminal--anchor 0) (* total cols))))
      (portal-terminal-copy-mode -1)
      (user-error "Terminal grid changed, selection cleared"))
    (list cols rows top total)))

(defun portal-terminal--row-text (row)
  (let ((first (* row portal-terminal--columns)))
    (portal--terminal-cells (portal-terminal--shown) portal-terminal--columns
                            first (1- (+ first portal-terminal--columns)))))

(defun portal-terminal--region-point ()
  (+ portal-terminal--cell (if portal-terminal--after 1 0)))

(defun portal-terminal--bounds ()
  "Inclusive cells for a mark, visual selection, or just the cursor."
  (let* ((point portal-terminal--cell)
         (anchor (or portal-terminal--anchor point))
         (cols portal-terminal--columns))
    (pcase portal-terminal--selection
      ('line (let ((start (* cols (/ (min point anchor) cols)))
                   (end (1- (* cols (1+ (/ (max point anchor) cols))))))
               (if (< point anchor) (cons end start) (cons start end))))
      ('region (let ((end (portal-terminal--region-point)))
                 (cond ((< anchor end) (cons anchor (1- end)))
                       ((> anchor end) (cons (1- anchor) end))
                       (t (cons point point)))))
      (_ (cons anchor point)))))

(defun portal-terminal--paint ()
  (pcase-let ((`(,anchor . ,point) (portal-terminal--bounds)))
    (portal--terminal-highlight (portal-terminal--shown) portal-terminal--columns anchor point)))

(defun portal-terminal--clear-mark ()
  (setq portal-terminal--anchor nil portal-terminal--selection nil))

(defun portal-terminal--dismiss ()
  (when portal-terminal-copy-mode (portal-terminal-copy-mode -1)))

(defun portal-terminal--resumed ()
  (when (portal-input-focused-p) (portal-terminal--dismiss)))

(defvar portal-terminal-copy-mode-map
  (let ((map (make-sparse-keymap)))
    (keymap-set map "C-g" #'portal-terminal-copy-cancel)
    (keymap-set map "RET" #'portal-terminal-copy-return)
    (keymap-set map "C-c C-c" #'portal-terminal-copy-resume)
    map)
  "Extra keys while a terminal's copy cursor is visible.")

;; Share the first command's geometry with minor mode setup, never
;; across commands. An absolute jump already knows its destination.
(defvar portal-terminal--entry-grid nil)
(defvar portal-terminal--entry-motion nil)

(define-minor-mode portal-terminal-copy-mode
  "Navigate the live terminal with a separate keyboard cursor.
The first motion after leaving Ghostty turns this on.  Set a mark
with C-SPC, copy with M-w, and return to typing with C-c C-c.
RET follows a visible URL at the cursor, otherwise it resumes input."
  :lighter " Copy" :keymap portal-terminal-copy-mode-map
  (if portal-terminal-copy-mode
      (condition-case err
          (pcase-let ((`(,cols ,rows ,top ,total)
                       (or portal-terminal--entry-grid (portal-terminal--grid))))
            (when (or (portal-input-focused-p) portal-input--origin) (portal-input-unfocus))
            (setq portal-terminal--columns cols)
            (unless portal-terminal--cell
              (setq portal-terminal--cell
                    (pcase portal-terminal--entry-motion
                      ('first 0)
                      ('last (* cols (1- total)))
                      (_ (let ((row (+ top rows -1)))
                           (while (and (> row top) (string-blank-p (portal-terminal--row-text row)))
                             (cl-decf row))
                           (* row cols))))))
            (unless portal-terminal--entry-motion (portal-terminal--paint))
            (add-hook 'portal-input-focus-change-hook #'portal-terminal--resumed nil t)
            (add-hook 'portal-view-close-hook #'portal-terminal--dismiss nil t))
        (error (setq portal-terminal-copy-mode nil portal-terminal--cell nil)
               (signal (car err) (cdr err))))
    (remove-hook 'portal-input-focus-change-hook #'portal-terminal--resumed t)
    (remove-hook 'portal-view-close-hook #'portal-terminal--dismiss t)
    (when (and portal-view--target portal-terminal--cell)
      (portal--terminal-highlight portal-view--target portal-terminal--columns 0 -1))
    (portal-terminal--clear-mark)
    (setq portal-terminal--cell nil portal-terminal--after nil)))

(defun portal-terminal-copy-cancel ()
  "Drop the selection, or leave copy mode if there is none."
  (interactive)
  (if portal-terminal--anchor
      (progn (portal-terminal--clear-mark) (portal-terminal--paint))
    (portal-terminal--dismiss)
    (portal-terminal-find-end)))

(defun portal-terminal-copy-resume ()
  "Return the keyboard to Ghostty."
  (interactive)
  (portal-terminal--dismiss)
  (portal-terminal-find-end)
  (portal-terminal-focus))

(defun portal-terminal--begin (&optional motion)
  (let ((grid (portal-terminal--grid)))
    (unless portal-terminal-copy-mode
      (let ((portal-terminal--entry-grid grid)
            (portal-terminal--entry-motion motion))
        (portal-terminal-copy-mode 1)))
    grid))

(defun portal-terminal--move (how count)
  (pcase-let* ((`(,cols ,rows ,top ,total) (portal-terminal--begin how))
               (pos portal-terminal--cell)
               (row (/ pos cols))
               (x (+ (% pos cols) (if portal-terminal--after 1 0)))
               (limit (1- (* cols total)))
               (shift (pcase how
                        ('page (* count (max 1 (- rows 2))))
                        ('half (* count (max 1 (/ rows 2)))))))
    (setq portal-terminal--after nil
          portal-terminal--cell
          (max 0 (min limit
                      (pcase how
                        ('char (+ pos count (if (and (= x cols) (< count 0)) 1 0)))
                        ('row (+ (* cols (min (1- total) (max 0 (+ row count)))) (min x (1- cols))))
                        ('start (* cols row))
                        ('end
                         (let ((text (string-trim-right (portal-terminal--row-text row))))
                           (portal-terminal--row-position row (max 0 (+ count (string-width text))))))
                        ('first 0)
                        ('last (* cols (1- total)))
                        ((or 'page 'half) (+ pos (* cols shift)))
                        (_ (portal-terminal--word how row x total))))))
    (let* ((here (/ portal-terminal--cell cols))
           (desired (cond (shift (+ top shift))
                          ((< here top) here)
                          ((>= here (+ top rows)) (1+ (- here rows)))
                          (t top))))
      (unless (= desired top)
        (portal--terminal-scroll (portal-terminal--shown) (max 0 (min desired (- total rows))) nil)))
    (portal-terminal--paint)))

(defun portal-terminal--row-position (row column)
  (setq portal-terminal--after (>= column portal-terminal--columns))
  (+ (* row portal-terminal--columns) (min column (1- portal-terminal--columns))))

(defun portal-terminal--word (how row x total)
  ;; Read only the rows crossed. Convert string positions to cell columns
  ;; so a wide character earlier on the row doesn't shift later words.
  (let ((step (if (eq how 'back) -1 1)) found)
    (while (and (null found) (<= 0 row) (< row total))
      (let* ((text (portal-terminal--row-text row))
             (ascii (not (string-match-p "[^ -~]" text)))
             (start 0) (column 0))
        ;; Printable ASCII indexes are already columns. For other rows
        ;; measure each span once, without allocating growing prefixes.
        (while (and (if (< step 0) (< column x) (null found))
                    (string-match "[[:alnum:]_]+\\|[^[:space:][:alnum:]_]+" text start))
          (let* ((a (match-beginning 0)) (b (match-end 0))
                 (left (if ascii a (+ column (string-width text start a))))
                 (right (if ascii b (+ left (string-width text a b)))))
            (setq start b column right)
            (pcase how
              ('back (when (< left x) (setq found left)))
              ('next (when (> left x) (setq found left)))
              ('word-end (when (> (1- right) x) (setq found (1- right))))
              ('forward (when (> right x) (setq found right)))))))
      (unless found (cl-incf row step) (setq x (if (< step 0) portal-terminal--columns -1))))
    (if found (portal-terminal--row-position row found) portal-terminal--cell)))

(defmacro portal-terminal--motion (name doc how count)
  `(defun ,name (&optional n)
     ,doc
     (interactive "p")
     (let ((n (or n 1))) (portal-terminal--move ',how ,count))))

(portal-terminal--motion portal-terminal-forward-char "Move right N cells." char n)
(portal-terminal--motion portal-terminal-backward-char "Move left N cells." char (- n))
(portal-terminal--motion portal-terminal-next-line "Move down N rows." row n)
(portal-terminal--motion portal-terminal-previous-line "Move up N rows." row (- n))
(portal-terminal--motion portal-terminal-scroll-up "Advance N pages." page n)
(portal-terminal--motion portal-terminal-scroll-down "Go back N pages." page (- n))
(portal-terminal--motion portal-terminal-half-up "Go back N half pages." half (- n))
(portal-terminal--motion portal-terminal-half-down "Advance N half pages." half n)

(defun portal-terminal-beginning-of-line ()
  "Move to column zero."
  (interactive)
  (portal-terminal--move 'start 0))
(defun portal-terminal-end-of-line ()
  "Move after the row's text."
  (interactive)
  (portal-terminal--move 'end 0))
(defun portal-terminal-last-char ()
  "Move to the last character."
  (interactive)
  (portal-terminal--move 'end -1))
(defun portal-terminal-top ()
  "Move to the oldest row."
  (interactive)
  (portal-terminal--move 'first 0))
(defun portal-terminal-bottom ()
  "Move to the newest row."
  (interactive)
  (portal-terminal--move 'last 0))
(defun portal-terminal-forward-word ()
  "Move past a word."
  (interactive)
  (portal-terminal--move 'forward 0))
(defun portal-terminal-backward-word ()
  "Move back a word."
  (interactive)
  (portal-terminal--move 'back 0))
(defun portal-terminal-next-word ()
  "Move to the next word."
  (interactive)
  (portal-terminal--move 'next 0))
(defun portal-terminal-word-end ()
  "Move to the last cell of a word."
  (interactive)
  (portal-terminal--move 'word-end 0))

(defun portal-terminal-next-prompt (&optional count)
  "Jump by COUNT shell prompts when shell integration is available."
  (interactive "p")
  (portal-terminal--dismiss)
  (portal--terminal-scroll (portal-terminal--shown) (or count 1) t))

(defun portal-terminal-previous-prompt ()
  "Jump to the previous shell prompt."
  (interactive)
  (portal-terminal-next-prompt -1))

(defun portal-terminal-set-mark (&optional kind)
  "Start a region at the copy cursor.  KIND may also be visual or line."
  (interactive)
  (portal-terminal--begin)
  (setq portal-terminal--selection (or kind 'region)
        portal-terminal--anchor (if (eq portal-terminal--selection 'region)
                                    (portal-terminal--region-point)
                                  portal-terminal--cell))
  (portal-terminal--paint)
  (message "Terminal mark set"))

(defun portal-terminal-visual ()
  "Select cells inclusively."
  (interactive)
  (portal-terminal-set-mark 'visual))

(defun portal-terminal-visual-line ()
  "Select whole rows."
  (interactive)
  (portal-terminal-set-mark 'line))

(defun portal-terminal-copy ()
  "Save the selected terminal text in the kill ring."
  (interactive)
  (portal-terminal--begin)
  (unless portal-terminal--anchor (user-error "Set a terminal mark first"))
  (when (and (eq portal-terminal--selection 'region)
             (= (portal-terminal--region-point) portal-terminal--anchor))
    (user-error "Empty terminal region"))
  (pcase-let* ((`(,a . ,b) (portal-terminal--bounds))
               (text (portal--terminal-cells (portal-terminal--shown) portal-terminal--columns
                                             (min a b) (max a b))))
    (when (eq portal-terminal--selection 'line)
      (setq text (concat (string-trim-right text "[\r\n]+") "\n")))
    (kill-new text)
    (portal-terminal--clear-mark)
    (portal-terminal--paint)
    (message "Copied %d characters" (length text))))

(defun portal-terminal-copy-return ()
  "Open the HTTP(S) or mailto URL at the cursor, or resume input."
  (interactive)
  (portal-terminal--grid)
  (let* ((cols portal-terminal--columns)
         (row (/ portal-terminal--cell cols))
         (x (% portal-terminal--cell cols))
         (text (portal-terminal--row-text row))
         (start 0) (case-fold-search t) url)
    (while (and (not url) (string-match "\\b\\(?:https?://\\|mailto:\\)[^[:space:]<>\"']+" text start))
      (setq start (match-end 0))
      (when (and (<= (string-width text 0 (match-beginning 0)) x)
                 (< x (string-width text 0 start)))
        (setq url (string-trim-right (match-string 0 text) "[][.,;:!?)}]+"))))
    (if url (browse-url url) (portal-terminal-copy-resume))))

;; The minibuffer supplies the needle. Ghostty owns the highlights and
;; reports progress on the same notification pipe as title changes.
(defvar portal-terminal--finding nil)
(defvar-local portal-terminal--count nil)
(defvar-local portal-terminal--first-match nil)
(defvar portal-terminal--find-backward nil)
(defvar portal-terminal--find-timer nil)

(defun portal-terminal--search-report (state)
  (when-let* ((query portal-terminal--query)
              (total (plist-get state :search-total))
              (index (plist-get state :search-index))
              ((>= total 0)))
    ;; Ghostty reports a count before it selects a match. Stepping
    ;; before that notification can race the search thread.
    (when (and portal-terminal--first-match (> total 0))
      (let ((direction portal-terminal--first-match))
        (setq portal-terminal--first-match nil)
        (when (< index 0)
          (portal--terminal-find-step portal-view--target (eq direction 'previous)))))
    (let ((count (if (and (> total 0) (< index 0))
                     (format "%d matches" total)
                   (format "%d/%d" (1+ index) total))))
      (unless (equal count portal-terminal--count)
        (setq portal-terminal--count count)
        (cond ((and (eq portal-terminal--finding (current-buffer)) (active-minibuffer-window))
               (with-current-buffer (window-buffer (active-minibuffer-window))
                 (minibuffer-message " [%s]" count)))
              ((and (not (active-minibuffer-window)) (eq (window-buffer) (current-buffer)))
               (let ((message-truncate-lines t)) (message "%s %s" count query))))))))

(defun portal-terminal-find-end ()
  "Remove search highlights in the current terminal."
  (interactive)
  (when portal-terminal--query
    (when portal-view--target (portal--terminal-find portal-view--target ""))
    (setq portal-terminal--query nil portal-terminal--count nil portal-terminal--first-match nil)
    (remove-hook 'portal-terminal--changed-functions #'portal-terminal--search-report t)
    (remove-hook 'portal-view-close-hook #'portal-terminal-find-end t)))

(defun portal-terminal--search (query)
  (if (string-empty-p query)
      (portal-terminal-find-end)
    (unless (and portal-terminal--query (string-equal-ignore-case query portal-terminal--query))
      (portal-terminal--dismiss)
      (portal--terminal-find portal-view--target query)
      (setq portal-terminal--query query portal-terminal--count nil
            portal-terminal--first-match (if portal-terminal--find-backward 'previous 'next))
      (add-hook 'portal-terminal--changed-functions #'portal-terminal--search-report nil t)
      (add-hook 'portal-view-close-hook #'portal-terminal-find-end nil t))))

(defun portal-terminal--find-update ()
  (let ((query (minibuffer-contents-no-properties)))
    (with-current-buffer portal-terminal--finding
      (portal-terminal--search query))))

(defun portal-terminal--find-soon ()
  ;; The worker answers asynchronously, without a query ID. Coalesce bursts
  ;; of typing so an intermediate match can't consume the first step.
  (when portal-terminal--find-timer (cancel-timer portal-terminal--find-timer))
  (let ((mini (current-buffer)) (origin portal-terminal--finding))
    (setq portal-terminal--find-timer
          (run-with-idle-timer
           0.08 nil
           (lambda ()
             (when (and (buffer-live-p origin) (active-minibuffer-window)
                        (eq mini (window-buffer (active-minibuffer-window))))
               (with-current-buffer mini (portal-terminal--find-update))))))))

(defvar-keymap portal-terminal-find-minibuffer-map
  :parent minibuffer-local-map
  "C-s" #'portal-terminal-find-next
  "C-r" #'portal-terminal-find-previous
  "s-g" #'portal-terminal-find-next
  "s-G" #'portal-terminal-find-previous)

(defun portal-terminal-find ()
  "Find text in the terminal as you type. RET keeps matches, C-g cancels."
  (interactive)
  (portal-terminal--shown)
  ;; Resizing the grid makes Ghostty restart its search. Keep the
  ;; minibuffer at one height even when the query or count is long.
  (let ((resize-mini-windows nil)
        (portal-terminal--finding (current-buffer)) portal-terminal--find-timer accepted)
    (unwind-protect
        (let ((query (minibuffer-with-setup-hook
                         (lambda ()
                           (add-hook 'post-command-hook #'portal-terminal--find-soon nil t))
                       (read-from-minibuffer "Find in terminal: " nil portal-terminal-find-minibuffer-map
                                             nil 'portal-terminal-find-history))))
          (portal-terminal--search query)
          (setq accepted t))
      (when portal-terminal--find-timer (cancel-timer portal-terminal--find-timer))
      (when (and (not accepted) (buffer-live-p portal-terminal--finding))
        (with-current-buffer portal-terminal--finding (portal-terminal-find-end))))))

(defun portal-terminal-find-next (&optional backward)
  "Visit the next match, or the previous one if BACKWARD."
  (interactive)
  (let ((reading (and portal-terminal--finding (minibufferp))))
    (when reading
      (when (string-empty-p (minibuffer-contents-no-properties))
        (insert (or (car portal-terminal-find-history) (user-error "No previous search"))))
      (portal-terminal--find-update))
    (with-current-buffer (if reading portal-terminal--finding (current-buffer))
      (if portal-terminal--query
          (progn
            (portal-terminal--dismiss)
            (if portal-terminal--first-match
                (setq portal-terminal--first-match (if backward 'previous 'next))
              (portal--terminal-find-step portal-view--target backward)))
        (let ((portal-terminal--find-backward backward)) (portal-terminal-find))))))

(defun portal-terminal-find-previous ()
  "Visit the previous terminal match."
  (interactive)
  (portal-terminal-find-next t))

;; After unfocusing, motions enter copy mode. Command chords can also
;; reach this map from inside Ghostty.
(keymap-set portal-terminal-mode-map "C-c C-t" #'portal-terminal-copy-mode)
(keymap-set portal-terminal-mode-map "C-f" #'portal-terminal-forward-char)
(keymap-set portal-terminal-mode-map "<right>" #'portal-terminal-forward-char)
(keymap-set portal-terminal-mode-map "C-b" #'portal-terminal-backward-char)
(keymap-set portal-terminal-mode-map "<left>" #'portal-terminal-backward-char)
(keymap-set portal-terminal-mode-map "C-n" #'portal-terminal-next-line)
(keymap-set portal-terminal-mode-map "<down>" #'portal-terminal-next-line)
(keymap-set portal-terminal-mode-map "C-p" #'portal-terminal-previous-line)
(keymap-set portal-terminal-mode-map "<up>" #'portal-terminal-previous-line)
(keymap-set portal-terminal-mode-map "M-f" #'portal-terminal-forward-word)
(keymap-set portal-terminal-mode-map "M-b" #'portal-terminal-backward-word)
(keymap-set portal-terminal-mode-map "C-a" #'portal-terminal-beginning-of-line)
(keymap-set portal-terminal-mode-map "C-e" #'portal-terminal-end-of-line)
(keymap-set portal-terminal-mode-map "M-<" #'portal-terminal-top)
(keymap-set portal-terminal-mode-map "M->" #'portal-terminal-bottom)
(keymap-set portal-terminal-mode-map "C-v" #'portal-terminal-scroll-up)
(keymap-set portal-terminal-mode-map "<next>" #'portal-terminal-scroll-up)
(keymap-set portal-terminal-mode-map "M-v" #'portal-terminal-scroll-down)
(keymap-set portal-terminal-mode-map "<prior>" #'portal-terminal-scroll-down)
(keymap-set portal-terminal-mode-map "C-c C-p" #'portal-terminal-previous-prompt)
(keymap-set portal-terminal-mode-map "C-c C-n" #'portal-terminal-next-prompt)
(keymap-set portal-terminal-mode-map "C-SPC" #'portal-terminal-set-mark)
(keymap-set portal-terminal-mode-map "C-@" #'portal-terminal-set-mark)
(keymap-set portal-terminal-mode-map "M-w" #'portal-terminal-copy)
(keymap-set portal-terminal-mode-map "C-s" #'portal-terminal-find)
(keymap-set portal-terminal-mode-map "s-f" #'portal-terminal-find)
(keymap-set portal-terminal-mode-map "C-r" #'portal-terminal-find-previous)
(keymap-set portal-terminal-mode-map "s-G" #'portal-terminal-find-previous)
(keymap-set portal-terminal-mode-map "s-g" #'portal-terminal-find-next)
(keymap-set portal-terminal-mode-map "C-g" #'portal-terminal-copy-cancel)

(defun portal-terminal--copy-evil-map ()
  ;; Evil caches the active minor mode maps across commands in the same state.
  (when (bound-and-true-p evil-local-mode) (evil-normalize-keymaps)))

(with-eval-after-load 'evil
  (add-hook 'portal-terminal-copy-mode-hook #'portal-terminal--copy-evil-map)
  (evil-define-key* 'normal portal-terminal-mode-map
    "h" #'portal-terminal-backward-char "l" #'portal-terminal-forward-char
    "j" #'portal-terminal-next-line "k" #'portal-terminal-previous-line
    "0" #'portal-terminal-beginning-of-line "$" #'portal-terminal-last-char
    "gg" #'portal-terminal-top "G" #'portal-terminal-bottom
    "w" #'portal-terminal-next-word "b" #'portal-terminal-backward-word
    "e" #'portal-terminal-word-end
    (kbd "C-u") #'portal-terminal-half-up (kbd "C-d") #'portal-terminal-half-down
    (kbd "C-b") #'portal-terminal-scroll-down (kbd "C-f") #'portal-terminal-scroll-up
    "{" #'portal-terminal-previous-prompt "}" #'portal-terminal-next-prompt
    "/" #'portal-terminal-find "n" #'portal-terminal-find-next "N" #'portal-terminal-find-previous
    "v" #'portal-terminal-visual "V" #'portal-terminal-visual-line "y" #'portal-terminal-copy
    "i" #'portal-terminal-copy-resume)
  (evil-define-key* 'normal portal-terminal-copy-mode-map
    (kbd "RET") #'portal-terminal-copy-return
    (kbd "<escape>") #'portal-terminal-copy-cancel
    "q" #'portal-terminal-copy-resume))

(provide 'portal-terminal-copy)
;;; portal-terminal-copy.el ends here
