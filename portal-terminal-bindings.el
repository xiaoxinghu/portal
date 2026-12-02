;;; portal-terminal-bindings.el --- Runtime native input bindings -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'json)
(require 'portal-terminal)
(declare-function portal--terminal-bindings "portal-terminal" (json))

(defvar portal-terminal-native-map (make-sparse-keymap)
  "Opt-in native shortcuts shared by all Portal terminals.
Each claims a chord for Emacs that the terminal's program would otherwise
get, such as a Control chord; a Super chord reaches Emacs anyway.
Initially empty.  Use `portal-terminal-bind-key' and
`portal-terminal-unbind-key' for live changes.  For direct edits, use
`portal-terminal-refresh-bindings'.
First chords must be modified ASCII keys; Emacs reads remaining prefix keys.")
(defvar portal-terminal-quick-native-map (make-sparse-keymap)
  "Additional native shortcuts for quick terminals, overriding the shared map.
Initially empty; this map never installs global Emacs shortcuts.")
(defvar portal-terminal--native-maps (cons (make-sparse-keymap) (make-sparse-keymap))
  "Last successfully registered dispatch maps: (REGULAR . QUICK).")

(defun portal-terminal--emacs-keys-map (keys)
  "Validate KEYS and build a sparse keymap delegating each chord to Emacs."
  (unless (listp keys)
    (user-error "portal-terminal-emacs-keys must be a list of chord strings"))
  (let ((map (make-sparse-keymap)) chords)
    (dolist (key keys map)
      (unless (stringp key)
        (user-error "Each entry in portal-terminal-emacs-keys must be a key string: %S" key))
      (let ((chord (portal-input--chord key)))
        (when (member chord chords)
          (user-error "Duplicate Emacs terminal key: %s" key))
        (push chord chords)
        (keymap-set map key 'portal-terminal-emacs)))))

(defun portal-terminal--nonempty-binding-p (binding &optional ancestors)
  "Whether BINDING contains a command; reject cyclic prefix ANCESTORS."
  (if (not (keymapp binding))
      (or (eq binding 'portal-terminal-emacs) (commandp binding))
    (when (memq binding ancestors) (user-error "Cyclic native prefix map"))
    (let (found)
      (map-keymap (lambda (_key value)
                   (when (portal-terminal--nonempty-binding-p value (cons binding ancestors))
                     (setq found t)))
                 binding)
      found)))

(defun portal-terminal--meta-event (key)
  "Return the Meta-modified Emacs event for KEY stored under `meta-prefix-char'."
  (event-convert-list
   (cons 'meta (append (event-modifiers key) (list (event-basic-type key))))))

(defun portal-terminal--compile-native-map (map)
  "Validate MAP, returning (SNAPSHOT . NATIVE-ENTRIES)."
  (let* ((snapshot (make-sparse-keymap))
         seen entries chords
         (add (lambda (key binding)
                (unless (or (eq binding 'portal-terminal-emacs)
                            (keymapp binding) (commandp binding))
                  (user-error "Native binding %s must be a command or prefix map" key))
                (when (portal-terminal--nonempty-binding-p binding)
                  (unless (integerp key)
                    (user-error "Native first chords must be modified ASCII keys: %s" key))
                  (let ((chord (portal-input--chord (key-description (vector key)))))
                    (when (member chord chords)
                      (user-error "Duplicate native chord: %s" (key-description (vector key))))
                    (push chord chords)
                    (define-key snapshot (vector key)
                                (if (keymapp binding) (copy-keymap binding) binding))
                    (push `((character . ,(car chord)) (modifiers . ,(cadr chord)) (event . ,key))
                          entries))))))
    (map-keymap
     (lambda (key _value)
       (unless (memq key seen)
         (push key seen)
         (let ((binding (lookup-key map (vector key))))
           (when binding
             ;; Emacs stores M-<ascii> bindings under `meta-prefix-char' (ESC).
             (if (and (eql key meta-prefix-char) (keymapp binding))
                 (let (meta-seen)
                   (map-keymap
                    (lambda (subkey _subvalue)
                      (unless (memq subkey meta-seen)
                        (push subkey meta-seen)
                        (when-let* ((subbinding (lookup-key binding (vector subkey))))
                          (unless (integerp subkey)
                            (user-error "Native first chords must be modified ASCII keys: %s"
                                        subkey))
                          (funcall add (portal-terminal--meta-event subkey) subbinding))))
                    binding))
               (funcall add key binding))))))
     map)
    (cons snapshot (vconcat (nreverse entries)))))

(defvar portal-terminal-emacs-keys)

(defun portal-terminal--refresh-bindings (emacs-keys)
  "Compile and publish terminal bindings using EMACS-KEYS."
  (let* ((emacs-map (portal-terminal--emacs-keys-map emacs-keys))
         (regular (portal-terminal--compile-native-map
                   (make-composed-keymap (list portal-terminal-native-map emacs-map))))
         (quick (portal-terminal--compile-native-map
                 (make-composed-keymap (list portal-terminal-quick-native-map
                                             portal-terminal-native-map
                                             emacs-map))))
         (payload (json-encode `((regular . ,(cdr regular)) (quick . ,(cdr quick))))))
    (cond ((fboundp 'portal--terminal-bindings) (portal--terminal-bindings payload))
          ((featurep 'portal-native-module)
           (user-error "Rebuild Portal and restart Emacs to enable native bindings")))
    (setq portal-terminal--native-maps (cons (car regular) (car quick)))))

;;;###autoload
(defun portal-terminal-refresh-bindings ()
  "Apply native keymap edits to existing and future terminal sessions.
Only first chords cross the native boundary; commands and prefix maps stay in
Elisp.  Invalid edits leave the last registered bindings active.  This does not
load the native module or create a terminal."
  (interactive)
  (portal-terminal--refresh-bindings portal-terminal-emacs-keys))

(defcustom portal-terminal-emacs-keys '("M-x")
  "Chords that belong to Emacs's live keymaps inside Portal terminals.
Each entry is one modified ASCII chord string, such as \"M-x\", \"M-SPC\"
or \"C-x\".  When pressed in a focused terminal, Emacs reads the full key
sequence through its normal keymaps (including Evil leader maps, prefix
maps and `which-key') and runs the command, then returns focus to the
terminal if it stays selected.  Pressing a prefix chord twice sends it
literally to the terminal.  Explicit bindings in `portal-terminal-native-map'
or `portal-terminal-quick-native-map' take precedence.  Changes apply live."
  :type '(repeat string)
  :group 'portal-input
  :set (lambda (symbol value)
         (portal-terminal--refresh-bindings value)
         (set-default symbol value)))

(defun portal-terminal--emacs-keys-changed (_symbol value operation _where)
  "Apply `portal-terminal-emacs-keys' VALUE on variable OPERATION."
  (when (memq operation '(set let unlet))
    (portal-terminal--refresh-bindings value)))
(add-variable-watcher 'portal-terminal-emacs-keys #'portal-terminal--emacs-keys-changed)
(add-hook 'portal-view-load-hook #'portal-terminal-refresh-bindings)
(portal-terminal-refresh-bindings)

(defun portal-terminal--edit-native-binding (map key command remove)
  "Update MAP at KEY with COMMAND, or REMOVE it; register or roll back."
  (unless (memq map (list portal-terminal-native-map portal-terminal-quick-native-map))
    (user-error "Use portal-terminal-native-map or portal-terminal-quick-native-map"))
  (let ((saved (copy-keymap map)))
    (condition-case err
        (progn
          (if remove (keymap-unset map key t) (keymap-set map key command))
          (portal-terminal-refresh-bindings))
      (error (setcdr map (cdr saved)) (signal (car err) (cdr err))))))

(defun portal-terminal-bind-key (map key command)
  "Bind KEY to COMMAND in native MAP and apply it immediately.
MAP is `portal-terminal-native-map' or `portal-terminal-quick-native-map'.
KEY uses `keymap-set' syntax and can be a sequence.  COMMAND can also be a
prefix keymap.  No global Emacs binding is installed."
  (portal-terminal--edit-native-binding map key command nil))

(defun portal-terminal-unbind-key (map key)
  "Remove KEY from native MAP and apply immediately.
Removing a quick override reveals any shared binding.  Empty prefix maps
do not intercept keys: removing their last command releases the chord."
  (portal-terminal--edit-native-binding map key nil t))

(provide 'portal-terminal-bindings)
;;; portal-terminal-bindings.el ends here
