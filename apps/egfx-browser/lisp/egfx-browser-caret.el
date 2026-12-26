;;; egfx-browser-caret.el --- Caret browsing and visual selection -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; `egfx-browser-caret-mode': move a caret through page text from the
;; keyboard and extend it into a selection, then copy or clip it.
;;   - the page side is `assets/egfx-caret-engine.js'
;;     (`window.__egfxCaret'), injected when the mode turns on; each key
;;     is one `egfx-browser-eval-js' call
;;   - two states: caret (moves collapse the selection) and visual
;;     (moves extend it from the mark); `v' / `C-SPC' toggle the mark
;;   - `y s', `y y', `M-w', `y o' and `y m' wait for any queued steps to
;;     drain, act on the selection, and leave the mode; leaving keeps the
;;     page selection
;;   - the mode turns off on a page load or URL change, a click in the
;;     page, keyboard focus moving to the page, and when the engine is
;;     gone or the WebView cannot run a step
;;   - under evil the keymap overrides every evil state

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'subr-x)
(require 'egfx-browser-backend)

(declare-function egfx-browser-eval-js "egfx-browser-app" (script &optional callback))
(declare-function egfx-browser-focus-emacs "egfx-browser-app" ())
(declare-function egfx-browser--native-scroll "egfx-browser-app" (dx dy &optional page point))
(declare-function egfx-browser--native-scroll-supported-p "egfx-browser-app" ())
(declare-function egfx-browser--refresh-chrome "egfx-browser-app" ())
(declare-function egfx-browser-copy-selection "egfx-browser-app" ())
(declare-function egfx-browser-clip-org "egfx-browser-integrations" (&optional full-page))
(declare-function egfx-browser-clip-markdown "egfx-browser-integrations" (&optional full-page))
(declare-function egfx-browser-selection-act "egfx-browser-integrations" (&optional action-fn))
(declare-function evil-make-overriding-map "evil-core" (keymap &optional state copy))
(declare-function evil-normalize-keymaps "evil-core" (&optional state))

(defvar egfx-browser--web-focused)
(defvar egfx-browser-load-finished-functions)
(defvar egfx-browser-message-hook)
(defvar egfx-browser-caret-mode)

(defvar egfx-browser--caret-source-cache nil
  "Lazily loaded source of bundled `assets/egfx-caret-engine.js'.")

(defvar-local egfx-browser--caret-visual nil
  "Non-nil while caret mode is in visual state: moves extend the selection.")

(defvar-local egfx-browser--caret-session 0
  "Counter of caret sessions in this buffer; a reply for an older one is dropped.")

(defvar-local egfx-browser--caret-busy nil
  "Non-nil while a step's reply is outstanding in this buffer.")

(defvar-local egfx-browser--caret-queue nil
  "Engine calls for moves/collapses pressed while one was in flight, newest first.")

(defvar-local egfx-browser--caret-drain-actions nil
  "Selection commands waiting for in-flight caret steps to finish, newest first.")

(defun egfx-browser--caret-build-call-js (expr)
  "Build JS expression invoking EXPR on `window.__egfxCaret' per manifest."
  (format "(function(){var c=window.__egfxCaret;if(%s)return '%s';return JSON.stringify(%s);})()"
          (egfx-browser--asset-missing-check-js "caret-engine" "c")
          (egfx-browser--asset-sentinel "caret-engine")
          expr))

(defconst egfx-browser--caret-reasons
  '(("editable" . "Focus is in a page field; caret mode needs page text")
    ("empty" . "No text on this page")
    ("lost" . "The page selection is gone; caret mode off")
    ("unsupported" . "This WebView cannot move a caret; caret mode off"))
  "Message shown for each reason the engine gives for refusing a step.")

(defun egfx-browser--caret-source ()
  "Return the caret engine's source, read once from `assets/manifest.json'."
  (or egfx-browser--caret-source-cache
      (when-let* ((source (egfx-browser--asset-guarded-source "caret-engine" t))
                  ((> (length source) 0)))
        (setq egfx-browser--caret-source-cache source))))

(defun egfx-browser--caret-abort (buffer text)
  "Turn caret mode off in BUFFER and notify TEXT."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (when (bound-and-true-p egfx-browser-caret-mode)
        (egfx-browser-caret-mode -1))))
  (egfx-browser--notify "%s" text))

