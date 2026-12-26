;;; egfx-browser-devtools.el --- Print, PDF, screenshot, DevTools, Console REPL & View Source -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Export and debugging tools for `egfx-browser':
;;   - Native print dialog (`egfx-browser-print'), PDF export
;;     (`egfx-browser-export-pdf'), and viewport/full-page PNG screenshots
;;     (`egfx-browser-screenshot')
;;   - Native DevTools launcher (`egfx-browser-devtools') across macOS
;;     WKWebView Web Inspector (inline docked or detached window), Windows
;;     WebView2, and Linux WebKitGTK
;;   - Cross-platform `*Browser Console*' (`egfx-browser-console-mode') capturing
;;     `console.*' logs and uncaught errors in real time with an interactive JS
;;     REPL evaluating directly against the linked page
;;   - View Source (`egfx-browser-view-source') in `html-mode' and Save Page

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'subr-x)
(require 'egfx-browser-backend)
(require 'egfx-browser-popup)

(defvar egfx-browser-download-directory)
(defvar egfx-browser--canvas)
(defvar egfx-browser--url)
(defvar egfx-browser--title)
(defvar egfx-browser--private)

(declare-function egfx-browser--ensure-buffer "egfx-browser-app" ())
(declare-function egfx-browser-eval-js "egfx-browser-app" (script &optional callback))
(declare-function egfx-browser--client-connected-p "egfx-browser-client" ())
(declare-function egfx-browser--client-rpc "egfx-browser-client"
                  (method &optional params on-ok on-err))

;; ---------------------------------------------------------------------------
;; Customization Variables
;; ---------------------------------------------------------------------------

(defcustom egfx-browser-console-max-entries 500
  "Maximum number of console log entries retained per `egfx-browser' buffer."
  :type 'integer
  :group 'egfx-browser)

(defcustom egfx-browser-pdf-paginated t
  "When non-nil, `egfx-browser-export-pdf' produces paginated `@media print' PDFs.
When nil (or toggled for a single export with `\\[universal-argument]' on
`egfx-browser-export-pdf'), exports a continuous single-page PDF matching the
full document scroll height where supported by the native WebView backend."
  :type 'boolean
  :group 'egfx-browser)

;; ---------------------------------------------------------------------------
;; Buffer-local Export & Console State
;; ---------------------------------------------------------------------------

(defvar-local egfx-browser--export-seq 0
  "Monotonic request counter for asynchronous PDF/screenshot exports.")

(defvar-local egfx-browser--export-callbacks nil
  "Hash table mapping pending export request IDs to completion callbacks.")

(defvar-local egfx-browser--console-logs nil
  "List of console log plists `(:time FLOAT :level SYM :text STR)', newest first.")

(defvar-local egfx-browser-console--target nil
  "Target `egfx-browser-mode' buffer associated with this console buffer.")

(defvar-local egfx-browser-console--filter nil
  "Active filter string or level symbol for `*Browser Console*'.")

(defvar egfx-browser--console-eval-history nil
  "Minibuffer history of JS expressions evaluated in `*Browser Console*'.")

;; ---------------------------------------------------------------------------
;; Filename & Export Event Routing
;; ---------------------------------------------------------------------------

(defun egfx-browser--export-default-file (ext)
  "Suggest a clean output filename with extension EXT in download directory."
  (let* ((raw (cond
               ((and (stringp egfx-browser--title)
                     (not (string-empty-p (string-trim egfx-browser--title))))
                (string-trim egfx-browser--title))
               ((and (stringp egfx-browser--url)
                     (string-match "\\`https?://\\([^/:?#]+\\)" egfx-browser--url))
                (match-string 1 egfx-browser--url))
               (t "page")))
         (slug (replace-regexp-in-string "[^[:alnum:]._-]+" "-" raw))
         (slug (replace-regexp-in-string "\\`-\\|-\\'" "" slug))
         (base (if (string-empty-p slug) "page"
                 (substring slug 0 (min 64 (length slug)))))
         (dir (if (and (boundp 'egfx-browser-download-directory)
                       (stringp egfx-browser-download-directory))
                  egfx-browser-download-directory
                default-directory)))
    (expand-file-name (concat base "." ext) dir)))

(defun egfx-browser--handle-export-result (ev)
  "Handle native `export-result' event EV in the current browser buffer."
  (let* ((id (plist-get ev :id))
         (ok (and (plist-get ev :ok) t))
         (kind (or (plist-get ev :kind) 'export))
         (path (or (plist-get ev :path) ""))
         (err (or (plist-get ev :error) ""))
         (cb (and (hash-table-p egfx-browser--export-callbacks)
                  (gethash id egfx-browser--export-callbacks))))
    (when (hash-table-p egfx-browser--export-callbacks)
      (remhash id egfx-browser--export-callbacks))
    (if (functionp cb)
        (funcall cb ok path err)
      (if ok
          (egfx-browser--notify "Saved %s: %s" kind path)
        (egfx-browser--notify "Failed to save %s (%s): %s" kind path err)))))

(defun egfx-browser--register-export-cb (callback)
  "Allocate an export request ID and register optional CALLBACK."
  (let ((id (cl-incf egfx-browser--export-seq)))
    (when (functionp callback)
      (unless (hash-table-p egfx-browser--export-callbacks)
        (setq egfx-browser--export-callbacks (make-hash-table :test #'eql)))
      (puthash id callback egfx-browser--export-callbacks))
    id))

;; ---------------------------------------------------------------------------
;; Print, Export PDF & Screenshot Commands
;; ---------------------------------------------------------------------------

(defun egfx-browser-print ()
  "Open the native print dialog for the current `egfx-browser' page."
  (interactive)
  (egfx-browser--ensure-buffer)
  (unless egfx-browser--canvas
    (user-error "No live WebView in current buffer"))
  (let ((ok (egfx-browser--call egfx-browser--canvas 'print)))
    (unless ok
      (egfx-browser-eval-js "window.print();"))
    t))

(defun egfx-browser-export-pdf (&optional file callback mode)
  "Export the current `egfx-browser' page to PDF FILE.
When CALLBACK is non-nil, calls `(funcall CALLBACK OK PATH ERROR)' on finish.
Optional MODE controls pagination:
  - nil (default): follow `egfx-browser-pdf-paginated'
  - `paginated' or t: export paginated `@media print' pages
  - `continuous': export a continuous single-page PDF where supported (macOS)
Interactively, `\\[universal-argument]' toggles pagination for this export."
  (interactive
   (progn
     (egfx-browser--ensure-buffer)
     (let* ((flip current-prefix-arg)
            (use-pag (if flip (not egfx-browser-pdf-paginated) egfx-browser-pdf-paginated))
            (def (egfx-browser--export-default-file "pdf"))
            (prompt (format "Export %s PDF to: "
                            (if use-pag "paginated" "continuous"))))
       (list (read-file-name prompt
                             (file-name-directory def) def nil
                             (file-name-nondirectory def))
             nil
             (if use-pag 'paginated 'continuous)))))
  (egfx-browser--ensure-buffer)
  (unless egfx-browser--canvas
    (user-error "No live WebView in current buffer"))
  (let* ((dest (expand-file-name (or file (egfx-browser--export-default-file "pdf"))))
         (use-paginated (cond
                         ((eq mode 'continuous) nil)
                         ((or (eq mode 'paginated) (eq mode t)) t)
                         (t (and egfx-browser-pdf-paginated t))))
         (id (egfx-browser--register-export-cb callback))
         (ok (or (ignore-errors
                   (egfx-browser--call egfx-browser--canvas
                                       'export-pdf id dest use-paginated))
                 (egfx-browser--call egfx-browser--canvas 'export-pdf id dest))))
    (unless ok
      (when (hash-table-p egfx-browser--export-callbacks)
        (remhash id egfx-browser--export-callbacks))
      (user-error "Native PDF export is unavailable on this backend"))
    (when (called-interactively-p 'any)
      (message "Exporting %s PDF to %s..."
               (if use-paginated "paginated" "continuous")
               dest))
    id))

(defun egfx-browser--screenshot-to-file (file full-page callback &optional max-width)
  "Internal screenshot worker supporting optional integer MAX-WIDTH downscaling."
  (egfx-browser--ensure-buffer)
  (unless egfx-browser--canvas
    (user-error "No live WebView in current buffer"))
  (let* ((dest (expand-file-name (or file (egfx-browser--export-default-file "png"))))
         (id (egfx-browser--register-export-cb callback))
         (ok (if (and (integerp max-width) (> max-width 0))
                 (or (ignore-errors
                       (egfx-browser--call egfx-browser--canvas
                                           'screenshot id dest (and full-page t)
                                           max-width))
                     (egfx-browser--call egfx-browser--canvas
                                         'screenshot id dest (and full-page t)))
               (egfx-browser--call egfx-browser--canvas
                                   'screenshot id dest (and full-page t)))))
    (unless ok
      (when (hash-table-p egfx-browser--export-callbacks)
        (remhash id egfx-browser--export-callbacks))
      (user-error "Native screenshot is unavailable on this backend"))
    id))

(defun egfx-browser-screenshot (&optional file full-page callback)
  "Save a PNG screenshot of the current `egfx-browser' page to FILE.
With prefix arg FULL-PAGE, capture the entire document height where supported.
When CALLBACK is non-nil, calls `(funcall CALLBACK OK PATH ERROR)' on finish."
  (interactive
   (progn
     (egfx-browser--ensure-buffer)
     (let ((def (egfx-browser--export-default-file "png")))
       (list (read-file-name (if current-prefix-arg
                                 "Save full-page screenshot (PNG) to: "
                               "Save viewport screenshot (PNG) to: ")
                             (file-name-directory def) def nil
                             (file-name-nondirectory def))
             (and current-prefix-arg t)))))
  (let* ((dest (expand-file-name (or file (egfx-browser--export-default-file "png"))))
         (id (egfx-browser--screenshot-to-file dest full-page callback)))
    (when (called-interactively-p 'any)
      (message "Capturing %s screenshot to %s..."
               (if full-page "full-page" "viewport") dest))
    id))

;; ---------------------------------------------------------------------------
;; Console Log Capture & Interactive `*Browser Console*' Buffer / JS REPL
;; ---------------------------------------------------------------------------

(defun egfx-browser--console-buffer-name (target)
  "Return the console buffer name linked to TARGET browser buffer."
  (format "*Browser Console: %s*"
          (replace-regexp-in-string "\\`\\*Browser\\(?: (Private)\\)?: \\|\\*\\'" ""
                                    (buffer-name target))))

(defun egfx-browser--console-find-buffer (target)
  "Return existing live console buffer linked to TARGET, or nil."
  (cl-find-if
   (lambda (b)
     (and (buffer-live-p b)
          (with-current-buffer b
            (and (derived-mode-p 'egfx-browser-console-mode)
                 (eq egfx-browser-console--target target)))))
   (buffer-list)))

(defun egfx-browser--console-record (level text &optional buffer)
  "Append a console entry `(LEVEL TEXT)' to BUFFER and refresh open console."
  (let ((buf (or buffer (current-buffer))))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (when (derived-mode-p 'egfx-browser-mode)
          (let ((entry (list :time (float-time)
                             :level (if (symbolp level) level (intern (format "%s" level)))
                             :text (or text ""))))
            (push entry egfx-browser--console-logs)
            (when (and (eq (plist-get entry :level) 'error)
                       (not egfx-browser--private)
                       (stringp egfx-browser--url)
                       (not (string-empty-p egfx-browser--url))
                       (fboundp 'egfx-browser--client-connected-p)
                       (egfx-browser--client-connected-p))
              (ignore-errors
                (egfx-browser--client-rpc
                 "eye.report"
                 `(("url" . ,egfx-browser--url)
                   ("title" . ,(or egfx-browser--title ""))
                   ("console_error" . (("level" . "error")
                                       ("message" . ,(or text ""))))))))
            (let ((cap (max 10 (or egfx-browser-console-max-entries 500))))
              (when (> (length egfx-browser--console-logs) cap)
                (setcdr (nthcdr (1- cap) egfx-browser--console-logs) nil)))
            (when-let* ((cbuf (egfx-browser--console-find-buffer buf)))
              (egfx-browser--console-render cbuf))
            entry))))))

(defun egfx-browser--console-handle-message (msg)
  "Parse `egfx:console:<level>:<text>' bridge message MSG."
  (when (string-prefix-p "egfx:console:" msg)
    (let* ((rest (substring msg 13))
           (colon (string-match ":" rest)))
      (when colon
        (let ((lvl (intern (downcase (substring rest 0 colon))))
              (txt (substring rest (1+ colon))))
          (egfx-browser--console-record lvl txt (current-buffer))
          t)))))

(defun egfx-browser--console-level-face (level)
  "Return Emacs face symbol for console LEVEL."
  (pcase level
    ('error 'error)
    ('warn 'warning)
    ('info 'font-lock-keyword-face)
    ('debug 'shadow)
    ('input 'font-lock-function-name-face)
    ('result 'success)
    (_ 'default)))

(defun egfx-browser--console-level-tag (level)
  "Return fixed-width level tag string for LEVEL."
  (pcase level
    ('error "[ERR ]")
    ('warn  "[WARN]")
    ('info  "[INFO]")
    ('debug "[DBG ]")
    ('input "[ >> ]")
    ('result "[ <= ]")
    (_      "[LOG ]")))

(defun egfx-browser--console-render (console-buf)
  "Re-render CONSOLE-BUF from its target browser buffer's log entries."
  (when (buffer-live-p console-buf)
    (with-current-buffer console-buf
      (let* ((target egfx-browser-console--target)
             (flt egfx-browser-console--filter)
             (logs (if (and target (buffer-live-p target))
                       (reverse (buffer-local-value 'egfx-browser--console-logs target))
                     nil))
             (at-end (= (point) (point-max)))
             (inhibit-read-only t))
        (erase-buffer)
        (insert (propertize "egfx-browser Console & JS REPL\n" 'face 'bold))
        (insert (propertize
                 (format "Target: %s   Filter: %s   Keys: [e/RET] eval JS  [c] clear  [/] filter  [b] browser  [q] quit\n"
                         (if (and target (buffer-live-p target)) (buffer-name target) "(closed)")
                         (or flt "all"))
                 'face 'shadow))
        (insert (propertize (make-string 78 ?─) 'face 'shadow) "\n")
        (let ((shown 0))
          (dolist (e logs)
            (let* ((lvl (plist-get e :level))
                   (txt (or (plist-get e :text) ""))
                   (ts (format-time-string "%H:%M:%S" (seconds-to-time (or (plist-get e :time) 0))))
                   (keep (cond
                          ((null flt) t)
                          ((symbolp flt) (eq lvl flt))
                          ((stringp flt)
                           (or (string-match-p (regexp-quote flt) (symbol-name lvl))
                               (string-match-p (regexp-quote flt) txt)))
                          (t t))))
              (when keep
                (cl-incf shown)
                (insert (propertize ts 'face 'shadow) " "
                        (propertize (egfx-browser--console-level-tag lvl)
                                    'face (egfx-browser--console-level-face lvl))
                        " " txt "\n"))))
          (when (= shown 0)
            (insert (propertize "(No console messages yet. Press `e' or `RET' to evaluate JavaScript.)\n"
                                'face 'shadow))))
        (when at-end
          (goto-char (point-max)))))))

(defvar egfx-browser-console-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "e") #'egfx-browser-console-eval)
    (define-key map (kbd "RET") #'egfx-browser-console-eval)
    (define-key map (kbd "c") #'egfx-browser-console-clear)
    (define-key map (kbd "/") #'egfx-browser-console-filter)
    (define-key map (kbd "g")
                (lambda ()
                  (interactive)
                  (egfx-browser--console-render (current-buffer))))
    (define-key map (kbd "b")
                (lambda ()
                  (interactive)
                  (if (and egfx-browser-console--target
                           (buffer-live-p egfx-browser-console--target))
                      (pop-to-buffer egfx-browser-console--target)
                    (user-error "Target browser buffer was closed"))))
    map)
  "Keymap active in `egfx-browser-console-mode' buffers.")

(define-derived-mode egfx-browser-console-mode special-mode "Browser-Console"
  "Major mode for inspecting web console output and evaluating JavaScript."
  (setq-local truncate-lines nil))

(defun egfx-browser-console (&optional buffer)
  "Open the interactive `*Browser Console*' and JS REPL for BUFFER."
  (interactive)
  (let ((target (or buffer
                    (and (derived-mode-p 'egfx-browser-mode) (current-buffer))
                    (and (derived-mode-p 'egfx-browser-console-mode)
                         egfx-browser-console--target))))
    (unless (and (bufferp target) (buffer-live-p target)
                 (with-current-buffer target (derived-mode-p 'egfx-browser-mode)))
      (signal 'egfx-browser-error '("Not in an egfx-browser buffer")))
    (let ((cbuf (or (egfx-browser--console-find-buffer target)
                    (get-buffer-create (egfx-browser--console-buffer-name target)))))
      (with-current-buffer cbuf
        (unless (derived-mode-p 'egfx-browser-console-mode)
          (egfx-browser-console-mode))
        (setq egfx-browser-console--target target)
        (egfx-browser--console-render cbuf))
      (egfx-browser--display-workspace-buffer
       cbuf 'console (called-interactively-p 'any))
      cbuf)))

(defun egfx-browser-console-logs (&optional buffer)
  "Return detached list of console log plists for BUFFER, oldest first."
  (let ((target (or buffer
                    (and (derived-mode-p 'egfx-browser-console-mode)
                         egfx-browser-console--target)
                    (current-buffer))))
    (unless (and (bufferp target) (buffer-live-p target)
                 (with-current-buffer target (derived-mode-p 'egfx-browser-mode)))
      (signal 'egfx-browser-error '("Not an egfx-browser buffer")))
    (mapcar #'copy-sequence
            (reverse (buffer-local-value 'egfx-browser--console-logs target)))))

(defun egfx-browser-console-eval (expression)
  "Evaluate JavaScript EXPRESSION in the linked browser buffer and log result."
  (interactive
   (list (read-string "JS> " nil 'egfx-browser--console-eval-history)))
  (let ((target (cond
                 ((derived-mode-p 'egfx-browser-console-mode)
                  egfx-browser-console--target)
                 ((derived-mode-p 'egfx-browser-mode)
                  (current-buffer))
                 (t nil))))
    (unless (and (bufferp target) (buffer-live-p target))
      (signal 'egfx-browser-error '("No live target egfx-browser buffer")))
    (let ((expr (string-trim (or expression ""))))
      (unless (string-empty-p expr)
        (egfx-browser--console-record 'input expr target)
        (with-current-buffer target
          (egfx-browser-eval-js
           (format "(function(__c){var __r;try{__r=(0,eval)('('+__c+')');}catch(__e){__r=(0,eval)(__c);}if(typeof __r==='object'&&__r!==null){try{return JSON.stringify(__r);}catch(e){}}return __r===undefined?'undefined':String(__r);})(%s)"
                   (json-encode expr))
           (lambda (ok val)
             (egfx-browser--console-record (if ok 'result 'error)
                                           (or val "")
                                           target))))))))

(defun egfx-browser-console-clear ()
  "Clear captured console log entries for the linked browser buffer."
  (interactive)
  (let ((target (cond
                 ((derived-mode-p 'egfx-browser-console-mode)
                  egfx-browser-console--target)
                 ((derived-mode-p 'egfx-browser-mode)
                  (current-buffer))
                 (t nil))))
    (unless (and (bufferp target) (buffer-live-p target))
      (signal 'egfx-browser-error '("No live target egfx-browser buffer")))
    (with-current-buffer target
      (setq egfx-browser--console-logs nil))
    (when-let* ((cbuf (egfx-browser--console-find-buffer target)))
      (egfx-browser--console-render cbuf))
    t))

(defun egfx-browser-console-filter (filter)
  "Filter `*Browser Console*' output by level or text substring FILTER.
Level names include `all', `error', `warn', `info', `log', and `debug'."
  (interactive
   (list (completing-read
          "Filter console (empty/all, error, warn, info, log, debug, or substring): "
          '("all" "error" "warn" "info" "log" "debug" "input" "result")
          nil nil)))
  (unless (derived-mode-p 'egfx-browser-console-mode)
    (user-error "Not in a Browser Console buffer"))
  (let ((s (string-trim (or filter ""))))
    (setq egfx-browser-console--filter
          (cond
           ((or (string-empty-p s) (string= (downcase s) "all")) nil)
           ((member (downcase s) '("error" "warn" "info" "log" "debug" "input" "result"))
            (intern (downcase s)))
           (t s)))
    (egfx-browser--console-render (current-buffer))
    egfx-browser-console--filter))

;; ---------------------------------------------------------------------------
;; DevTools, View Source & Save Page
;; ---------------------------------------------------------------------------

(defun egfx-browser-devtools (&optional detach)
  "Toggle developer tools for the current `egfx-browser' buffer.
Opens the native WebView inspector on macOS (`wkwebview'), Windows
(`webview2'), and Linux (`webkitgtk'), falling back to `*Browser Console*'
when native DevTools are unavailable.
With prefix arg DETACH (`C-u <f12>' / `C-u G d'), open the inspector in a
detached window or switch between docked and detached presentation where
supported."
  (interactive "P")
  (egfx-browser--ensure-buffer)
  (let* ((detach-p (and detach t))
         (res (and egfx-browser--canvas
                   (if detach-p
                       (egfx-browser--call egfx-browser--canvas 'open-devtools t)
                     (egfx-browser--call egfx-browser--canvas 'open-devtools))))
         (engine (egfx-browser--engine-symbol)))
    (cond
     ((eq res 'closed)
      (when (called-interactively-p 'any)
        (egfx-browser--notify "Closed Web Inspector (%s)" engine)))
     ((eq res 'detached)
      (when (called-interactively-p 'any)
        (egfx-browser--notify "Detached Web Inspector (%s)" engine)))
     ((eq res 'attached)
      (when (called-interactively-p 'any)
        (egfx-browser--notify "Docked Web Inspector (%s)" engine)))
     (res
      (when (called-interactively-p 'any)
        (if (memq engine '(wkwebview webkitgtk))
            (egfx-browser--notify "Opened Web Inspector (C-u <f12> to detach/dock)")
          (egfx-browser--notify "Opened native DevTools (%s)" engine))))
     (t
      (egfx-browser-console (current-buffer))
      (when (called-interactively-p 'any)
        (if (eq engine 'wkwebview)
            (egfx-browser--notify "Opened *Browser Console* (Safari Develop menu can also inspect this WKWebView)")
          (egfx-browser--notify "Opened *Browser Console*")))))
    (or res t)))

(defun egfx-browser--open-source-buffer (title html)
  "Display HTML source for TITLE in an `html-mode' Emacs buffer."
  (let ((sbuf (get-buffer-create (format "*Browser Source: %s*"
                                         (if (and (stringp title) (not (string-empty-p title)))
                                             title "Page")))))
    (with-current-buffer sbuf
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert (or html ""))
        (goto-char (point-min)))
      (cond
       ((fboundp 'html-mode) (html-mode))
       ((fboundp 'sgml-mode) (sgml-mode)))
      (setq-local buffer-read-only t)
      (egfx-browser--display-workspace-buffer sbuf 'source nil))
    sbuf))

(defvar-local egfx-browser--source-callbacks nil
  "Hash table mapping pending View Source request IDs to title/callbacks.")

(defun egfx-browser--source-handle-message (msg)
  "Handle `egfx:source:<id>:<html...>' async View Source payload MSG."
  (when (string-prefix-p "egfx:source:" msg)
    (let* ((rest (substring msg 12))
           (colon (string-match ":" rest)))
      (when colon
        (let* ((id (string-to-number (substring rest 0 colon)))
               (html (substring rest (1+ colon)))
               (title (and (hash-table-p egfx-browser--source-callbacks)
                           (gethash id egfx-browser--source-callbacks))))
          (when title
            (remhash id egfx-browser--source-callbacks)
            (egfx-browser--open-source-buffer title html)
            t))))))

(defun egfx-browser-view-source (&optional live-dom)
  "Inspect the current page's HTML source in an Emacs `html-mode' buffer.
Fetches original HTML for HTTP(S) pages (falling back to serialized DOM).
With prefix arg LIVE-DOM (`C-u s'), inspect the live serialized DOM directly."
  (interactive "P")
  (egfx-browser--ensure-buffer)
  (let ((buf (current-buffer))
        (title (or egfx-browser--title egfx-browser--url "Page"))
        (http-p (and (stringp egfx-browser--url)
                     (string-match-p "\\`https?://" egfx-browser--url))))
    (if (and http-p (not live-dom)
             (not (eq (plist-get (and egfx-browser--canvas
                                      (egfx-live-p egfx-browser--canvas)
                                      (egfx-canvas-info egfx-browser--canvas))
                                 :backend)
                      'mock)))
        (let ((id (cl-incf egfx-browser--export-seq)))
          (unless (hash-table-p egfx-browser--source-callbacks)
            (setq egfx-browser--source-callbacks (make-hash-table :test #'eql)))
          (puthash id title egfx-browser--source-callbacks)
          (let ((req-id
                 (egfx-browser-eval-js
                  (format
                   "(function(id){
function fallback(){var dt=document.doctype?('<!DOCTYPE '+document.doctype.name+'>\\n'):'';return dt+(document.documentElement?document.documentElement.outerHTML:'');}
function emit(h){if(window.__egfxBridge)window.__egfxBridge.send('egfx:source:'+id+':'+(h||''));}
if(typeof fetch==='function'){
  fetch(location.href,{credentials:'include'}).then(function(r){return r.text();})
    .then(function(t){emit(t||fallback());})
    .catch(function(){emit(fallback());});
}else{emit(fallback());}
return 'pending';
})(%d);"
                   id))))
            (unless req-id
              (remhash id egfx-browser--source-callbacks))
            req-id))
      (egfx-browser-eval-js
       "(function(){try{var dt=document.doctype?('<!DOCTYPE '+document.doctype.name+'>\\n'):'';return dt+(document.documentElement?document.documentElement.outerHTML:'');}catch(e){return '';}})()"
       (lambda (ok val)
         (if (and ok (stringp val) (not (string-empty-p val)))
             (egfx-browser--open-source-buffer title val)
           (when (buffer-live-p buf)
             (egfx-browser--notify "Unable to read page source"))))))))

(defun egfx-browser-save-page (&optional file)
  "Save the current page's serialized HTML source to FILE."
  (interactive
   (progn
     (egfx-browser--ensure-buffer)
     (let ((def (egfx-browser--export-default-file "html")))
       (list (read-file-name "Save page HTML to: "
                             (file-name-directory def) def nil
                             (file-name-nondirectory def))))))
  (egfx-browser--ensure-buffer)
  (let ((dest (expand-file-name (or file (egfx-browser--export-default-file "html")))))
    (egfx-browser-eval-js
     "(function(){var dt=document.doctype?('<!DOCTYPE '+document.doctype.name+'>\\n'):'';return dt+(document.documentElement?document.documentElement.outerHTML:'');})()"
     (lambda (ok val)
       (if (and ok (stringp val))
           (progn
             (make-directory (file-name-directory dest) t)
             (with-temp-file dest
               (insert val))
             (egfx-browser--notify "Saved page HTML: %s" dest))
         (egfx-browser--notify "Failed to capture page HTML"))))))

(provide 'egfx-browser-devtools)
;;; egfx-browser-devtools.el ends here
