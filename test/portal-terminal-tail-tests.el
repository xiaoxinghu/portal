;;; portal-terminal-tail-tests.el --- Reading a terminal's last rows -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; `portal-terminal-tail' against a screen that answers as Ghostty's does:
;; the rows it finds and the count it must not trust.  That a real terminal
;; answers so, shown, hidden or a Rex block's, is the graphical suites'.

(require 'cl-lib)
(require 'ert)
(require 'portal-terminal)

(defvar portal-tail-test--screen nil
  "The screen's rows, oldest first: a string, or (STRING) for a soft-wrapped row.")
(defvar portal-tail-test--grid nil "What `portal--terminal-grid' answers.")
(defvar portal-tail-test--reads nil "How many rows the reads so far covered.")

(defun portal-tail-test--cells (_target columns first last)
  "Read whole rows as Ghostty's plain formatter writes them.
A cell past the end of the screen is one of its last row.  A soft-wrapped
row joins the next; each other row ends a line once a row with text
follows, and the blank rows after the last text are left out."
  (should (= columns (car portal-tail-test--grid)))
  (should (zerop (% first columns)))
  (should (= (% last columns) (1- columns)))
  (let* ((end (1- (length portal-tail-test--screen)))
         (from (min end (/ first columns))) (to (min end (/ last columns)))
         (newlines 0) (parts nil))
    (cl-incf portal-tail-test--reads (- to from -1))
    (cl-loop for row from from to to
             for (line . wrapped) = (let ((row (aref portal-tail-test--screen row)))
                                      (if (consp row) (cons (car row) t) (list row)))
             do (unless (string-empty-p line)
                  (push (make-string newlines ?\n) parts)
                  (push line parts)
                  (setq newlines 0))
             (unless wrapped (cl-incf newlines)))
    (apply #'concat (nreverse parts))))

(defmacro portal-tail-test--with (screen grid &rest body)
  "Run BODY in a terminal's buffer whose screen is SCREEN and grid GRID."
  (declare (indent 2))
  `(with-temp-buffer
     (let ((portal-tail-test--screen (vconcat ,screen))
           (portal-tail-test--grid ,grid)
           (portal-tail-test--reads 0)
           (portal-view--target "terminal:7"))
       (cl-letf (((symbol-function 'portal--terminal-grid)
                  (lambda (_) (or portal-tail-test--grid (error "No such view"))))
                 ((symbol-function 'portal--terminal-cells) #'portal-tail-test--cells)
                 ((symbol-function 'portal--terminal-text)
                  (lambda (&rest _) (ert-fail "A read must not select")))
                 ((symbol-function 'portal--terminal-highlight)
                  (lambda (&rest _) (ert-fail "A read must not mark")))
                 ((symbol-function 'portal--terminal-scroll)
                  (lambda (&rest _) (ert-fail "A read must not scroll"))))
         ,@body))))

(defun portal-tail-test--numbered (count)
  "Return COUNT rows, \"line 1\" to \"line COUNT\"."
  (cl-loop for i from 1 to count collect (format "line %d" i)))

(ert-deftest portal-tail-counts-back-from-the-last-row-with-text ()
  ;; A short session: the rows under its prompt are blank.
  (portal-tail-test--with '("$ make" "ok" "$" "" "" "" "" "") '(20 8 0 8)
    (should (equal (portal-terminal-tail 2) "ok\n$"))
    (should (equal (portal-terminal-tail 1) "$"))
    ;; Fewer rows than asked for are all there is.
    (should (equal (portal-terminal-tail 50) "$ make\nok\n$")))
  ;; A screen whose last row has text, with scrollback above it.
  (portal-tail-test--with (portal-tail-test--numbered 300) '(20 8 292 300)
    (should (equal (portal-terminal-tail 3) "line 298\nline 299\nline 300"))
    (should (equal (portal-terminal-tail 300)
                   (string-join (portal-tail-test--numbered 300) "\n")))))

(ert-deftest portal-tail-joins-soft-wraps-and-keeps-blank-rows ()
  (portal-tail-test--with '("$ cat" ("0123456789") ("0123456789") "012" "" "after" "" "")
      '(10 8 0 8)
    ;; Six rows, of which three are one line and one is blank.
    (should (equal (portal-terminal-tail 6) "$ cat\n01234567890123456789012\n\nafter"))
    ;; The count is of rows: three of them end in the middle of the line.
    (should (equal (portal-terminal-tail 3) "012\n\nafter"))
    (should (equal (portal-terminal-tail 4) "0123456789012\n\nafter"))))

(ert-deftest portal-tail-leaves-out-trailing-blanks ()
  ;; A shell may write spaces to the end of a row, and rows of nothing else.
  (portal-tail-test--with '("one   " "two" "    " "  " "" "") '(10 6 0 6)
    (should (equal (portal-terminal-tail 2) "one\ntwo"))
    (should (equal (portal-terminal-tail 1) "two")))
  (portal-tail-test--with '("" "" "" "") '(10 4 0 4)
    (should (equal (portal-terminal-tail 5) "")))
  (portal-tail-test--with '("   " "" "" "") '(10 4 0 4)
    (should (equal (portal-terminal-tail 5) "")))
  ;; A view whose grid is not there yet has no text either.
  (portal-tail-test--with nil '(0 0 0 0)
    (should (equal (portal-terminal-tail 5) ""))))

(ert-deftest portal-tail-reads-the-screen-not-the-count ()
  ;; The count Portal holds trails the screen as output arrives, and leads
  ;; it after a clear.  Whatever it says, the newest rows are read.
  (dolist (rows '(1 8 9 122 300 478 5000))
    (dolist (count '(0 1 8 122 299 300 301 478 100000))
      (dolist (blank '(0 1 7))
        (let ((screen (append (portal-tail-test--numbered rows) (make-list blank ""))))
          (portal-tail-test--with screen (list 20 8 (max 0 (- count 8)) count)
            (ert-info ((format "%d rows, %d blank, counted as %d" rows blank count))
              (should (equal (portal-terminal-tail 2)
                             (if (= rows 1) "line 1"
                               (format "line %d\nline %d" (1- rows) rows))))
              ;; However wrong the count, the search reads few rows.
              (should (< portal-tail-test--reads 10000)))))))))

;; The search looks a few rows ahead before it reads to the end of the
;; screen.  Neither rows that repeat nor a long gap may mislead it.
(ert-deftest portal-tail-finds-text-past-repeats-and-gaps ()
  (dolist (count '(0 5 200 500 100000))
    (portal-tail-test--with (append (make-list 400 "same") '("same")) (list 20 8 0 count)
      (should (equal (portal-terminal-tail 2) "same\nsame")))
    (portal-tail-test--with (append '("before") (make-list 300 "") '("after") (make-list 5 ""))
        (list 20 8 0 count)
      (should (equal (portal-terminal-tail 1) "after"))
      (should (equal (portal-terminal-tail 302) (concat "before" (make-string 301 ?\n) "after"))))))

(ert-deftest portal-tail-is-nil-without-a-terminal-to-read ()
  (with-temp-buffer
    (should-not (portal-terminal-tail 5)))
  (let ((buffer (generate-new-buffer " *portal-tail*")))
    (kill-buffer buffer)
    (should-not (portal-terminal-tail 5 buffer)))
  (portal-tail-test--with '("text") '(10 1 0 1)
    (let ((buffer (current-buffer)))
      (with-temp-buffer
        (should (equal (portal-terminal-tail 5 buffer) "text"))))
    ;; A web view's buffer has a target too.
    (let ((portal-view--target "web:7"))
      (should-not (portal-terminal-tail 5)))
    ;; Its view closed in the module before Emacs heard.
    (setq portal-tail-test--grid nil)
    (should-not (portal-terminal-tail 5)))
  (should-error (portal-terminal-tail 0) :type 'wrong-type-argument)
  (should-error (portal-terminal-tail nil) :type 'wrong-type-argument))

(ert-deftest portal-tail-reads-again-after-a-failed-read ()
  ;; A resize between the grid and a read fails that read.
  (portal-tail-test--with '("one" "two") '(10 2 0 2)
    (let ((failures 1))
      (cl-letf (((symbol-function 'portal--terminal-cells)
                 (lambda (&rest arguments)
                   (if (> failures 0)
                       (progn (cl-decf failures) (error "Terminal cells are unavailable"))
                     (apply #'portal-tail-test--cells arguments)))))
        (should (equal (portal-terminal-tail 2) "one\ntwo"))
        (setq failures 1000)
        (should-error (portal-terminal-tail 2))))))

(provide 'portal-terminal-tail-tests)
;;; portal-terminal-tail-tests.el ends here