(defun egfx-browser--caret-call (expr &optional callback bundle)
  "Run caret engine expression EXPR in the current browser buffer.
EXPR is JavaScript over `c', the engine object.  With BUNDLE, the
engine's source goes first.  CALLBACK, when non-nil, is called in the
buffer with the engine's answer as a plist, once it says ok; any other
answer turns the mode off with its reason.  An answer for a session
that has since ended is dropped."
  (let ((buf (current-buffer))
        (session egfx-browser--caret-session)
        (sentinel (egfx-browser--asset-sentinel "caret-engine")))
    (egfx-browser-eval-js
     (concat (if bundle (concat (egfx-browser--caret-source) "\n") "")
             (egfx-browser--caret-build-call-js expr))
     (and callback
          (lambda (ok val)
            (when (and (buffer-live-p buf)
                       (buffer-local-value 'egfx-browser-caret-mode buf)
                       (eql session (buffer-local-value 'egfx-browser--caret-session buf)))
              (let ((reply (and ok (stringp val)
                                (not (equal val sentinel))
                                (ignore-errors
                                  (json-parse-string val :object-type 'plist
                                                     :false-object nil
                                                     :null-object nil)))))
                (cond
                 ((not ok)
                  (egfx-browser--caret-abort buf (format "Caret mode off: %s" val)))
                 ((equal val sentinel)
                  (egfx-browser--caret-abort buf "Page changed; caret mode off"))
                 ((not (consp reply))
                  (egfx-browser--caret-abort buf "Caret mode off: unexpected reply"))
                 ((plist-get reply :ok)
                  (with-current-buffer buf (funcall callback reply)))
                 (t
                  (let ((reason (plist-get reply :reason)))
                    (egfx-browser--caret-abort
                     buf (or (cdr (assoc reason egfx-browser--caret-reasons))
                             (format "Caret mode off: %s" reason)))))))))))))

(defun egfx-browser--caret-ensure ()
  "Signal a `user-error' unless caret mode is on in this buffer."
  (unless (bound-and-true-p egfx-browser-caret-mode)
    (user-error "Caret mode is not on in this buffer")))

(defun egfx-browser--caret-scrolling (expr)
  "Return engine expression EXPR with the scroll its steps owe attached.
The answer gains `scroll', the CSS pixels `egfx-browser--caret-scroll'
then scrolls by."
  (format "Object.assign(%s,{scroll:c.takeScroll()})" expr))

