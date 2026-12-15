;;; egfx-browser-caret-tests.el --- Tests for caret browsing -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Tests for caret browsing: the page-side caret engine, run in jsdom
;; through `egfx-caret-engine.js', and `egfx-browser-caret-mode'.

;;; Code:

(require 'cl-lib)
(require 'ert)
(require 'egfx)
(require 'egaf)
(require 'egfx-browser)

(defconst egfx-browser-caret-test--dir
  (file-name-directory (or load-file-name buffer-file-name))
  "Directory holding these tests.")

(defun egfx-browser-caret-test--asset ()
  "Return the caret engine asset's file name."
  (expand-file-name "../assets/egfx-caret-engine.js" egfx-browser-caret-test--dir))

;;;; Engine

(ert-deftest egfx-browser-caret-test-engine-parses ()
  (let ((node (executable-find "node")))
    (unless node (ert-skip "node not found"))
    (should (eql (call-process node nil nil nil "--check"
                               (egfx-browser-caret-test--asset))
                 0))))

(ert-deftest egfx-browser-caret-test-engine-in-dom ()
  ;; Runs the real engine in jsdom (found through NODE_PATH or a local
  ;; node_modules); skipped when node or jsdom is missing.
  (let ((node (executable-find "node"))
        (harness (expand-file-name "egfx-caret-engine.js"
                                   egfx-browser-caret-test--dir)))
    (unless node (ert-skip "node not found"))
    (with-temp-buffer
      (let ((status (call-process node nil (list t nil) nil harness
                                  (egfx-browser-caret-test--asset))))
        (when (eql status 3) (ert-skip "jsdom not found"))
        (should (eql status 0))
        (let* ((r (json-parse-string (buffer-string) :object-type 'alist
                                     :array-type 'list :false-object nil
                                     :null-object nil))
               ;; A missing case or key is an error, so a `should-not'
               ;; below sees a value the harness reported as empty.
               (get (lambda (c k)
                      (let ((case (or (assq c r) (error "No case %s" c))))
                        (cdr (or (assq k (cdr case))
                                 (error "No key %s in case %s" k c)))))))
          ;; Enter: collapsed caret in the first visible paragraph, one
          ;; click-through fixed marker on its rect, synced once.
          (should (equal (funcall get 'enter 'result) '((ok . t) (visual))))
          (should (eq (funcall get 'enter 'collapsed) t))
          (should (eq (funcall get 'enter 'inFirst) t))
          (should (eql (funcall get 'enter 'markers) 1))
          (should (eql (funcall get 'enter 'sync) 1))
          (should (equal (funcall get 'enter 'markerTop) "30px"))
          (should (equal (funcall get 'enter 'markerLeft) "10px"))
          (should (equal (funcall get 'enter 'pointerEvents) "none"))
          (should (equal (funcall get 'enter 'position) "fixed"))
          ;; Unselectable, so a document boundary step never ends in it.
          (should (string-match-p "[^-]user-select: none"
                                  (funcall get 'enter 'markerStyle)))
          (should (string-match-p "-webkit-user-select: none"
                                  (funcall get 'enter 'markerStyle)))
          (should (eq (funcall get 'enter 'styleIsDarkreader) t))
          ;; Extend: modify gets the arguments, one sync per step.
          (should (equal (funcall get 'extend 'results)
                         '(((ok . t) (collapsed)) ((ok . t) (collapsed)))))
          (should (equal (funcall get 'extend 'modify)
                         '(("extend" "forward" "character")
                           ("extend" "forward" "character"))))
          (should (eql (funcall get 'extend 'sync) 2))
          (should (equal (funcall get 'extend 'text) "Fi"))
          ;; Each sync saw the selection after its step, not before.
          (should (equal (funcall get 'extend 'syncAt) (funcall get 'extend 'offsets)))
          (should (equal (funcall get 'extend 'offsets) '(1 2)))
          ;; Move collapses.
          (should (equal (funcall get 'move 'result) '((ok . t) (collapsed . t))))
          (should (equal (funcall get 'move 'last) '("move" "backward" "word")))
          (should (eq (funcall get 'move 'collapsed) t))
          (should (eql (funcall get 'move 'sync) 3))
          ;; Collapse keeps the focus end.
          (should (equal (funcall get 'collapse 'result) '((ok . t) (collapsed . t))))
          (should (eq (funcall get 'collapse 'collapsed) t))
          (should (eql (funcall get 'collapse 'offset) 3))
          (should (eql (funcall get 'collapse 'synced) 1))
          ;; Bad arguments throw.
          (should (equal (funcall get 'badArgs 'errors)
                         '("egfx-caret: bad alter jump"
                           "egfx-caret: bad direction up"
                           "egfx-caret: bad granularity sentence")))
          ;; An existing selection is kept and starts visual state.
          (should (equal (funcall get 'visual 'result) '((ok . t) (visual . t))))
          (should (equal (funcall get 'visual 'text) "brave"))
          (should (eql (funcall get 'visual 'markers) 1))
          ;; Entering twice: one marker, one style, one click message.
          (should (eql (funcall get 'twice 'markers) 1))
          (should (eql (funcall get 'twice 'styles) 1))
          (should (equal (funcall get 'twice 'sent) '("egfx:caret:click")))
          ;; Fields (including Shadow DOM inputs) and empty pages refuse, drawing nothing.
          (should (equal (funcall get 'editable 'result)
                         '((ok) (reason . "editable"))))
          (should (eql (funcall get 'editable 'markers) 0))
          (should (equal (funcall get 'contentEditable 'result)
                         '((ok) (reason . "editable"))))
          (should (eql (funcall get 'contentEditable 'markers) 0))
          (should (equal (funcall get 'shadowEditable 'result)
                         '((ok) (reason . "editable"))))
          (should (eql (funcall get 'shadowEditable 'markers) 0))
          (should (equal (funcall get 'empty 'result) '((ok) (reason . "empty"))))
          (should (eql (funcall get 'empty 'markers) 0))
          (should (equal (funcall get 'noLayout 'result) '((ok . t) (visual))))
          (should (eq (funcall get 'noLayout 'inH) t))
          ;; Scrolling only when the caret leaves the viewport.
          (should (eql (funcall get 'scroll 'innerHeight) 768))
          (should-not (funcall get 'scroll 'inside))
          (should (equal (funcall get 'scroll 'below) '((0 160))))
          (should (equal (funcall get 'scroll 'above) '((0 -90))))
          ;; A caret between elements is drawn at the end of the text
          ;; before it (the bold word's box) and scrolled to; at the very
          ;; start, at the first text.
          (should (equal (funcall get 'boundary 'atEnd)
                         '((scroll (0 192)) (left . "80px") (top . "900px"))))
          (should (equal (funcall get 'boundary 'atStart)
                         '((scroll) (left . "0px") (top . "10px"))))
          ;; A click reports once.
          (should (equal (funcall get 'click 'sent) '("egfx:caret:click")))
          ;; Exit cleans up and keeps the selection.
          (should (eq (funcall get 'exit 'result) t))
          (should (eql (funcall get 'exit 'markers) 0))
          (should (eql (funcall get 'exit 'styles) 0))
          (should-not (funcall get 'exit 'sent))
          (should (equal (funcall get 'exit 'kept) "He"))
          (should (equal (funcall get 'exit 'text) "He"))
          ;; A line end with no box: the end of the character before it;
          ;; the start of the text: the start of the character after it.
          (should (equal (funcall get 'noRect 'atEnd) '((left . "65px") (top . "40px"))))
          (should (equal (funcall get 'noRect 'atStart) '((left . "25px") (top . "40px"))))
          ;; Degraded WebViews: no Selection.modify refuses, no bridge works.
          (should (equal (funcall get 'unsupported 'result)
                         '((ok) (reason . "unsupported"))))
          (should (equal (funcall get 'noBridge 'enter) '((ok . t) (visual))))
          (should (equal (funcall get 'noBridge 'move) '((ok . t) (collapsed . t))))
          ;; Native scrolling: the step reports the overshoot instead of
          ;; scrolling, a second step before that scroll lands owes only
          ;; its own line, and nothing is owed past the page end.
          (should-not (funcall get 'nativeScroll 'scrollBy))
          (should (equal (funcall get 'nativeScroll 'owed) '(160 100 0)))
          (should (equal (funcall get 'nativeScroll 'clamped) 20))
          ;; The start-position walk stops after 2000 text nodes.
          (should (eq (funcall get 'scanCap 'inFirst) t))
          ;; A lost selection is reported, not papered over.
          (should (equal (funcall get 'lost 'result) '((ok) (reason . "lost"))))
          ;; Loading again keeps the live engine.
          (should (eq (funcall get 'reload 'same) t))
          (should (eql (funcall get 'reload 'version) 2))
          (should (eql (funcall get 'reload 'markers) 1)))))))

;;;; Mode

(defmacro egfx-browser-caret-test--with-tab (&rest body)
  "Run BODY in a selected browser tab with JavaScript stubbed.
`egfx-browser-eval-js' appends each script to SCRIPTS and answers its
callback at once with the next (OK VALUE) of REPLIES, or with a plain
success when REPLIES is empty.  MESSAGES holds the notified messages,
newest first.  TAB is the browser buffer, opened in the key style
`egfx-browser-keymap-style' has around BODY."
  (declare (indent 0))
  `(let ((egfx-default-backend 'mock)
         (egfx-browser-auto-save-session nil)
         (egfx-browser-auto-suspend-minutes nil)
         (egfx-browser-persist-settings nil)
         (egfx-browser-profile-directory
          (make-temp-file "egfx-caret-test-profile-" t))
         (egfx-browser-profiles-root
          (make-temp-file "egfx-caret-test-profiles-" t))
         (scripts nil)
         (replies nil)
         (messages nil))
     (unwind-protect
         (cl-letf (((symbol-function 'egfx-browser-eval-js)
                    (lambda (script &optional callback)
                      (setq scripts (append scripts (list script)))
                      (when callback
                        (apply callback (or (pop replies)
                                            (list t "{\"ok\":true}"))))
                      t))
                   ((symbol-function 'egfx-browser--notify)
                    (lambda (fmt &rest args)
                      (when fmt (push (apply #'format fmt args) messages)))))
           (let ((tab (egfx-browser-open "https://example.com/article")))
             (switch-to-buffer tab)
             (ignore tab scripts replies messages)
             ,@body))
       (ignore-errors (egfx-browser-close-all t))
       (ignore-errors (delete-directory egfx-browser-profile-directory t))
       (ignore-errors (delete-directory egfx-browser-profiles-root t)))))

(defun egfx-browser-caret-test--bundle-p (script)
  "Return non-nil when SCRIPT carries the caret engine bundle."
  (string-match-p "window.__egfxCaret = {" script))

(ert-deftest egfx-browser-caret-test-enter ()
  (egfx-browser-caret-test--with-tab
    (push '(t "{\"ok\":true,\"visual\":false}") replies)
    (egfx-browser-caret-mode 1)
    (should egfx-browser-caret-mode)
    (should-not egfx-browser--caret-visual)
    (should (= (length scripts) 1))
    (should (egfx-browser-caret-test--bundle-p (car scripts)))
    (should (string-match-p "c\\.enter(" (car scripts)))
    ;; The mode is buffer-local.
    (with-temp-buffer (should-not egfx-browser-caret-mode))))

(ert-deftest egfx-browser-caret-test-moves ()
  (egfx-browser-caret-test--with-tab
    (egfx-browser-caret-mode 1)
    (setq scripts nil)
    (execute-kbd-macro (kbd "l v l"))
    (should (= (length scripts) 2))
    (should (string-match-p (regexp-quote "c.move(\"move\",\"forward\",\"character\")")
                            (nth 0 scripts)))
    (should (string-match-p (regexp-quote "c.move(\"extend\",\"forward\",\"character\")")
                            (nth 1 scripts)))
    (should-not (cl-some #'egfx-browser-caret-test--bundle-p scripts))
    (should egfx-browser--caret-visual)
    ;; Every movement key, Vim and Emacs, in visual state.
    (dolist (case '(("h" "backward" "character") ("l" "forward" "character")
                    ("j" "forward" "line") ("k" "backward" "line")
                    ("w" "forward" "word") ("e" "forward" "word")
                    ("b" "backward" "word") ("0" "backward" "lineboundary")
                    ("$" "forward" "lineboundary")
                    ("g g" "backward" "documentboundary")
                    ("G" "forward" "documentboundary")
                    ("C-f" "forward" "character") ("C-b" "backward" "character")
                    ("C-n" "forward" "line") ("C-p" "backward" "line")
                    ("M-f" "forward" "word") ("M-b" "backward" "word")
                    ("C-a" "backward" "lineboundary") ("C-e" "forward" "lineboundary")
                    ("M-<" "backward" "documentboundary")
                    ("M->" "forward" "documentboundary")
                    ("<left>" "backward" "character") ("<right>" "forward" "character")
                    ("<down>" "forward" "line") ("<up>" "backward" "line")))
      (setq scripts nil)
      (execute-kbd-macro (kbd (car case)))
      (should (equal (list (car case) (length scripts)) (list (car case) 1)))
      (should (string-match-p
               (regexp-quote (format "c.move(\"extend\",%S,%S)" (nth 1 case) (nth 2 case)))
               (car scripts))))))

(ert-deftest egfx-browser-caret-test-moves-vimium ()
  ;; The caret keymap is the same in the Vimium style.
  (let ((egfx-browser-keymap-style 'vimium))
    (egfx-browser-caret-test--with-tab
      (egfx-browser-caret-mode 1)
      (setq scripts nil)
      (execute-kbd-macro (kbd "j v w"))
      (should (equal (mapcar (lambda (s)
                               (and (string-match "c\\.move([^)]*)" s) (match-string 0 s)))
                             scripts)
                     '("c.move(\"move\",\"forward\",\"line\")"
                       "c.move(\"extend\",\"forward\",\"word\")"))))))

(ert-deftest egfx-browser-caret-test-moves-queue ()
  ;; Moves pressed while one is in flight go together in one call once
  ;; its reply arrives, in the order pressed; none is dropped.
  (egfx-browser-caret-test--with-tab
    (egfx-browser-caret-mode 1)
    (let ((pending nil) (sent nil))
      (cl-letf (((symbol-function 'egfx-browser-eval-js)
                 (lambda (script &optional callback)
                   (setq sent (append sent (list script)))
                   (when callback (setq pending (append pending (list callback))))
                   t)))
        (execute-kbd-macro (kbd "j j w"))
        (should (= (length sent) 1))
        (funcall (pop pending) t "{\"ok\":true}")
        (should (= (length sent) 2))
        (should (string-match-p
                 (regexp-quote "[c.move(\"move\",\"forward\",\"line\"),c.move(\"move\",\"forward\",\"word\")].pop()")
                 (nth 1 sent)))
        ;; Once that reply is in, the next key goes at once.
        (funcall (pop pending) t "{\"ok\":true}")
        (execute-kbd-macro (kbd "k"))
        (should (= (length sent) 3))
        (should-not egfx-browser--caret-queue)))))

(ert-deftest egfx-browser-caret-test-queue-serializes-collapse-and-actor ()
  ;; Toggling mark off while moves are in flight serializes `c.collapse()'
  ;; in key order instead of racing ahead, and a copy/clip actor waits for
  ;; the queued moves to drain before copying and exiting.
  (egfx-browser-caret-test--with-tab
    (egfx-browser-caret-mode 1)
    (let ((pending nil) (sent nil) (copied 0))
      (cl-letf (((symbol-function 'egfx-browser-eval-js)
                 (lambda (script &optional callback)
                   (setq sent (append sent (list script)))
                   (when callback (setq pending (append pending (list callback))))
                   t))
                ((symbol-function 'egfx-browser-copy-selection)
                 (lambda () (interactive) (cl-incf copied))))
        ;; 1. Visual on: `j` in flight, then `j` + `v` (collapse) + `l` queued in order.
        (execute-kbd-macro (kbd "v j j v l"))
        (should (= (length sent) 1))
        (funcall (pop pending) t "{\"ok\":true}")
        (should (= (length sent) 2))
        (should (string-match-p
                 (regexp-quote "[c.move(\"extend\",\"forward\",\"line\"),c.collapse(),c.move(\"move\",\"forward\",\"character\")].pop()")
                 (nth 1 sent)))
        (funcall (pop pending) t "{\"ok\":true}")
        ;; 2. Copy actor pressed while moves are in flight waits until queue drains.
        (setq sent nil)
        (execute-kbd-macro (kbd "v j w y s"))
        (should (= (length sent) 1))
        (should (= copied 0))
        (should egfx-browser-caret-mode)
        (funcall (pop pending) t "{\"ok\":true}")
        (should (= (length sent) 2))
        (should (= copied 0))
        (should egfx-browser-caret-mode)
        (funcall (pop pending) t "{\"ok\":true}")
        (should (= copied 1))
        (should-not egfx-browser-caret-mode)
        (should (string-match-p "c\\.exit()" (car (last sent))))))))

(ert-deftest egfx-browser-caret-test-move-after-signal ()
  ;; A move whose engine call signals leaves nothing in flight, so the
  ;; next move is sent, not queued behind a reply that never comes.
  (egfx-browser-caret-test--with-tab
    (egfx-browser-caret-mode 1)
    (setq scripts nil)
    (let ((real (symbol-function 'egfx-browser-eval-js))
          (fail t))
      (cl-letf (((symbol-function 'egfx-browser-eval-js)
                 (lambda (script &optional callback)
                   (if fail
                       (progn (setq fail nil) (error "Dispatch failed"))
                     (funcall real script callback)))))
        (should-error (execute-kbd-macro (kbd "w")))
        (should-not egfx-browser--caret-busy)
        (execute-kbd-macro (kbd "j"))
        (should (= (length scripts) 1))
        (should (string-match-p "c\\.move(\"move\",\"forward\",\"line\")" (car scripts)))
        (should-not egfx-browser--caret-queue)))))

(ert-deftest egfx-browser-caret-test-native-scroll ()
  ;; Where the WebView takes native wheel events, the engine reports the
  ;; scroll a step needs instead of scrolling from JavaScript, which
  ;; leaves WKWebView's tiles stale, and Emacs scrolls natively.
  (egfx-browser-caret-test--with-tab
    (let ((wheel nil) (native t))
      (cl-letf (((symbol-function 'egfx-browser--native-scroll-supported-p) (lambda () t))
                ((symbol-function 'egfx-browser--native-scroll)
                 (lambda (dx dy &rest _) (push (list dx dy) wheel) native)))
        (push '(t "{\"ok\":true,\"visual\":false,\"scroll\":30}") replies)
        (egfx-browser-caret-mode 1)
        (should (string-match-p (regexp-quote "c.enter({\"nativeScroll\":true})") (car scripts)))
        (should (string-match-p "c\\.takeScroll()" (car scripts)))
        (should (equal wheel '((0 30))))
        (setq wheel nil scripts nil)
        (push '(t "{\"ok\":true,\"collapsed\":true,\"scroll\":120}") replies)
        (execute-kbd-macro (kbd "j"))
        (should (string-match-p "c\\.takeScroll()" (car scripts)))
        (should (equal wheel '((0 120))))
        ;; No scroll needed: no wheel event.
        (setq wheel nil)
        (execute-kbd-macro (kbd "j"))
        (should-not wheel)
        ;; Without wheel injection at run time, JavaScript scrolls.
        (setq native nil scripts nil)
        (push '(t "{\"ok\":true,\"collapsed\":true,\"scroll\":-45}") replies)
        (execute-kbd-macro (kbd "k"))
        (should (equal wheel '((0 -45))))
        (should (equal (car (last scripts)) "window.scrollBy(0,-45);"))))
    ;; A WebView without wheel injection lets the engine scroll itself.
    (egfx-browser-caret-mode -1)
    (cl-letf (((symbol-function 'egfx-browser--native-scroll-supported-p) (lambda () nil)))
      (setq scripts nil)
      (egfx-browser-caret-mode 1)
      (should (string-match-p (regexp-quote "c.enter({\"nativeScroll\":false})") (car scripts))))))

(ert-deftest egfx-browser-caret-test-action-error-keeps-mode ()
  ;; A copy or clip that fails leaves caret mode on, so the user can fix
  ;; the selection and try again.
  (egfx-browser-caret-test--with-tab
    (cl-letf (((symbol-function 'egfx-browser-copy-selection)
               (lambda () (interactive) (user-error "No selection"))))
      (egfx-browser-caret-mode 1)
      (should-error (execute-kbd-macro (kbd "y s")) :type 'user-error)
      (should egfx-browser-caret-mode))))

(ert-deftest egfx-browser-caret-test-copy-and-clip-exit ()
  (dolist (case '(("y s" . egfx-browser-copy-selection)
                  ("y y" . egfx-browser-copy-selection)
                  ("M-w" . egfx-browser-copy-selection)
                  ("y o" . egfx-browser-clip-org)
                  ("y m" . egfx-browser-clip-markdown)))
    (egfx-browser-caret-test--with-tab
      (cl-letf (((symbol-function (cdr case))
                 (lambda (&optional _arg)
                   (interactive)
                   (setq scripts (append scripts (list "ACTION"))))))
        (egfx-browser-caret-mode 1)
        (execute-kbd-macro (kbd "v l"))
        (execute-kbd-macro (kbd (car case)))
        (should-not egfx-browser-caret-mode)
        ;; The action reads the selection before exit drops the marker.
        (should (equal (last scripts 2)
                       (list "ACTION" (car (last scripts)))))
        (should (string-match-p "c\\.exit()" (car (last scripts))))))))

(ert-deftest egfx-browser-caret-test-existing-selection-and-collapse ()
  (egfx-browser-caret-test--with-tab
    (push '(t "{\"ok\":true,\"visual\":true}") replies)
    (egfx-browser-caret-mode 1)
    (should egfx-browser--caret-visual)
    (setq scripts nil)
    (execute-kbd-macro (kbd "v"))
    (should-not egfx-browser--caret-visual)
    (should (= (length scripts) 1))
    (should (string-match-p "c\\.collapse()" (car scripts)))
    ;; C-SPC sets the mark again.
    (execute-kbd-macro (kbd "C-SPC"))
    (should egfx-browser--caret-visual)))

(ert-deftest egfx-browser-caret-test-refusals ()
  (dolist (case '(("{\"ok\":false,\"reason\":\"editable\"}" . "page field")
                  ("{\"ok\":false,\"reason\":\"empty\"}" . "No text")
                  ("{\"ok\":false,\"reason\":\"lost\"}" . "selection is gone")
                  ("{\"ok\":false,\"reason\":\"unsupported\"}" . "cannot move a caret")
                  ("{\"ok\":false,\"reason\":\"zzz\"}" . "Caret mode off: zzz")
                  ("garbage" . "unexpected reply")
                  ("[]" . "unexpected reply")))
    (egfx-browser-caret-test--with-tab
      (push (list t (car case)) replies)
      (egfx-browser-caret-mode 1)
      (should-not egfx-browser-caret-mode)
      (should (cl-some (lambda (m) (string-match-p (cdr case) m)) messages))
      (should-not (memq #'egfx-browser--caret-on-load
                        egfx-browser-load-finished-functions)))))

(ert-deftest egfx-browser-caret-test-refusal-mid-session ()
  ;; A step the page refuses after entry turns the mode off with its reason.
  (egfx-browser-caret-test--with-tab
    (egfx-browser-caret-mode 1)
    (push '(t "{\"ok\":false,\"reason\":\"lost\"}") replies)
    (execute-kbd-macro (kbd "j"))
    (should-not egfx-browser-caret-mode)
    (should (cl-some (lambda (m) (string-match-p "selection is gone" m)) messages))))

(ert-deftest egfx-browser-caret-test-start-error-rolls-back ()
  ;; A signal while starting leaves the mode off and its hooks removed.
  (egfx-browser-caret-test--with-tab
    (cl-letf (((symbol-function 'egfx-browser-eval-js)
               (lambda (&rest _) (error "Canvas gone"))))
      (should-error (egfx-browser-caret-mode 1))
      (should-not egfx-browser-caret-mode)
      (should-not (memq #'egfx-browser--caret-on-load egfx-browser-load-finished-functions))
      (should-not (memq #'egfx-browser--caret-on-message egfx-browser-message-hook)))))

(ert-deftest egfx-browser-caret-test-takes-focus-from-page ()
  ;; Entering takes keyboard focus from the page only when it has it.
  (dolist (case '((t . 1) (nil . 0)))
    (egfx-browser-caret-test--with-tab
      (let ((calls 0))
        (cl-letf (((symbol-function 'egfx-browser-focus-emacs)
                   (lambda () (cl-incf calls))))
          (setq egfx-browser--web-focused (car case))
          (egfx-browser-caret-mode 1)
          (should egfx-browser-caret-mode)
          (should (eql calls (cdr case))))))))

(ert-deftest egfx-browser-caret-test-web-focus-exit ()
  ;; Keyboard focus moving to the page by any path ends the session in
  ;; that tab only.
  (egfx-browser-caret-test--with-tab
    (egfx-browser-caret-mode 1)
    (let ((other (egfx-browser-open "https://example.org/")))
      (with-current-buffer other (setq egfx-browser--web-focused t))
      (should (buffer-local-value 'egfx-browser-caret-mode tab))
      (with-current-buffer tab (setq egfx-browser--web-focused t))
      (should-not (buffer-local-value 'egfx-browser-caret-mode tab))
      (should (cl-some (lambda (m) (string-match-p "Focus moved to the page" m))
                       messages)))))

(ert-deftest egfx-browser-caret-test-engine-gone ()
  (egfx-browser-caret-test--with-tab
    (egfx-browser-caret-mode 1)
    (setq scripts nil)
    (push '(t "__EGFX_NEED_CARET__") replies)
    (execute-kbd-macro (kbd "j"))
    (should-not egfx-browser-caret-mode)
    (should (cl-some (lambda (m) (string-match-p "Page changed" m)) messages))
    (should-not (cl-some #'egfx-browser-caret-test--bundle-p scripts))))

(ert-deftest egfx-browser-caret-test-webview-not-live ()
  (egfx-browser-caret-test--with-tab
    (push '(nil "WebView is not live") replies)
    (egfx-browser-caret-mode 1)
    (should-not egfx-browser-caret-mode)
    (should (cl-some (lambda (m) (string-match-p "WebView is not live" m)) messages))))

(ert-deftest egfx-browser-caret-test-swallows-printable-keys ()
  (egfx-browser-caret-test--with-tab
    (let ((ran nil))
      (cl-letf (((symbol-function 'egfx-browser-close)
                 (lambda () (interactive) (setq ran 'close)))
                ((symbol-function 'egfx-browser-follow-hint)
                 (lambda () (interactive) (setq ran 'hint))))
        (egfx-browser-caret-mode 1)
        (setq scripts nil messages nil)
        (execute-kbd-macro (kbd "x q f"))
        (should-not ran)
        (should-not scripts)
        (should egfx-browser-caret-mode)
        (should (= (cl-count-if (lambda (m) (string-match-p "ESC or C-g to leave" m))
                                messages)
                   3))
        ;; An unbound key after a prefix is swallowed as well.
        (execute-kbd-macro (kbd "g x"))
        (should-not ran)
        (should-not scripts)))
    ;; SPC is left to the user's own bindings.
    (should-not (lookup-key egfx-browser-caret-mode-map (kbd "SPC")))
    (dolist (c (number-sequence ?! ?~))
      (should (lookup-key egfx-browser-caret-mode-map (vector c))))))

(ert-deftest egfx-browser-caret-test-exits ()
  (dolist (key '("<escape>" "C-g"))
    (egfx-browser-caret-test--with-tab
      (egfx-browser-caret-mode 1)
      (setq scripts nil)
      (execute-kbd-macro (kbd key))
      (should-not egfx-browser-caret-mode)
      (should (string-match-p "c\\.exit()" (car (last scripts))))
      ;; The normal browsing keys are back.
      (should-not (eq (key-binding (kbd "j"))
                      (lookup-key egfx-browser-caret-mode-map (kbd "j")))))))

(ert-deftest egfx-browser-caret-test-load-and-click-exit ()
  (egfx-browser-caret-test--with-tab
    (egfx-browser-caret-mode 1)
    (run-hook-with-args 'egfx-browser-load-finished-functions tab)
    (should-not egfx-browser-caret-mode)
    (should-not (memq #'egfx-browser--caret-on-load
                      egfx-browser-load-finished-functions))
    ;; A click in this tab ends its session; a click in another does not.
    ;; The hook runs in the buffer the message came to, as
    ;; `egfx-browser--handle-web-message' runs it.
    (egfx-browser-caret-mode 1)
    (let ((other (egfx-browser-open "https://example.org/"))
          (on (lambda () (buffer-local-value 'egfx-browser-caret-mode tab)))
          (send (lambda (buf msg)
                  (with-current-buffer buf
                    (run-hook-with-args 'egfx-browser-message-hook buf msg)))))
      (funcall send other "egfx:caret:click")
      (should (funcall on))
      (funcall send tab "egfx:other")
      (should (funcall on))
      (funcall send tab "egfx:caret:click")
      (should-not (funcall on))
      ;; Leaving removes the handler from the tab's hook.
      (should-not (memq #'egfx-browser--caret-on-message
                        (buffer-local-value 'egfx-browser-message-hook tab))))))

(ert-deftest egfx-browser-caret-test-stale-reply-ignored ()
  ;; An answer that arrives after the session it belongs to has ended
  ;; leaves a newer session alone.
  (egfx-browser-caret-test--with-tab
    (let ((pending nil))
      (cl-letf (((symbol-function 'egfx-browser-eval-js)
                 (lambda (_script &optional callback)
                   (when callback (push callback pending))
                   t)))
        (egfx-browser-caret-mode 1)
        (let ((old (car pending)))
          (egfx-browser-caret-mode -1)
          (egfx-browser-caret-mode 1)
          (funcall old t "{\"ok\":false,\"reason\":\"editable\"}")
          (should egfx-browser-caret-mode))))))

(ert-deftest egfx-browser-caret-test-early-mark-kept ()
  ;; A `v' pressed before the enter reply arrives stays: the reply's
  ;; visual:false describes the page before the mark was set.
  (egfx-browser-caret-test--with-tab
    (let ((pending nil))
      (cl-letf (((symbol-function 'egfx-browser-eval-js)
                 (lambda (_script &optional callback)
                   (when callback (push callback pending))
                   t)))
        (egfx-browser-caret-mode 1)
        (let ((enter (car pending)))
          (egfx-browser-caret-toggle-mark)
          (funcall enter t "{\"ok\":true,\"visual\":false}")
          (should egfx-browser-caret-mode)
          (should egfx-browser--caret-visual))))))

(ert-deftest egfx-browser-caret-test-outside-browser ()
  (with-temp-buffer
    (should-error (egfx-browser-caret-mode 1) :type 'user-error)
    (should-not egfx-browser-caret-mode)
    (should-error (egfx-browser-caret-toggle-mark) :type 'user-error)))

(ert-deftest egfx-browser-caret-test-evil-call ()
  (let ((calls nil)
        (egfx-browser-caret-mode-hook nil))
    (cl-letf (((symbol-function 'evil-make-overriding-map)
               (lambda (&rest args) (push args calls))))
      (egfx-browser--caret-evil))
    (should (equal calls (list (list egfx-browser-caret-mode-map nil))))
    (should (memq 'evil-normalize-keymaps egfx-browser-caret-mode-hook))))

;;;; Entry keys, menus, header pill and EGAF shell badge

(ert-deftest egfx-browser-caret-test-entry-keys-and-menus ()
  (should (eq (lookup-key egfx-browser-default-mode-map (kbd "C")) #'egfx-browser-caret-mode))
  (should (eq (lookup-key egfx-browser-vimium-mode-map (kbd "c")) #'egfx-browser-caret-mode))
  ;; Both `?' menus list it; their columns are resolved from the spec tables.
  (pcase-dolist (`(,specs ,map ,key)
                 `((,egfx-browser--default-menu-specs ,egfx-browser-default-mode-map "C")
                   (,egfx-browser--vimium-menu-specs ,egfx-browser-vimium-mode-map "c")))
    (let* ((flat (apply #'append (egfx-browser--menu-resolve-groups specs map)))
           (by-cmd (mapcar (lambda (sp)
                             (cons (egfx-browser--menu-spec-command sp) (car sp)))
                           flat)))
      (should (equal (alist-get 'egfx-browser-caret-mode by-cmd) key))))
  ;; The key turns the mode on from a selected browser buffer in both styles.
  (pcase-dolist (`(,style . ,key) '((default . "C") (vimium . "c")))
    (let ((egfx-browser-keymap-style style))
      (egfx-browser-caret-test--with-tab
        (should (eq (current-local-map) egfx-browser-mode-map))
        (should (eq (keymap-parent egfx-browser-mode-map)
                    (if (eq style 'vimium) egfx-browser-vimium-mode-map
                      egfx-browser-default-mode-map)))
        (execute-kbd-macro (kbd key))
        (should egfx-browser-caret-mode)
        (should (string-match-p "c\\.enter(" (car scripts)))))))

(defun egfx-browser-caret-test--header ()
  "Return the current buffer's header line as plain text."
  (let ((hl (egfx-browser--header-line)))
    (substring-no-properties (if (stringp hl) hl (format-mode-line hl)))))

(ert-deftest egfx-browser-caret-test-header-pill ()
  (egfx-browser-caret-test--with-tab
    ;; A long URL fills the address bar.
    (setq egfx-browser--url
          (concat "https://docs.example.com/guides/" (make-string 120 ?a) "/index.html"))
    (dolist (width '(80 200))
      (cl-letf (((symbol-function 'window-total-width) (lambda (&rest _) width))
                ((symbol-function 'window-width) (lambda (&rest _) width))
                ((symbol-function 'window-body-width) (lambda (&rest _) width)))
        (should-not (string-match-p " \\(CARET\\|VISUAL\\) " (egfx-browser-caret-test--header)))
        (push '(t "{\"ok\":true,\"visual\":false}") replies)
        (egfx-browser-caret-mode 1)
        (should (string-match-p " CARET " (egfx-browser-caret-test--header)))
        (execute-kbd-macro (kbd "v"))
        (should (string-match-p " VISUAL " (egfx-browser-caret-test--header)))
        (should-not (string-match-p " CARET " (egfx-browser-caret-test--header)))
        (egfx-browser-caret-mode -1)
        (should-not (string-match-p " \\(CARET\\|VISUAL\\) "
                                    (egfx-browser-caret-test--header)))))))

(ert-deftest egfx-browser-caret-test-egaf-shell-badge ()
  ;; Default EGAF 120 FPS shell renders the clickable `CARET' / `VISUAL' badge.
  (let ((egfx-browser-chrome-engine 'egaf)
        (egfx-browser--force-egaf-shell t)
        (egfx-browser-chrome-layout 'topbar))
    (unwind-protect
        (egfx-browser-caret-test--with-tab
          (cl-letf (((symbol-function 'egfx-available-p) (lambda (&rest _) t))
                    ((symbol-function 'frame-visible-p) (lambda (&rest _) t)))
            (egfx-browser--shell-sync t)
            (should (egaf-live-p egfx-browser--shell-app))
            (should-not (egaf-layout-rect egfx-browser--shell-app 'shell-badge-caret))
            (push '(t "{\"ok\":true,\"visual\":false}") replies)
            (egfx-browser-caret-mode 1)
            (should (egaf-layout-rect egfx-browser--shell-app 'shell-badge-caret))
            (execute-kbd-macro (kbd "v"))
            (should egfx-browser--caret-visual)
            (should (egaf-layout-rect egfx-browser--shell-app 'shell-badge-caret))
            (egfx-browser-caret-mode -1)
            (should-not (egaf-layout-rect egfx-browser--shell-app 'shell-badge-caret))))
      (egfx-browser--shell-teardown-if-idle))))

(ert-deftest egfx-browser-caret-test-keys-under-evil ()
  "With evil loaded, the caret keys beat evil's normal and motion state
keys, its `g' and `y' prefixes included; skipped when evil is not on
`load-path' (CI does not install it)."
  (unless (locate-library "evil") (ert-skip "evil not found"))
  (require 'evil)
  (egfx-browser-caret-test--with-tab
    (evil-local-mode 1)
    (egfx-browser-caret-mode 1)
    (dolist (state '(evil-normal-state evil-motion-state))
      (funcall state)
      (dolist (key '("h" "j" "g g" "y s" "x" "<escape>" "C-g"))
        (should (equal (list state key (key-binding (kbd key)))
                       (list state key (lookup-key egfx-browser-caret-mode-map (kbd key))))))
      (should-not (eq (key-binding (kbd "SPC"))
                      (lookup-key egfx-browser-caret-mode-map (kbd "SPC")))))))

(provide 'egfx-browser-caret-tests)
;;; egfx-browser-caret-tests.el ends here