(defun egfx-browser--caret-scroll (reply)
  "Scroll the page by the `scroll' the engine's REPLY owes.
A wheel event, as `egfx-browser--native-scroll' sends: in WKWebView a
scroll from JavaScript leaves the selection highlight and the caret
marker unpainted.  JavaScript scrolls where the wheel event fails."
  (let ((dy (plist-get reply :scroll)))
    (when (and (numberp dy) (/= (round dy) 0))
      (or (egfx-browser--native-scroll 0 (round dy))
          (egfx-browser-eval-js (format "window.scrollBy(0,%d);" (round dy)))))))

(defun egfx-browser--caret-run-actor (command)
  "Execute COMMAND interactively on the selection and leave caret mode."
  (egfx-browser--caret-ensure)
  (call-interactively command)
  (egfx-browser-caret-mode -1))

(defun egfx-browser--caret-send (calls)
  "Run engine CALLS, a list of step expressions, in one round trip.
Steps pressed before its reply are queued and go together once it
arrives, so held keys never pile up evals the page cannot keep up with.
Once the queue empties, any deferred copy/clip actor runs."
  (setq egfx-browser--caret-busy t)
  (condition-case err
      (egfx-browser--caret-call
       (egfx-browser--caret-scrolling
        (if (cdr calls) (format "[%s].pop()" (string-join calls ",")) (car calls)))
       (lambda (reply)
         (setq egfx-browser--caret-busy nil)
         (egfx-browser--caret-scroll reply)
         (cond
          (egfx-browser--caret-queue
           (let ((queued (reverse egfx-browser--caret-queue)))
             (setq egfx-browser--caret-queue nil)
             (egfx-browser--caret-send queued)))
          (egfx-browser--caret-drain-actions
           (let ((cmd (car (nreverse egfx-browser--caret-drain-actions))))
             (setq egfx-browser--caret-drain-actions nil)
             (when (and cmd egfx-browser-caret-mode)
               (egfx-browser--caret-run-actor cmd)))))))
    ;; No reply will come to clear the flag.
    (error
     (setq egfx-browser--caret-busy nil)
     (signal (car err) (cdr err)))))

(defun egfx-browser--caret-enqueue-step (call)
  "Send engine step CALL now or queue it behind an in-flight step."
  (if egfx-browser--caret-busy
      (push call egfx-browser--caret-queue)
    (egfx-browser--caret-send (list call))))

(defun egfx-browser--caret-move (direction granularity)
  "Move the caret, or extend the selection in visual state.
DIRECTION is \"forward\" or \"backward\", GRANULARITY one of the
engine's granularities."
  (egfx-browser--caret-ensure)
  (egfx-browser--caret-enqueue-step
   (format "c.move(%s,%s,%s)"
           (json-encode (if egfx-browser--caret-visual "extend" "move"))
           (json-encode direction) (json-encode granularity))))

(defun egfx-browser--caret-mover (direction granularity)
  "Return a command moving the caret in DIRECTION by GRANULARITY."
  (lambda ()
    (interactive)
    (egfx-browser--caret-move direction granularity)))

(defun egfx-browser--caret-actor (command)
  "Return a command running COMMAND on the selection, then leaving caret mode.
If moves or collapses are still in flight, wait until the queue drains
before running COMMAND so trailing steps stay in the selection.  When
COMMAND signals, the mode stays on so the user can adjust the selection."
  (lambda ()
    (interactive)
    (egfx-browser--caret-ensure)
    (if (or egfx-browser--caret-busy egfx-browser--caret-queue)
        (push command egfx-browser--caret-drain-actions)
      (egfx-browser--caret-run-actor command))))

(defun egfx-browser-caret-toggle-mark ()
  "Toggle the mark in caret mode.
Setting it starts visual state at the caret; clearing it collapses the
selection to the caret (serialized with any in-flight move steps)."
  (interactive)
  (egfx-browser--caret-ensure)
  (if egfx-browser--caret-visual
      (progn
        (setq egfx-browser--caret-visual nil)
        (egfx-browser--caret-enqueue-step "c.collapse()"))
    (setq egfx-browser--caret-visual t))
  (egfx-browser--refresh-chrome))

(defun egfx-browser-caret-exit ()
  "Leave caret mode, keeping the page selection."
  (interactive)
  (egfx-browser--caret-ensure)
  (egfx-browser-caret-mode -1))

(defvar egfx-browser-caret-mode-map
  (let ((map (make-sparse-keymap))
        (swallow (lambda ()
                   (interactive)
                   (egfx-browser--notify "Caret mode: ESC or C-g to leave"))))
    ;; Every printable key but SPC does nothing, so a stray `x' does not
    ;; close the tab; the bindings below take their own slots back.  `g'
    ;; and `y' are prefixes below.
    (dolist (c (number-sequence ?! ?~))
      (unless (memq c '(?g ?y))
        (define-key map (vector c) swallow)))
    (pcase-dolist (`(,keys ,direction ,granularity)
                   '((("h" "C-b" "<left>") "backward" "character")
                     (("l" "C-f" "<right>") "forward" "character")
                     (("j" "C-n" "<down>") "forward" "line")
                     (("k" "C-p" "<up>") "backward" "line")
                     (("w" "e" "M-f") "forward" "word")
                     (("b" "M-b") "backward" "word")
                     (("0" "C-a") "backward" "lineboundary")
                     (("$" "C-e") "forward" "lineboundary")
                     (("g g" "M-<") "backward" "documentboundary")
                     (("G" "M->") "forward" "documentboundary")))
      (dolist (key keys)
        (define-key map (kbd key) (egfx-browser--caret-mover direction granularity))))
    (dolist (key '("v" "C-SPC" "C-@"))
      (define-key map (kbd key) #'egfx-browser-caret-toggle-mark))
    (pcase-dolist (`(,keys ,command)
                   '((("y s" "y y" "M-w") egfx-browser-copy-selection)
                     (("y o") egfx-browser-clip-org)
                     (("y m") egfx-browser-clip-markdown)
                     (("y a") egfx-browser-selection-act)))
      (dolist (key keys)
        (define-key map (kbd key) (egfx-browser--caret-actor command))))
    (dolist (key '("<escape>" "C-g"))
      (define-key map (kbd key) #'egfx-browser-caret-exit))
    ;; An unbound key after a prefix is swallowed too, not looked up in
    ;; the browser's own maps.
    (dolist (prefix '(?g ?y))
      (define-key map (vector prefix t) swallow))
    map)
  "Keymap of `egfx-browser-caret-mode', the same in both key styles.")

(defun egfx-browser--caret-on-load (buffer)
  "Turn caret mode off in BUFFER, whose page loaded or changed URL."
  (egfx-browser--caret-abort buffer "Page changed; caret mode off"))

(defun egfx-browser--caret-on-message (buffer msg)
  "Turn caret mode off in BUFFER when MSG reports a click in its page."
  (when (and (equal msg "egfx:caret:click")
             (buffer-live-p buffer)
             (buffer-local-value 'egfx-browser-caret-mode buffer))
    (with-current-buffer buffer
      (egfx-browser-caret-mode -1))))

(defun egfx-browser--caret-start ()
  "Start a caret session in the current browser buffer."
  (unless (derived-mode-p 'egfx-browser-mode)
    (setq egfx-browser-caret-mode nil)
    (user-error "Caret mode works in an egfx-browser buffer"))
  (unless (egfx-browser--caret-source)
    (setq egfx-browser-caret-mode nil)
    (user-error "Caret engine asset not found"))
  (when egfx-browser--web-focused
    (egfx-browser-focus-emacs))
  (setq egfx-browser--caret-visual nil
        egfx-browser--caret-busy nil
        egfx-browser--caret-queue nil
        egfx-browser--caret-drain-actions nil)
  (cl-incf egfx-browser--caret-session)
  (add-hook 'egfx-browser-load-finished-functions #'egfx-browser--caret-on-load nil t)
  (add-hook 'egfx-browser-message-hook #'egfx-browser--caret-on-message nil t)
  (egfx-browser--refresh-chrome)
  (egfx-browser--notify "Caret mode: v marks, y s copies, y o clips, ESC or C-g leaves")
  ;; Last: a reply that arrives at once may turn the mode off again.
  (egfx-browser--caret-call
   (egfx-browser--caret-scrolling
    (format "c.enter(%s)"
            (json-encode `((nativeScroll . ,(if (egfx-browser--native-scroll-supported-p)
                                                t :json-false))))))
   (lambda (reply)
     (egfx-browser--caret-scroll reply)
     ;; Only ever set: a `v' pressed before this reply stays.
     (when (plist-get reply :visual)
       (setq egfx-browser--caret-visual t))
     (egfx-browser--refresh-chrome))
   t))

(defun egfx-browser--caret-stop ()
  "End the caret session in the current buffer, keeping the selection."
  (cl-incf egfx-browser--caret-session)
  (setq egfx-browser--caret-visual nil
        egfx-browser--caret-busy nil
        egfx-browser--caret-queue nil
        egfx-browser--caret-drain-actions nil)
  (remove-hook 'egfx-browser-load-finished-functions #'egfx-browser--caret-on-load t)
  (remove-hook 'egfx-browser-message-hook #'egfx-browser--caret-on-message t)
  (when (derived-mode-p 'egfx-browser-mode)
    (egfx-browser--caret-call "c.exit()")
    (egfx-browser--refresh-chrome)))

(define-minor-mode egfx-browser-caret-mode
  "Move a caret through page text and select from the keyboard.
In caret state the movement keys move a caret; in visual state they
extend the selection from the mark.  The mode starts in visual state
when the page already has a selection.

\\<egfx-browser-caret-mode-map>Vim keys (h j k l, w e b, 0 $, g g G) and Emacs keys (C-f C-b
C-n C-p, M-f M-b, C-a C-e, M-< M->, arrows) move by character, line,
word, line boundary and document boundary.  \\[egfx-browser-caret-toggle-mark] toggles the mark.
y s, y y and M-w copy the selection, y o and y m clip it as Org or
Markdown, and each then leaves the mode.  \\[egfx-browser-caret-exit] leaves, keeping the
selection.  Other printable keys except SPC do nothing.

The mode turns off on a page load or URL change, on a click in the
page, when keyboard focus moves to the page, and when the engine is
gone or the WebView cannot run a step."
  :lighter nil
  :keymap egfx-browser-caret-mode-map
  (if egfx-browser-caret-mode
      (condition-case err
          (egfx-browser--caret-start)
        ;; Whatever failed, the mode must not stay on half started.
        (error
         (setq egfx-browser-caret-mode nil)
         (ignore-errors (egfx-browser--caret-stop))
         (signal (car err) (cdr err))))
    (egfx-browser--caret-stop)))

(defun egfx-browser--caret-on-web-focus (_symbol newval operation where)
  "Turn caret mode off in WHERE when keyboard focus goes to its page.
A watcher of `egfx-browser--web-focused': with the page focused, keys
reach the page, not the caret keymap.  NEWVAL and OPERATION are the
watcher's."
  (when (and newval (eq operation 'set) (buffer-live-p where)
             (buffer-local-value 'egfx-browser-caret-mode where))
    (with-demoted-errors "Caret mode: %S"
      (egfx-browser--caret-abort where "Focus moved to the page; caret mode off"))))

(add-variable-watcher 'egfx-browser--web-focused #'egfx-browser--caret-on-web-focus)

(defun egfx-browser--caret-evil ()
  "Let the caret keymap override every evil state.
The map holds one override state, so one call with a nil state (evil's
`all') covers normal and motion state alike."
  (evil-make-overriding-map egfx-browser-caret-mode-map nil)
  (add-hook 'egfx-browser-caret-mode-hook #'evil-normalize-keymaps))

(with-eval-after-load 'evil (egfx-browser--caret-evil))

(provide 'egfx-browser-caret)
;;; egfx-browser-caret.el ends here
