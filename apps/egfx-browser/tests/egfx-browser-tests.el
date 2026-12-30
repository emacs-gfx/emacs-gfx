;;; egfx-browser-tests.el --- Public-API acceptance tests for egfx-browser -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Tests exclusively through `egfx-browser' and `egfx' public interfaces.

;;; Code:

(require 'cl-lib)
(require 'ert)
(require 'egfx)
(require 'egfx-browser)

(defmacro egfx-browser-test--with-profile (&rest body)
  "Run BODY with mock backend and isolated temporary profile directories."
  (declare (indent 0))
  `(let* ((egfx-default-backend 'mock)
          (egfx-browser--active-session-id nil)
          (egfx-browser--download-seq 0)
          (egfx-browser--downloads nil)
          (egfx-browser--download-key-map (make-hash-table :test #'equal))
          (egfx-browser--remote-download-key-map (make-hash-table :test #'equal))
          (egfx-browser--downloads-loaded-store nil)
          (egfx-browser--space-last-buffer (make-hash-table :test #'equal))
          (egfx-browser--space-groups-cache (make-hash-table :test #'equal))
          (egfx-browser--space-split-secondary (make-hash-table :test #'equal))
          (egfx-browser--space-baseline-profile nil)
          (egfx-browser--space-baseline-proxy :unset)
          (egfx-browser-auto-save-session nil)
          (egfx-browser-auto-suspend-minutes nil)
          (egfx-browser-active-profile "default")
          (egfx-browser-adblock-enabled t)
          (egfx-browser-adblock-custom-rules nil)
          (egfx-browser-adblock-allowlist nil)
          (egfx-browser-user-agent nil)
          (egfx-browser-proxy nil)
          (egfx-browser-userscripts nil)
          (egfx-browser-userstyles nil)
          (egfx-browser-color-scheme 'auto)
          (egfx-browser-dark-reader 'auto)
          (egfx-browser-dark-reader-options '(:brightness 100 :contrast 100 :sepia 0))
          (egfx-browser-font-override 'manual)
          (egfx-browser-font-latin nil)
          (egfx-browser-font-cjk nil)
          (egfx-browser-font-mono-latin nil)
          (egfx-browser-font-mono-cjk nil)
          (egfx-browser-chrome-engine 'text)
          (egfx-browser-tab-style 'compact)
          (egfx-browser-tab-max-width 'auto)
          (egfx-browser-show-tab-url nil)
          (egfx-browser-header-height nil)
          (egfx-browser-persist-settings t)
          (egfx-browser-browse-url-rules nil)
          (egfx-browser-browse-url-default-action 'egfx-browser)
          (egfx-browser-browse-url-fallback nil)
          (egfx-browser-clip-org-file nil)
          (egfx-browser-edit-default-mode #'text-mode)
          (egfx-browser-edit-focus-web-on-commit t)
          (egfx-browser-server-policy 'disabled)
          (egfx-browser-remote-control nil)
          (egfx-browser-status-hook nil)
          (egfx-browser-profile-directory
           (make-temp-file "egfx-browser-test-profile-" t))
          (egfx-browser-profiles-root
           (make-temp-file "egfx-browser-test-profiles-" t))
          (egfx-browser-userscripts-directory
           (make-temp-file "egfx-browser-test-uscripts-" t)))
     (unwind-protect
         (progn
           (ignore-errors (delete-other-windows))
           (when (< (frame-width) 80)
             (ignore-errors (set-frame-width (selected-frame) 80)))
           ,@body)
       (ignore-errors (delete-other-windows))
       (when (< (frame-width) 80)
         (ignore-errors (set-frame-width (selected-frame) 80)))
       (ignore-errors (egfx-browser-close-all t))
       (when (fboundp 'egfx-browser--all-buffers)
         (dolist (b (copy-sequence (egfx-browser--all-buffers t)))
           (when (buffer-live-p b)
             (ignore-errors (kill-buffer b)))))
       (dolist (b (copy-sequence (buffer-list)))
         (when (and (buffer-live-p b)
                    (or (member (buffer-name b)
                                '("*Browser Bookmarks*" "*Browser History*"
                                  "*Browser Tabs*" "*Browser Downloads*"
                                  "*Browser Hub*"
                                  "*Browser UserScripts*" "*Browser Settings*"
                                  "*Browser Background Pages*"
                                  "*Browser Memory Snapshot*"
                                  "*Browser Page Changes*"
                                  "*Browser Watched Pages*"
                                  "*Browser Quick Action*"
                                  "*egfx-browser-info*" "*egfx-browser-permissions*"
                                  "*egfx-browser-cookies*" "*egfx-browser-doctor*"))
                        (string-prefix-p "*Browser Console:" (buffer-name b))
                        (string-prefix-p "*Browser Source:" (buffer-name b))
                        (string-prefix-p "*Browser Reader:" (buffer-name b))
                        (string-prefix-p "*Browser Clip:" (buffer-name b))
                        (string-prefix-p "*Browser Edit:" (buffer-name b))))
           (kill-buffer b)))
       (when (file-directory-p egfx-browser-profile-directory)
         (ignore-errors (delete-directory egfx-browser-profile-directory t)))
       (when (file-directory-p egfx-browser-profiles-root)
         (ignore-errors (delete-directory egfx-browser-profiles-root t)))
       (when (file-directory-p egfx-browser-userscripts-directory)
         (ignore-errors (delete-directory egfx-browser-userscripts-directory t))))))

(defun egfx-browser-test--header-line (&optional window buffer)
  "Render `header-line-format' for BUFFER in WINDOW.
Uses `format-mode-line' interactively; in `--batch' (where Emacs's C
`format-mode-line' short-circuits to \"\"), evaluates `header-line-format' in
WINDOW's geometry context and interprets `%' mode-line escapes faithfully."
  (let ((buf (or buffer (current-buffer))))
    (if (not noninteractive)
        (format-mode-line 'header-line-format nil window buf)
      (let* ((eval-in-buf
              (lambda ()
                (with-current-buffer buf
                  (if (and (consp header-line-format)
                           (eq (car header-line-format) :eval))
                      (eval (cadr header-line-format) t)
                    (or header-line-format "")))))
             (rendered
              (if (window-live-p window)
                  (with-selected-window window
                    (funcall eval-in-buf))
                (funcall eval-in-buf))))
        (if (stringp rendered)
            (replace-regexp-in-string
             "%\\(%\\|[0-9]*[^%]\\)"
             (lambda (m) (if (string= m "%%") "%" ""))
             rendered t t)
          "")))))

(defmacro egfx-browser-test--with-native-harness (calls-sym emit-fn-sym &rest body)
  "Run BODY capturing `egfx-native-call' RPCs in CALLS-SYM and wiring EMIT-FN-SYM.
EMIT-FN-SYM is bound to `(lambda (buf ev) ...)' which dispatches EV through the
`:on-native-event' callback registered with `egfx-canvas' for BUF."
  (declare (indent 2))
  (let ((handlers (make-symbol "handlers"))
        (orig-canvas (make-symbol "orig-canvas"))
        (orig-call (make-symbol "orig-call")))
    `(let* ((,calls-sym nil)
            (,handlers (make-hash-table :test #'eq))
            (,orig-canvas (symbol-function 'egfx-canvas))
            (,orig-call (symbol-function 'egfx-native-call))
            (,emit-fn-sym
             (lambda (buf ev)
               (let ((fn (or (gethash buf ,handlers)
                             (and (bufferp buf)
                                  (buffer-live-p buf)
                                  (gethash (buffer-local-value
                                            'egfx-browser--canvas buf)
                                           ,handlers)))))
                 (unless (functionp fn)
                   (error "No :on-native-event handler captured for %S" buf))
                 (funcall fn ev)))))
       (cl-letf (((symbol-function 'egfx-canvas)
                  (lambda (&rest args)
                    (let* ((cb (plist-get args :on-native-event))
                           (in-spec (plist-get args :in))
                           (target (or (plist-get args :buffer)
                                       (and (listp in-spec)
                                            (plist-get in-spec :buffer))
                                       (and (not (listp in-spec))
                                            (current-buffer))))
                           (cv (apply ,orig-canvas args)))
                      (when (functionp cb)
                        (when target
                          (puthash target cb ,handlers))
                        (when cv
                          (puthash cv cb ,handlers)))
                      cv)))
                 ((symbol-function 'egfx-native-call)
                  (lambda (cv method &rest args)
                    (push (list cv method args) ,calls-sym)
                    (apply ,orig-call cv method args))))
         ,@body))))

(ert-deftest egfx-browser-test-open-url-normalization-and-lifecycle ()
  (egfx-browser-test--with-profile
    (let ((egfx-browser-search-url-format "https://example.org/search?q=%s")
          (buf1 nil)
          (buf2 nil))
      ;; Bare hostname defaults to https://
      (setq buf1 (egfx-browser-open "example.com"))
      (should (buffer-live-p buf1))
      (let ((st (egfx-browser-state buf1)))
        (should (equal (plist-get st :url) "https://example.com"))
        (should (eq (plist-get st :security) 'secure))
        (should (eq (plist-get st :backend) 'mock))
        (should (eq (plist-get st :live) t))
        (should-not (plist-get st :web-focused)))
      ;; Preserves Emacs mode-line and installs header-line
      (with-current-buffer buf1
        (should (derived-mode-p 'egfx-browser-mode))
        (should header-line-format)
        (should mode-line-format)
        ;; Plain search query formats through search template
        (should (equal (egfx-browser-goto "emacs webkit")
                       "https://example.org/search?q=emacs%20webkit"))
        ;; Insecure remote http reports `insecure'
        (should (equal (egfx-browser-goto "http://example.org/plain")
                       "http://example.org/plain"))
        (should (eq (plist-get (egfx-browser-state) :security) 'insecure))
        ;; Localhost uses http:// and reports `local'
        (should (equal (egfx-browser-goto "localhost:8080/test")
                       "http://localhost:8080/test"))
        (should (eq (plist-get (egfx-browser-state) :security) 'local)))
      ;; Opening HTML creates a second independent buffer
      (setq buf2 (egfx-browser-open-html "<h1>Hello</h1>" :title "Demo Page"))
      (should (buffer-live-p buf2))
      (should-not (eq buf1 buf2))
      (let ((st2 (egfx-browser-state buf2)))
        (should (equal (plist-get st2 :title) "Demo Page"))
        (should (equal (plist-get st2 :url) "about:blank"))
        (should (eq (plist-get st2 :security) 'local))
        (should (eq (plist-get st2 :live) t)))
      ;; Close-all kills all browser buffers cleanly
      (should (>= (egfx-browser-close-all) 2))
      (should-not (buffer-live-p buf1))
      (should-not (buffer-live-p buf2)))))

(ert-deftest egfx-browser-test-focus-zoom-find-scroll-and-js ()
  (egfx-browser-test--with-profile
    (let ((buf (egfx-browser-open "https://example.com/docs")))
      (with-current-buffer buf
        ;; Dual-mode focus switching & toggle
        (should (egfx-browser-focus-web))
        (should (eq (plist-get (egfx-browser-state) :web-focused) t))
        (should (egfx-browser-toggle-focus))
        (should-not (plist-get (egfx-browser-state) :web-focused))
        (should (egfx-browser-toggle-focus))
        (should (eq (plist-get (egfx-browser-state) :web-focused) t))
        (should (egfx-browser-focus-emacs))
        (should-not (plist-get (egfx-browser-state) :web-focused))
        ;; Entering minibuffer restores Emacs focus automatically
        (should (egfx-browser-focus-web))
        (should (eq (plist-get (egfx-browser-state) :web-focused) t))
        (run-hooks 'minibuffer-setup-hook)
        (should-not (plist-get (egfx-browser-state) :web-focused))
        ;; Zoom in / out / reset
        (should (> (egfx-browser-zoom-in) 1.05))
        (should (= (egfx-browser-zoom-reset) 1.0))
        (should (< (egfx-browser-zoom-out) 0.95))
        (should (= (egfx-browser-zoom-reset) 1.0))
        ;; Scrolling & navigation commands succeed without error
        (should (egfx-browser-scroll-down))
        (should (egfx-browser-scroll-up))
        (should (egfx-browser-scroll-page-down))
        (should (egfx-browser-scroll-page-up))
        (should (integerp (egfx-browser-scroll-top)))
        (should (integerp (egfx-browser-scroll-bottom)))
        (should (egfx-browser-back))
        (should (egfx-browser-forward))
        (should (egfx-browser-reload))
        (should (egfx-browser-stop))
        ;; In-page find lifecycle including case-sensitivity toggle
        (should (egfx-browser-find "Emacs"))
        (should (equal (plist-get (egfx-browser-state) :find-query) "Emacs"))
        (should (eq (egfx-browser-find-toggle-case) t))
        (should (eq (plist-get (egfx-browser-state) :find-case-sensitive) t))
        (should (egfx-browser-find-next))
        (should (egfx-browser-find-previous))
        (should (egfx-browser-find-clear))
        (should-not (plist-get (egfx-browser-state) :find-query))
        (should (= (plist-get (egfx-browser-state) :find-count) 0))
        ;; Audio mute toggle
        (should (eq (egfx-browser-toggle-mute) t))
        (should (eq (plist-get (egfx-browser-state) :muted) t))
        (should-not (egfx-browser-toggle-mute))
        (should-not (plist-get (egfx-browser-state) :muted))
        ;; Async JS evaluation returns monotonic request IDs
        (let ((id1 (egfx-browser-eval-js "1 + 1" #'ignore))
              (id2 (egfx-browser-eval-js "document.title")))
          (should (integerp id1))
          (should (> id2 id1)))
        ;; Close single buffer
        (should (egfx-browser-close)))
      (should-not (buffer-live-p buf)))))

(ert-deftest egfx-browser-test-scroll-uses-native-wheel-with-js-fallback ()
  (egfx-browser-test--with-profile
    (egfx-browser-test--with-native-harness calls _emit
      (with-current-buffer (egfx-browser-open "https://example.com/docs")
        (let ((step egfx-browser-scroll-step)
              (methods (lambda ()
                         (mapcar (lambda (c) (cons (nth 1 c) (nth 2 c)))
                                 (reverse calls)))))
          (setq calls nil)
          (egfx-browser-scroll-down)
          (egfx-browser-scroll-up)
          (egfx-browser-scroll-page-down)
          (egfx-browser-scroll-page-up)
          (should (equal (funcall methods)
                         `((scroll-wheel 0 ,step) (scroll-wheel 0 ,(- step))
                           (scroll-wheel 0 0.85 t) (scroll-wheel 0 -0.85 t))))
          ;; A native module without wheel injection falls back to JavaScript.
          (let ((orig (symbol-function 'egfx-native-call)))
            (cl-letf (((symbol-function 'egfx-native-call)
                       (lambda (cv method &rest args)
                         (if (eq method 'scroll-wheel)
                             (error "Unknown egfx-webview method: scroll-wheel")
                           (apply orig cv method args)))))
              (setq calls nil)
              (should (integerp (egfx-browser-scroll-down)))
              (should (integerp (egfx-browser-scroll-page-up)))
              (should (equal (mapcar #'car (funcall methods))
                             '(eval-js eval-js))))))))))

(ert-deftest egfx-browser-test-horizontal-scroll-aims-native-wheel ()
  (egfx-browser-test--with-profile
    (egfx-browser-test--with-native-harness calls _emit
      (with-current-buffer (egfx-browser-open "https://example.com/docs")
        (let* ((step egfx-browser-scroll-step)
               (reply nil)
               (orig-eval (symbol-function 'egfx-browser-eval-js))
               (methods (lambda ()
                          (mapcar (lambda (c) (cons (nth 1 c) (nth 2 c)))
                                  (reverse calls)))))
          ;; Answer the page's scroll-target query with REPLY at once.
          (cl-letf (((symbol-function 'egfx-browser-eval-js)
                     (lambda (script &optional cb)
                       (prog1 (funcall orig-eval script)
                         (when cb (funcall cb t reply))))))
            (setq reply "120.5,40" calls nil)
            (egfx-browser-scroll-right)
            (should (equal (cdr (funcall methods))
                           `((scroll-wheel ,step 0 nil 120.5 40))))
            (setq reply "center" calls nil)
            (egfx-browser-scroll-left)
            (should (equal (cdr (funcall methods))
                           `((scroll-wheel ,(- step) 0))))
            ;; A page script without `scrollPoint' falls back to JavaScript.
            (setq reply "" calls nil)
            (egfx-browser-scroll-right)
            (should (equal (mapcar #'car (funcall methods))
                           '(eval-js eval-js)))
            ;; Non-string JS reply falls back safely without signaling.
            (setq reply nil calls nil)
            (egfx-browser-scroll-right)
            (should (equal (mapcar #'car (funcall methods))
                           '(eval-js eval-js)))
            ;; Native backends without `scroll-wheel' skip the scrollPoint probe.
            (cl-letf (((symbol-function 'egfx-canvas-info)
                       (lambda (_cv) '(:backend native-container)))
                      ((symbol-function 'egfx-browser--load-module)
                       (lambda () t))
                      ((symbol-function 'egfx-browser--native-capabilities)
                       (lambda () "web-message,counted-find")))
              (setq calls nil)
              (should (integerp (egfx-browser-scroll-right)))
              (should (integerp (egfx-browser-scroll-down)))
              (should (equal (mapcar #'car (funcall methods))
                             '(eval-js eval-js))))))))))

(ert-deftest egfx-browser-test-background-lazy-downloads-info-and-permissions ()
  (let ((orig-buf (current-buffer)))
    (unwind-protect
        (egfx-browser-test--with-profile
          ;; Background tab stays undisplayed and lazy until selected
          (let ((bg-buf (egfx-browser-open-background "https://example.org/bg")))
            (should (buffer-live-p bg-buf))
            (should (eq (current-buffer) orig-buf))
            (let ((st (egfx-browser-state bg-buf)))
              (should (equal (plist-get st :url) "https://example.org/bg"))
              (should (eq (plist-get st :pending-load) t))
              (should-not (plist-get st :live)))
            ;; Displaying the background buffer mounts it automatically
            (switch-to-buffer bg-buf)
            (run-hook-with-args 'window-buffer-change-functions (selected-window))
            (let ((st (egfx-browser-state bg-buf)))
              (should-not (plist-get st :pending-load))
              (should (eq (plist-get st :live) t))
              (should (eq (plist-get st :backend) 'mock)))
            ;; Page info & capabilities
            (with-current-buffer bg-buf
              (let ((info (egfx-browser-page-info)))
                (should (equal (plist-get info :url) "https://example.org/bg"))
                (should (eq (plist-get info :security) 'secure)))
              (should (listp (egfx-browser-capabilities))))
            ;; Downloads manager opens in egfx-browser-downloads-mode
            (let ((dl-buf (egfx-browser-downloads)))
              (should (buffer-live-p dl-buf))
              (with-current-buffer dl-buf
                (should (derived-mode-p 'egfx-browser-downloads-mode))))
            (should (listp (egfx-browser-download-list)))
            (should (integerp (egfx-browser-download-clear)))
            (should-error (egfx-browser-download-cancel 999999) :type 'user-error)
            ;; Permissions listing & reset
            (should (listp (egfx-browser-permissions)))
            (should (integerp (egfx-browser-reset-permissions)))))
      (when (buffer-live-p orig-buf) (switch-to-buffer orig-buf)))))

(ert-deftest egfx-browser-test-copy-external-doctor-and-errors ()
  (egfx-browser-test--with-profile
    (let* ((opened-external nil)
           (egfx-browser-external-browser-function
            (lambda (u) (setq opened-external u))))
      ;; Doctor returns structured capability plist compatible with `etaf-install-doctor'
      (let ((doc (egfx-browser-doctor)))
        (should (plist-member doc :ready))
        (should (plist-member doc :required))
        (should (plist-member doc :optional))
        (should (consp (plist-get doc :required)))
        (dolist (section '(:required :optional))
          (dolist (fact (plist-get doc section))
            (should (listp fact))
            (should (stringp (car fact)))
            (should (stringp (nth 2 fact)))))
        (should (equal (not (null (plist-get doc :ready)))
                       (cl-every #'cadr (plist-get doc :required))))
        (should (plist-member doc :engine))
        (should (plist-member doc :capabilities))
        (should (plist-member doc :module-outdated))
        (should (plist-member doc :sqlite))
        (should (plist-member doc :profile-directory))
        (should (plist-member doc :download-directory)))
      ;; Copy URL and external browser handoff
      (let ((buf (egfx-browser-open "https://emacs-taf.org/")))
        (with-current-buffer buf
          (should (equal (egfx-browser-copy-url) "https://emacs-taf.org/"))
          (should (equal (car kill-ring) "https://emacs-taf.org/"))
          (should (equal (egfx-browser-open-external) "https://emacs-taf.org/"))
          (should (equal opened-external "https://emacs-taf.org/"))))
      ;; Commands outside browser buffer signal egfx-browser-error
      (with-temp-buffer
        (should-error (egfx-browser-state) :type 'egfx-browser-error)
        (should-error (egfx-browser-goto "https://example.com") :type 'egfx-browser-error))
      ;; Non-string HTML signals egfx-browser-error
      (should-error (egfx-browser-open-html 123) :type 'egfx-browser-error))))

(ert-deftest egfx-browser-test-unavailable-fallback-renders-notice ()
  ;; In headless batch mode with default backend (not mock), native GUI is
  ;; unavailable and egfx-browser degrades cleanly with a diagnostic notice.
  (egfx-browser-test--with-profile
    (let ((egfx-default-backend 'auto))
      (should-not (egfx-browser-available-p))
      (let ((buf (egfx-browser-open "https://example.com")))
        (should (buffer-live-p buf))
        (let ((st (egfx-browser-state buf)))
          (should (equal (plist-get st :url) "https://example.com"))
          (should-not (plist-get st :live)))
        (with-current-buffer buf
          (let ((txt (buffer-string)))
            (should (string-match-p "Native WebView backend is not available" txt))
            (should (string-match-p "Reason:" txt))
            (should (string-match-p "egfx-install-all-native" txt))
            (should (string-match-p "egfx-browser-doctor" txt))))))))

(ert-deftest egfx-browser-test-search-prefixes-and-history-store ()
  (egfx-browser-test--with-profile
    (let ((buf (egfx-browser-open "gh emacs egfx")))
      (with-current-buffer buf
        ;; Search engine prefix expansion
        (should (equal (plist-get (egfx-browser-state) :url)
                       "https://github.com/search?q=emacs%20egfx"))
        (should (equal (egfx-browser-goto "g sqlite emacs")
                       "https://www.google.com/search?q=sqlite%20emacs"))
        (should (equal (egfx-browser-goto "w Emacs")
                       "https://en.wikipedia.org/w/index.php?search=Emacs"))
        (should (equal (egfx-browser-goto "https://alpha.example/one")
                       "https://alpha.example/one"))
        (should (equal (egfx-browser-goto "https://beta.example/two")
                       "https://beta.example/two"))
        ;; Per-tab history recorded every visited URL
        (should (>= (plist-get (egfx-browser-state) :tab-history-count) 5)))
      ;; Persistent SQLite file created when Emacs supports SQLite
      (when (and (fboundp 'sqlite-available-p) (sqlite-available-p))
        (should (file-exists-p (expand-file-name "browser.sqlite"
                                                 egfx-browser-profile-directory))))
      ;; History list & search filtering
      (let ((all (egfx-browser-history-list))
            (alpha (egfx-browser-history-list "alpha.example")))
        (should (>= (length all) 5))
        (should (= (length alpha) 1))
        (should (equal (plist-get (car alpha) :url) "https://alpha.example/one")))
      ;; Interactive `*Browser History*' buffer opens cleanly
      (let ((hbuf (egfx-browser-history)))
        (should (buffer-live-p hbuf))
        (with-current-buffer hbuf
          (should (derived-mode-p 'egfx-browser-history-mode))
          (should (string-match-p "beta.example" (buffer-string)))))
      ;; Clear by domain removes only matching entries
      (should (= (egfx-browser-history-clear "alpha.example") 1))
      (should (null (egfx-browser-history-list "alpha.example")))
      (should (= (length (egfx-browser-history-list "beta.example")) 1))
      ;; Clear all empties history
      (should (>= (egfx-browser-history-clear) 4))
      (should (null (egfx-browser-history-list))))))

(ert-deftest egfx-browser-test-bookmarks-and-netscape-html-roundtrip ()
  (egfx-browser-test--with-profile
    (let ((buf (egfx-browser-open "https://docs.example/guide"))
          (export-file (expand-file-name "bookmarks.html" egfx-browser-profile-directory)))
      (with-current-buffer buf
        (should-not (plist-get (egfx-browser-state) :bookmarked))
        ;; Quick toggle adds & removes bookmark
        (should (egfx-browser-bookmark-toggle))
        (should (eq (plist-get (egfx-browser-state) :bookmarked) t))
        (should-not (egfx-browser-bookmark-toggle))
        (should-not (plist-get (egfx-browser-state) :bookmarked)))
      ;; Add structured bookmarks with folder, tags, notes, and special chars
      (egfx-browser-bookmark-add "https://docs.example/guide"
                                 "Emacs Guide" "Dev/Emacs" "emacs, lisp" "Great reference")
      (egfx-browser-bookmark-add "https://news.example/"
                                 "Daily & News" "" "news" "")
      (should (= (length (egfx-browser-bookmark-list)) 2))
      (should (= (length (egfx-browser-bookmark-list nil "Dev/Emacs")) 1))
      (should (= (length (egfx-browser-bookmark-list nil nil "lisp")) 1))
      (should (eq (plist-get (egfx-browser-state buf) :bookmarked) t))
      ;; Interactive `*Browser Bookmarks*' manager opens cleanly
      (let ((bbuf (egfx-browser-bookmarks)))
        (should (buffer-live-p bbuf))
        (with-current-buffer bbuf
          (should (derived-mode-p 'egfx-browser-bookmarks-mode))
          (should (string-match-p "Emacs Guide" (buffer-string)))))
      ;; Export to Netscape HTML and import into a clean second profile
      (should (= (egfx-browser-bookmarks-export-html export-file) 2))
      (should (file-exists-p export-file))
      (let ((raw (with-temp-buffer
                   (insert-file-contents export-file)
                   (buffer-string))))
        (should (string-match-p "NETSCAPE-Bookmark-file-1" raw))
        (should (string-match-p "Daily &amp; News" raw)))
      (let ((egfx-browser-profile-directory
             (make-temp-file "egfx-browser-test-import-" t)))
        (unwind-protect
            (progn
              (should (null (egfx-browser-bookmark-list)))
              (should (= (egfx-browser-bookmarks-import-html export-file) 2))
              (let ((guide (car (egfx-browser-bookmark-list "docs.example")))
                    (news (car (egfx-browser-bookmark-list "news.example"))))
                (should (equal (plist-get guide :title) "Emacs Guide"))
                (should (equal (plist-get guide :folder) "Dev/Emacs"))
                (should (equal (plist-get guide :tags) "emacs, lisp"))
                (should (equal (plist-get news :title) "Daily & News"))))
          (when (file-directory-p egfx-browser-profile-directory)
            (ignore-errors (delete-directory egfx-browser-profile-directory t))))))))

(ert-deftest egfx-browser-test-per-origin-zoom-persistence ()
  (egfx-browser-test--with-profile
    (let ((buf1 (egfx-browser-open "https://site-a.example/p1?q=a%20b")))
      (with-current-buffer buf1
        (egfx-browser-zoom-in)
        (egfx-browser-zoom-in)
        (should (< (abs (- (plist-get (egfx-browser-state) :zoom) 1.2)) 0.01))
        ;; Header-line escapes literal `%' so `format-mode-line' renders them verbatim
        (let ((rendered (egfx-browser-test--header-line)))
          (should (string-match-p "\\[120%\\]" rendered))
          (should (string-match-p "a%20b" rendered))))
      ;; Opening another page on the same origin restores saved 120% zoom
      (let ((buf2 (egfx-browser-open "https://site-a.example/p2")))
        (should (< (abs (- (plist-get (egfx-browser-state buf2) :zoom) 1.2)) 0.01))
        (with-current-buffer buf2
          ;; Navigating to a different origin resets zoom back to default 100%
          (egfx-browser-goto "https://site-b.example/home")
          (should (< (abs (- (plist-get (egfx-browser-state) :zoom) 1.0)) 0.01))
          ;; Navigating back to site-a restores 120% again
          (egfx-browser-goto "https://site-a.example/p3")
          (should (< (abs (- (plist-get (egfx-browser-state) :zoom) 1.2)) 0.01))
          ;; Resetting zoom to 100% clears persisted custom zoom for site-a
          (egfx-browser-zoom-reset)
          (should (= (plist-get (egfx-browser-state) :zoom) 1.0))))
      ;; Fresh tab on site-a now opens at default 100%
      (let ((buf3 (egfx-browser-open "https://site-a.example/p4")))
        (should (= (plist-get (egfx-browser-state buf3) :zoom) 1.0))))))

(ert-deftest egfx-browser-test-tabs-undo-pin-duplicate-suspend-and-sessions ()
  (egfx-browser-test--with-profile
    (let ((buf-a (egfx-browser-open "https://a.example/"))
          (buf-b (egfx-browser-open "https://b.example/")))
      ;; Pin tab A and customize its zoom
      (with-current-buffer buf-a
        (egfx-browser-zoom-in)
        (should (eq (egfx-browser-toggle-pin) t))
        (should (eq (plist-get (egfx-browser-state) :pinned) t)))
      ;; Duplicate tab B into an unpinned copy
      (let ((buf-b2 (with-current-buffer buf-b (egfx-browser-duplicate))))
        (should (buffer-live-p buf-b2))
        (should-not (eq buf-b buf-b2))
        (should (equal (plist-get (egfx-browser-state buf-b2) :url) "https://b.example/"))
        (should-not (plist-get (egfx-browser-state buf-b2) :pinned)))
      ;; Interactive `*Browser Tabs*' manager lists live tabs and shares browser shortcuts
      (let ((tbuf (egfx-browser-tabs)))
        (should (buffer-live-p tbuf))
        (with-current-buffer tbuf
          (should (derived-mode-p 'egfx-browser-tabs-mode))
          (should (string-match-p "a.example" (buffer-string)))
          (goto-char (point-min))
          (search-forward "a.example")
          (should (eq (key-binding (kbd "RET")) #'egfx-browser-tab-switch-at-point))
          (should (eq (key-binding (kbd "d")) #'egfx-browser-tab-close-at-point))
          (should (eq (key-binding (kbd "x")) #'egfx-browser-tab-pin-at-point))
          ;; Browser shortcuts work seamlessly as one unified browser from the sidebar
          (should (eq (key-binding (kbd "?")) #'egfx-browser-menu))
          (should (eq (key-binding (kbd "o")) #'egfx-browser-goto))
          (should (eq (key-binding (kbd "l")) #'egfx-browser-back))
          (should (eq (key-binding (kbd "g")) #'egfx-browser-reload))
          (should (eq (key-binding (kbd "M")) #'egfx-browser-session-menu))))
      ;; `egfx-browser-close-all' preserves pinned tabs by default
      (should (= (egfx-browser-close-all) 2))
      (should (buffer-live-p buf-a))
      (should-not (buffer-live-p buf-b))
      ;; Undo-close restores the last closed tab
      (let ((reopened (egfx-browser-undo-close)))
        (should (buffer-live-p reopened))
        (should (equal (plist-get (egfx-browser-state reopened) :url) "https://b.example/"))
        ;; Manual suspend on a visible tab stays suspended across window hooks
        (switch-to-buffer reopened)
        (should (egfx-browser-suspend reopened))
        (run-hook-with-args 'window-buffer-change-functions (selected-window))
        (let ((st (egfx-browser-state reopened)))
          (should-not (plist-get st :live))
          (should (eq (plist-get st :suspended) t))
          (should (eq (plist-get st :pending-load) t)))
        ;; Reload wakes suspended tab immediately
        (with-current-buffer reopened
          (egfx-browser-reload))
        (let ((st (egfx-browser-state reopened)))
          (should (eq (plist-get st :live) t))
          (should-not (plist-get st :suspended))
          (should-not (plist-get st :pending-load)))
        ;; Hiding a suspended tab and switching back to it auto-wakes it
        (should (egfx-browser-suspend reopened))
        (switch-to-buffer buf-a)
        (run-hook-with-args 'window-buffer-change-functions (selected-window))
        (switch-to-buffer reopened)
        (run-hook-with-args 'window-buffer-change-functions (selected-window))
        (should (eq (plist-get (egfx-browser-state reopened) :live) t))
        ;; Named session save -> close all (including pinned) -> lazy restore
        (switch-to-buffer reopened)
        (should (= (egfx-browser-session-save "work") 2))
        (should (member "work" (egfx-browser-session-list)))
        (should (= (egfx-browser-close-all t) 2))
        (should-not (buffer-live-p buf-a))
        (should-not (buffer-live-p reopened))
        (let* ((restored (egfx-browser-session-restore "work"))
               (ra (cl-find "https://a.example/" restored
                            :key (lambda (b) (plist-get (egfx-browser-state b) :url))
                            :test #'equal))
               (rb (cl-find "https://b.example/" restored
                            :key (lambda (b) (plist-get (egfx-browser-state b) :url))
                            :test #'equal)))
          (should (= (length restored) 2))
          (should (buffer-live-p ra))
          (should (buffer-live-p rb))
          ;; Active tab mounted immediately; non-active tab restored lazily
          (should (eq (plist-get (egfx-browser-state rb) :live) t))
          (should-not (plist-get (egfx-browser-state rb) :pending-load))
          (should-not (plist-get (egfx-browser-state ra) :live))
          (should (eq (plist-get (egfx-browser-state ra) :pending-load) t))
          (should (eq (plist-get (egfx-browser-state ra) :pinned) t))
          (should (< (abs (- (plist-get (egfx-browser-state ra) :zoom) 1.1)) 0.01))
          ;; Selecting lazy restored tab mounts it while preserving pin & zoom
          (switch-to-buffer ra)
          (run-hook-with-args 'window-buffer-change-functions (selected-window))
          (let ((sta (egfx-browser-state ra)))
            (should (eq (plist-get sta :live) t))
            (should-not (plist-get sta :pending-load))
            (should (eq (plist-get sta :pinned) t))
            (should (< (abs (- (plist-get sta :zoom) 1.1)) 0.01))))
        ;; Deleting session removes it from session list
        (should (egfx-browser-session-delete "work"))
        (should-not (member "work" (egfx-browser-session-list)))))))

(ert-deftest egfx-browser-test-private-mode-isolation ()
  (egfx-browser-test--with-profile
    (let ((pub (egfx-browser-open "https://public.example/home"))
          (priv (egfx-browser-open-private "https://secret.example/vault")))
      (should (buffer-live-p priv))
      (should (string-match-p "(Private)" (buffer-name priv)))
      (let ((st (egfx-browser-state priv)))
        (should (eq (plist-get st :private) t))
        (should (equal (plist-get st :url) "https://secret.example/vault")))
      ;; Header-line shows PRIV indicator
      (with-current-buffer priv
        (should (string-match-p "PRIV" (egfx-browser-test--header-line)))
        ;; Zoom inside private tab is not persisted to SQLite
        (egfx-browser-zoom-in)
        (egfx-browser-zoom-in)
        (should (< (abs (- (plist-get (egfx-browser-state) :zoom) 1.2)) 0.01)))
      ;; Private visits are never recorded into SQLite history
      (should (null (egfx-browser-history-list "secret.example")))
      (should (= (length (egfx-browser-history-list "public.example")) 1))
      ;; Opening same origin in standard tab stays at default 100% zoom
      (let ((pub2 (egfx-browser-open "https://secret.example/other")))
        (should (= (plist-get (egfx-browser-state pub2) :zoom) 1.0))
        (kill-buffer pub2))
      ;; Session save ignores private tabs (only public.example is saved)
      (should (= (egfx-browser-session-save "priv-check") 1))
      (egfx-browser-session-delete "priv-check")
      ;; Closing a private tab does not push it onto undo-close stack
      (kill-buffer priv)
      (should-not (buffer-live-p priv))
      (let ((reopened (ignore-errors (egfx-browser-undo-close))))
        (when (buffer-live-p reopened)
          (should-not (equal (plist-get (egfx-browser-state reopened) :url)
                             "https://secret.example/vault"))
          (kill-buffer reopened)))
      (should (buffer-live-p pub)))))

(ert-deftest egfx-browser-test-multi-profile-isolation ()
  (egfx-browser-test--with-profile
    ;; Create named profile "work"
    (let ((work-dir (egfx-browser-profile-create "work")))
      (should (file-directory-p work-dir))
      (should (member "default" (egfx-browser-profile-list)))
      (should (member "work" (egfx-browser-profile-list))))
    ;; Visit & bookmark in default profile
    (let ((def-buf (egfx-browser-open "https://personal.example/")))
      (egfx-browser-bookmark-add "https://personal.example/" "Personal")
      ;; Open separate tab directly inside "work" profile without switching active profile
      (let ((work-buf (egfx-browser-open-in-profile "work" "https://corp.example/dash")))
        (should (equal (plist-get (egfx-browser-state work-buf) :profile) "work"))
        (with-current-buffer work-buf
          (should (string-match-p "\\[work\\]" (egfx-browser-test--header-line))))
        ;; Default profile (def-buf & non-browser buffer) does not see corp.example
        (with-current-buffer def-buf
          (should (null (egfx-browser-history-list "corp.example")))
          (should (= (length (egfx-browser-history-list "personal.example")) 1)))
        (with-temp-buffer
          (should (null (egfx-browser-history-list "corp.example")))
          ;; Switching active profile to "work" isolates history & bookmarks
          (should (equal (egfx-browser-profile-switch "work") "work"))
          (should (= (length (egfx-browser-history-list "corp.example")) 1))
          (should (null (egfx-browser-history-list "personal.example")))
          (should (null (egfx-browser-bookmark-list))))
        ;; Cannot delete default profile or a profile with live open tabs
        (should-error (egfx-browser-profile-delete "default") :type 'user-error)
        (should-error (egfx-browser-profile-delete "work") :type 'user-error)
        (kill-buffer work-buf))
      ;; Once tabs are closed, profile deletes cleanly and falls back to "default"
      (should (egfx-browser-profile-delete "work"))
      (should-not (member "work" (egfx-browser-profile-list)))
      (should (equal egfx-browser-active-profile "default"))
      (should (= (length (egfx-browser-bookmark-list)) 1))
      (should (buffer-live-p def-buf)))))

(ert-deftest egfx-browser-test-adblock-rules-allowlist-and-import ()
  (egfx-browser-test--with-profile
    (let ((buf (egfx-browser-open "https://news.example/story")))
      (let ((st (egfx-browser-adblock-status "https://news.example/story")))
        (should (eq (plist-get st :enabled) t))
        (should (> (plist-get st :rule-count) 30))
        (should-not (plist-get st :site-allowed)))
      ;; Pause content blocking for current site -> persisted & shown in header-line
      (with-current-buffer buf
        (should (eq (egfx-browser-adblock-toggle-site) t))
        (should (eq (plist-get (egfx-browser-state) :adblock-site-allowed) t))
        (should (string-match-p "AD-OFF" (egfx-browser-test--header-line)))
        ;; Resume blocking for current site
        (should-not (egfx-browser-adblock-toggle-site))
        (should-not (plist-get (egfx-browser-state) :adblock-site-allowed)))
      ;; Global toggle off -> 0 active rules, toggle back on restores rules
      (should-not (egfx-browser-adblock-toggle))
      (should (= (plist-get (egfx-browser-adblock-status) :rule-count) 0))
      (should (eq (egfx-browser-adblock-toggle) t))
      ;; Import EasyList + hosts filter file increases rule count
      (let* ((before (plist-get (egfx-browser-adblock-status) :rule-count))
             (f (expand-file-name "custom-list.txt" egfx-browser-profile-directory)))
        (with-temp-file f
          (insert "! Test EasyList\n")
          (insert "[Adblock Plus 2.0]\n")
          (insert "||adserver.test^\n")
          (insert "0.0.0.0 tracker.test\n")
          (insert "@@||friendly.test^\n")
          (insert "example.com##.banner\n"))
        (let ((after (egfx-browser-adblock-import-file f)))
          (should (= after (+ before 2))))))))

(ert-deftest egfx-browser-test-clear-data-user-agent-and-proxy ()
  (egfx-browser-test--with-profile
    (let ((buf (egfx-browser-open "https://clean.example/page")))
      (with-current-buffer buf
        (egfx-browser-zoom-in)
        (egfx-browser-zoom-in)
        ;; User-Agent preset switching (buffer-local, global, and reset)
        (let ((iphone (egfx-browser-set-user-agent "iphone-safari")))
          (should (string-match-p "iPhone" iphone))
          (should (equal (plist-get (egfx-browser-state) :user-agent) iphone))
          (should-not egfx-browser-user-agent))
        (let ((chrome (egfx-browser-set-user-agent "chrome-desktop" t)))
          (should (string-match-p "Chrome/" chrome))
          (should (equal egfx-browser-user-agent chrome)))
        (should-not (egfx-browser-set-user-agent "default" t))
        (should-not (plist-get (egfx-browser-state) :user-agent))
        ;; Site cookie inspection command runs cleanly
        (should (integerp (egfx-browser-site-cookies))))
      ;; Clear browsing data removes history and custom zoom
      (should (= (length (egfx-browser-history-list)) 1))
      (let ((res (egfx-browser-clear-data '(history zoom) 'all)))
        (should (= (plist-get res :history) 1))
        (should (= (plist-get res :zoom) 1)))
      (should (null (egfx-browser-history-list)))
      (let ((fresh (egfx-browser-open "https://clean.example/p2")))
        (should (= (plist-get (egfx-browser-state fresh) :zoom) 1.0)))
      ;; Proxy validation & configuration
      (should (equal (egfx-browser-set-proxy "socks5://127.0.0.1:1080")
                     "socks5://127.0.0.1:1080"))
      (should (equal egfx-browser-proxy "socks5://127.0.0.1:1080"))
      (should (equal (egfx-browser-set-proxy "direct") "direct"))
      (should-not (egfx-browser-set-proxy ""))
      (should-error (egfx-browser-set-proxy "not-a-valid-proxy") :type 'user-error))))

(ert-deftest egfx-browser-test-hints-horizontal-scroll-and-pagination ()
  (egfx-browser-test--with-profile
    ;; Keymap exposes Link Hints, input focus, horizontal scroll, pagination,
    ;; enhancement, DevTools, and transient command menu bindings.
    (should (eq (lookup-key egfx-browser-mode-map (kbd "f")) #'egfx-browser-hint-follow))
    (should (eq (lookup-key egfx-browser-mode-map (kbd "F")) #'egfx-browser-hint-follow-background))
    (should (eq (lookup-key egfx-browser-mode-map (kbd "y f")) #'egfx-browser-hint-yank))
    (should (eq (lookup-key egfx-browser-mode-map (kbd "y c")) #'egfx-browser-hint-copy-code))
    (should (eq (lookup-key egfx-browser-mode-map (kbd "M-i")) #'egfx-browser-focus-input))
    (should (eq (lookup-key egfx-browser-mode-map (kbd "[ [")) #'egfx-browser-prev-page))
    (should (eq (lookup-key egfx-browser-mode-map (kbd "] ]")) #'egfx-browser-next-page))
    (should (eq (lookup-key egfx-browser-mode-map (kbd "g")) #'egfx-browser-reload))
    (should (eq (lookup-key egfx-browser-mode-map (kbd "d")) #'egfx-browser-color-scheme-toggle))
    (should (eq (lookup-key egfx-browser-mode-map (kbd "R")) #'egfx-browser-reader-mode))
    (should (eq (lookup-key egfx-browser-mode-map (kbd "<f12>")) #'egfx-browser-devtools))
    (should (eq (lookup-key egfx-browser-mode-map (kbd "?")) #'egfx-browser-menu))
    (should (eq (lookup-key egfx-browser-mode-map (kbd "C-c ;")) #'egfx-browser-menu))
    (let ((buf (egfx-browser-open "https://hints.example/page1")))
      (with-current-buffer buf
        (should (integerp (egfx-browser-scroll-right)))
        (should (integerp (egfx-browser-scroll-left)))
        (should (integerp (egfx-browser-hint-follow)))
        (should (integerp (egfx-browser-hint-follow-background)))
        (should (integerp (egfx-browser-hint-yank)))
        (should (integerp (egfx-browser-hint-copy-code)))
        (should (integerp (egfx-browser-focus-input)))
        (should (integerp (egfx-browser-focus-input 2)))
        (should (integerp (egfx-browser-next-page)))
        (should (integerp (egfx-browser-prev-page)))))))

(ert-deftest egfx-browser-test-userscripts-userstyles-and-dark-mode ()
  (egfx-browser-test--with-profile
    ;; Drop disk-discovered *.user.js and *.user.css into userscripts dir
    (with-temp-file (expand-file-name "demo.user.js" egfx-browser-userscripts-directory)
      (insert "// ==UserScript==\n"
              "// @name Disk Demo Script\n"
              "// @match *://*.docs.example/*\n"
              "// @run-at document-start\n"
              "// ==/UserScript==\n"
              "window.__diskDemo = true;\n"))
    (with-temp-file (expand-file-name "clean.user.css" egfx-browser-userscripts-directory)
      (insert "/* @name Disk Clean Style */\n"
              "/* @match *://*.docs.example/* */\n"
              "body { line-height: 1.7; }\n"))
    ;; Register inline UserScript and UserStyle via public API
    (let ((sc (egfx-browser-userscript-add "Inline Script" "*://*.docs.example/*"
                                           "window.__inlineDemo = 1;" 'document-end))
          (st (egfx-browser-userstyle-add "Inline Style" "*" "a { text-decoration: none; }")))
      (should (equal (plist-get sc :name) "Inline Script"))
      (should (eq (plist-get sc :run-at) 'document-end))
      (should (equal (plist-get st :name) "Inline Style")))
    (let ((reloaded (egfx-browser-userscripts-reload)))
      (should (= (plist-get reloaded :scripts) 2))
      (should (= (plist-get reloaded :styles) 2)))
    (let ((listed (egfx-browser-userscripts)))
      (should (= (length (plist-get listed :scripts)) 2))
      (should (= (length (plist-get listed :styles)) 2))
      (should (get-buffer "*Browser UserScripts*")))
    ;; Adaptive color scheme: global cycle & per-host persistence vs private tab
    (let ((buf (egfx-browser-open "https://docs.example/guide")))
      (with-current-buffer buf
        (should (eq (egfx-browser-color-scheme-toggle t) 'dark))
        (should (eq (plist-get (egfx-browser-state) :color-scheme) 'dark))
        (should (eq (egfx-browser-color-scheme-toggle t) 'light))
        (should (eq (plist-get (egfx-browser-state) :color-scheme) 'light))
        ;; Per-site override forces dark for docs.example even when global is `light'
        (should (eq (egfx-browser-color-scheme-toggle) 'dark))
        (should (eq (plist-get (egfx-browser-state) :color-scheme) 'dark))
        ;; Reader mode request dispatches cleanly
        (should (integerp (egfx-browser-reader-mode)))
        (should (integerp (egfx-browser-reader-mode t))))
      ;; Second standard tab on same host inherits persisted per-site dark override
      (let ((buf2 (egfx-browser-open "https://docs.example/other")))
        (should (eq (plist-get (egfx-browser-state buf2) :color-scheme) 'dark))
        (kill-buffer buf2))
      ;; Private tab does not read or overwrite persisted site override
      (let ((priv (egfx-browser-open-private "https://docs.example/secret")))
        (with-current-buffer priv
          (should (eq (plist-get (egfx-browser-state) :color-scheme) 'light))
          (should (eq (egfx-browser-color-scheme-toggle) 'dark))
          (should (eq (plist-get (egfx-browser-state) :color-scheme) 'dark)))
        (kill-buffer priv))
      ;; Global cycle returns cleanly to `auto'
      (should (eq (egfx-browser-color-scheme-toggle t) 'auto)))))

(ert-deftest egfx-browser-test-devtools-console-exports-and-source ()
  (egfx-browser-test--with-profile
    (let ((buf (egfx-browser-open "https://dev.example/app")))
      (with-current-buffer buf
        ;; Console buffer opens in egfx-browser-console-mode and logs REPL input
        (let ((cbuf (egfx-browser-console)))
          (should (buffer-live-p cbuf))
          (with-current-buffer cbuf
            (should (derived-mode-p 'egfx-browser-console-mode))
            (egfx-browser-console-eval "1 + 2")
            (let ((logs (egfx-browser-console-logs buf)))
              (should (= (length logs) 1))
              (should (eq (plist-get (car logs) :level) 'input))
              (should (equal (plist-get (car logs) :text) "1 + 2")))
            (should (eq (egfx-browser-console-filter "input") 'input))
            (should (null (egfx-browser-console-filter "all")))
            (should (egfx-browser-console-clear))
            (should (null (egfx-browser-console-logs buf)))))
        ;; DevTools, Print, Export PDF, Screenshot, View Source & Save Page
        (should (egfx-browser-devtools))
        (should (egfx-browser-devtools t))
        ;; Verify native DevTools state routing (`opened'/`closed'/`detached'/`attached')
        ;; does not hijack macOS `wkwebview' into `*Browser Console*' when native succeeds.
        (let ((console-opened nil))
          (cl-letf (((symbol-function 'egfx-browser--engine-symbol) (lambda () 'wkwebview))
                    ((symbol-function 'egfx-browser--call)
                     (lambda (_c method &rest args)
                       (when (eq method 'open-devtools)
                         (if (car args) 'detached 'opened))))
                    ((symbol-function 'egfx-browser-console)
                     (lambda (&rest _) (setq console-opened t))))
            (should (eq (egfx-browser-devtools) 'opened))
            (should (eq (egfx-browser-devtools t) 'detached))
            (should-not console-opened)))
        ;; When native DevTools returns nil, fall back to `*Browser Console*'.
        (let ((console-opened nil))
          (cl-letf (((symbol-function 'egfx-browser--engine-symbol) (lambda () 'wkwebview))
                    ((symbol-function 'egfx-browser--call) (lambda (&rest _) nil))
                    ((symbol-function 'egfx-browser-console)
                     (lambda (&rest _) (setq console-opened t))))
            (should (egfx-browser-devtools))
            (should console-opened)))
        (should (egfx-browser-print))
        (let ((pdf (expand-file-name "out.pdf" egfx-browser-profile-directory))
              (png (expand-file-name "out.png" egfx-browser-profile-directory))
              (html (expand-file-name "out.html" egfx-browser-profile-directory)))
          (should (integerp (egfx-browser-export-pdf pdf #'ignore)))
          (let ((pdf-calls nil))
            (cl-letf (((symbol-function 'egfx-browser--call)
                       (lambda (_canvas method &rest args)
                         (when (eq method 'export-pdf)
                           (push args pdf-calls))
                         t)))
              (should (integerp (egfx-browser-export-pdf pdf #'ignore)))
              (should (eq (nth 2 (car pdf-calls)) t))
              (should (integerp (egfx-browser-export-pdf pdf #'ignore 'continuous)))
              (should (eq (nth 2 (car pdf-calls)) nil))
              (let ((egfx-browser-pdf-paginated nil))
                (should (integerp (egfx-browser-export-pdf pdf #'ignore)))
                (should (eq (nth 2 (car pdf-calls)) nil))
                (should (integerp (egfx-browser-export-pdf pdf #'ignore 'paginated)))
                (should (eq (nth 2 (car pdf-calls)) t)))
              (cl-letf (((symbol-function 'read-file-name)
                         (lambda (&rest _) pdf)))
                (let ((current-prefix-arg '(4)))
                  (call-interactively #'egfx-browser-export-pdf)
                  (should (eq (nth 2 (car pdf-calls)) nil))))))
          (should (integerp (egfx-browser-screenshot png nil #'ignore)))
          (should (integerp (egfx-browser-screenshot png t #'ignore)))
          (should (integerp (egfx-browser-view-source)))
          (should (integerp (egfx-browser-view-source t)))
          (should (integerp (egfx-browser-save-page html))))))))

(ert-deftest egfx-browser-test-browse-url-routing-and-install ()
  (egfx-browser-test--with-profile
    (let* ((ext-urls nil)
           (custom-urls nil)
           (orig-fn browse-url-browser-function)
           (egfx-browser-browse-url-fallback (lambda (u &rest _) (push u ext-urls)))
           (egfx-browser-browse-url-rules
            (list (cons "bank\\.example" 'external)
                  (cons "secret\\.example" 'private)
                  (cons "bg\\.example" 'background)
                  (cons "corp\\.example" '(:profile "work"))
                  (cons "custom\\.example" (lambda (u &rest _) (push u custom-urls))))))
      (unwind-protect
          (progn
            ;; Install & verify non-recursive external routing
            (should (eq (egfx-browser-browse-url-install) #'egfx-browser-browse-url))
            (should (eq browse-url-browser-function #'egfx-browser-browse-url))
            (egfx-browser-browse-url "https://bank.example/login")
            (should (equal ext-urls '("https://bank.example/login")))
            ;; Custom function rule
            (egfx-browser-browse-url "https://custom.example/hook")
            (should (equal custom-urls '("https://custom.example/hook")))
            ;; Private rule
            (let ((priv (egfx-browser-browse-url "https://secret.example/x")))
              (should (buffer-live-p priv))
              (should (eq (plist-get (egfx-browser-state priv) :private) t)))
            ;; Background rule
            (let ((bg (egfx-browser-browse-url "https://bg.example/lazy")))
              (should (buffer-live-p bg))
              (should (eq (plist-get (egfx-browser-state bg) :pending-load) t)))
            ;; Named profile rule
            (let ((work (egfx-browser-browse-url "https://corp.example/app")))
              (should (buffer-live-p work))
              (should (equal (plist-get (egfx-browser-state work) :profile) "work")))
            ;; Default rule opens standard foreground buffer; `&' does not recurse
            (let ((std (egfx-browser-browse-url "https://docs.example/manual")))
              (should (buffer-live-p std))
              (with-current-buffer std
                (should (equal (egfx-browser-open-external) "https://docs.example/manual"))
                (should (member "https://docs.example/manual" ext-urls))))
            ;; Uninstall restores original browse-url-browser-function
            (should (eq (egfx-browser-browse-url-install t) orig-fn))
            (should (eq browse-url-browser-function orig-fn)))
        (setq browse-url-browser-function orig-fn)))))

(ert-deftest egfx-browser-test-bookmark-el-and-org-integration ()
  (egfx-browser-test--with-profile
    (require 'bookmark)
    (require 'ol)
    (let ((bookmark-alist nil)
          (bookmark-save-flag nil)
          (org-stored-links nil))
      ;; Keybindings present in egfx-browser-mode-map (`C-c C-*' & `y *', never `C-c <letter>')
      (should (eq (lookup-key egfx-browser-mode-map (kbd "e")) #'egfx-browser-edit-field))
      (should (eq (lookup-key egfx-browser-mode-map (kbd "C-c '")) #'egfx-browser-edit-field))
      (should (eq (lookup-key egfx-browser-vimium-mode-map (kbd "C-c '")) #'egfx-browser-edit-field))
      (should (eq (lookup-key egfx-browser-mode-map (kbd "C-c C-e")) #'egfx-browser-edit-field))
      (should (eq (lookup-key egfx-browser-mode-map (kbd "C-c C-o")) #'egfx-browser-clip-org))
      (should (eq (lookup-key egfx-browser-mode-map (kbd "C-c C-l")) #'egfx-browser-org-store-link))
      (should (eq (lookup-key egfx-browser-mode-map (kbd "y o")) #'egfx-browser-clip-org))
      (should (eq (lookup-key egfx-browser-mode-map (kbd "y m")) #'egfx-browser-clip-markdown))
      (should (eq (lookup-key egfx-browser-mode-map (kbd "y l")) #'egfx-browser-org-store-link))
      ;; Create bookmark.el entry from browser buffer
      (let ((buf (egfx-browser-open "https://emacs.example/guide")))
        (with-current-buffer buf
          (should (functionp bookmark-make-record-function))
          (bookmark-set "Emacs Guide")
          (let ((rec (bookmark-get-bookmark "Emacs Guide")))
            (should (equal (bookmark-prop-get rec 'location) "https://emacs.example/guide"))
            (should (eq (bookmark-prop-get rec 'handler) #'egfx-browser-bookmark-jump)))
          ;; Org store-link stores [[URL][TITLE]] in org-stored-links & kill-ring
          (let ((lnk (egfx-browser-org-store-link)))
            (should (string-match-p "https://emacs\\.example/guide" lnk))
            (should (equal (caar org-stored-links) "https://emacs.example/guide"))
            (should (equal (car kill-ring) lnk)))
          ;; Org & Markdown clipping commands dispatch cleanly
          (should (integerp (egfx-browser-clip-org)))
          (should (integerp (egfx-browser-clip-markdown))))
        ;; Jumping while buffer is live reuses the existing buffer
        (with-temp-buffer
          (bookmark-jump "Emacs Guide")
          (should (eq (current-buffer) buf)))
        ;; Jumping after closing reopens the bookmarked URL in a fresh browser buffer
        (kill-buffer buf)
        (should-not (buffer-live-p buf))
        (bookmark-jump "Emacs Guide")
        (should (derived-mode-p 'egfx-browser-mode))
        (should (equal (plist-get (egfx-browser-state) :url)
                       "https://emacs.example/guide"))))))

(ert-deftest egfx-browser-test-edit-with-emacs-lifecycle ()
  (egfx-browser-test--with-profile
    (let ((buf (egfx-browser-open "https://forum.example/compose")))
      (with-current-buffer buf
        (should (integerp (egfx-browser-edit-field))))
      ;; Edit minor mode keybindings & guard errors outside edit mode
      (should (eq (lookup-key egfx-browser-edit-mode-map (kbd "C-c C-c")) #'egfx-browser-edit-commit))
      (should (eq (lookup-key egfx-browser-edit-mode-map (kbd "C-c C-s")) #'egfx-browser-edit-sync))
      (should (eq (lookup-key egfx-browser-edit-mode-map (kbd "C-c C-k")) #'egfx-browser-edit-abort))
      (with-temp-buffer
        (should-error (egfx-browser-edit-commit) :type 'user-error)
        (should-error (egfx-browser-edit-sync) :type 'user-error)
        (should-error (egfx-browser-edit-abort) :type 'user-error)))))

(ert-deftest egfx-browser-test-non-invasive-keymaps-and-auto-focus ()
  (egfx-browser-test--with-profile
    ;; Elisp Manual §D.2: major mode MUST NOT bind any `C-c <letter>' key.
    (dolist (ch (append (number-sequence ?a ?z) (number-sequence ?A ?Z)))
      (let ((binding (lookup-key egfx-browser-mode-map (kbd (format "C-c %c" ch)))))
        (should-not (or (commandp binding) (keymapp binding)))))
    ;; Standard Emacs navigation, passthrough, help inheritance & macOS chords
    (should (eq (lookup-key egfx-browser-mode-map (kbd "C-n")) #'egfx-browser-scroll-down))
    (should (eq (lookup-key egfx-browser-mode-map (kbd "C-p")) #'egfx-browser-scroll-up))
    (should (eq (lookup-key egfx-browser-mode-map (kbd "C-v")) #'egfx-browser-scroll-page-down))
    (should (eq (lookup-key egfx-browser-mode-map (kbd "M-v")) #'egfx-browser-scroll-page-up))
    (should (eq (lookup-key egfx-browser-mode-map (kbd "M-<")) #'egfx-browser-scroll-top))
    (should (eq (lookup-key egfx-browser-mode-map (kbd "M->")) #'egfx-browser-scroll-bottom))
    (should (eq (lookup-key egfx-browser-mode-map (kbd "C-z")) #'egfx-browser-toggle-passthrough))
    (should (eq (lookup-key egfx-browser-mode-map (kbd "C-g")) #'egfx-browser-quit-or-clear-find))
    (should (eq (lookup-key egfx-browser-mode-map (kbd "s-l")) #'egfx-browser-edit-url))
    (should (eq (lookup-key egfx-browser-mode-map (kbd "s-r")) #'egfx-browser-reload))
    (should (commandp (lookup-key egfx-browser-mode-map (kbd "s-R"))))
    (should (eq (lookup-key egfx-browser-mode-map [remap kill-ring-save]) #'egfx-browser-copy-selection))
    ;; `?' & `C-c ;' open 1:1 mirror transient cheatsheet; `h' inherits `describe-mode'
    (should (eq (lookup-key egfx-browser-mode-map (kbd "?")) #'egfx-browser-menu))
    (should (eq (lookup-key egfx-browser-mode-map (kbd "C-c ;")) #'egfx-browser-menu))
    (should (eq (lookup-key egfx-browser-mode-map (kbd "h")) #'describe-mode))
    (should-not (lookup-key egfx-browser-mode-map (kbd "<escape>")))
    ;; Every direct key and prefix group (`M', `A', `G', `y') works without `?' first
    (should (eq (lookup-key egfx-browser-mode-map (kbd "E")) #'egfx-browser-open-private))
    (should (eq (lookup-key egfx-browser-mode-map (kbd "v")) #'egfx-browser-tabs))
    (should (eq (lookup-key egfx-browser-mode-map (kbd "V")) #'egfx-browser-switch-tab))
    (should (eq (lookup-key egfx-browser-mode-map (kbd "c")) #'egfx-browser-duplicate))
    (should (eq (lookup-key egfx-browser-mode-map (kbd "x")) #'egfx-browser-toggle-pin))
    (should (eq (lookup-key egfx-browser-mode-map (kbd "z")) #'egfx-browser-suspend))
    (should (eq (lookup-key egfx-browser-mode-map (kbd "m")) #'egfx-browser-toggle-mute))
    (should (eq (lookup-key egfx-browser-mode-map (kbd "L")) #'egfx-browser-tab-history))
    (should (eq (lookup-key egfx-browser-mode-map (kbd "S")) #'egfx-browser-stop))
    (should (eq (lookup-key egfx-browser-mode-map (kbd "Q")) #'egfx-browser-close-all))
    (should (eq (lookup-key egfx-browser-mode-map (kbd "I")) #'egfx-browser-page-info))
    (should (eq (lookup-key egfx-browser-mode-map (kbd "i")) #'egfx-browser-focus-input))
    (should (eq (lookup-key egfx-browser-mode-map (kbd "M")) #'egfx-browser-session-menu))
    (should (eq (lookup-key egfx-browser-mode-map (kbd "A")) #'egfx-browser-privacy-menu))
    (should (eq (lookup-key egfx-browser-mode-map (kbd "G")) #'egfx-browser-tools-menu))
    (should (eq (lookup-key egfx-browser-mode-map (kbd "] t")) #'egfx-browser-tab-next))
    (should (eq (lookup-key egfx-browser-mode-map (kbd "[ t")) #'egfx-browser-tab-previous))
    (should (eq (lookup-key egfx-browser-mode-map (kbd "C-<tab>")) #'egfx-browser-tab-next))
    (should (eq (lookup-key egfx-browser-mode-map (kbd "C-S-<tab>")) #'egfx-browser-tab-previous))
    (should (commandp (lookup-key egfx-browser-mode-map (kbd "s-1"))))
    (should (commandp (lookup-key egfx-browser-mode-map (kbd "s-9"))))
    ;; Transient command menus are registered prefixes & all sub-menu actions are interactive
    (should (commandp #'egfx-browser-menu))
    (should (commandp #'egfx-browser-session-menu))
    (should (commandp #'egfx-browser-privacy-menu))
    (should (commandp #'egfx-browser-tools-menu))
    (should (commandp #'egfx-browser-adblock-status))
    (should (commandp #'egfx-browser-profile-list))
    (should (commandp #'egfx-browser-session-list))
    (should (get 'egfx-browser-menu 'transient--layout))
    (should (get 'egfx-browser-session-menu 'transient--layout))
    (should (get 'egfx-browser-privacy-menu 'transient--layout))
    (should (get 'egfx-browser-tools-menu 'transient--layout))
    ;; Strict 1:1 mirror invariant: every resolved key in `egfx-browser-menu'
    ;; matches the exact same direct command in `egfx-browser-mode-map'.
    ;; Handles both Emacs 29 (`[level class plist children]' / `(level class plist)')
    ;; and Emacs 30+ (`[class plist children]' / `(class . plist)') transient layouts.
    (let ((checked 0))
      (cl-labels ((plist-with-key-cmd (obj)
                    (and (consp obj)
                         (keywordp (car obj))
                         (plist-get obj :key)
                         (plist-get obj :command)))
                  (walk-layout (node)
                    (cond
                     ((vectorp node)
                      (let ((setup-fn
                             (cl-loop for el across node
                                      when (and (consp el) (keywordp (car el))
                                                (functionp (plist-get el :setup-children)))
                                      return (plist-get el :setup-children))))
                        (if setup-fn
                            (mapc #'walk-layout (funcall setup-fn nil))
                          (mapc #'walk-layout node))))
                     ((plist-with-key-cmd node)
                      (let ((k (plist-get node :key))
                            (cmd (plist-get node :command)))
                        (cl-incf checked)
                        (should (eq (lookup-key egfx-browser-mode-map (kbd k)) cmd))))
                     ((and (consp node) (plist-with-key-cmd (cdr node)))
                      (let ((k (plist-get (cdr node) :key))
                            (cmd (plist-get (cdr node) :command)))
                        (cl-incf checked)
                        (should (eq (lookup-key egfx-browser-mode-map (kbd k)) cmd))))
                     ((consp node) (mapc #'walk-layout node)))))
        (walk-layout (get 'egfx-browser-menu 'transient--layout)))
      (should (>= checked 40)))
    (should (eq egfx-browser-menu-display 'child-frame))
    (let ((egfx-browser-menu-display 'side-window))
      (should (eq egfx-browser-menu-display 'side-window)))
    ;; Auxiliary list modes bind `j'/`k' to movement, never destructive delete
    (dolist (km (list egfx-browser-bookmarks-mode-map
                      egfx-browser-history-mode-map
                      egfx-browser-tabs-mode-map
                      egfx-browser-downloads-mode-map))
      (should (eq (lookup-key km (kbd "j")) #'next-line))
      (should (eq (lookup-key km (kbd "k")) #'previous-line)))
    ;; `*Browser Tabs*' inherits browser shortcuts while keeping local navigation safe
    (should (eq (keymap-parent egfx-browser-tabs-mode-map) egfx-browser-mode-map))
    (should (eq (lookup-key egfx-browser-tabs-mode-map (kbd "RET")) #'egfx-browser-tab-switch-at-point))
    (should (eq (lookup-key egfx-browser-tabs-mode-map (kbd "C-n")) #'next-line))
    (should (eq (lookup-key egfx-browser-tabs-mode-map (kbd "C-p")) #'previous-line))
    (should (eq (lookup-key egfx-browser-tabs-mode-map (kbd "C-g")) #'keyboard-quit))
    (should (eq (lookup-key egfx-browser-tabs-mode-map (kbd "t")) #'egfx-browser-open))
    (should (eq (lookup-key egfx-browser-tabs-mode-map (kbd "u")) #'egfx-browser-undo-close))
    (should (eq (lookup-key egfx-browser-tabs-mode-map (kbd "?")) #'egfx-browser-menu))
    (should (eq (lookup-key egfx-browser-tabs-mode-map (kbd "A")) #'egfx-browser-privacy-menu))
    ;; Smart C-g & passthrough lifecycle
    (let ((buf (egfx-browser-open "https://focus.example/page")))
      (with-current-buffer buf
        ;; Normal state: clean header-line with menu button and without `[EMACS]' noise
        (let* ((hl (egfx-browser-test--header-line))
               (url-col (string-match "focus\\.example" hl)))
          (should (string-match-p "≡" hl))
          (should-not (string-match-p "EMACS" hl))
          (should-not (string-match-p "INPUT" hl))
          ;; Explicit mode badge (`PASS') sits on the right side of the pill (0 URL/title shift!)
          (should (egfx-browser-toggle-passthrough))
          (let ((hl-pass (egfx-browser-test--header-line)))
            (should (string-match-p "PASS" hl-pass))
            (should (= (string-match "focus\\.example" hl-pass) url-col))
            (should (> (string-match "PASS" hl-pass) url-col)))
          (egfx-browser-toggle-passthrough)
          (should-not (string-match-p "PASS" (egfx-browser-test--header-line))))
        ;; C-g with no active find signals `quit' normally
        (should (eq (condition-case nil
                        (progn (egfx-browser-quit-or-clear-find) nil)
                      (quit 'caught))
                    'caught))
        ;; C-g with active find clears find instead of signaling `quit'
        (egfx-browser-find "hello")
        (should (equal (plist-get (egfx-browser-state) :find-query) "hello"))
        (should (egfx-browser-quit-or-clear-find))
        (should-not (plist-get (egfx-browser-state) :find-query))
        ;; Normal & cache-bypassing hard reload both dispatch cleanly
        (should (egfx-browser-reload))
        (should (egfx-browser-reload t))
        ;; Explicit passthrough toggle & exit
        (should (egfx-browser-toggle-passthrough))
        (should (eq (plist-get (egfx-browser-state) :passthrough) t))
        (should (string-match-p "PASS" (egfx-browser-test--header-line)))
        (egfx-browser-toggle-passthrough)
        (should-not (plist-get (egfx-browser-state) :passthrough))
        (should-not (plist-get (egfx-browser-state) :web-focused))))))

(ert-deftest egfx-browser-test-redisplay-zero-sqlite-and-cache-invalidation ()
  (egfx-browser-test--with-profile
    (let ((buf (egfx-browser-open "https://cache.example/page")))
      (with-current-buffer buf
        ;; Warm initial SQLite caches on first header-line & state evaluation.
        (should (stringp (egfx-browser-test--header-line)))
        (when (and (fboundp 'sqlite-available-p) (sqlite-available-p))
          (let ((select-calls 0)
                (orig-select (symbol-function 'sqlite-select)))
            (cl-letf (((symbol-function 'sqlite-select)
                       (lambda (&rest args)
                         (cl-incf select-calls)
                         (apply orig-select args))))
              ;; Repeated header-line redraws must perform zero SQLite reads.
              (dotimes (_ 20)
                (should (stringp (egfx-browser-test--header-line))))
              (should (= select-calls 0))
              ;; Toggling per-site adblock updates cache coherently with zero reads.
              (should (egfx-browser-adblock-toggle-site))
              (should (string-match-p "AD-OFF" (egfx-browser-test--header-line)))
              (dotimes (_ 10)
                (should (string-match-p "AD-OFF" (egfx-browser-test--header-line))))
              (should (= select-calls 0))
              (should-not (egfx-browser-adblock-toggle-site))
              (should-not (string-match-p "AD-OFF" (egfx-browser-test--header-line)))
              (should (= select-calls 0))
              ;; Zoom, color-scheme, and *Browser Tabs* refresh stay SQLite-read-free.
              (egfx-browser-zoom-in)
              (should (memq (egfx-browser-color-scheme-toggle) '(dark light)))
              (let ((tabs-buf (egfx-browser-tabs)))
                (should (buffer-live-p tabs-buf))
                (with-current-buffer tabs-buf
                  (revert-buffer t t)))
              (should (= select-calls 0)))))
        ;; Clearing persisted zoom invalidates cached site_prefs cleanly.
        (let ((cleared (egfx-browser-clear-data '(zoom))))
          (should (>= (plist-get cleared :zoom) 1)))))
    ;; Disk UserScript edits are picked up on explicit reload.
    (let ((script-file (expand-file-name "hot.user.js" egfx-browser-userscripts-directory)))
      (with-temp-file script-file
        (insert "// @name Hot Script V1\nwindow.__v = 1;\n"))
      (should (= (plist-get (egfx-browser-userscripts-reload) :scripts) 1))
      (should (equal (plist-get (car (plist-get (egfx-browser-userscripts) :scripts)) :name)
                     "Hot Script V1"))
      (with-temp-file script-file
        (insert "// @name Hot Script V2\nwindow.__v = 2;\n"))
      (should (= (plist-get (egfx-browser-userscripts-reload) :scripts) 1))
      (should (equal (plist-get (car (plist-get (egfx-browser-userscripts) :scripts)) :name)
                     "Hot Script V2")))))

(ert-deftest egfx-browser-test-tab-styles-navigation-and-header-click-safety ()
  (should (eq (default-value 'egfx-browser-tab-style) 'compact))
  (egfx-browser-test--with-profile
    (let ((egfx-browser-tab-style 'compact)
          (b1 (egfx-browser-open "https://one.example/"))
          (b2 (egfx-browser-open "https://two.example/"))
          (b3 (egfx-browser-open "https://three.example/")))
      ;; Never forces an extra top `tab-line' in any mode
      (with-current-buffer b3
        (should-not tab-line-format)
        ;; 1. Default `compact' style merges tabs + `+' inline inside single header-line
        (let ((hl (egfx-browser-test--header-line)))
          (should (string-match-p "two\\." hl))
          (should (string-match-p "three" hl))
          (should (string-match-p "\\+" hl))
          (let* ((tab-pos (string-match "two\\." hl))
                 (hl-pos (string-match "≡" hl))
                 (tmap (get-text-property tab-pos 'local-map hl))
                 (hmap (get-text-property hl-pos 'local-map hl)))
            (should (functionp (lookup-key tmap [header-line down-mouse-1])))
            (should-not (eq (lookup-key tmap [header-line down-mouse-1])
                            #'mouse-drag-header-line))
            (should (functionp (lookup-key tmap [header-line mouse-1])))
            (should (eq (lookup-key hmap [header-line down-mouse-1]) #'ignore))
            (should (functionp (lookup-key hmap [header-line mouse-1])))))
        ;; 1b. `fixed' style switches cleanly and keeps uniform single-bar tabs
        (should (eq (egfx-browser-tab-style-set 'fixed) 'fixed))
        (should-not tab-line-format)
        (let ((hl (egfx-browser-test--header-line)))
          (should (string-match-p "two\\." hl))
          (should (string-match-p "three" hl))
          (should (string-match-p "\\+" hl))
          (should-not (string-match-p "https://three\\.example" hl)))
        ;; 2. `sidebar' style shows sidebar toggle + tab count in single header-line
        (should (eq (egfx-browser-tab-style-set 'sidebar) 'sidebar))
        (should-not tab-line-format)
        (let ((hl (egfx-browser-test--header-line)))
          (should (string-match-p "◧" hl))
          (should (string-match-p "3" hl))
          (let* ((sb-pos (string-match "◧" hl))
                 (smap (get-text-property sb-pos 'local-map hl)))
            (should (eq (lookup-key smap [header-line down-mouse-1]) #'ignore))
            (should (functionp (lookup-key smap [header-line mouse-1])))))
        ;; 3. `popover' style renders `[N ▾]' popover button in single header-line
        (should (eq (egfx-browser-tab-style-set 'popover) 'popover))
        (should-not tab-line-format)
        (let ((hl (egfx-browser-test--header-line)))
          (should (string-match-p "3 ▾" hl)))
        ;; 4. `none' style keeps minimal single-row address bar only
        (should (eq (egfx-browser-tab-style-set 'none) 'none))
        (should-not tab-line-format)
        (let ((hl (egfx-browser-test--header-line)))
          (should-not (string-match-p "◧" hl))
          (should-not (string-match-p "3 ▾" hl)))
        ;; Stable visual tab cycling (b1 -> b2 -> b3 -> b1) & direct 1..9 selection
        (should (eq (egfx-browser-tab-select 1) b1))
        (should (eq (egfx-browser-tab-next) b2))
        (should (eq (egfx-browser-tab-next) b3))
        (should (eq (egfx-browser-tab-next) b1))
        (should (eq (egfx-browser-tab-previous) b3))
        (should (eq (egfx-browser-tab-select 2) b2)))
      ;; Pinning moves tab to left in visual order; closing middle tab focuses adjacent browser tab
      (with-current-buffer b3
        (egfx-browser-toggle-pin))
      (should (eq (egfx-browser-tab-select 1) b3))
      (switch-to-buffer b2)
      (egfx-browser-close)
      (should-not (buffer-live-p b2))
      (should (memq (current-buffer) (list b1 b3))))))

(ert-deftest egfx-browser-test-cookie-import-files-chrome-crypto-and-bookmarks ()
  (egfx-browser-test--with-profile
    (let* ((tmp (make-temp-file "egfx-imp-test-" t))
           (future (+ (float-time) 86400.0))
           (past (- (float-time) 3600.0))
           (sent-calls nil))
      (unwind-protect
          (cl-letf (((symbol-function 'egfx-native-call)
                     (let ((orig (symbol-function 'egfx-native-call)))
                       (lambda (cv method &rest args)
                         (when (eq method 'set-cookies)
                           (push args sent-calls))
                         (apply orig cv method args)))))
            (let ((buf (egfx-browser-open "https://www.bilibili.com/video/BV1test")))
              (with-current-buffer buf
                ;; 1. Netscape cookies.txt (with #HttpOnly_, expired filtering, domain filtering)
                (let ((ns-file (expand-file-name "cookies.txt" tmp)))
                  (with-temp-file ns-file
                    (insert "# Netscape HTTP Cookie File\n")
                    (insert (format "#HttpOnly_.bilibili.com\tTRUE\t/\tTRUE\t%.0f\tSESSDATA\tsecret_tok\n" future))
                    (insert (format ".bilibili.com\tTRUE\t/\tFALSE\t%.0f\tEXPIRED\told\n" past))
                    (insert (format ".github.com\tTRUE\t/\tTRUE\t%.0f\tuser_session\tgh_tok\n" future)))
                  (setq sent-calls nil)
                  (let ((res (egfx-browser-import-cookies-file ns-file "bilibili.com")))
                    (should (plist-get res :ok))
                    (should (= (plist-get res :count) 1))
                    (should (= (length sent-calls) 1))
                    (let ((parts (split-string (nth 1 (car sent-calls)) "\037")))
                      (should (equal (nth 0 parts) "SESSDATA"))
                      (should (equal (nth 1 parts) "secret_tok"))
                      (should (equal (nth 2 parts) ".bilibili.com"))
                      (should (equal (nth 3 parts) "/"))
                      (should (equal (nth 5 parts) "1"))
                      (should (equal (nth 6 parts) "1"))
                      (should-not (string-match-p "EXPIRED" (nth 1 (car sent-calls))))
                      (should-not (string-match-p "github" (nth 1 (car sent-calls)))))))
                ;; 2. Playwright storageState.json (cookies + localStorage origins)
                (let ((ss-file (expand-file-name "state.json" tmp)))
                  (with-temp-file ss-file
                    (insert (format
                             "{\"cookies\":[{\"name\":\"sid\",\"value\":\"abc123\",\"domain\":\".bilibili.com\",\"path\":\"/\",\"expires\":%.0f,\"httpOnly\":true,\"secure\":true,\"sameSite\":\"Lax\"}],\"origins\":[{\"origin\":\"https://www.bilibili.com\",\"localStorage\":[{\"name\":\"theme\",\"value\":\"dark\"}]}]}"
                             future)))
                  (setq sent-calls nil)
                  (let ((res (egfx-browser-import-cookies-file ss-file)))
                    (should (plist-get res :ok))
                    (should (= (plist-get res :count) 1))
                    (should (= (plist-get res :origins) 1))
                    (let ((parts (split-string (nth 1 (car sent-calls)) "\037")))
                      (should (equal (nth 0 parts) "sid"))
                      (should (equal (nth 1 parts) "abc123"))
                      (should (equal (nth 2 parts) ".bilibili.com"))
                      (should (equal (nth 5 parts) "1"))
                      (should (equal (nth 6 parts) "1"))
                      (should (equal (nth 7 parts) "Lax")))))
                ;; 3. Real Chromium SQLite + PBKDF2-HMAC-SHA1 + AES-128-CBC + v24 SHA-256 host prefix
                (when (and (fboundp 'sqlite-available-p) (sqlite-available-p)
                           (fboundp 'gnutls-available-p) (gnutls-available-p))
                  (let* ((fake-chrome (expand-file-name "FakeChrome" tmp))
                         (prof-dir (expand-file-name "Default" fake-chrome))
                         (db-file (expand-file-name "Cookies" prof-dir))
                         (bm-file (expand-file-name "Bookmarks" prof-dir))
                         (password "test-master-pass")
                         (iters (if (eq system-type 'darwin) 1003 1))
                         (key (egfx-browser--import-pbkdf2-sha1 password "saltysalt" iters 16))
                         (iv (make-string 16 ?\s))
                         (host ".bilibili.com")
                         (plain-body (concat (secure-hash 'sha256 host nil nil t)
                                             (encode-coding-string "v24_sess_ok" 'utf-8)))
                         (pad-len (- 16 (% (length plain-body) 16)))
                         (padded (concat plain-body (make-string pad-len pad-len)))
                         (enc-prefix (if (eq system-type 'gnu/linux) "v11" "v10"))
                         (enc-blob (concat (string-to-unibyte enc-prefix)
                                           (car (gnutls-symmetric-encrypt
                                                 'AES-128-CBC (copy-sequence key) iv padded))))
                         (enc-hex (mapconcat (lambda (b) (format "%02x" b)) enc-blob ""))
                         (exp-webkit (truncate (* (+ future 11644473600.0) 1000000.0)))
                         (db nil))
                    (make-directory prof-dir t)
                    (unwind-protect
                        (progn
                          (setq db (sqlite-open db-file))
                          (sqlite-execute db "CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT)")
                          (sqlite-execute db "INSERT INTO meta VALUES('version', '24')")
                          (sqlite-execute
                           db
                           "CREATE TABLE cookies(host_key TEXT, name TEXT, value TEXT, encrypted_value BLOB, path TEXT, expires_utc INTEGER, is_secure INTEGER, is_httponly INTEGER, samesite INTEGER)")
                          (sqlite-execute
                           db
                           (format "INSERT INTO cookies VALUES(?, ?, ?, X'%s', ?, ?, ?, ?, ?)" enc-hex)
                           (list host "SESSDATA" "" "/" exp-webkit 1 1 1))
                          (sqlite-execute
                           db
                           "INSERT INTO cookies VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?)"
                           (list ".other.example" "IGNORED" "nope" "" "/" exp-webkit 1 0 1)))
                      (when db (sqlite-close db)))
                    ;; Plain-JSON Chromium Bookmarks
                    (with-temp-file bm-file
                      (insert "{\"roots\":{\"bookmark_bar\":{\"type\":\"folder\",\"name\":\"Bookmarks bar\",\"children\":[{\"type\":\"folder\",\"name\":\"Dev\",\"children\":[{\"type\":\"url\",\"name\":\"Emacs China\",\"url\":\"https://emacs-china.org/\"}]}]},\"other\":{\"type\":\"folder\",\"name\":\"Other bookmarks\",\"children\":[]},\"synced\":{\"type\":\"folder\",\"name\":\"Mobile bookmarks\",\"children\":[]}}}"))
                    (let ((egfx-browser--import-password-resolver (lambda (_b _s _a) password))
                          (egfx-browser--chromium-key-cache (make-hash-table :test #'equal))
                          (egfx-browser-cookie-sync-domains '("bilibili.com")))
                      (cl-letf (((symbol-function 'egfx-browser--import-browser-specs)
                                 (lambda ()
                                   `((chrome :label "Google Chrome" :family chromium
                                             :root ,fake-chrome
                                             :service "Chrome Safe Storage" :account "Chrome")))))
                        (setq sent-calls nil)
                        (let ((res (egfx-browser-import-site-cookies 'chrome "Default")))
                          (should (plist-get res :ok))
                          (should (= (plist-get res :count) 1))
                          (let ((parts (split-string (nth 1 (car sent-calls)) "\037")))
                            (should (equal (nth 0 parts) "SESSDATA"))
                            (should (equal (nth 1 parts) "v24_sess_ok"))
                            (should (equal (nth 2 parts) ".bilibili.com"))
                            (should (equal (nth 5 parts) "1"))
                            (should (equal (nth 6 parts) "1"))
                            (should (equal (nth 7 parts) "Lax")))
                          (should-not (string-match-p "IGNORED" (nth 1 (car sent-calls)))))
                        ;; Sync configured domains helper
                        (setq sent-calls nil)
                        (let ((sres (egfx-browser-sync-domain-cookies 'chrome "Default")))
                          (should (plist-get sres :ok))
                          (should (= (plist-get sres :count) 1)))
                        ;; Bookmarks import
                        (should (= (egfx-browser-import-browser-bookmarks 'chrome "Default") 1))
                        (should (cl-find "https://emacs-china.org/"
                                         (egfx-browser-bookmark-list "emacs-china.org")
                                         :key (lambda (bm) (plist-get bm :url))
                                         :test #'equal)))))))
              ;; 4. Private tab refuses desktop cookie import
              (let ((priv (egfx-browser-open-private "https://www.bilibili.com/")))
                (with-current-buffer priv
                  (should-error (egfx-browser-import-site-cookies 'chrome "Default")
                                :type 'user-error)))))
        (when (file-directory-p tmp)
          (ignore-errors (delete-directory tmp t)))))))

(ert-deftest egfx-browser-test-popover-fuzzy-search-and-menu-sanitize ()
  (egfx-browser-test--with-profile
    (egfx-browser-test--with-native-harness _calls emit
      (let ((b1 (egfx-browser-open "https://emacs-china.org/t/etaf-emacs/32121"))
            (b2 (egfx-browser-open "https://www.bilibili.com/video/BV1test"))
            (b3 (egfx-browser-open "https://crates.io/")))
        (funcall emit b1 '(:type title-changed :title "ETAF: Emacs 文本应用程序框架"))
        (funcall emit b2 '(:type title-changed :title "哔哩哔哩 (゜-゜)つロ 干杯"))
        (funcall emit b3 '(:type title-changed :title "crates.io: Rust Package Registry"))
        ;; Fuzzy search over title, URL, CJK, multi-token, and character subsequence
        (let ((all (list b1 b2 b3)))
          (should (equal (egfx-browser--popover-filter-tabs all "") all))
          (should (equal (egfx-browser--popover-filter-tabs all "etaf 文本") (list b1)))
          (should (equal (egfx-browser--popover-filter-tabs all "emch") (list b1)))
          (should (equal (egfx-browser--popover-filter-tabs all "哔哩") (list b2)))
          (should (equal (egfx-browser--popover-filter-tabs all "rust pkg") (list b3)))
          (should (null (egfx-browser--popover-filter-tabs all "nonexistent-xyz"))))
        ;; Transient menu bottom separator sanitizer strips `__\n' & trailing blanks cleanly
        (with-temp-buffer
          (insert "Navigate\n o Open\n\n")
          (insert (propertize "__" 'display '(space :height (1))))
          (insert (propertize "\n" 'line-height t))
          (egfx-browser--menu-sanitize-buffer (current-buffer))
          (should (equal (buffer-string) "Navigate\n o Open")))))))

(ert-deftest egfx-browser-test-darkreader-engine-and-custom-web-fonts ()
  ;; Default custom web font families remain neutral `nil' until user configures them
  (should-not (default-value 'egfx-browser-font-latin))
  (should-not (default-value 'egfx-browser-font-cjk))
  (should-not (default-value 'egfx-browser-font-mono-latin))
  (should-not (default-value 'egfx-browser-font-mono-cjk))
  (egfx-browser-test--with-profile
    (let ((egfx-browser-color-scheme 'dark)
          (egfx-browser-dark-reader 'auto)
          (egfx-browser-font-override 'manual)
          (egfx-browser-font-latin "PragmataPro")
          (egfx-browser-font-cjk "LXGW WenKai")
          (egfx-browser-font-mono-latin "PragmataPro")
          (egfx-browser-font-mono-cjk "LXGW WenKai Mono"))
      (egfx-browser-test--with-native-harness calls _emit
        (let ((buf (egfx-browser-open "https://emacs-china.org/")))
          (with-current-buffer buf
            ;; Bundled MIT Dark Reader asset is pushed via `set-user-scripts' with double-init guard
            (let ((dr-pushed
                   (cl-some (lambda (c)
                              (and (eq (nth 1 c) 'set-user-scripts)
                                   (stringp (car (nth 2 c)))
                                   (string-match-p "if(!window\\.DarkReader){" (car (nth 2 c)))))
                            calls)))
              (should dr-pushed))
            ;; Dark Reader switcher updates state cleanly
            (should-not (egfx-browser-dark-reader-set nil))
            (should (eq (egfx-browser-dark-reader-set 'force) 'force))
            (should (eq (egfx-browser-dark-reader-set 'auto) 'auto))
            ;; Per-site custom font toggle (`a') persists in SQLite, shows `Aa' badge,
            ;; and emits quoted font stacks + localized aliases via `applyFont'
            (should (eq (lookup-key egfx-browser-mode-map (kbd "a")) #'egfx-browser-font-toggle))
            (should-not (string-match-p "\\bAa\\b" (egfx-browser-test--header-line)))
            (setq calls nil)
            (should (egfx-browser-font-toggle nil))
            (should (string-match-p "\\bAa\\b" (egfx-browser-test--header-line)))
            (let ((font-js
                   (cl-some (lambda (c)
                              (and (eq (nth 1 c) 'eval-js)
                                   (stringp (nth 1 (nth 2 c)))
                                   (string-match-p "applyFont" (nth 1 (nth 2 c)))
                                   (nth 1 (nth 2 c))))
                            calls)))
              (should font-js)
              (should (string-match-p "PragmataPro" font-js))
              (should (string-match-p "LXGW WenKai" font-js))
              (should (string-match-p "霞鹜文楷" font-js))
              (should (string-match-p "LXGW WenKai Mono" font-js))
              (should (string-match-p "霞鹜文楷等宽" font-js)))
            ;; CSS injection sanitization & case-insensitive generic keyword preservation
            (setq calls nil)
            (egfx-browser-font-set "custom" "Foo;color:red}" "LXGW WenKai" "Monospace" "LXGW WenKai Mono")
            (let ((san-js
                   (cl-some (lambda (c)
                              (and (eq (nth 1 c) 'eval-js)
                                   (stringp (nth 1 (nth 2 c)))
                                   (string-match-p "applyFont" (nth 1 (nth 2 c)))
                                   (nth 1 (nth 2 c))))
                            calls)))
              (should san-js)
              (should (string-match-p "Foocolor:red" san-js))
              (should-not (string-match-p "Foo;color:red}" san-js))
              (should (string-match-p "monospace" san-js)))
            ;; Preset switching updates global Latin/CJK stacks WITHOUT touching dark mode
            (setq calls nil)
            (let ((res (egfx-browser-font-set "jetbrains-wenkai")))
              (should (equal (plist-get res :latin) "JetBrains Mono"))
              (should (equal (plist-get res :cjk) "LXGW WenKai")))
            (should-not (cl-some (lambda (c) (eq (nth 1 c) 'set-color-scheme)) calls))
            (should-not (cl-some (lambda (c)
                                   (and (eq (nth 1 c) 'eval-js)
                                        (stringp (nth 1 (nth 2 c)))
                                        (string-match-p "applyDarkMode" (nth 1 (nth 2 c)))))
                                 calls))
            (should (cl-some (lambda (c)
                               (and (eq (nth 1 c) 'eval-js)
                                    (stringp (nth 1 (nth 2 c)))
                                    (string-match-p "applyFont" (nth 1 (nth 2 c)))))
                             calls))
            ;; Reset site override hides `Aa' badge and never touches dark mode
            (setq calls nil)
            (should (egfx-browser-font-reset-site))
            (should-not (string-match-p "\\bAa\\b" (egfx-browser-test--header-line)))
            (should-not (cl-some (lambda (c) (eq (nth 1 c) 'set-color-scheme)) calls))
            (should-not (cl-some (lambda (c)
                                   (and (eq (nth 1 c) 'eval-js)
                                        (stringp (nth 1 (nth 2 c)))
                                        (string-match-p "applyDarkMode" (nth 1 (nth 2 c)))))
                                 calls))
            ;; Interactive custom font picker annotates ONLY the active font (never stray dashes)
            (let ((cjk-table nil)
                  (step 0))
              (cl-letf (((symbol-function 'font-family-list)
                         (lambda () '("PingFang SC" "LXGW WenKai" "JetBrains Mono")))
                        ((symbol-function 'completing-read)
                         (lambda (_prompt table &rest _args)
                           (cl-incf step)
                           (cond
                            ((= step 1) "custom")
                            ((= step 2) "JetBrains Mono")
                            ((= step 3) (setq cjk-table table) "PingFang SC")
                            ((= step 4) "JetBrains Mono")
                            (t "PingFang SC")))))
                (call-interactively #'egfx-browser-font-set))
              (let* ((md (funcall cjk-table "" nil 'metadata))
                     (ann (cdr (assq 'annotation-function (cdr md)))))
                (should (functionp ann))
                (should (equal (funcall ann "PingFang SC") ""))
                (should (equal (funcall ann "LXGW WenKai") "  [current]"))))
            ;; Global `C-u a' flips policy to `always' and shows `Aa'
            (egfx-browser-font-reset-site)
            (should (eq (egfx-browser-font-toggle t) 'always))
            (should (string-match-p "\\bAa\\b" (egfx-browser-test--header-line)))
            ;; Per-site toggle can still opt out individually when global is `always'
            (should-not (egfx-browser-font-toggle nil))
            (should-not (string-match-p "\\bAa\\b" (egfx-browser-test--header-line)))
            ;; Reset site color scheme returns to global policy
            (should (eq (egfx-browser-color-scheme-toggle) 'light))
            (should (eq (plist-get (egfx-browser-state) :color-scheme) 'light))
            (should (egfx-browser-color-scheme-reset-site))
            (should (eq (plist-get (egfx-browser-state) :color-scheme) 'dark))))))))

(ert-deftest egfx-browser-test-file-url-color-scheme-toggle ()
  "Per-file color-scheme overrides sync across native CSV, JS map, and `#anchor' tabs with zero hot-path SQLite reads."
  (egfx-browser-test--with-profile
    (egfx-browser-test--with-native-harness calls _emit
      (let* ((f (make-temp-file "egfx-file,theme=1-" nil ".html"))
             (url (egfx-browser--file-to-url f))
             (anchor-url (concat url "?v=1#chapter-2"))
             (expected-key (egfx-browser--store-host-key url))
             (egfx-browser-color-scheme 'dark)
             (egfx-browser-dark-reader 'auto))
        (unwind-protect
            (progn
              (with-temp-file f
                (insert "<!doctype html><html><body>Light page</body></html>"))
              (should (equal (egfx-browser--origin-of anchor-url) url))
              (should (equal (egfx-browser--store-host-key anchor-url) expected-key))
              (should-not (string-match-p "[,;=]" expected-key))
              (let ((b1 (egfx-browser-open url))
                    (b2 (egfx-browser-open anchor-url)))
                (with-current-buffer b1
                  (should (eq (egfx-browser--dark-mode-effective b1) 'dark))
                  (should (eq (egfx-browser--dark-mode-effective b2) 'dark))
                  ;; Toggling switches `file://' page and `#anchor' sibling to light
                  (should (eq (egfx-browser-color-scheme-toggle) 'light))
                  (should (eq (egfx-browser--dark-mode-effective b1) 'light))
                  (should (eq (egfx-browser--dark-mode-effective b2) 'light))
                  (should (eq (plist-get (egfx-browser-state b1) :color-scheme) 'light))
                  ;; Both native CSV policy and `document-start' JS map include escaped key
                  (let ((egfx-browser--store-dir-override egfx-browser--profile-dir))
                    (should (equal (egfx-browser--store-dark-mode-overrides-csv)
                                   (concat expected-key "=light"))))
                  (let* ((js-call (cl-find-if
                                   (lambda (c) (eq (nth 1 c) 'set-user-scripts))
                                   calls))
                         (start-js (car (nth 2 js-call))))
                    (should (stringp start-js))
                    (should (string-match-p (regexp-quote expected-key) start-js))
                    (should (string-match-p "l\\.protocol" start-js)))
                  ;; Hot-path sync/redraw performs zero SQLite SELECT queries
                  (when (and (fboundp 'sqlite-available-p) (sqlite-available-p))
                    (let ((select-calls 0)
                          (orig-select (symbol-function 'sqlite-select)))
                      (cl-letf (((symbol-function 'sqlite-select)
                                 (lambda (&rest args)
                                   (cl-incf select-calls)
                                   (apply orig-select args))))
                        (egfx-browser--enhance-sync-buffer b1 t)
                        (egfx-browser--enhance-sync-buffer b2 t)
                        (should (= select-calls 0)))))
                  ;; Toggling again returns to global dark and clears override
                  (should (eq (egfx-browser-color-scheme-toggle) 'dark))
                  (should (eq (egfx-browser--dark-mode-effective b1) 'dark))
                  (should (eq (egfx-browser--dark-mode-effective b2) 'dark))
                  (let ((egfx-browser--store-dir-override egfx-browser--profile-dir))
                    (should (equal (egfx-browser--store-dark-mode-overrides-csv) "")))
                  ;; Reset site clears a persisted `file://' override
                  (should (eq (egfx-browser-color-scheme-toggle) 'light))
                  (should (egfx-browser-color-scheme-reset-site))
                  (should (eq (egfx-browser--dark-mode-effective b1) 'dark))
                  (should (eq (egfx-browser--dark-mode-effective b2) 'dark)))))
          (delete-file f))))))

(ert-deftest egfx-browser-test-audit-safety-and-private-guards ()
  (egfx-browser-test--with-profile
    (egfx-browser-test--with-native-harness calls emit
      ;; 1. Empty string domain in history-clear NEVER wipes all history
      (let ((b1 (egfx-browser-open "https://keep.example/1"))
            (b2 (egfx-browser-open "https://keep.example/2")))
        (should (= (egfx-browser-history-clear "") 0))
        (should (= (egfx-browser-history-clear "   ") 0))
        (should (= (length (egfx-browser-history-list)) 2))
        ;; 2. Import cookies refuses empty domain filter for non-'all scopes
        (should-error (egfx-browser-import-browser-cookies 'chrome "Default" 'domains "")
                      :type 'user-error)
        (with-temp-buffer
          (should-error (egfx-browser-import-browser-cookies 'chrome "Default" 'current-site nil)
                        :type 'user-error))
        ;; 3. Default :443 / :80 ports normalize to canonical origin (verified via per-origin zoom)
        (let ((z443 (egfx-browser-open "https://port-norm.example:443/a")))
          (with-current-buffer z443
            (egfx-browser-zoom-in)
            (egfx-browser-zoom-in))
          (let ((zplain (egfx-browser-open "https://port-norm.example/b")))
            (should (< (abs (- (plist-get (egfx-browser-state zplain) :zoom) 1.2)) 0.01))
            (kill-buffer zplain))
          (kill-buffer z443))
        (let ((z80 (egfx-browser-open "http://port-norm-http.example:80/a")))
          (with-current-buffer z80
            (egfx-browser-zoom-in))
          (let ((zplain (egfx-browser-open "http://port-norm-http.example/b")))
            (should (< (abs (- (plist-get (egfx-browser-state zplain) :zoom) 1.1)) 0.01))
            (kill-buffer zplain))
          (kill-buffer z80))
        ;; 4. Private tab refuses persistent bookmark & adblock site allowlist
        (let ((priv (egfx-browser-open-private "https://secret.example/page")))
          (with-current-buffer priv
            (should-error (egfx-browser-bookmark-toggle) :type 'user-error)
            (should-error (egfx-browser-adblock-toggle-site) :type 'user-error))
          (kill-buffer priv))
        ;; 5. Markdown clip link insertion never corrupts already-inserted URLs
        (with-current-buffer b1
          (let ((req-id (egfx-browser-clip-markdown t)))
            (funcall emit b1
                     (list :type 'js-result :id req-id :ok t
                           :value (json-encode
                                   '((title . "Link Test")
                                     (url . "https://keep.example/1")
                                     (byline . "")
                                     (selection . "")
                                     (blocks . [((tag . "p")
                                                 (text . "Visit a and then a again")
                                                 (links . [((text . "a")
                                                            (href . "https://example.com/path/a"))]))])))))
            (should (string-match-p
                     (regexp-quote "Visit [a](https://example.com/path/a) and then a again")
                     (car kill-ring)))))
        ;; 6. Named sessions round-trip :profile through public session & profile APIs
        (kill-buffer b1)
        (kill-buffer b2)
        (egfx-browser-profile-create "work")
        (let ((wbuf (egfx-browser-open-in-profile "work" "https://work.example/dash")))
          (with-temp-buffer
            (should (= (egfx-browser-session-save "prof-test") 1)))
          (kill-buffer wbuf)
          (with-temp-buffer
            (let ((restored (egfx-browser-session-restore "prof-test")))
              (should (= (length restored) 1))
              (should (equal (plist-get (egfx-browser-state (car restored)) :profile) "work"))
              (should (equal (plist-get (egfx-browser-state (car restored)) :url)
                             "https://work.example/dash")))
            (egfx-browser-session-delete "prof-test"))
          (ignore calls))))))

(ert-deftest egfx-browser-test-reader-mode-and-hints-behavior ()
  (egfx-browser-test--with-profile
    (egfx-browser-test--with-native-harness calls emit
      (let ((buf (egfx-browser-open "https://docs.example/article")))
        (with-current-buffer buf
          ;; 1. Reader Mode in-page toggle updates state & `READ' header-line badge
          (let ((rid (egfx-browser-reader-mode)))
            (should (integerp rid))
            (funcall emit buf
                     (list :type 'js-result :id rid :ok t
                           :value "{\"active\":true,\"title\":\"EGFX Guide\",\"byline\":\"Ada\",\"blocks\":3}"))
            (should (eq (plist-get (egfx-browser-state) :reader-mode) t))
            (should (string-match-p "\\bREAD\\b" (egfx-browser-test--header-line))))
          (let ((rid2 (egfx-browser-reader-mode)))
            (funcall emit buf
                     (list :type 'js-result :id rid2 :ok t
                           :value "{\"active\":false,\"title\":\"EGFX Guide\",\"byline\":\"\",\"blocks\":0}"))
            (should-not (plist-get (egfx-browser-state) :reader-mode))
            (should-not (string-match-p "\\bREAD\\b" (egfx-browser-test--header-line))))
          ;; 2. Reader Mode in Emacs buffer (`C-u R') renders structured blocks & sanitizes non-http links
          (let ((erid (egfx-browser-reader-mode t)))
            (funcall emit buf
                     (list :type 'js-result :id erid :ok t
                           :value (json-encode
                                   '((active . :json-false)
                                     (title . "EGFX Guide")
                                     (byline . "Ada Lovelace")
                                     (url . "https://docs.example/article")
                                     (blocks . [((tag . "h2") (text . "Overview") (links . []))
                                                ((tag . "p") (text . "Read the spec.")
                                                 (links . [((text . "Spec") (href . "https://docs.example/spec"))
                                                           ((text . "Bad") (href . "javascript:alert(1)"))]))
                                                ((tag . "blockquote") (text . "Quoted line") (links . []))
                                                ((tag . "pre") (text . "(egfx-browser-open \"https://x\")") (links . []))
                                                ((tag . "li") (text . "Bullet one") (links . []))])))))
            (let ((rbuf (get-buffer "*Browser Reader: EGFX Guide*")))
              (should (buffer-live-p rbuf))
              (with-current-buffer rbuf
                (should (derived-mode-p 'special-mode))
                (let ((txt (buffer-string)))
                  (should (string-match-p "EGFX Guide" txt))
                  (should (string-match-p "Ada Lovelace" txt))
                  (should (string-match-p "Overview" txt))
                  (should (string-match-p "│ Quoted line" txt))
                  (should (string-match-p "• Bullet one" txt))
                  (should (string-match-p "\\[Spec\\]" txt))
                  (should-not (string-match-p "javascript:alert" txt))
                  (should-not (string-match-p "\\[Bad\\]" txt))))))
          ;; 3. Link Hints prefix filtering -> yank activation -> kill-ring
          (let ((egfx-browser-hint-chars "asdfghjkl"))
            (let ((hid (egfx-browser-hint-yank)))
              (setq calls nil)
              (funcall emit buf
                       (list :type 'js-result :id hid :ok t
                             :value "[{\"label\":\"sa\",\"href\":\"https://docs.example/a\",\"edit\":false,\"text\":\"Alpha\"},{\"label\":\"sd\",\"href\":\"https://docs.example/d\",\"edit\":false,\"text\":\"Delta\"}]"))
              (should (keymapp overriding-terminal-local-map))
              ;; Prefix `s' narrows matches via `window.__egfxHints.filter("s")'
              (funcall (lookup-key overriding-terminal-local-map (kbd "s")))
              (should (cl-some (lambda (c)
                                 (and (eq (nth 1 c) 'eval-js)
                                      (stringp (nth 1 (nth 2 c)))
                                      (string-match-p "filter(\"s\")" (nth 1 (nth 2 c)))))
                               calls))
              ;; Completing `d' activates `sd' in yank mode and copies href to `kill-ring'
              (setq calls nil)
              (funcall (lookup-key overriding-terminal-local-map (kbd "d")))
              (let ((act-call (cl-find-if
                               (lambda (c)
                                 (and (eq (nth 1 c) 'eval-js)
                                      (stringp (nth 1 (nth 2 c)))
                                      (string-match-p "activate(\"sd\",\"yank\")" (nth 1 (nth 2 c)))))
                               calls)))
                (should act-call)
                (funcall emit buf
                         (list :type 'js-result :id (car (nth 2 act-call)) :ok t
                               :value "{\"href\":\"https://docs.example/d\",\"edit\":false,\"text\":\"Delta\"}")))
              (should (equal (car kill-ring) "https://docs.example/d")))
            ;; 4. Background-tab hint opens a lazy background browser buffer
            (let ((hid (egfx-browser-hint-follow-background))
                  (before-bufs (buffer-list)))
              (setq calls nil)
              (funcall emit buf
                       (list :type 'js-result :id hid :ok t
                             :value "[{\"label\":\"a\",\"href\":\"https://docs.example/bg-target\",\"edit\":false,\"text\":\"BG\"}]"))
              (funcall (lookup-key overriding-terminal-local-map (kbd "a")))
              (let ((act-call (cl-find-if
                               (lambda (c)
                                 (and (eq (nth 1 c) 'eval-js)
                                      (stringp (nth 1 (nth 2 c)))
                                      (string-match-p "activate(\"a\",\"background\")" (nth 1 (nth 2 c)))))
                               calls)))
                (should act-call)
                (funcall emit buf
                         (list :type 'js-result :id (car (nth 2 act-call)) :ok t
                               :value "{\"href\":\"https://docs.example/bg-target\",\"edit\":false,\"text\":\"BG\"}")))
              (let ((bg (cl-find-if (lambda (b)
                                      (and (not (memq b before-bufs))
                                           (buffer-live-p b)
                                           (with-current-buffer b
                                             (derived-mode-p 'egfx-browser-mode))))
                                    (buffer-list))))
                (should (buffer-live-p bg))
                (should (equal (plist-get (egfx-browser-state bg) :url)
                               "https://docs.example/bg-target"))
                (should (eq (plist-get (egfx-browser-state bg) :pending-load) t))
                (kill-buffer bg)))
            ;; 5. Mistyped non-alphabet key `q' cancels hints safely without closing tab
            (let ((hid (egfx-browser-hint-follow)))
              (funcall emit buf
                       (list :type 'js-result :id hid :ok t
                             :value "[{\"label\":\"a\",\"href\":\"https://docs.example/x\",\"edit\":false,\"text\":\"X\"}]"))
              (setq calls nil)
              (funcall (lookup-key overriding-terminal-local-map (kbd "q")))
              (should (buffer-live-p buf))
              (should (cl-some (lambda (c)
                                 (and (eq (nth 1 c) 'eval-js)
                                      (stringp (nth 1 (nth 2 c)))
                                      (string-match-p "__egfxHints\\.clear()" (nth 1 (nth 2 c)))))
                               calls)))
            ;; 6. `egfx:hints:cancel' web-message exits active hint keymap
            (let ((hid (egfx-browser-hint-follow)))
              (funcall emit buf
                       (list :type 'js-result :id hid :ok t
                             :value "[{\"label\":\"a\",\"href\":\"https://docs.example/x\",\"edit\":false,\"text\":\"X\"}]"))
              (should (keymapp overriding-terminal-local-map))
              (funcall emit buf '(:type web-message :message "egfx:hints:cancel"))
              (should-not overriding-terminal-local-map))))))))

(ert-deftest egfx-browser-test-native-events-web-messages-and-narrow-header-fit ()
  (egfx-browser-test--with-profile
    (egfx-browser-test--with-native-harness _calls emit
      (let* ((custom-msgs nil)
             (egfx-browser-message-hook
              (list (lambda (b m) (push (cons b m) custom-msgs))))
             (buf (egfx-browser-open "https://emacs-gfx.github.io/zh-cn/egfx-browser/architecture/overview")))
        (with-current-buffer buf
          ;; 1. Native navigation, title, find, and audio events reflect in state & header-line
          (funcall emit buf '(:type nav-changed
                              :url "https://emacs-gfx.github.io/zh-cn/egfx-browser/architecture/overview"
                              :loading nil :progress 1.0 :can-back t :can-forward nil))
          (funcall emit buf '(:type title-changed :title "EGFX Reference"))
          (egfx-browser-find "WebView")
          (funcall emit buf '(:type find-result :found t :index 2 :count 7))
          (funcall emit buf '(:type audio-changed :playing t :muted nil))
          (let ((st (egfx-browser-state))
                (hl (egfx-browser-test--header-line)))
            (should (equal (plist-get st :title) "EGFX Reference"))
            (should (eq (plist-get st :can-back) t))
            (should-not (plist-get st :can-forward))
            (should (= (plist-get st :find-index) 2))
            (should (= (plist-get st :find-count) 7))
            (should (eq (plist-get st :playing-audio) t))
            (should (string-match-p "EGFX Reference" hl))
            (should (string-match-p "2/7" hl))
            (should (string-match-p "♪" hl)))
          (egfx-browser-find-clear)
          (funcall emit buf '(:type audio-changed :playing nil :muted nil))
          ;; 2. Web-message hover preview, autofocus anti-hijack, user input focus, console & custom hook
          ;; Default hover display (`overlay') keeps header-line jitter-free; `header' mode renders inline
          ;; Idle hover messages must not invoke tooltip teardown unless a tooltip is active/pending.
          (let ((tooltip-help-message nil)
                (tooltip-timeout-id nil)
                (dismiss-calls 0))
            (cl-letf (((symbol-function 'egfx-browser--popup-dismiss-tooltip)
                       (lambda (&rest _) (setq dismiss-calls (1+ dismiss-calls)))))
              (funcall emit buf '(:type web-message :message "egfx:hover:https://target.example/doc"))
              (should (= dismiss-calls 0))
              (setq tooltip-help-message "Header tip")
              (funcall emit buf '(:type web-message :message "egfx:hover:https://target.example/doc"))
              (should (= dismiss-calls 1))))
          (should (equal (plist-get (egfx-browser-state) :hover-url) "https://target.example/doc"))
          (should-not (string-match-p "target\\.example/doc" (egfx-browser-test--header-line)))
          (let ((egfx-browser-hover-url-display 'header))
            (let ((hl (egfx-browser-test--header-line)))
              (should (string-match-p "↗" hl))
              (should (string-match-p "target\\.example/doc" hl))))
          (funcall emit buf '(:type web-message :message "egfx:hover:"))
          (let ((egfx-browser-hover-url-display 'header))
            (should-not (string-match-p "target\\.example/doc" (egfx-browser-test--header-line))))
          ;; Unsolicited <input autofocus> (`egfx:st:100') MUST NOT hijack focus
          (funcall emit buf '(:type web-message :message "egfx:st:100"))
          (should-not (plist-get (egfx-browser-state) :web-focused))
          (should-not (string-match-p "\\bINPUT\\b" (egfx-browser-test--header-line)))
          ;; User-initiated click on editable input (`egfx:st:101') grants input focus & `INPUT' badge
          (funcall emit buf '(:type web-message :message "egfx:st:101"))
          (should (eq (plist-get (egfx-browser-state) :web-focused) t))
          (should (string-match-p "\\bINPUT\\b" (egfx-browser-test--header-line)))
          ;; Leaving editable element (`egfx:st:001') releases focus back to Emacs
          (funcall emit buf '(:type web-message :message "egfx:st:001"))
          (should-not (plist-get (egfx-browser-state) :web-focused))
          (should-not (string-match-p "\\bINPUT\\b" (egfx-browser-test--header-line)))
          ;; Unsolicited widget focus (`egfx:st:0001') MUST NOT hijack focus
          (funcall emit buf '(:type web-message :message "egfx:st:0001"))
          (should-not (plist-get (egfx-browser-state) :web-focused))
          (should-not (plist-get (egfx-browser-state) :widget-active))
          (should-not (plist-get (egfx-browser-state) :input-active))
          ;; User-initiated ARIA menu/dialog/slider (`egfx:st:0011' / `egfx:click:0011')
          ;; grants WebView focus without mislabeling `INPUT' badge
          (funcall emit buf '(:type web-message :message "egfx:st:0011"))
          (should (eq (plist-get (egfx-browser-state) :web-focused) t))
          (should (eq (plist-get (egfx-browser-state) :widget-active) t))
          (should-not (plist-get (egfx-browser-state) :input-active))
          (should-not (string-match-p "\\bINPUT\\b" (egfx-browser-test--header-line)))
          ;; Arrow-key navigation inside focused widget (`egfx:st:0001') preserves WebView focus
          (funcall emit buf '(:type web-message :message "egfx:st:0001"))
          (should (eq (plist-get (egfx-browser-state) :web-focused) t))
          (should (eq (plist-get (egfx-browser-state) :widget-active) t))
          ;; Tabbing from widget into an editable input inside a modal (`egfx:st:1000')
          ;; promotes cleanly to `INPUT' without dropping focus
          (funcall emit buf '(:type web-message :message "egfx:st:1000"))
          (should (eq (plist-get (egfx-browser-state) :web-focused) t))
          (should (eq (plist-get (egfx-browser-state) :input-active) t))
          (should-not (plist-get (egfx-browser-state) :widget-active))
          (should (string-match-p "\\bINPUT\\b" (egfx-browser-test--header-line)))
          ;; Tabbing back from input to widget (`egfx:st:0001') clears `INPUT' badge & keeps focus
          (funcall emit buf '(:type web-message :message "egfx:st:0001"))
          (should (eq (plist-get (egfx-browser-state) :web-focused) t))
          (should (eq (plist-get (egfx-browser-state) :widget-active) t))
          (should-not (plist-get (egfx-browser-state) :input-active))
          (should-not (string-match-p "\\bINPUT\\b" (egfx-browser-test--header-line)))
          ;; Closing the widget (`egfx:st:0000') returns focus to Emacs automatically
          (funcall emit buf '(:type web-message :message "egfx:st:0000"))
          (should-not (plist-get (egfx-browser-state) :web-focused))
          (should-not (plist-get (egfx-browser-state) :widget-active))
          ;; Colon-delimited 4-bit widget message (`egfx:st:0:0:1:1') & click release (`egfx:click:0010')
          (funcall emit buf '(:type web-message :message "egfx:st:0:0:1:1"))
          (should (eq (plist-get (egfx-browser-state) :web-focused) t))
          (should (eq (plist-get (egfx-browser-state) :widget-active) t))
          (funcall emit buf '(:type web-message :message "egfx:click:0010"))
          (should-not (plist-get (egfx-browser-state) :web-focused))
          (should-not (plist-get (egfx-browser-state) :widget-active))
          ;; Link Hints script covers ARIA popup/widget controls and `markUserAct'
          (let ((hjs (egfx-browser--hints-collect-script 'follow "asdf")))
            (should (string-match-p "menuitemradio" hjs))
            (should (string-match-p "aria-haspopup" hjs))
            (should (string-match-p "function isWidget(" hjs))
            (should (string-match-p "markUserAct" hjs))
            (should (string-match-p "syncState" hjs)))
          ;; Console forwarding & custom user hook pass-through
          (funcall emit buf '(:type web-message :message "egfx:console:warn:Deprecated API"))
          (let ((logs (egfx-browser-console-logs buf)))
            (should (= (length logs) 1))
            (should (eq (plist-get (car logs) :level) 'warn))
            (should (equal (plist-get (car logs) :text) "Deprecated API")))
          (funcall emit buf '(:type web-message :message "custom:ping:42"))
          (should (equal custom-msgs (list (cons buf "custom:ping:42")))))
        ;; 3. Real split narrow window header-line rendered width check across all 4 tab styles
        (funcall emit buf '(:type title-changed :title "egfx-browser 原生浏览器 | EGFX 参考手册"))
        (save-window-excursion
          (delete-other-windows)
          (let* ((narrow-win (split-window-right))
                 (narrow-w (window-width narrow-win)))
            (should (<= narrow-w 45))
            (set-window-buffer narrow-win buf)
            ;; Single-tab narrow fit across every tab style
            (dolist (style '(compact sidebar popover none))
              (let* ((egfx-browser-tab-style style)
                     (hl (egfx-browser-test--header-line narrow-win buf)))
                (should (<= (string-width hl) narrow-w))
                (should (string-match-p "≡" hl))
                (should (or (string-match-p "☆" hl) (string-match-p "★" hl)))))
            ;; Multi-tab narrow fit in default `compact' mode (tests overflow compression)
            (let ((b2 (egfx-browser-open-background "https://two.example/docs"))
                  (b3 (egfx-browser-open-background "https://three.example/api")))
              (unwind-protect
                  (let* ((egfx-browser-tab-style 'compact)
                         (hl (egfx-browser-test--header-line narrow-win buf)))
                    (should (<= (string-width hl) narrow-w))
                    (should (string-match-p "≡" hl))
                    (should (or (string-match-p "☆" hl) (string-match-p "★" hl))))
                (when (buffer-live-p b2) (kill-buffer b2))
                (when (buffer-live-p b3) (kill-buffer b3))))))))))

(ert-deftest egfx-browser-test-clip-resilience-and-reader-find-rescope ()
  (egfx-browser-test--with-profile
    (egfx-browser-test--with-native-harness calls emit
      (let ((buf (egfx-browser-open "https://clip.example/article")))
        (funcall emit buf '(:type title-changed :title "Clip Article"))
        (with-current-buffer buf
          ;; 1. JSON null fields never crash `egfx-browser-clip-markdown'
          (let ((req-id (egfx-browser-clip-markdown t)))
            (should (integerp req-id))
            (funcall emit buf
                     (list :type 'js-result :id req-id :ok t
                           :value "{\"title\":null,\"url\":null,\"byline\":null,\"selection\":null,\"blocks\":[{\"tag\":null,\"text\":null},{\"tag\":\"p\",\"text\":\"Survives null fields\"}]}"))
            (should (string-match-p "Clip Article" (car kill-ring)))
            (should (string-match-p "Survives null fields" (car kill-ring)))
            (should (get-buffer "*Browser Clip: Clip Article.md*")))
          ;; 2. Failing `markdown-mode' hook falls back cleanly without swallowing clip
          (cl-letf (((symbol-function 'markdown-mode)
                     (lambda () (error "Simulated markdown-mode hook failure"))))
            (let ((req-id (egfx-browser-clip-markdown t)))
              (should (integerp req-id))
              (funcall emit buf
                       (list :type 'js-result :id req-id :ok t
                             :value "{\"title\":\"Hook Test\",\"url\":\"https://clip.example/article\",\"byline\":\"\",\"selection\":\"\",\"blocks\":[{\"tag\":\"p\",\"text\":\"Still opens buffer\"}]}"))
              (let ((cbuf (get-buffer "*Browser Clip: Hook Test.md*")))
                (should (buffer-live-p cbuf))
                (with-current-buffer cbuf
                  (should (derived-mode-p 'text-mode))
                  (should (string-match-p "Still opens buffer" (buffer-string)))))))
          ;; 3. Failed native `eval-js' dispatch invokes callback immediately instead of hanging
          (let ((cb-args nil))
            (cl-letf (((symbol-function 'egfx-native-call)
                       (lambda (&rest _args) nil)))
              (should-not (egfx-browser-eval-js "1+1" (lambda (ok val) (setq cb-args (list ok val))))))
            (should (equal (car cb-args) nil))
            (should (stringp (cadr cb-args))))
          ;; 4. Toggling Reader Mode while find is active re-dispatches `find' to re-scope highlights
          (should (egfx-browser-find "Article"))
          (setq calls nil)
          (let ((rid (egfx-browser-reader-mode)))
            (should (integerp rid))
            (funcall emit buf
                     (list :type 'js-result :id rid :ok t
                           :value "{\"active\":true,\"title\":\"Clip Article\",\"byline\":\"\",\"blocks\":2}"))
            (should (cl-find-if (lambda (c)
                                  (and (eq (nth 1 c) 'find)
                                       (equal (car (nth 2 c)) "Article")))
                                calls)))
          ;; 5. Clipping a suspended tab falls back immediately instead of silently doing nothing
          (egfx-browser-suspend)
          (should-not (egfx-browser-clip-markdown t))
          (should (string-match-p "Clip Article" (car kill-ring))))))))

(ert-deftest egfx-browser-test-header-hide-styles-and-pip ()
  (egfx-browser-test--with-profile
    (egfx-browser-test--with-native-harness calls emit
      ;; 1. `egfx-browser-show-header-line' nil starts without header-line and toggles cleanly
      (let ((egfx-browser-show-header-line nil))
        (let ((b0 (egfx-browser-open "https://minimal.example/")))
          (with-current-buffer b0
            (should-not header-line-format)
            (should-not (plist-get (egfx-browser-state) :header-line))
            (should (eq (egfx-browser-toggle-header-line) t))
            (should header-line-format)
            (should (eq (plist-get (egfx-browser-state) :header-line) t))
            (should-not (egfx-browser-toggle-header-line -1))
            (should-not header-line-format))
          (kill-buffer b0)))
      ;; 2. Header polish: load progress modes, icon-only pinned tabs, favicon msg, and PiP
      (let ((b1 (egfx-browser-open "https://alpha.example/docs"))
            (b2 (egfx-browser-open-background "https://beta.example/app")))
        (with-current-buffer b1
          (funcall emit b1 '(:type nav-changed :url "https://alpha.example/docs"
                                   :loading t :progress 0.42 :can-back nil :can-forward nil))
          ;; Default `icon' mode avoids percentage jitter in header-line
          (let ((egfx-browser-show-load-progress 'icon))
            (should-not (string-match-p "42%" (egfx-browser-test--header-line))))
          (let ((egfx-browser-show-load-progress nil))
            (should-not (string-match-p "42%" (egfx-browser-test--header-line))))
          (let ((egfx-browser-show-load-progress 'percent))
            (should (string-match-p "42%" (egfx-browser-test--header-line))))
          ;; Pinned tab default `icon-only' omits redundant PIN text badge
          (egfx-browser-toggle-pin)
          (let ((egfx-browser-pinned-tab-style 'icon-only))
            (should-not (string-match-p "\\bPIN\\b" (egfx-browser-test--header-line))))
          (let ((egfx-browser-pinned-tab-style 'icon-title))
            (should (string-match-p "\\bPIN\\b" (egfx-browser-test--header-line))))
          ;; Favicon discovery message is accepted cleanly without error
          (funcall emit b1 '(:type web-message :message "egfx:favicon:https://alpha.example/favicon.png"))
          ;; Video PiP dispatches togglePiP bridge call and handles status reply cleanly
          (setq calls nil)
          (should (integerp (egfx-browser-toggle-pip)))
          (should (cl-find-if (lambda (c)
                                (and (eq (nth 1 c) 'eval-js)
                                     (string-match-p "togglePiP" (or (nth 1 (nth 2 c)) ""))))
                              calls))
          (funcall emit b1 '(:type web-message :message "egfx:pip:{\"ok\":true,\"action\":\"enter\",\"mode\":\"w3c\"}"))
          (should (eq (egfx-browser-pip-close) t)))
        (kill-buffer b2)
        (kill-buffer b1)))))

(ert-deftest egfx-browser-test-straight-assets-favicon-svg-tab-equal-and-copy-sel ()
  "Verify straight.el asset discovery, SVG comment favicon detection, tab URL/equal-width options, and selection copy bridge."
  ;; 1. straight.el build/ -> repos/ package root discovery
  (let* ((tmp (make-temp-file "egfx-straight-" t))
         (build-dir (expand-file-name "straight/build/egfx-browser" tmp))
         (repo-dir (expand-file-name "straight/repos/egfx-browser" tmp))
         (assets-dir (expand-file-name "assets" repo-dir))
         (dr-file (expand-file-name "darkreader.js" assets-dir))
         (build-el (expand-file-name "egfx-browser.elc" build-dir)))
    (unwind-protect
        (progn
          (make-directory build-dir t)
          (make-directory assets-dir t)
          (with-temp-file dr-file (insert "window.DarkReader={};"))
          (with-temp-file build-el (insert "; mock elc"))
          (cl-letf (((symbol-function 'locate-library)
                     (lambda (name &rest _)
                       (when (member name '("egfx-browser" "egfx-browser.el"))
                         build-el))))
            (let ((root (egfx-browser--package-root)))
              (should (string= (file-truename root) (file-truename (file-name-as-directory repo-dir))))
              (should (equal (file-truename (egfx-browser--darkreader-asset-path))
                             (file-truename dr-file))))))
      (ignore-errors (delete-directory tmp t))))
  ;; 2. Comment-prefixed SVG favicon detection (e.g. ChatGPT favicon.svg)
  (should (equal (egfx-browser--favicon-detect-bytes
                  "<!-- https://github.com/openai/openai/favicon.svg -->\n<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 180 180\"></svg>")
                 '(svg . "svg")))
  (should (equal (egfx-browser--favicon-detect-bytes
                  "\xef\xbb\xbf<?xml version=\"1.0\"?><!-- comment --><!DOCTYPE svg><SVG></SVG>")
                 '(svg . "svg")))
  ;; 3. Tab URL toggle, equal-width tab mode, and selectedText bridge copy
  (egfx-browser-test--with-profile
    (egfx-browser-test--with-native-harness calls emit
      (let* ((egfx-browser-tab-style 'compact)
             (b1 (egfx-browser-open "https://chatgpt.com/c/demo-thread-123"))
             (b2 (egfx-browser-open-background "https://github.com/emacs-gfx/emacs-gfx")))
        (with-current-buffer b1
          (funcall emit b1 '(:type title-changed :title "ChatGPT"))
          (with-current-buffer b2
            (setq egfx-browser--title "emacs-gfx/emacs-gfx: Native graphics"))
          ;; Default `compact' style expands active tab and allows inline URL
          (let ((egfx-browser-tab-style 'compact))
            (should (string-match-p "ChatGPT" (egfx-browser-test--header-line))))
          ;; `fixed' tab style keeps all tabs uniform width, hides inline URL,
          ;; respects `egfx-browser-tab-max-width' (both integer cap and nil even-split),
          ;; and keeps header-line width stable across tab switches
          (dolist (cap '(20 nil))
            (let ((egfx-browser-tab-style 'fixed)
                  (egfx-browser-tab-max-width cap))
              (let ((hl1 (egfx-browser-test--header-line))
                    (hl2 (with-current-buffer b2
                           (egfx-browser-test--header-line))))
                (should (string-match-p "ChatGPT" hl1))
                (should-not (string-match-p "https://chatgpt\\.com" hl1))
                (should (<= (abs (- (string-width hl1) (string-width hl2))) 2)))))
          ;; Copy selection and Org store-link both query `window.__egfxBridge.selectedText'
          (setq calls nil)
          (egfx-browser-copy-selection)
          (should (cl-find-if (lambda (c)
                                (and (eq (nth 1 c) 'eval-js)
                                     (string-match-p "selectedText" (or (nth 1 (nth 2 c)) ""))))
                              calls))
          (setq calls nil)
          (cl-letf (((symbol-function 'egfx-canvas-info)
                     (lambda (_cv) '(:backend native-container))))
            (egfx-browser-org-store-link))
          (should (cl-find-if (lambda (c)
                                (and (eq (nth 1 c) 'eval-js)
                                     (string-match-p "selectedText" (or (nth 1 (nth 2 c)) ""))))
                              calls)))
        (kill-buffer b2)
        (kill-buffer b1))))
  ;; 4. Transient echo-area auto-clear never clobbers newer or minibuffer messages
  (let ((cur-msg nil)
        (cleared 0)
        (scheduled-fn nil)
        (mb-active nil)
        (egfx-browser--echo-clear-timer nil)
        (egfx-browser--last-echo-text nil))
    (cl-letf (((symbol-function 'current-message) (lambda () cur-msg))
              ((symbol-function 'active-minibuffer-window) (lambda () mb-active))
              ((symbol-function 'run-at-time)
               (lambda (_sec _rep fn &rest args)
                 (setq scheduled-fn (lambda () (apply fn args)))
                 'fake-timer))
              ((symbol-function 'timerp) (lambda (x) (eq x 'fake-timer)))
              ((symbol-function 'cancel-timer) (lambda (_x) nil))
              ((symbol-function 'message)
               (lambda (fmt &rest args)
                 (if (null fmt)
                     (progn (setq cur-msg nil) (cl-incf cleared) nil)
                   (setq cur-msg (apply #'format fmt args))))))
      (let ((noninteractive nil))
        ;; Matching message auto-clears when timer fires
        (egfx-browser--notify "Copied %d chars" 42)
        (should (equal cur-msg "Copied 42 chars"))
        (should (functionp scheduled-fn))
        (funcall scheduled-fn)
        (should (null cur-msg))
        (should (= cleared 1))
        ;; Newer foreign message is NOT clobbered when stale timer fires
        (egfx-browser--notify "Browser audio muted")
        (setq cur-msg "Other package status")
        (funcall scheduled-fn)
        (should (equal cur-msg "Other package status"))
        (should (= cleared 1))
        ;; Active minibuffer is NOT disturbed
        (egfx-browser--notify "Bookmarked: Example")
        (setq mb-active t)
        (funcall scheduled-fn)
        (should (equal cur-msg "Bookmarked: Example"))
        (should (= cleared 1))
        ;; Explicit click-clear clears matching browser message when minibuffer inactive
        (setq mb-active nil)
        (egfx-browser--clear-echo)
        (should (null cur-msg))
        (should (= cleared 2))))))

(ert-deftest egfx-browser-test-fast-dark-active-close-and-event-hardening ()
  (egfx-browser-test--with-profile
    (egfx-browser-test--with-native-harness calls emit
      ;; 1. Active tab in `compact' & `fixed' styles renders a clickable `×' close button
      ;;    (hidden when pinned, matching inactive tabs)
      (dolist (style '(compact fixed))
        (let* ((egfx-browser-tab-style style)
               (b1 (egfx-browser-open "https://tab-close-1.example/"))
               (b2 (egfx-browser-open "https://tab-close-2.example/")))
          (with-current-buffer b2
            (let ((hl (egfx-browser-test--header-line)))
              (should (string-match-p "×" hl))
              ;; Verify the close button at the end of the active pill invokes `egfx-browser-close'
              (let ((found-close nil))
                (dotimes (idx (length hl))
                  (when (and (eq (aref hl idx) ?×)
                             (equal (get-text-property idx 'help-echo hl) "Close tab (q / s-w)"))
                    (setq found-close t)))
                (should found-close)))
            ;; Pinning hides the active tab's close button
            (egfx-browser-toggle-pin)
            (let ((hl-pin (egfx-browser-test--header-line))
                  (found-close nil))
              (dotimes (idx (length hl-pin))
                (when (and (eq (aref hl-pin idx) ?×)
                           (equal (get-text-property idx 'help-echo hl-pin) "Close tab (q / s-w)"))
                  (setq found-close t)))
              (should-not found-close)))
          (kill-buffer b2)
          (kill-buffer b1)))
      ;; 2. Live color-scheme toggle updates native policy + scheme directly and sends
      ;;    lightweight `applyDarkMode' WITHOUT 352 KB darkreader.js prefix, while
      ;;    `egfx:need-darkreader' injects UMD-guarded bundle on demand
      (let* ((egfx-browser-color-scheme 'light)
             (egfx-browser-dark-reader 'auto)
             (buf (egfx-browser-open "https://fast-dark.example/")))
        (with-current-buffer buf
          (setq calls nil)
          (should (eq (egfx-browser-color-scheme-toggle) 'dark))
          (should (cl-some (lambda (c)
                             (and (eq (nth 1 c) 'set-color-scheme-policy)
                                  (equal (nth 0 (nth 2 c)) "light")
                                  (string-match-p "fast-dark\\.example=dark"
                                                  (nth 1 (nth 2 c)))))
                           calls))
          (should (cl-some (lambda (c)
                             (and (eq (nth 1 c) 'set-color-scheme)
                                  (equal (car (nth 2 c)) "dark")))
                           calls))
          (let* ((eval-call (cl-find-if (lambda (c) (eq (nth 1 c) 'eval-js)) calls))
                 (eval-js (and eval-call (nth 1 (nth 2 eval-call)))))
            (should (stringp eval-js))
            (should (string-match-p "applyDarkMode(\"dark\",\"darkreader\"" eval-js))
            (should (< (length eval-js) 512)))
          ;; On-demand `egfx:need-darkreader' injects AMD-safe UMD-guarded Dark Reader source
          (setq calls nil)
          (funcall emit buf (list :type 'web-message :message "egfx:need-darkreader"))
          (let* ((dr-call (cl-find-if (lambda (c) (eq (nth 1 c) 'eval-js)) calls))
                 (dr-js (and dr-call (nth 1 (nth 2 dr-call)))))
            (should (stringp dr-js))
            (should (string-match-p "function(define,module,exports)" dr-js))
            (should (string-match-p "applyDarkMode" dr-js))))
        (kill-buffer buf))
      ;; 3. `egfx-browser-eval-js' adapts 1-arg/0-arg callbacks safely, rejects non-functions,
      ;;    isolates callback errors, and flushes pending callbacks on navigation & crash
      (let ((buf (egfx-browser-open "https://cb-hardening.example/")))
        (with-current-buffer buf
          (should-error (egfx-browser-eval-js "1+1" 12345) :type 'wrong-type-argument)
          (let ((got-1 nil)
                (got-0 nil)
                (got-flushed nil))
            (let ((id1 (egfx-browser-eval-js "1" (lambda (v) (setq got-1 v))))
                  (id0 (egfx-browser-eval-js "2" (lambda () (setq got-0 t))))
                  (id-err (egfx-browser-eval-js "3" (lambda (_ok _v) (error "boom")))))
              (funcall emit buf (list :type 'js-result :id id1 :ok t :value "ok1"))
              (funcall emit buf (list :type 'js-result :id id0 :ok t :value "ok0"))
              (funcall emit buf (list :type 'js-result :id id-err :ok t :value "okE"))
              (should (equal got-1 "ok1"))
              (should (eq got-0 t)))
            ;; Navigation flushes pending callbacks with `(nil "Navigation interrupted")'
            (egfx-browser-eval-js "slow()" (lambda (ok v) (setq got-flushed (list ok v))))
            (egfx-browser-goto "https://cb-hardening.example/page2")
            (should (equal got-flushed '(nil "Navigation interrupted")))
            (should (= (hash-table-count egfx-browser--js-callbacks) 0)))
          ;; 4. Colon-delimited `egfx:st:1:1:1' parses cleanly; unsolicited `egfx:source:' & `egfx:cmd:' ignored
          (funcall emit buf (list :type 'web-message :message "egfx:st:1:1:1"))
          (should egfx-browser--selection-active)
          (should egfx-browser--input-active)
          (should-not (egfx-browser--source-handle-message "egfx:source:999999:<html>evil</html>"))
          (should-not (egfx-browser--favicon-valid-host-p "about:blank"))
          (should-not (egfx-browser--favicon-valid-host-p "New Tab"))
          (should (egfx-browser--favicon-valid-host-p "github.com"))
          ;; 5. `egfx-browser-capabilities' never closes an active floating PiP buffer
          (let ((egfx-browser--pip-buffer buf)
                (pip-closed nil))
            (cl-letf (((symbol-function 'egfx-browser-pip-close)
                       (lambda () (setq pip-closed t))))
              (egfx-browser-capabilities buf)
              (should-not pip-closed)))
          ;; 6. Canceling a download does not create a duplicate row when native `canceled' arrives
          (setq egfx-browser--downloads nil)
          (clrhash egfx-browser--download-key-map)
          (funcall emit buf (list :type 'download-updated :id 77 :state 'started
                                  :url "https://cb-hardening.example/a.zip"
                                  :filename "a.zip" :path "/tmp/a.zip"
                                  :received 10 :total 100))
          (let ((gid (plist-get (car (egfx-browser-download-list)) :id)))
            (should (egfx-browser-download-cancel gid))
            (funcall emit buf (list :type 'download-updated :id 77 :state 'canceled
                                    :url "https://cb-hardening.example/a.zip"
                                    :filename "a.zip" :path "/tmp/a.zip"
                                    :received 10 :total 100))
            (should (= (length (egfx-browser-download-list)) 1))))
        (kill-buffer buf)))))

(ert-deftest egfx-browser-test-unified-hub-and-panel-style ()
  (should (eq (default-value 'egfx-browser-panel-style) 'popup))
  (egfx-browser-test--with-profile
    (egfx-browser-test--with-native-harness _calls emit
      (let* ((b1 (egfx-browser-open "https://emacs-china.org/t/hub/1"))
             (b2 (egfx-browser-open "https://github.com/emacs-gfx/egfx-browser")))
        (funcall emit b1 '(:type title-changed :title "Emacs China 讨论"))
        (funcall emit b2 '(:type title-changed :title "emacs-gfx/egfx-browser"))
        ;; Seed bookmarks, history, and downloads
        (egfx-browser-bookmark-add "https://emacs-china.org/t/hub/1" "Emacs China 书签" "Community" "emacs, cn")
        (egfx-browser-bookmark-add "https://docs.rs/wgpu" "wgpu Rust Docs" "Dev/GPU" "rust, wgpu")
        (funcall emit b2 '(:type download-updated :id 91 :state completed
                                 :url "https://github.com/emacs-gfx/egfx-browser/archive/v1.tar.gz"
                                 :filename "egfx-v1.tar.gz" :path "/tmp/egfx-v1.tar.gz"
                                 :received 2048 :total 2048))
        (funcall emit b2 '(:type download-updated :id 92 :state started
                                 :url "https://example.org/model.bin"
                                 :filename "model.bin" :path "/tmp/model.bin"
                                 :received 512 :total 4096))
        ;; 1. Fuzzy filtering across all 4 Hub sections (tabs, bookmarks, history, downloads)
        (let ((bms (egfx-browser--hub-raw-items 'bookmarks))
              (hist (egfx-browser--hub-raw-items 'history))
              (dls (egfx-browser--hub-raw-items 'downloads)))
          (should (= (length bms) 2))
          (should (= (length (egfx-browser--hub-filter-items 'bookmarks bms "dev wgpu")) 1))
          (should (= (length (egfx-browser--hub-filter-items 'bookmarks bms "书签")) 1))
          (should (>= (length (egfx-browser--hub-filter-items 'history hist "github")) 1))
          (should (= (length (egfx-browser--hub-filter-items 'downloads dls "model started")) 1))
          (should (= (length (egfx-browser--hub-filter-items 'downloads dls "tar completed")) 1)))
        ;; 2. Rendering each Hub section produces consistent 4-tab bar + section content
        (let ((egfx-browser--popover-query "")
              (egfx-browser--popover-search-active nil)
              (egfx-browser--popover-frame nil)
              (egfx-browser--popover-frame-state nil))
          (dolist (pair '((tabs . "Emacs China")
                          (bookmarks . "wgpu Rust Docs")
                          (history . "github.com")
                          (downloads . "egfx-v1.tar.gz")))
            (setq egfx-browser--hub-section (car pair)
                  egfx-browser--hub-items-cache nil)
            (egfx-browser--popover-render t)
            (with-current-buffer egfx-browser--popover-buffer-name
              (let ((txt (buffer-string)))
                (should (string-match-p "Tabs" txt))
                (should (string-match-p "Bookmarks" txt))
                (should (string-match-p "History" txt))
                (should (string-match-p "Downloads" txt))
                (should (string-match-p (regexp-quote (cdr pair)) txt))
                (if (eq (car pair) 'tabs)
                    (should (string-match-p "New" txt))
                  (should (string-match-p "Full" txt))))))
          ;; 3. Section cycling wraps cleanly across all 4 sections and preserves query
          (setq egfx-browser--hub-section 'tabs
                egfx-browser--popover-query "rust")
          (egfx-browser--hub-cycle-section 1)
          (should (eq egfx-browser--hub-section 'bookmarks))
          (should (equal egfx-browser--popover-query "rust"))
          (egfx-browser--hub-cycle-section 1)
          (should (eq egfx-browser--hub-section 'history))
          (egfx-browser--hub-cycle-section 1)
          (should (eq egfx-browser--hub-section 'downloads))
          (egfx-browser--hub-cycle-section 1)
          (should (eq egfx-browser--hub-section 'tabs))
          (egfx-browser--hub-cycle-section -1)
          (should (eq egfx-browser--hub-section 'downloads))
          ;; 4. Copy URL and in-place delete work for bookmarks and history
          (let ((bm (car (egfx-browser--hub-filter-items
                          'bookmarks (egfx-browser--hub-raw-items 'bookmarks) "wgpu"))))
            (egfx-browser--hub-copy-item 'bookmarks bm)
            (should (equal (car kill-ring) "https://docs.rs/wgpu"))
            (egfx-browser--hub-delete-item 'bookmarks bm)
            (should (= (length (egfx-browser-bookmark-list)) 1))))
        ;; 5. Interactive GUI dispatch respects `egfx-browser-panel-style' and `C-u' full-buffer override
        (let ((hub-calls nil))
          (cl-letf (((symbol-function 'display-graphic-p) (lambda (&rest _) t))
                    ((symbol-function 'egfx-browser--hub-open)
                     (lambda (sec &optional ip)
                       (push (list sec ip) hub-calls)
                       'hub-opened)))
            (let ((egfx-browser-panel-style 'popup))
              (should (eq (call-interactively #'egfx-browser-bookmarks) 'hub-opened))
              (should (eq (call-interactively #'egfx-browser-history) 'hub-opened))
              (should (eq (call-interactively #'egfx-browser-downloads) 'hub-opened))
              (should (equal (nreverse hub-calls)
                             '((bookmarks t) (history t) (downloads t))))
              ;; Prefix arg `C-u' bypasses Hub and opens full manager buffer
              (let ((current-prefix-arg '(4)))
                (let ((buf (call-interactively #'egfx-browser-bookmarks)))
                  (should (buffer-live-p buf))
                  (with-current-buffer buf
                    (should (derived-mode-p 'egfx-browser-bookmarks-mode))))))
            ;; `egfx-browser-panel-style' set to `'same-window' uses `switch-to-buffer'
            (let ((egfx-browser-panel-style 'same-window)
                  (switched nil)
                  (popped nil))
              (cl-letf (((symbol-function 'switch-to-buffer)
                         (lambda (b &rest _) (setq switched b) b))
                        ((symbol-function 'pop-to-buffer)
                         (lambda (b &rest _) (setq popped b) b)))
                (call-interactively #'egfx-browser-history)
                (should (buffer-live-p switched))
                (should-not popped)))))
        (kill-buffer b1)
        (kill-buffer b2)))))

(ert-deftest egfx-browser-test-inspector-cards-and-workspace-dock ()
  (should (eq (default-value 'egfx-browser-workspace-dock) 'auto))
  (egfx-browser-test--with-profile
    (egfx-browser-test--with-native-harness calls emit
      (let ((buf (egfx-browser-open "https://github.com/emacs-gfx/egfx-browser")))
        (funcall emit buf '(:type title-changed :title "emacs-gfx/egfx-browser"))
        (egfx-browser--store-permission-set "https://github.com" "notifications" 'allow)
        (egfx-browser-userscript-add "Demo Script" '("https://github.com/*") "console.log(1);")
        ;; 1. Inspector card renderer formats Page Info, Permissions, Cookies, and UserScripts cleanly
        (let ((shown nil))
          (cl-letf (((symbol-function 'display-graphic-p) (lambda (&rest _) t))
                    ((symbol-function 'egfx-browser--popup-show-info-card)
                     (lambda (&rest plist)
                       (push (plist-get plist :title) shown)
                       (let ((r (egfx-browser--info-card-render
                                 (plist-get plist :title)
                                 (plist-get plist :subtitle)
                                 (plist-get plist :sections)
                                 (plist-get plist :actions)
                                 (plist-get plist :buffer-fn)
                                 64)))
                         (car r)))))
            (let ((egfx-browser-panel-style 'popup))
              (with-current-buffer buf
                ;; Page Info interactive GUI -> floating card
                (let ((st (call-interactively #'egfx-browser-page-info)))
                  (should (equal (plist-get st :url) "https://github.com/emacs-gfx/egfx-browser")))
                (with-current-buffer egfx-browser--info-card-buffer-name
                  (let ((txt (buffer-string)))
                    (should (string-match-p "Page Info" txt))
                    (should (string-match-p "Copy URL" txt))
                    (should (string-match-p "Full" txt))))
                ;; Permissions interactive GUI -> floating card
                (should (= (length (call-interactively #'egfx-browser-permissions)) 1))
                (with-current-buffer egfx-browser--info-card-buffer-name
                  (should (string-match-p "notifications" (buffer-string))))
                ;; UserScripts interactive GUI -> floating card
                (let ((res (call-interactively #'egfx-browser-userscripts)))
                  (should (= (length (plist-get res :scripts)) 1)))
                (with-current-buffer egfx-browser--info-card-buffer-name
                  (should (string-match-p "Demo Script" (buffer-string))))
                ;; Site Cookies async callback -> floating card
                (setq calls nil)
                (call-interactively #'egfx-browser-site-cookies)
                (let* ((ev-call (cl-find-if (lambda (c) (eq (nth 1 c) 'eval-js)) calls))
                       (eid (and ev-call (car (nth 2 ev-call)))))
                  (should (integerp eid))
                  (funcall emit buf (list :type 'js-result :id eid :ok t
                                          :value "{\"cookie\":\"theme=dark; sid=1\",\"localStorage\":3,\"sessionStorage\":1}")))
                (with-current-buffer egfx-browser--info-card-buffer-name
                  (let ((txt (buffer-string)))
                    (should (string-match-p "Site Cookies" txt))
                    (should (string-match-p "theme=dark" txt))
                    (should (string-match-p "3 key(s)" txt))))
                ;; Prefix arg `C-u' bypasses floating card and opens full `*egfx-browser-info*' buffer
                (let ((current-prefix-arg '(4)))
                  (call-interactively #'egfx-browser-page-info)
                  (should (buffer-live-p (get-buffer "*egfx-browser-info*"))))))
            (should (equal (nreverse shown)
                           '("Page Info" "Site Permissions"
                             "UserScripts & UserStyles" "Site Cookies & Storage")))))
        ;; 2. `egfx-browser--display-workspace-buffer' honors `'auto' (console->bottom, edit/source->right)
        ;;    and explicit `'bottom' / `'right' / `'default' policies
        (let ((dock-sides nil))
          (cl-letf (((symbol-function 'display-buffer-in-side-window)
                     (lambda (b alist)
                       (push (cons (buffer-name b) (cdr (assq 'side alist))) dock-sides)
                       (selected-window))))
            (let ((egfx-browser-workspace-dock 'auto)
                  (b-con (get-buffer-create "*Test Dock Console*"))
                  (b-ed  (get-buffer-create "*Test Dock Edit*"))
                  (b-src (get-buffer-create "*Test Dock Source*")))
              (unwind-protect
                  (progn
                    (egfx-browser--display-workspace-buffer b-con 'console nil)
                    (egfx-browser--display-workspace-buffer b-ed 'edit nil)
                    (egfx-browser--display-workspace-buffer b-src 'source nil)
                    (should (equal (nreverse dock-sides)
                                   '(("*Test Dock Console*" . bottom)
                                     ("*Test Dock Edit*" . right)
                                     ("*Test Dock Source*" . right))))
                    (setq dock-sides nil)
                    (let ((egfx-browser-workspace-dock 'bottom))
                      (egfx-browser--display-workspace-buffer b-ed 'edit nil)
                      (should (equal dock-sides '(("*Test Dock Edit*" . bottom))))))
                (kill-buffer b-con)
                (kill-buffer b-ed)
                (kill-buffer b-src)))))
        ;; 3. Replacing an open inspector card in place must NOT hide the frame
        ;;    when retiring the previous `set-transient-map' exit callback.
        (let ((hide-calls 0)
              (fake-frame (selected-frame))
              (egfx-browser--info-card-frame nil)
              (egfx-browser--info-card-exit-fn nil)
              (egfx-browser--info-card-source-window nil))
          (cl-letf (((symbol-function 'display-graphic-p) (lambda (&rest _) t))
                    ((symbol-function 'egfx-browser--popup-make-frame)
                     (lambda (&rest _) fake-frame))
                    ((symbol-function 'egfx-browser--popup-apply-theme) #'ignore)
                    ((symbol-function 'egfx-browser--popup-measure-size) (lambda (&rest _) '(400 . 200)))
                    ((symbol-function 'egfx-browser--popup-apply-geometry) #'ignore)
                    ((symbol-function 'set-window-dedicated-p) #'ignore)
                    ((symbol-function 'set-window-buffer) #'ignore)
                    ((symbol-function 'frame-parent) (lambda (_) fake-frame))
                    ((symbol-function 'egfx-browser--popup-hide-frame)
                     (lambda (&rest _) (setq hide-calls (1+ hide-calls)))))
            (unwind-protect
                (progn
                  (egfx-browser--popup-show-info-card
                   :title "Card A" :sections '(("Sec" . (("Key" . "Val A")))))
                  (should (= hide-calls 0))
                  (should (functionp egfx-browser--info-card-exit-fn))
                  ;; Replacing directly with Card B must keep frame visible (0 hides)
                  (egfx-browser--popup-show-info-card
                   :title "Card B" :sections '(("Sec" . (("Key" . "Val B")))))
                  (should (= hide-calls 0))
                  (should (functionp egfx-browser--info-card-exit-fn))
                  ;; Explicit close hides exactly once
                  (egfx-browser--info-card-close)
                  (should (= hide-calls 1)))
              (when (functionp egfx-browser--info-card-exit-fn)
                (let ((egfx-browser--info-card-replacing t))
                  (funcall egfx-browser--info-card-exit-fn))))))
        (kill-buffer buf)))))

(ert-deftest egfx-browser-test-clip-code-blocks-visible-state ()
  (egfx-browser-test--with-profile
    (egfx-browser-test--with-native-harness calls emit
      (let ((buf (egfx-browser-open "https://docs.example/code")))
        (with-current-buffer buf
          ;; 1. Extraction script preserves live-DOM rendered text, protects syntax comment tokens,
          ;;    and handles non-selectable gutters + CodeMirror blocks.
          (setq calls nil)
          (let* ((req-id (egfx-browser-clip-markdown t))
                 (eval-call (cl-find-if (lambda (c) (eq (nth 1 c) 'eval-js)) calls))
                 (js (nth 1 (nth 2 eval-call))))
            (should (integerp req-id))
            (should (stringp js))
            (should (string-match-p "origMap" js))
            (should (string-match-p "visibleText" js))
            (should (string-match-p "isGutterCodeNode" js))
            (should (string-match-p "detectCodeLang" js))
            ;; Multiline code blocks preserve line breaks, blank lines, line-1 indent,
            ;; optional language tag, and dynamically widen fences when code contains ```.
            (funcall emit buf
                     (list :type 'js-result :id req-id :ok t
                           :value (json-encode
                                   '((title . "Code Clip")
                                     (url . "https://docs.example/code")
                                     (byline . "")
                                     (selection . "")
                                     (blocks . [((tag . "pre")
                                                 (lang . "elisp")
                                                 (text . "\n  (defun demo ()\n    (message \"ok\"))\n\n  (demo)\n")
                                                 (links . []))
                                                ((tag . "pre")
                                                 (lang . "markdown")
                                                 (text . "```sh\necho hi\n```")
                                                 (links . []))
                                                ((tag . "pre")
                                                 (lang . nil)
                                                 (text . "line1\nline2")
                                                 (links . []))])))))
            (let ((md (car kill-ring)))
              (should (string-match-p
                       (regexp-quote "```elisp\n  (defun demo ()\n    (message \"ok\"))\n\n  (demo)\n```")
                       md))
              (should (string-match-p
                       (regexp-quote "````markdown\n```sh\necho hi\n```\n````")
                       md))
              (should (string-match-p
                       (regexp-quote "```\nline1\nline2\n```")
                       md))))
          ;; 2. Org clip preserves multiline code, line-1 indent, and optional language tag
          (let ((req-id (egfx-browser-clip-org t)))
            (should (integerp req-id))
            (funcall emit buf
                     (list :type 'js-result :id req-id :ok t
                           :value (json-encode
                                   '((title . "Code Clip")
                                     (url . "https://docs.example/code")
                                     (byline . "")
                                     (selection . "")
                                     (blocks . [((tag . "pre")
                                                 (lang . "sh")
                                                 (text . "  make native\n  make check\n")
                                                 (links . []))
                                                ((tag . "pre")
                                                 (lang . "bad lang!")
                                                 (text . "plain1\nplain2")
                                                 (links . []))])))))
            (let ((org (car kill-ring)))
              (should (string-match-p
                       (regexp-quote "#+begin_src sh\n  make native\n  make check\n#+end_src")
                       org))
              (should (string-match-p
                       (regexp-quote "#+begin_src\nplain1\nplain2\n#+end_src")
                       org)))))
        (kill-buffer buf)))))

(ert-deftest egfx-browser-test-three-tier-settings-persistence-and-origin-sync ()
  (should (eq (lookup-key egfx-browser-mode-map (kbd ",")) #'egfx-browser-settings))
  (should (eq (default-value 'egfx-browser-persist-settings) t))
  (egfx-browser-test--with-profile
    ;; 1. Tier-1 interactive global preferences persist across simulated restart
    ;;    and respect 3-way `init.el' edits.
    (let ((b0 (egfx-browser-open "https://persist.example/")))
      (with-current-buffer b0
        (egfx-browser-font-set "pragmata-wenkai")
        (should (eq (egfx-browser-font-toggle t) 'always))
        (should (eq (egfx-browser-color-scheme-toggle t) 'dark))
        (should-not (egfx-browser-dark-reader-set nil))
        (should (eq (egfx-browser-tab-style-set 'sidebar) 'sidebar))
        (should-not (egfx-browser-adblock-toggle))
        (egfx-browser-set-user-agent "chrome-desktop" t)
        (egfx-browser-set-proxy "http://127.0.0.1:7890")
        (egfx-browser-profile-create "work")
        (should (equal (egfx-browser-profile-switch "work") "work")))
      (kill-buffer b0))
    ;; Copy SQLite files to simulate a fresh Emacs process loading the same store
    (when (and (fboundp 'sqlite-available-p) (sqlite-available-p))
      (let ((p2 (make-temp-file "egfx-browser-test-restart-" t))
            (p3 (make-temp-file "egfx-browser-test-initwin-" t)))
        (unwind-protect
            (progn
              (dolist (f (directory-files egfx-browser-profile-directory t "\\`browser\\.sqlite"))
                (copy-file f (expand-file-name (file-name-nondirectory f) p2) t)
                (copy-file f (expand-file-name (file-name-nondirectory f) p3) t))
              ;; Simulated restart with unchanged startup defaults -> restores ALL saved globals
              (let ((egfx-browser-profile-directory p2)
                    (egfx-browser-color-scheme 'auto)
                    (egfx-browser-dark-reader 'auto)
                    (egfx-browser-font-override 'manual)
                    (egfx-browser-font-latin nil)
                    (egfx-browser-font-cjk nil)
                    (egfx-browser-font-mono-latin nil)
                    (egfx-browser-font-mono-cjk nil)
                    (egfx-browser-tab-style 'compact)
                    (egfx-browser-adblock-enabled t)
                    (egfx-browser-active-profile "default")
                    (egfx-browser-user-agent nil)
                    (egfx-browser-proxy nil))
                (let ((data (egfx-browser-settings)))
                  (should (equal egfx-browser-font-latin "PragmataPro"))
                  (should (equal egfx-browser-font-cjk "LXGW WenKai"))
                  (should (equal egfx-browser-font-mono-latin "PragmataPro"))
                  (should (equal egfx-browser-font-mono-cjk "LXGW WenKai Mono"))
                  (should (eq egfx-browser-font-override 'always))
                  (should (eq egfx-browser-color-scheme 'dark))
                  (should-not egfx-browser-dark-reader)
                  (should (eq egfx-browser-tab-style 'sidebar))
                  (should-not egfx-browser-adblock-enabled)
                  (should (equal egfx-browser-active-profile "work"))
                  (should (stringp egfx-browser-user-agent))
                  (should (equal egfx-browser-proxy "http://127.0.0.1:7890"))
                  (let ((font-row (cl-find "font-latin" (plist-get data :global)
                                           :key (lambda (x) (plist-get x :key)) :test #'equal)))
                    (should (eq (plist-get font-row :source) 'saved))))
                ;; `egfx-browser-settings-reset' restores startup baselines
                (should (> (egfx-browser-settings-reset) 0))
                (should (eq egfx-browser-color-scheme 'auto))
                (should (eq egfx-browser-dark-reader 'auto))
                (should-not egfx-browser-font-latin)
                (should (eq egfx-browser-tab-style 'compact))
                (should egfx-browser-adblock-enabled)
                (should (equal egfx-browser-active-profile "default")))
              ;; Simulated restart where user edited `init.el' (`tab-style' -> `popover'):
              ;; `init.el' edit wins for `tab-style', while untouched globals still restore!
              (let ((egfx-browser-profile-directory p3)
                    (egfx-browser-color-scheme 'auto)
                    (egfx-browser-dark-reader 'auto)
                    (egfx-browser-font-override 'manual)
                    (egfx-browser-font-latin nil)
                    (egfx-browser-font-cjk nil)
                    (egfx-browser-font-mono-latin nil)
                    (egfx-browser-font-mono-cjk nil)
                    (egfx-browser-tab-style 'popover)
                    (egfx-browser-adblock-enabled t)
                    (egfx-browser-active-profile "default")
                    (egfx-browser-user-agent nil)
                    (egfx-browser-proxy nil))
                (let ((data (egfx-browser-settings)))
                  (should (eq egfx-browser-tab-style 'popover))
                  (should (equal egfx-browser-font-latin "PragmataPro"))
                  (should (eq egfx-browser-color-scheme 'dark))
                  (let ((tab-row (cl-find "tab-style" (plist-get data :global)
                                          :key (lambda (x) (plist-get x :key)) :test #'equal)))
                    (should (eq (plist-get tab-row :source) 'init))))))
          (ignore-errors (delete-directory p2 t))
          (ignore-errors (delete-directory p3 t)))))
    ;; 2. `egfx-browser-persist-settings' nil keeps interactive globals session-only
    (let ((p-sess (make-temp-file "egfx-browser-test-sess-" t)))
      (unwind-protect
          (let ((egfx-browser-profile-directory p-sess)
                (egfx-browser-persist-settings nil)
                (egfx-browser-tab-style 'compact)
                (egfx-browser-font-latin nil))
            (egfx-browser-tab-style-set 'fixed)
            (egfx-browser-font-set "inter-pingfang")
            (let* ((data (egfx-browser-settings))
                   (tab-row (cl-find "tab-style" (plist-get data :global)
                                     :key (lambda (x) (plist-get x :key)) :test #'equal)))
              (should (eq (plist-get tab-row :source) 'session)))
            (let ((p-sess2 (make-temp-file "egfx-browser-test-sess2-" t)))
              (unwind-protect
                  (progn
                    (dolist (f (directory-files p-sess t "\\`browser\\.sqlite"))
                      (copy-file f (expand-file-name (file-name-nondirectory f) p-sess2) t))
                    (let ((egfx-browser-profile-directory p-sess2)
                          (egfx-browser-persist-settings t)
                          (egfx-browser-tab-style 'compact)
                          (egfx-browser-font-latin nil))
                      (egfx-browser-settings)
                      (should (eq egfx-browser-tab-style 'compact))
                      (should-not egfx-browser-font-latin)))
                (ignore-errors (delete-directory p-sess2 t)))))
        (ignore-errors (delete-directory p-sess t)))))
  ;; 3. Tier-2: `'never' font policy blocks per-site overrides, same-origin multi-tab
  ;;    live sync, three-state sources, `egfx-browser-reset-site', and `clear-data'
  (egfx-browser-test--with-profile
    (let ((egfx-browser-color-scheme 'dark)
          (egfx-browser-font-override 'manual)
          (egfx-browser-font-latin "PragmataPro")
          (egfx-browser-font-cjk "LXGW WenKai"))
      (let ((b1 (egfx-browser-open "https://sync.example/a"))
            (b2 (egfx-browser-open "https://sync.example/b"))
            (b3 (egfx-browser-open "https://other.example/c")))
        ;; Initially all inherit global policy
        (should (eq (plist-get (egfx-browser-state b1) :color-scheme-source) 'global))
        (should (eq (plist-get (egfx-browser-state b2) :color-scheme-source) 'global))
        (should (eq (plist-get (egfx-browser-state b1) :font-override-source) 'global))
        ;; Toggling color scheme, custom font, zoom, and adblock on b1 syncs sibling b2 live
        (with-current-buffer b1
          (should (eq (egfx-browser-color-scheme-toggle) 'light))
          (should (egfx-browser-font-toggle nil))
          (egfx-browser-zoom-in)
          (should (egfx-browser-adblock-toggle-site)))
        (let ((s1 (egfx-browser-state b1))
              (s2 (egfx-browser-state b2))
              (s3 (egfx-browser-state b3)))
          (should (eq (plist-get s1 :color-scheme) 'light))
          (should (eq (plist-get s1 :color-scheme-source) 'site))
          (should (eq (plist-get s2 :color-scheme) 'light))
          (should (eq (plist-get s2 :color-scheme-source) 'site))
          (should (eq (plist-get s3 :color-scheme) 'dark))
          (should (eq (plist-get s3 :color-scheme-source) 'global))
          (should (eq (plist-get s1 :font-override) t))
          (should (eq (plist-get s1 :font-override-source) 'site))
          (should (eq (plist-get s2 :font-override) t))
          (should (eq (plist-get s2 :font-override-source) 'site))
          (should-not (plist-get s3 :font-override))
          (should (< (abs (- (plist-get s2 :zoom) 1.1)) 0.01))
          (should (eq (plist-get s2 :zoom-override) t))
          (should (< (abs (- (plist-get s3 :zoom) 1.0)) 0.01)))
        ;; Global `egfx-browser-font-override' set to `never' overrides per-site `on'
        (let ((egfx-browser-font-override 'never))
          (should-not (plist-get (egfx-browser-state b1) :font-override))
          (with-current-buffer b1
            (should-error (egfx-browser-font-toggle nil) :type 'user-error)))
        ;; Settings inspector lists the overridden site
        (let* ((data (with-current-buffer b1 (egfx-browser-settings)))
               (site (cl-find "https://sync.example" (plist-get data :sites)
                              :key (lambda (x) (plist-get x :origin)) :test #'equal)))
          (should site)
          (should (eq (plist-get site :color-scheme) 'light))
          (should (eq (plist-get site :font-override) 'on))
          (should (eq (plist-get site :adblock-paused) t)))
        ;; `egfx-browser-reset-site' clears all overrides and live-syncs b1 + b2
        (with-current-buffer b1
          (should (egfx-browser-reset-site)))
        (let ((s1 (egfx-browser-state b1))
              (s2 (egfx-browser-state b2)))
          (should (eq (plist-get s1 :color-scheme) 'dark))
          (should (eq (plist-get s1 :color-scheme-source) 'global))
          (should (eq (plist-get s2 :color-scheme) 'dark))
          (should (eq (plist-get s2 :color-scheme-source) 'global))
          (should-not (plist-get s1 :font-override))
          (should-not (plist-get s2 :font-override))
          (should-not (plist-get s1 :adblock-site-allowed))
          (should (< (abs (- (plist-get s2 :zoom) 1.0)) 0.01)))
        ;; `egfx-browser-clear-data' with `(site-prefs)' clears color-scheme/font overrides across origins
        (with-current-buffer b1
          (egfx-browser-color-scheme-toggle)
          (egfx-browser-font-toggle nil))
        (with-current-buffer b3
          (egfx-browser-color-scheme-toggle))
        (let ((cleared (egfx-browser-clear-data '(site-prefs))))
          (should (= (plist-get cleared :site-prefs) 3)))
        (should (eq (plist-get (egfx-browser-state b1) :color-scheme-source) 'global))
        (should (eq (plist-get (egfx-browser-state b1) :font-override-source) 'global))
        (should (eq (plist-get (egfx-browser-state b3) :color-scheme-source) 'global))))))

(ert-deftest egfx-browser-test-color-scheme-host-redirect-and-cache-sync ()
  (egfx-browser-test--with-profile
    (let ((egfx-browser-color-scheme 'dark))
      (let* ((b1 (egfx-browser-open "https://forum.example/"))
             (b2 (egfx-browser-open "https://other.example/")))
        (should (eq (plist-get (egfx-browser-state b1) :color-scheme) 'dark))
        (should (eq (plist-get (egfx-browser-state b2) :color-scheme) 'dark))
        ;; Override forum.example to light; opening http://forum.example shares
        ;; the same host key so HTTP->HTTPS redirects mount in light immediately.
        (with-current-buffer b1
          (should (eq (egfx-browser-color-scheme-toggle) 'light)))
        (should (eq (plist-get (egfx-browser-state b1) :color-scheme-source) 'site))
        (let ((b-http (egfx-browser-open "http://forum.example/topic/1")))
          (should (eq (plist-get (egfx-browser-state b-http) :color-scheme) 'light))
          ;; Explicit non-standard port uses host:port key and stays dark.
          (let ((b-port (egfx-browser-open "http://forum.example:8080/")))
            (should (eq (plist-get (egfx-browser-state b-port) :color-scheme) 'dark))
            (kill-buffer b-port))
          (kill-buffer b-http))
        ;; Toggling `d' a second time returns to global polarity AND clears the
        ;; per-site override back to `global' (auto), leaving zero stale rows.
        (with-current-buffer b1
          (should (eq (egfx-browser-color-scheme-toggle) 'dark)))
        (should (eq (plist-get (egfx-browser-state b1) :color-scheme) 'dark))
        (should (eq (plist-get (egfx-browser-state b1) :color-scheme-source) 'global))
        (should-not (cl-find "https://forum.example"
                             (plist-get (egfx-browser-settings t) :sites)
                             :key (lambda (x) (plist-get x :origin)) :test #'equal))
        ;; Same for `a' (custom font): toggling twice under `manual' clears override.
        (with-current-buffer b1
          (should (egfx-browser-font-toggle nil))
          (should (eq (plist-get (egfx-browser-state b1) :font-override-source) 'site))
          (should-not (egfx-browser-font-toggle nil))
          (should (eq (plist-get (egfx-browser-state b1) :font-override-source) 'global)))
        ;; `*Browser Settings*' single-row keys (`d' clears scheme, `x' resets all)
        (with-current-buffer b1
          (should (eq (egfx-browser-color-scheme-toggle) 'light))
          (should (egfx-browser-font-toggle nil)))
        (egfx-browser-settings t)
        (with-current-buffer "*Browser Settings*"
          (goto-char (point-min))
          (should (search-forward "https://forum.example" nil t))
          (call-interactively (lookup-key (current-local-map) (kbd "d")))
          (should (eq (plist-get (egfx-browser-state b1) :color-scheme-source) 'global))
          (should (eq (plist-get (egfx-browser-state b1) :font-override-source) 'site))
          (goto-char (point-min))
          (should (search-forward "https://forum.example" nil t))
          (call-interactively (lookup-key (current-local-map) (kbd "x")))
          (should (eq (plist-get (egfx-browser-state b1) :font-override-source) 'global)))
        ;; Clearing site-prefs invalidates cached overrides coherently.
        (with-current-buffer b1
          (should (eq (egfx-browser-color-scheme-toggle) 'light)))
        (egfx-browser-clear-data '(site-prefs))
        (let ((b-http2 (egfx-browser-open "http://forum.example/topic/2")))
          (should (eq (plist-get (egfx-browser-state b-http2) :color-scheme) 'dark))
          (kill-buffer b-http2))
        (kill-buffer b1)
        (kill-buffer b2)))))

(ert-deftest egfx-browser-test-outdated-native-method-fallback ()
  "Unknown native methods degrade gracefully with a one-time outdated-module hint."
  (let ((egfx-browser--module-missing-methods nil)
        (egfx-browser--module-outdated-warned nil)
        (call-count 0)
        (messages nil))
    (cl-letf (((symbol-function 'egfx-live-p) (lambda (_) t))
              ((symbol-function 'egfx-browser--load-module) (lambda () t))
              ((symbol-function 'egfx-browser--native-available-p) (lambda () t))
              ((symbol-function 'egfx-browser--native-capabilities) (lambda () "find"))
              ((symbol-function 'message)
               (lambda (fmt &rest args)
                 (push (apply #'format fmt args) messages)))
              ((symbol-function 'egfx-native-call)
               (lambda (_cv method &rest _args)
                 (setq call-count (1+ call-count))
                 (cond
                  ((eq method 'set-color-scheme-policy)
                   (signal 'egfx-error
                           (list "Unknown egfx-webview method: set-color-scheme-policy")))
                  ((eq method 'explode)
                   (signal 'egfx-error (list "Surface closed")))
                  (t 'ok)))))
      (should-not (egfx-browser--module-outdated-p))
      ;; First unknown-method call degrades to nil and emits one actionable hint
      (should-not (egfx-browser--call 'dummy 'set-color-scheme-policy "dark" ""))
      (should (= call-count 1))
      (should (member 'set-color-scheme-policy egfx-browser--module-missing-methods))
      (should (egfx-browser--module-outdated-p))
      (should (= (length messages) 1))
      (should (string-match-p "C-u M-x egfx-install-native" (car messages)))
      ;; Repeat calls short-circuit without hitting C or spamming messages
      (should-not (egfx-browser--call 'dummy 'set-color-scheme-policy "light" ""))
      (should (= call-count 1))
      (should (= (length messages) 1))
      ;; Known methods continue working normally
      (should (eq (egfx-browser--call 'dummy 'set-color-scheme "dark") 'ok))
      (should (= call-count 2))
      ;; Genuine non-unknown `egfx-error' signals still propagate
      (should-error (egfx-browser--call 'dummy 'explode) :type 'egfx-error))))

(ert-deftest egfx-browser-test-defuddle-clip-tables-lazy-inject-and-reader ()
  "Verify lazy Defuddle/clip-engine injection, self-heal, tables, rich MD/Org & Reader."
  (egfx-browser-test--with-profile
    (egfx-browser-test--with-native-harness calls emit
      (let ((buf (egfx-browser-open "https://emacs-gfx.github.io/zh-cn/game-ecosystem/")))
        (with-current-buffer buf
          ;; 1. First clip call injects bundled `Defuddle' + `__egfxClipEngine' once.
          (setq calls nil)
          (let* ((req1 (egfx-browser-clip-markdown t))
                 (c1 (cl-find-if (lambda (c) (eq (nth 1 c) 'eval-js)) calls))
                 (js1 (nth 1 (nth 2 c1))))
            (should (integerp req1))
            (should (string-match-p "window\\.Defuddle" js1))
            (should (string-match-p "__egfxClipEngine" js1))
            (should (string-match-p "htmlToOrg" js1))
            (should (string-match-p "htmlToMarkdown" js1))
            ;; Pre-rendered rich Markdown payload (with tables, published date, links, code)
            (funcall emit buf
                     (list :type 'js-result :id req1 :ok t
                           :value (json-encode
                                   '((ok . t)
                                     (title . "游戏生态与 EGFX ARCADE")
                                     (url . "https://emacs-gfx.github.io/zh-cn/game-ecosystem/")
                                     (byline . "Emacs GFX")
                                     (published . "2026-12-08")
                                     (isSelection . :json-false)
                                     (markdown . "## 四层生态架构\n\n| 层级 | 核心包 |\n| --- | --- |\n| **L0** | `egfx` |")))))
            (let ((md (car kill-ring)))
              (should (string-match-p "^# 游戏生态与 EGFX ARCADE$" md))
              (should (string-match-p "^- Published: 2026-12-08$" md))
              (should (string-match-p "| 层级 | 核心包 |" md))
              (should (string-match-p "| \\*\\*L0\\*\\* | `egfx` |" md))))

          ;; 2. Second clip call on same page sends compact RPC without re-injecting bundle.
          (setq calls nil)
          (let* ((req2 (egfx-browser-clip-org t))
                 (c2 (cl-find-if (lambda (c) (eq (nth 1 c) 'eval-js)) calls))
                 (js2 (nth 1 (nth 2 c2))))
            (should (integerp req2))
            (should (< (length js2) 4096))
            (should (string-match-p "__EGFX_NEED_CLIP_ENGINE__" js2))
            ;; Simulate silent page reload returning sentinel -> auto self-heal re-injects once
            (setq calls nil)
            (funcall emit buf
                     (list :type 'js-result :id req2 :ok t
                           :value "__EGFX_NEED_CLIP_ENGINE__"))
            (let* ((c-heal (cl-find-if (lambda (c) (eq (nth 1 c) 'eval-js)) calls))
                   (req-heal (car (nth 2 c-heal)))
                   (js-heal (nth 1 (nth 2 c-heal))))
              (should c-heal)
              (should (string-match-p "window\\.Defuddle" js-heal))
              (funcall emit buf
                       (list :type 'js-result :id req-heal :ok t
                             :value (json-encode
                                     '((ok . t)
                                       (title . "游戏生态与 EGFX ARCADE")
                                       (url . "https://emacs-gfx.github.io/zh-cn/game-ecosystem/")
                                       (byline . "")
                                       (published . "2026-12-08")
                                       (isSelection . t)
                                       (org . "| 层级 | 核心包 |\n|---+---|\n| *L0* | ~egfx~ |")))))
              (let ((org (car kill-ring)))
                (should (string-match-p (regexp-quote ":PUBLISHED: 2026-12-08") org))
                (should (string-match-p
                         (regexp-quote "| 层级 | 核心包 |\n|---+---|\n| *L0* | ~egfx~ |")
                         org)))))

          ;; 3. Navigation resets injected flag so next page injects cleanly on demand.
          (funcall emit buf '(:type nav-changed
                              :url "https://emacs-gfx.github.io/zh-cn/egfx-browser/"
                              :loading t :progress 0.2 :can-back t :can-forward nil))
          (setq calls nil)
          (let* ((req3 (egfx-browser-reader-mode t))
                 (c3 (cl-find-if (lambda (c) (eq (nth 1 c) 'eval-js)) calls))
                 (js3 (nth 1 (nth 2 c3))))
            (should (integerp req3))
            (should (string-match-p "window\\.Defuddle" js3))
            ;; Structured Emacs Reader buffer renders aligned tables, callouts, dl, nested lists
            (funcall emit buf
                     (list :type 'js-result :id req3 :ok t
                           :value (json-encode
                                   '((active . :json-false)
                                     (title . "Reader Tables")
                                     (byline . "Ada")
                                     (published . "2026-12-09")
                                     (url . "https://emacs-gfx.github.io/zh-cn/egfx-browser/")
                                     (blocks . [((tag . "table")
                                                 (caption . "Layers")
                                                 (headerCount . 1)
                                                 (rows . [["层级" "Core"] ["L0" "egfx"]])
                                                 (links . []))
                                                ((tag . "callout")
                                                 (calloutType . "warning")
                                                 (title . "Warning")
                                                 (text . "Watch edge cases")
                                                 (links . []))
                                                ((tag . "dt") (text . "egfx-canvas") (links . []))
                                                ((tag . "dd") (text . "Mount view") (links . []))
                                                ((tag . "li") (depth . 1) (marker . "1.") (checkbox . "[x]")
                                                 (text . "Nested task") (links . []))
                                                ((tag . "hr") (text . "---") (links . []))])))))
            (let ((rbuf (get-buffer "*Browser Reader: Reader Tables*")))
              (should (buffer-live-p rbuf))
              (with-current-buffer rbuf
                (let ((txt (buffer-string)))
                  (should (string-match-p "Layers" txt))
                  (should (string-match-p (regexp-quote "| 层级 | Core |") txt))
                  (should (string-match-p (regexp-quote "|------+------|") txt))
                  (should (string-match-p "┃ Warning" txt))
                  (should (string-match-p "egfx-canvas" txt))
                  (should (string-match-p "    1\\. \\[x\\] Nested task" txt))))))

          ;; 4. Fallback `:blocks' table formatting escapes pipes in Markdown and Org
          (let ((req-fb (egfx-browser-clip-markdown t)))
            (funcall emit buf
                     (list :type 'js-result :id req-fb :ok t
                           :value (json-encode
                                   '((title . "Fallback Table")
                                     (url . "https://example.com/t")
                                     (blocks . [((tag . "table")
                                                 (caption . "Demo")
                                                 (headerCount . 1)
                                                 (rows . [["A" "B"] ["x | y" "z"]]))])))))
            (should (string-match-p
                     (regexp-quote "| A | B |\n| --- | --- |\n| x \\| y | z |")
                     (car kill-ring))))
          (let ((req-fbo (egfx-browser-clip-org t)))
            (funcall emit buf
                     (list :type 'js-result :id req-fbo :ok t
                           :value (json-encode
                                   '((title . "Fallback Table")
                                     (url . "https://example.com/t")
                                     (blocks . [((tag . "table")
                                                 (caption . "Demo")
                                                 (headerCount . 1)
                                                 (rows . [["A" "B"] ["x | y" "z"]]))])))))
            (should (string-match-p
                     (regexp-quote "#+CAPTION: Demo\n| A | B |\n|---+---|\n| x \\vert{} y | z |")
                     (car kill-ring)))))
        (kill-buffer buf)))))

(ert-deftest egfx-browser-test-chrome-theme-height-and-tab-reorder ()
  (egfx-browser-test--with-profile
    (let ((egfx-browser-chrome-theme 'chrome)
          (egfx-browser-header-height 44)
          (egfx-browser-tab-style 'compact))
      (let* ((pal-light (let ((egfx-browser-chrome-theme 'light))
                          (setq egfx-browser--chrome-palette-cache nil)
                          (egfx-browser--chrome-palette)))
             (pal-dark (let ((egfx-browser-chrome-theme 'dark))
                         (setq egfx-browser--chrome-palette-cache nil)
                         (egfx-browser--chrome-palette)))
             (hm-default (let ((egfx-browser-header-height nil))
                           (egfx-browser--header-metrics)))
             (hm-tall (egfx-browser--header-metrics)))
        (should (string= (plist-get pal-light :fg) "#1f1f1f"))
        (should (string= (plist-get pal-dark :fg) "#f1f3f4"))
        (should (> (plist-get hm-tall :box-v) (plist-get hm-default :box-v)))
        (should (>= (plist-get hm-tall :icon-h) (plist-get hm-default :icon-h))))
      (let ((b1 (egfx-browser-open "https://one.example/"))
            (b2 (egfx-browser-open "https://two.example/"))
            (b3 (egfx-browser-open "https://three.example/")))
        ;; Reorder via public commands and direct reorder helper
        (should (equal (egfx-browser--ordered-tabs) (list b1 b2 b3)))
        (with-current-buffer b3
          (should (egfx-browser-tab-move-left))
          (should (equal (egfx-browser--ordered-tabs) (list b1 b3 b2)))
          (should (egfx-browser-tab-move-left))
          (should (equal (egfx-browser--ordered-tabs) (list b3 b1 b2)))
          (should-not (egfx-browser-tab-move-left))
          (should (egfx-browser-tab-move-right))
          (should (equal (egfx-browser--ordered-tabs) (list b1 b3 b2))))
        ;; Pinned group boundary is preserved on reorder
        (with-current-buffer b1 (egfx-browser-toggle-pin))
        (should (equal (egfx-browser--ordered-tabs) (list b1 b3 b2)))
        (should (egfx-browser--tab-reorder b2 b1 nil))
        (should (equal (egfx-browser--ordered-tabs) (list b1 b2 b3)))
        ;; Session save preserves visual tab order
        (should (= (egfx-browser-session-save "ordered") 3))
        (let ((saved (egfx-browser--store-session-load "ordered")))
          (should (equal (mapcar (lambda (e) (plist-get e :url)) saved)
                         '("https://one.example/"
                           "https://two.example/"
                           "https://three.example/"))))
        ;; Header line tags visible tab pills with buffer identity for mouse dragging
        (with-current-buffer b3
          (let* ((hl (egfx-browser-test--header-line))
                 (p2 (string-match "two\\." hl))
                 (p3 (string-match "three" hl)))
            (should (eq (get-text-property p2 'egfx-browser-tab-buffer hl) b2))
            (should (eq (get-text-property p3 'egfx-browser-tab-buffer hl) b3))))))))

(ert-deftest egfx-browser-test-local-file-urls-and-open-file ()
  (egfx-browser-test--with-profile
    (let* ((tmp (make-temp-file "egfx-file-test-" t))
           (doc (expand-file-name "my notes #1 (中文).html" tmp)))
      (unwind-protect
          (progn
            (with-temp-file doc (insert "<h1>Local Doc</h1>"))
            ;; POSIX path with spaces, `#', and UTF-8 bytes
            (let ((u (egfx-browser--file-to-url doc)))
              (should (string-prefix-p "file:///" u))
              (should (string-match-p "my%20notes%20%231" u))
              (should (string-match-p "%E4%B8%AD%E6%96%87" u))
              (should (equal (egfx-browser--short-host (concat u "#sec"))
                             "my notes #1 (中文).html")))
            ;; Windows drive path & malformed file://C:\... normalization
            (should (equal (egfx-browser--normalize-target "F:\\App\\my doc #2.pdf")
                           "file:///F:/App/my%20doc%20%232.pdf"))
            (should (equal (egfx-browser--normalize-target "file://C:\\Users\\demo\\a.html")
                           "file:///C:/Users/demo/a.html"))
            ;; Relative existing regular file opens as file://, while directories do not hijack searches
            (let ((default-directory tmp))
              (should (string-prefix-p "file:///"
                                       (egfx-browser--normalize-target "my notes #1 (中文).html")))
              (make-directory (expand-file-name "subdocs" tmp))
              (should (string-match-p "\\`https://duckduckgo\\.com/\\?q=subdocs\\'"
                                      (egfx-browser--normalize-target "subdocs"))))
            ;; Public `egfx-browser-open-file' command
            (let ((buf (egfx-browser-open-file doc)))
              (should (buffer-live-p buf))
              (should (string-prefix-p "file:///" (plist-get (egfx-browser-state buf) :url)))
              (should (string-match-p "my notes #1" (buffer-name buf)))))
        (ignore-errors (delete-directory tmp t))))))

(ert-deftest egfx-browser-test-custom-import-directories-and-firefox-portable ()
  (skip-unless (and (fboundp 'sqlite-available-p) (sqlite-available-p)))
  (egfx-browser-test--with-profile
    (let* ((tmp (make-temp-file "egfx-ff-portable-" t))
           ;; Scoop-style direct profile directory (cookies.sqlite & places.sqlite directly in root)
           (ff-prof (expand-file-name "persist/firefox/profile" tmp))
           (ck-db (expand-file-name "cookies.sqlite" ff-prof))
           (pl-db (expand-file-name "places.sqlite" ff-prof)))
      (unwind-protect
          (progn
            (make-directory ff-prof t)
            (let ((db (sqlite-open ck-db)))
              (sqlite-execute db "CREATE TABLE moz_cookies (host TEXT, name TEXT, value TEXT, path TEXT, expiry INTEGER, isSecure INTEGER, isHttpOnly INTEGER, sameSite INTEGER)")
              (sqlite-execute db "INSERT INTO moz_cookies VALUES ('.reddit.com', 'reddit_session', 'abc123', '/', 4102444800, 1, 1, 1)")
              (sqlite-close db))
            (let ((db (sqlite-open pl-db)))
              (sqlite-execute db "CREATE TABLE moz_places (id INTEGER PRIMARY KEY, url TEXT, title TEXT)")
              (sqlite-execute db "CREATE TABLE moz_bookmarks (id INTEGER PRIMARY KEY, type INTEGER, fk INTEGER, parent INTEGER, title TEXT)")
              (sqlite-execute db "INSERT INTO moz_bookmarks VALUES (1, 2, NULL, 0, 'Emacs')")
              (sqlite-execute db "INSERT INTO moz_places VALUES (10, 'https://emacs-gfx.github.io/', 'Emacs GFX')")
              (sqlite-execute db "INSERT INTO moz_bookmarks VALUES (2, 1, 10, 1, 'Emacs GFX')")
              (sqlite-close db))
            (let ((egfx-browser-import-browser-directories `((firefox . ,ff-prof)))
                  (egfx-browser-cookie-import-browser 'auto)
                  (egfx-browser-cookie-import-profile "Default")
                  (sent-calls nil))
              ;; Configured custom directory takes priority in `auto' detection & resolves direct profile
              (let ((spec (egfx-browser--import-browser-spec 'auto)))
                (should (eq (car spec) 'firefox))
                (should (equal (plist-get (cdr spec) :root) ff-prof)))
              (let ((profs (egfx-browser--import-list-profiles 'firefox nil)))
                (should (assoc "." profs)))
              (egfx-browser-test--with-native-harness _calls _emit
                (cl-letf (((symbol-function 'egfx-browser--call)
                           (lambda (_cv op &rest args)
                             (when (eq op 'set-cookies) (push args sent-calls))
                             t)))
                  (let ((buf (egfx-browser-open "https://www.reddit.com/")))
                    (with-current-buffer buf
                      (let ((res (egfx-browser-import-site-cookies 'auto "Default")))
                        (should (plist-get res :ok))
                        (should (= (plist-get res :count) 1))
                        (should (string-match-p "reddit_session" (nth 1 (car sent-calls)))))))))
              ;; Firefox bookmarks import from `places.sqlite'
              (should (= (egfx-browser-import-browser-bookmarks 'firefox "Default") 1))
              (should (cl-find "https://emacs-gfx.github.io/"
                               (egfx-browser-bookmark-list "emacs-gfx")
                               :key (lambda (bm) (plist-get bm :url))
                               :test #'equal))))
        (ignore-errors (delete-directory tmp t))))))

(ert-deftest egfx-browser-test-userscript-wildcard-header-parsing ()
  (let* ((tmp (make-temp-file "egfx-us-" t))
         (js-file (expand-file-name "demo.user.js" tmp))
         (css-file (expand-file-name "demo.user.css" tmp)))
    (unwind-protect
        (progn
          (with-temp-file js-file
            (insert "// ==UserScript==\n"
                    "// @name Wildcard Demo\n"
                    "// @match https://*.github.com/*\n"
                    "// @exclude https://gist.github.com/*\n"
                    "// @run-at document-start\n"
                    "// ==/UserScript==\n"
                    "console.log('ok');\n"))
          (with-temp-file css-file
            (insert "/* @name Clean CSS */\n"
                    "/* @match *://*.example.com/* */\n"
                    "body { margin: 0; }\n"))
          (let ((js (egfx-browser--parse-user-file js-file 'script))
                (css (egfx-browser--parse-user-file css-file 'style)))
            (should (equal (plist-get js :name) "Wildcard Demo"))
            (should (equal (plist-get js :match) '("https://*.github.com/*")))
            (should (equal (plist-get js :exclude) '("https://gist.github.com/*")))
            (should (eq (plist-get js :run-at) 'document-start))
            (should (egfx-browser--entry-matches-url-p js "https://docs.github.com/en"))
            (should-not (egfx-browser--entry-matches-url-p js "https://gist.github.com/a"))
            (should (equal (plist-get css :match) '("*://*.example.com/*")))
            (should (egfx-browser--entry-matches-url-p css "https://sub.example.com/x"))))
      (ignore-errors (delete-directory tmp t)))))

(ert-deftest egfx-browser-test-startup-session-restore-prompt ()
  (egfx-browser-test--with-profile
    (let ((b1 (egfx-browser-open "https://alpha.example/"))
          (b2 (egfx-browser-open "https://beta.example/")))
      (should (= (egfx-browser-session-save "default") 2))
      (kill-buffer b1)
      (kill-buffer b2))
    (should (null (egfx-browser--all-buffers)))
    ;; 1. `ask' mode: opening first page via ANY entry point (e.g. bookmark/URL)
    ;;    triggers the non-blocking top-right toast once without blocking.
    (let ((noninteractive nil)
          (egfx-browser-restore-session-on-startup 'ask)
          (egfx-browser--startup-session-checked nil)
          (egfx-browser--startup-session-toast-delay nil)
          (toast-calls nil))
      (cl-letf (((symbol-function 'egfx-browser--popup-show-session-toast)
                 (lambda (count restore-fn &optional anchor _timeout)
                   (push (list count restore-fn anchor) toast-calls)
                   nil)))
        (let* ((first (egfx-browser-open "https://alpha.example/"))
               (second (egfx-browser-open "https://gamma.example/")))
          (should (= (length toast-calls) 1))
          (should (= (nth 0 (car toast-calls)) 2))
          (should egfx-browser--startup-session-checked)
          ;; Clicking Restore restores remaining saved tabs lazily in background
          ;; without duplicating the already-open URL or clobbering existing tabs.
          (funcall (nth 1 (car toast-calls)))
          (let ((urls (mapcar (lambda (b) (plist-get (egfx-browser-state b) :url))
                              (egfx-browser--ordered-tabs))))
            (should (member "https://alpha.example/" urls))
            (should (member "https://beta.example/" urls))
            (should (member "https://gamma.example/" urls))
            (should (= (length urls) 3)))
          (mapc #'kill-buffer (copy-sequence (egfx-browser--all-buffers)))
          (ignore first second))))
    ;; 2. Toast buffer renders title, count, and clickable Restore/Dismiss/× controls
    (let* ((clicked nil)
           (rendered (egfx-browser--session-toast-render
                      2 (lambda () (setq clicked t)) 38))
           (tbuf (car rendered)))
      (should (buffer-live-p tbuf))
      (with-current-buffer tbuf
        (let ((txt (buffer-string)))
          (should (string-match-p "Restore previous session\\?" txt))
          (should (string-match-p "2 saved tabs" txt))
          (should (string-match-p "Restore" txt))
          (should (string-match-p "Dismiss" txt)))
        (goto-char (point-min))
        (forward-line 2)
        (should (search-forward " Restore " nil t))
        (let* ((rpos (1- (point)))
               (rface (get-text-property rpos 'face))
               (rmface (get-text-property rpos 'mouse-face))
               (km (get-text-property rpos 'keymap))
               (fn (and km (lookup-key km [mouse-1]))))
          (should-not (plist-get rface :underline))
          (should-not (plist-get rmface :underline))
          (should-not (equal (plist-get rface :background)
                             (plist-get rmface :background)))
          (should (search-forward " Dismiss " nil t))
          (let* ((dpos (1- (point)))
                 (dface (get-text-property dpos 'face))
                 (dmface (get-text-property dpos 'mouse-face)))
            (should-not (plist-get dface :underline))
            (should-not (plist-get dmface :underline))
            (should-not (equal (plist-get dface :background)
                               (plist-get dmface :background))))
          (should (functionp fn))
          (let ((tooltip-help-message "Keep browsing without restoring previous session")
                (help-cleared nil))
            (let ((show-help-function (lambda (m) (when (null m) (setq help-cleared t)))))
              (funcall fn nil)
              (should (null tooltip-help-message))
              (should help-cleared)))
          (should clicked)))
      (kill-buffer tbuf))
    ;; 2b. Pastel dark-theme accents (e.g. `#fff59d') and light palettes both
    ;;     highlight upward on hover without underlining or dimming backwards.
    (let* ((pastel-pal '(:dark t :toolbar-bg "#192024" :fg "#ffffff"
                         :fg-muted "#cccdce" :accent "#fff59d"))
           (pri-d (egfx-browser--button-pill-colors pastel-pal 'primary))
           (sec-d (egfx-browser--button-pill-colors pastel-pal 'secondary))
           (light-pal '(:dark nil :toolbar-bg "#dee3ec" :fg "#1f1f1f"
                        :fg-muted "#3c4043" :accent "#1a73e8"))
           (pri-l (egfx-browser--button-pill-colors light-pal 'primary))
           (sec-l (egfx-browser--button-pill-colors light-pal 'secondary)))
      (should (> (egfx-browser--color-luminance (plist-get pri-d :hover-bg))
                 (+ (egfx-browser--color-luminance (plist-get pri-d :bg)) 0.10)))
      (should (> (egfx-browser--color-luminance (plist-get sec-d :hover-bg))
                 (+ (egfx-browser--color-luminance (plist-get sec-d :bg)) 0.08)))
      (should (> (egfx-browser--color-luminance (plist-get pri-l :hover-bg))
                 (egfx-browser--color-luminance (plist-get pri-l :bg))))
      (should (< (egfx-browser--color-luminance (plist-get sec-l :hover-bg))
                 (egfx-browser--color-luminance (plist-get sec-l :bg)))))
    ;; 3. `auto' mode via `egfx-browser--maybe-restore-startup-session' restores immediately
    (let ((noninteractive nil)
          (egfx-browser-restore-session-on-startup 'auto)
          (egfx-browser--startup-session-checked nil))
      (let ((restored (egfx-browser--maybe-restore-startup-session nil)))
        (should (= (length restored) 2))
        (should (equal (mapcar (lambda (b) (plist-get (egfx-browser-state b) :url)) restored)
                       '("https://alpha.example/" "https://beta.example/")))
        (mapc #'kill-buffer restored)))
    ;; 4. `auto' mode when first tab opens via bookmark/direct open restores siblings lazily
    (let ((noninteractive nil)
          (egfx-browser-restore-session-on-startup 'auto)
          (egfx-browser--startup-session-checked nil))
      (let ((bm-tab (egfx-browser-open "https://bookmark.example/")))
        (should (buffer-live-p bm-tab))
        (let ((urls (mapcar (lambda (b) (plist-get (egfx-browser-state b) :url))
                            (egfx-browser--ordered-tabs))))
          (should (= (length urls) 3))
          (should (member "https://alpha.example/" urls))
          (should (member "https://beta.example/" urls))
          (should (member "https://bookmark.example/" urls)))
        (mapc #'kill-buffer (copy-sequence (egfx-browser--all-buffers)))))
    ;; 5. Manual `egfx-browser-session-restore' as first action suppresses startup toast
    (let ((noninteractive nil)
          (egfx-browser-restore-session-on-startup 'ask)
          (egfx-browser--startup-session-checked nil)
          (egfx-browser--startup-session-toast-delay nil)
          (toast-shown nil))
      (cl-letf (((symbol-function 'egfx-browser--popup-show-session-toast)
                 (lambda (&rest _) (setq toast-shown t) nil)))
        (let ((restored (egfx-browser-session-restore "default")))
          (should (= (length restored) 2))
          (should-not toast-shown)
          (should egfx-browser--startup-session-checked)
          (mapc #'kill-buffer restored))))
    ;; 6. `nil' mode: disabled
    (let ((noninteractive nil)
          (egfx-browser-restore-session-on-startup nil)
          (egfx-browser--startup-session-checked nil)
          (egfx-browser--startup-session-toast-delay nil)
          (toast-shown nil))
      (cl-letf (((symbol-function 'egfx-browser--popup-show-session-toast)
                 (lambda (&rest _) (setq toast-shown t) nil)))
        (let ((b (egfx-browser-open "https://disabled.example/")))
          (should-not toast-shown)
          (kill-buffer b))))))

(ert-deftest egfx-browser-test-vimium-keymap-style-and-commands ()
  (egfx-browser-test--with-profile
    (unwind-protect
        (progn
          ;; Default style stays Emacs-first
          (should (eq egfx-browser-keymap-style 'default))
          ;; Strict 1:1 mirror invariant for `egfx-browser-vimium-menu'
          (should (commandp #'egfx-browser-vimium-menu))
          (should (get 'egfx-browser-vimium-menu 'transient--layout))
          (customize-set-variable 'egfx-browser-keymap-style 'vimium)
          (let ((checked 0))
            (cl-labels ((plist-with-key-cmd (obj)
                          (and (consp obj)
                               (keywordp (car obj))
                               (plist-get obj :key)
                               (plist-get obj :command)))
                        (walk-layout (node)
                          (cond
                           ((vectorp node)
                            (let ((setup-fn
                                   (cl-loop for el across node
                                            when (and (consp el) (keywordp (car el))
                                                      (functionp (plist-get el :setup-children)))
                                            return (plist-get el :setup-children))))
                              (if setup-fn
                                  (mapc #'walk-layout (funcall setup-fn nil))
                                (mapc #'walk-layout node))))
                           ((plist-with-key-cmd node)
                            (let ((k (plist-get node :key))
                                  (cmd (plist-get node :command)))
                              (cl-incf checked)
                              (should (eq (lookup-key egfx-browser-vimium-mode-map (kbd k)) cmd))
                              (should (eq (lookup-key egfx-browser-mode-map (kbd k)) cmd))))
                           ((and (consp node) (plist-with-key-cmd (cdr node)))
                            (let ((k (plist-get (cdr node) :key))
                                  (cmd (plist-get (cdr node) :command)))
                              (cl-incf checked)
                              (should (eq (lookup-key egfx-browser-vimium-mode-map (kbd k)) cmd))
                              (should (eq (lookup-key egfx-browser-mode-map (kbd k)) cmd))))
                           ((consp node) (mapc #'walk-layout node)))))
              (walk-layout (get 'egfx-browser-vimium-menu 'transient--layout)))
            (should (>= checked 40)))
          (customize-set-variable 'egfx-browser-keymap-style 'default)
          ;; Bare ESC must remain unbound for native focus release
          (should-not (lookup-key egfx-browser-vimium-mode-map (kbd "<escape>")))
          ;; Core official Vimium bindings
          (should (eq (lookup-key egfx-browser-vimium-mode-map (kbd "h")) #'egfx-browser-scroll-left))
          (should (eq (lookup-key egfx-browser-vimium-mode-map (kbd "j")) #'egfx-browser-scroll-down))
          (should (eq (lookup-key egfx-browser-vimium-mode-map (kbd "k")) #'egfx-browser-scroll-up))
          (should (eq (lookup-key egfx-browser-vimium-mode-map (kbd "l")) #'egfx-browser-scroll-right))
          (should (eq (lookup-key egfx-browser-vimium-mode-map (kbd "d")) #'egfx-browser-scroll-half-page-down))
          (should (eq (lookup-key egfx-browser-vimium-mode-map (kbd "u")) #'egfx-browser-scroll-half-page-up))
          (should (eq (lookup-key egfx-browser-vimium-mode-map (kbd "g g")) #'egfx-browser-scroll-top))
          (should (eq (lookup-key egfx-browser-vimium-mode-map (kbd "G")) #'egfx-browser-scroll-bottom))
          (should (eq (lookup-key egfx-browser-vimium-mode-map (kbd "H")) #'egfx-browser-back))
          (should (eq (lookup-key egfx-browser-vimium-mode-map (kbd "L")) #'egfx-browser-forward))
          (should (eq (lookup-key egfx-browser-vimium-mode-map (kbd "J")) #'egfx-browser-tab-previous))
          (should (eq (lookup-key egfx-browser-vimium-mode-map (kbd "K")) #'egfx-browser-tab-next))
          (should (eq (lookup-key egfx-browser-vimium-mode-map (kbd "g T")) #'egfx-browser-tab-previous))
          (should (eq (lookup-key egfx-browser-vimium-mode-map (kbd "g t")) #'egfx-browser-tab-next))
          (should (commandp (lookup-key egfx-browser-vimium-mode-map (kbd "g 0"))))
          (should (commandp (lookup-key egfx-browser-vimium-mode-map (kbd "g $"))))
          (should (eq (lookup-key egfx-browser-vimium-mode-map (kbd "^")) #'egfx-browser-tab-previous-visited))
          (should (eq (lookup-key egfx-browser-vimium-mode-map (kbd "x")) #'egfx-browser-close))
          (should (eq (lookup-key egfx-browser-vimium-mode-map (kbd "X")) #'egfx-browser-undo-close))
          (should (eq (lookup-key egfx-browser-vimium-mode-map (kbd "r")) #'egfx-browser-reload))
          (should (eq (lookup-key egfx-browser-vimium-mode-map (kbd "o")) #'egfx-browser-goto))
          (should (eq (lookup-key egfx-browser-vimium-mode-map (kbd "O")) #'egfx-browser-open))
          (should (eq (lookup-key egfx-browser-vimium-mode-map (kbd "b")) #'egfx-browser-bookmarks))
          (should (eq (lookup-key egfx-browser-vimium-mode-map (kbd "T")) #'egfx-browser-switch-tab))
          (should (eq (lookup-key egfx-browser-vimium-mode-map (kbd "f")) #'egfx-browser-hint-follow))
          (should (eq (lookup-key egfx-browser-vimium-mode-map (kbd "F")) #'egfx-browser-hint-follow-background))
          (should (eq (lookup-key egfx-browser-vimium-mode-map (kbd "i")) #'egfx-browser-toggle-passthrough))
          (should (eq (lookup-key egfx-browser-vimium-mode-map (kbd "g i")) #'egfx-browser-focus-input))
          (should (eq (lookup-key egfx-browser-vimium-mode-map (kbd "g u")) #'egfx-browser-url-up))
          (should (eq (lookup-key egfx-browser-vimium-mode-map (kbd "g U")) #'egfx-browser-url-root))
          (should (eq (lookup-key egfx-browser-vimium-mode-map (kbd "g e")) #'egfx-browser-edit-url))
          (should (eq (lookup-key egfx-browser-vimium-mode-map (kbd "g s")) #'egfx-browser-view-source))
          (should (eq (lookup-key egfx-browser-vimium-mode-map (kbd "y y")) #'egfx-browser-copy-url))
          (should (eq (lookup-key egfx-browser-vimium-mode-map (kbd "y t")) #'egfx-browser-duplicate))
          (should (eq (lookup-key egfx-browser-vimium-mode-map (kbd "n")) #'egfx-browser-find-next))
          (should (eq (lookup-key egfx-browser-vimium-mode-map (kbd "N")) #'egfx-browser-find-previous))
          (should (eq (lookup-key egfx-browser-vimium-mode-map (kbd "< <")) #'egfx-browser-tab-move-left))
          (should (eq (lookup-key egfx-browser-vimium-mode-map (kbd "> >")) #'egfx-browser-tab-move-right))
          ;; Live switching via `customize-set-variable' updates live tabs & sidebar
          (let ((b1 (egfx-browser-open "https://github.com/emacs-gfx/egfx-browser/issues/20?tab=1#top"))
                (b2 (egfx-browser-open "https://example.org:8080/a/b/c")))
            (with-current-buffer b1
              (should (eq (current-local-map) egfx-browser-mode-map))
              (should (eq (keymap-parent egfx-browser-mode-map) egfx-browser-default-mode-map)))
            (customize-set-variable 'egfx-browser-keymap-style 'vimium)
            (with-current-buffer b1
              (should (eq (current-local-map) egfx-browser-mode-map))
              (should (eq (keymap-parent egfx-browser-mode-map) egfx-browser-vimium-mode-map))
              (should (eq (lookup-key (current-local-map) (kbd "H")) #'egfx-browser-back)))
            (should (eq (keymap-parent egfx-browser-tabs-mode-map)
                        egfx-browser-mode-map))
            ;; `?' dispatches to `egfx-browser-vimium-menu' in `vimium' style
            (let ((opened-prefix nil))
              (cl-letf (((symbol-function 'egfx-browser--menu-setup)
                         (lambda (prefix) (setq opened-prefix prefix))))
                (egfx-browser-menu)
                (should (eq opened-prefix 'egfx-browser-vimium-menu))))
            ;; `gu' (URL up) and `gU' (URL root) step cleanly up the hierarchy
            (with-current-buffer b1
              (should (equal (egfx-browser-url-up)
                             "https://github.com/emacs-gfx/egfx-browser/issues/20?tab=1"))
              (should (equal (egfx-browser-url-up)
                             "https://github.com/emacs-gfx/egfx-browser/issues/20"))
              (should (equal (egfx-browser-url-up)
                             "https://github.com/emacs-gfx/egfx-browser/issues"))
              (should (equal (egfx-browser-url-root) "https://github.com/"))
              (should-not (egfx-browser-url-up))
              (should-not (egfx-browser-url-root)))
            (with-current-buffer b2
              (should (equal (egfx-browser-url-up) "https://example.org:8080/a/b"))
              (should (equal (egfx-browser-url-root) "https://example.org:8080/"))
              ;; Half-page scroll commands execute cleanly
              (should (egfx-browser-scroll-half-page-down))
              (should (egfx-browser-scroll-half-page-up)))
            ;; `^' switches back to the previously visited browser tab
            (switch-to-buffer b1)
            (switch-to-buffer b2)
            (should (eq (egfx-browser-tab-previous-visited) b1))
            (should (eq (current-buffer) b1))
            (kill-buffer b1)
            (kill-buffer b2)))
      (customize-set-variable 'egfx-browser-keymap-style 'default))))

(ert-deftest egfx-browser-test-clear-data-native-status-and-proxy-partitions ()
  (egfx-browser-test--with-profile
    ;; 1. SQLite-only scope reports `not-requested' for native WebView clearing
    (let ((res (egfx-browser-clear-data '(history) 'all)))
      (should-not (plist-get res :native-cleared))
      (should (eq (plist-get res :native-status) 'not-requested)))
    ;; 2. Requesting cookies with no open non-private tab reports `no-live-view'
    (let ((res (egfx-browser-clear-data '(cookies) 'all)))
      (should-not (plist-get res :native-cleared))
      (should (eq (plist-get res :native-status) 'no-live-view)))
    ;; 3. Trailing-slash profile dir matches, and native failure reports `failed'
    (let ((b1 (egfx-browser-open "https://clear-a.example/"))
          (calls nil))
      (with-current-buffer b1
        (setq egfx-browser--profile-dir
              (file-name-as-directory egfx-browser--profile-dir)))
      (cl-letf (((symbol-function 'egfx-browser--call)
                 (lambda (canvas method &rest args)
                   (when (eq method 'clear-data)
                     (push (list canvas args) calls)
                     nil))))
        (let ((res (with-current-buffer b1
                     (egfx-browser-clear-data '(cookies cache storage) 'all))))
          (should (= (length calls) 1))
          (should-not (plist-get res :native-cleared))
          (should (eq (plist-get res :native-status) 'failed))))
      ;; 4. Distinct proxy partitions in the same profile are each cleared once,
      ;;    and a failing first buffer falls back to the next live buffer in its partition.
      (let* ((b1-dup (egfx-browser-open "https://clear-a2.example/"))
             (egfx-browser-proxy "http://127.0.0.1:7890")
             (b2 (egfx-browser-open "https://clear-b.example/"))
             (c1 (buffer-local-value 'egfx-browser--canvas b1))
             (c1-dup (buffer-local-value 'egfx-browser--canvas b1-dup))
             (c2 (buffer-local-value 'egfx-browser--canvas b2))
             (hit-canvases nil))
        (cl-letf (((symbol-function 'egfx-browser--call)
                   (lambda (canvas method &rest _args)
                     (when (eq method 'clear-data)
                       (push canvas hit-canvases)
                       ;; Simulate b1 failing so b1-dup must handle the direct partition
                       (not (eq canvas c1))))))
          (let ((res (with-current-buffer b1
                       (egfx-browser-clear-data 'all nil))))
            (should (plist-get res :native-cleared))
            (should (eq (plist-get res :native-status) 'ok))
            (should (memq c1 hit-canvases))
            (should (memq c1-dup hit-canvases))
            (should (memq c2 hit-canvases))
            (should (= (length hit-canvases) 3))))
        (kill-buffer b2)
        (kill-buffer b1-dup))
      (kill-buffer b1))))

(ert-deftest egfx-browser-test-clear-site-data-and-forget-site ()
  (egfx-browser-test--with-profile
    (egfx-browser-test--with-native-harness calls emit
      (let ((b-www (egfx-browser-open "https://www.alpha.example/a"))
            (b-sub (egfx-browser-open "https://sub.alpha.example/b"))
            (b-evil (egfx-browser-open "https://evil-alpha.example/c"))
            (b-q (egfx-browser-open "https://beta.example/d?next=https://alpha.example/")))
        (with-current-buffer b-www
          (egfx-browser-zoom-in)
          (egfx-browser-color-scheme-toggle)
          (egfx-browser-adblock-toggle-site)
          (egfx-browser--store-permission-set "https://www.alpha.example" "camera" 'allow))
        (with-current-buffer b-evil
          (egfx-browser-zoom-in)
          (egfx-browser-adblock-toggle-site)
          (egfx-browser--store-permission-set "https://evil-alpha.example" "camera" 'allow))
        ;; 1. `egfx-browser-clear-site-data' clears only website data for root domain `alpha.example',
        ;;    preserving history and browser-side overrides.
        (setq calls nil)
        (let ((res (with-current-buffer b-www
                     (egfx-browser-clear-site-data))))
          (should (equal (plist-get res :domain) "alpha.example"))
          (should (equal (plist-get res :origin) "https://www.alpha.example"))
          (should (plist-get res :native-cleared))
          (should (eq (plist-get res :native-status) 'ok))
          (let ((c (cl-find-if (lambda (x) (eq (nth 1 x) 'clear-site-data)) calls)))
            (should c)
            (should (equal (nth 1 (nth 2 c)) "https://www.alpha.example"))
            (should (equal (nth 2 (nth 2 c)) "alpha.example"))
            (should (equal (nth 3 (nth 2 c)) "all"))
            (funcall emit b-www (list :type 'site-data-cleared :id (nth 0 (nth 2 c)) :ok t :error "")))
          ;; History and overrides untouched by clear-site-data
          (should (= (length (egfx-browser-history-list)) 4))
          (should (plist-get (egfx-browser-state b-www) :adblock-site-allowed)))
        ;; 2. `egfx-browser-forget-site' clears native data + strict domain history + all site overrides
        ;;    while leaving `evil-alpha.example' and `beta.example?next=https://alpha.example/' intact.
        (setq calls nil)
        (let ((res (with-current-buffer b-www
                     (egfx-browser-forget-site))))
          (should (equal (plist-get res :domain) "alpha.example"))
          (should (= (plist-get res :history) 2))
          (should (>= (plist-get res :site-overrides) 1))
          (should (= (plist-get res :adblock) 1))
          (should (plist-get res :native-cleared))
          (let ((c (cl-find-if (lambda (x) (eq (nth 1 x) 'clear-site-data)) calls)))
            (should c)
            (should (equal (nth 2 (nth 2 c)) "alpha.example"))
            (funcall emit b-www (list :type 'site-data-cleared :id (nth 0 (nth 2 c)) :ok t :error "")))
          ;; Strict domain boundary: evil-alpha.example and query-param URL survive
          (let ((urls (mapcar (lambda (h) (plist-get h :url)) (egfx-browser-history-list))))
            (should (= (length urls) 2))
            (should (member "https://evil-alpha.example/c" urls))
            (should (member "https://beta.example/d?next=https://alpha.example/" urls)))
          ;; alpha.example overrides cleared; evil-alpha.example overrides preserved
          (should (= (plist-get (egfx-browser-state b-www) :zoom) 1.0))
          (should-not (plist-get (egfx-browser-state b-www) :adblock-site-allowed))
          (should (plist-get (egfx-browser-state b-evil) :adblock-site-allowed))
          (let ((perms (egfx-browser-permissions)))
            (should (= (length perms) 1))
            (should (equal (caar (car perms)) "https://evil-alpha.example"))))
        ;; 3. `*Browser History*' binds `F' to `egfx-browser-history-forget-site-at-point'
        (should (eq (lookup-key egfx-browser-history-mode-map (kbd "F"))
                    #'egfx-browser-history-forget-site-at-point))
        (let ((hbuf (egfx-browser-history t)))
          (with-current-buffer hbuf
            (goto-char (point-min))
            (while (and (not (eobp))
                        (not (string-match-p "evil-alpha\\.example"
                                             (or (tabulated-list-get-id) ""))))
              (forward-line 1))
            (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
              (egfx-browser-history-forget-site-at-point))))
        (let ((urls (mapcar (lambda (h) (plist-get h :url)) (egfx-browser-history-list))))
          (should (equal urls '("https://beta.example/d?next=https://alpha.example/"))))
        ;; 4. Private tab `clear-site-data' targets only its own ephemeral canvas
        (let* ((priv (egfx-browser-open-private "https://secret.example/login"))
               (pcv (buffer-local-value 'egfx-browser--canvas priv)))
          (setq calls nil)
          (with-current-buffer priv
            (let ((res (egfx-browser-clear-site-data)))
              (should (plist-get res :native-cleared))
              (let ((sc (cl-remove-if-not (lambda (x) (eq (nth 1 x) 'clear-site-data)) calls)))
                (should (= (length sc) 1))
                (should (eq (car (car sc)) pcv)))))
          (kill-buffer priv))
        (kill-buffer b-www)
        (kill-buffer b-sub)
        (kill-buffer b-evil)
        (kill-buffer b-q))
      ;; 5. No open non-private tab reports `no-live-view'
      (let ((res (egfx-browser-clear-site-data "orphan.example")))
        (should-not (plist-get res :native-cleared))
        (should (eq (plist-get res :native-status) 'no-live-view))))))

(ert-deftest egfx-browser-test-native-cookies-inspector-and-profile-delete-store ()
  (egfx-browser-test--with-profile
    (egfx-browser-test--with-native-harness calls emit
      ;; 1. Native `get-cookies' surfaces HttpOnly cookies in Site Cookies card & buffer
      (let ((buf (egfx-browser-open "https://app.cookie.example/dashboard")))
        (with-current-buffer buf
          (let ((card-text nil))
            (cl-letf (((symbol-function 'display-graphic-p) (lambda (&rest _) t))
                      ((symbol-function 'egfx-browser--popup-show-info-card)
                       (lambda (&rest plist)
                         (let ((r (egfx-browser--info-card-render
                                   (plist-get plist :title)
                                   (plist-get plist :subtitle)
                                   (plist-get plist :sections)
                                   (plist-get plist :actions)
                                   (plist-get plist :buffer-fn)
                                   68)))
                           (with-current-buffer (car r)
                             (setq card-text (buffer-string)))
                           (car r)))))
              (let ((egfx-browser-panel-style 'popup))
                (setq calls nil)
                (call-interactively #'egfx-browser-site-cookies)
                (let* ((gc (cl-find-if (lambda (c) (eq (nth 1 c) 'get-cookies)) calls))
                       (ev (cl-find-if (lambda (c) (eq (nth 1 c) 'eval-js)) calls))
                       (gid (and gc (nth 0 (nth 2 gc))))
                       (eid (and ev (nth 0 (nth 2 ev)))))
                  (should (integerp gid))
                  (should (equal (nth 1 (nth 2 gc)) "cookie.example"))
                  (should (integerp eid))
                  (funcall emit buf
                           (list :type 'cookies-list :id gid :ok t :error ""
                                 :json "[{\"name\":\"SESSDATA\",\"domain\":\".cookie.example\",\"path\":\"/\",\"secure\":true,\"httpOnly\":true,\"session\":true,\"expires\":0,\"valueLen\":32},{\"name\":\"theme\",\"domain\":\"app.cookie.example\",\"path\":\"/\",\"secure\":false,\"httpOnly\":false,\"session\":false,\"expires\":1900000000,\"valueLen\":4}]"))
                  (funcall emit buf
                           (list :type 'js-result :id eid :ok t
                                 :value "{\"cookie\":\"theme=dark\",\"localStorage\":4,\"sessionStorage\":2}"))
                  (should (stringp card-text))
                  (should (string-match-p "2 cookies (1 HttpOnly)" card-text))
                  (should (string-match-p "SESSDATA" card-text))
                  (should (string-match-p "HttpOnly, Secure, Session" card-text))
                  (should (string-match-p "4 key(s)" card-text))
                  (should (string-match-p "Clear Site Data" card-text))
                  (should (string-match-p "Forget Site" card-text))))))
          ;; 2. `egfx-browser-clear-data 'all' also clears persisted adblock allowlist
          (should (egfx-browser-adblock-toggle-site))
          (should (plist-get (egfx-browser-state) :adblock-site-allowed))
          (let ((cleared (egfx-browser-clear-data 'all nil)))
            (should (= (plist-get cleared :adblock) 1)))
          (should-not (plist-get (egfx-browser-state) :adblock-site-allowed)))
        (kill-buffer buf))
      ;; 3. `egfx-browser-profile-delete' cleans OS-level persistent store for the profile
      (let* ((wdir (egfx-browser-profile-create "ephem-clean"))
             (deleted-stores nil))
        (cl-letf (((symbol-function 'egfx-browser--delete-profile-store)
                   (lambda (dir) (push dir deleted-stores) t)))
          (should (egfx-browser-profile-delete "ephem-clean"))
          (should (= (length deleted-stores) 1))
          (should (equal (directory-file-name (expand-file-name (car deleted-stores)))
                         (directory-file-name (expand-file-name wdir)))))))))

(ert-deftest egfx-browser-test-global-sessions-across-profiles-and-page-info ()
  (egfx-browser-test--with-profile
    (egfx-browser-test--with-native-harness _calls _emit
      (egfx-browser-profile-create "work")
      (let ((b1 (egfx-browser-open "https://home.example/"))
            (b2 (egfx-browser-open-in-profile "work" "https://corp.example/")))
        (with-current-buffer b1
          (egfx-browser--store-permission-set "https://home.example" "camera" 'allow)
          ;; Page Info surfaces remembered permissions and unified site actions
          (let ((card-text nil))
            (cl-letf (((symbol-function 'display-graphic-p) (lambda (&rest _) t))
                      ((symbol-function 'egfx-browser--popup-show-info-card)
                       (lambda (&rest plist)
                         (let ((r (egfx-browser--info-card-render
                                   (plist-get plist :title)
                                   (plist-get plist :subtitle)
                                   (plist-get plist :sections)
                                   (plist-get plist :actions)
                                   (plist-get plist :buffer-fn)
                                   68)))
                           (with-current-buffer (car r)
                             (setq card-text (buffer-string)))
                           (car r)))))
              (let ((egfx-browser-panel-style 'popup))
                (call-interactively #'egfx-browser-page-info)
                (should (string-match-p "camera=allow" card-text))
                (should (string-match-p "Cookies & Data" card-text))
                (should (string-match-p "Reset Overrides" card-text))
                (should (string-match-p "Forget Site" card-text)))))
          ;; Full buffer mode also shows remembered permissions
          (egfx-browser-page-info t)
          (with-current-buffer "*egfx-browser-info*"
            (should (string-match-p "Permissions:.*camera=allow" (buffer-string)))))
        ;; Save tab session under default profile, then switch to "work" profile:
        ;; saved tab session MUST remain visible, restorable, and deletable globally.
        (should (= (egfx-browser-session-save "cross-prof") 2))
        (kill-buffer b1)
        (kill-buffer b2)
        (egfx-browser-profile-switch "work")
        (should (member "cross-prof" (egfx-browser-session-list)))
        (let ((restored (egfx-browser-session-restore "cross-prof")))
          (should (= (length restored) 2))
          (should (member "default" (mapcar (lambda (b) (plist-get (egfx-browser-state b) :profile)) restored)))
          (should (member "work" (mapcar (lambda (b) (plist-get (egfx-browser-state b) :profile)) restored)))
          (dolist (b restored) (when (buffer-live-p b) (kill-buffer b))))
        (should (egfx-browser-session-delete "cross-prof"))
        (should-not (member "cross-prof" (egfx-browser-session-list)))))))

(ert-deftest egfx-browser-test-wal-session-v4-switch-fork-and-checkpoints ()
  (egfx-browser-test--with-profile
    (egfx-browser-test--with-native-harness calls emit
      (let* ((egfx-browser-auto-save-session t)
             (b1 (egfx-browser-open "https://docs.example/ch1"))
             (b2 (egfx-browser-open "https://docs.example/ch2"))
             (tid1 (plist-get (egfx-browser-state b1) :tab-id)))
        (should (stringp tid1))
        (should (string-prefix-p "tab_" tid1))
        (should (equal (plist-get (egfx-browser-state b1) :session) "default"))
        ;; Passive `egfx:scroll:' message updates buffer scroll state and WAL store
        (funcall emit b1 (list :type 'web-message :message "egfx:scroll:24:1280:0.4250"))
        (let ((st1 (egfx-browser-state b1)))
          (should (= (plist-get st1 :scroll-x) 24))
          (should (= (plist-get st1 :scroll-y) 1280))
          (should (< (abs (- (plist-get st1 :scroll-ratio) 0.425)) 0.001)))
        (should (= (egfx-browser-session-save "default") 2))
        ;; Zero-reload fork creates an independent session while keeping live buffers
        (should (equal (egfx-browser-session-fork "experiment") "experiment"))
        (should (buffer-live-p b1))
        (should (buffer-live-p b2))
        (should (equal (plist-get (egfx-browser-state b1) :session) "experiment"))
        (should (member "default" (egfx-browser-session-list)))
        (should (member "experiment" (egfx-browser-session-list)))
        ;; Closing b2 inside `experiment' does not remove it from `default'
        (kill-buffer b2)
        (should (= (egfx-browser-session-save "experiment") 1))
        (let ((switched (egfx-browser-session-switch "default")))
          (should (= (length switched) 2))
          (let* ((rb1 (cl-find-if (lambda (b)
                                    (equal (plist-get (egfx-browser-state b) :url)
                                           "https://docs.example/ch1"))
                                  switched))
                 (rst1 (and rb1 (egfx-browser-state rb1))))
            (should rb1)
            (should (= (plist-get rst1 :scroll-x) 24))
            (should (= (plist-get rst1 :scroll-y) 1280))
            ;; Wake lazy background tab via `egfx-browser-reload', then finish load -> `restoreCheckpoint' injected
            (with-current-buffer rb1 (egfx-browser-reload))
            (setq calls nil)
            (funcall emit rb1 (list :type 'nav-changed
                                    :url "https://docs.example/ch1"
                                    :loading nil :progress 1.0
                                    :can-back nil :can-fwd nil))
            (should (cl-some (lambda (c)
                               (and (eq (nth 1 c) 'eval-js)
                                    (string-match-p "restoreCheckpoint"
                                                    (or (nth 1 (nth 2 c)) ""))))
                             calls))))))))

(ert-deftest egfx-browser-test-activity-status-bus-and-remote-control ()
  (egfx-browser-test--with-profile
    (should (eq (lookup-key egfx-browser-mode-map (kbd "C-c C-c")) #'egfx-browser-tab-resolve-activity))
    (should (eq (lookup-key egfx-browser-vimium-mode-map (kbd "C-c C-c")) #'egfx-browser-tab-resolve-activity))
    ;; Redundant experimental modes (detach/attach/tty-graphics) must remain completely absent
    (dolist (sym '(egfx-browser-tab-detach
                   egfx-browser-tab-attach
                   egfx-browser-tty-graphics-view
                   egfx-browser-tty-native-view))
      (should-not (fboundp sym)))
    (dolist (k '("C-c C-d" "C-c C-a" "C-c C-v"))
      (should-not (commandp (lookup-key egfx-browser-mode-map (kbd k))))
      (should-not (commandp (lookup-key egfx-browser-vimium-mode-map (kbd k)))))
    ;; Global keymap must remain completely untouched
    (dolist (k '("C-c C-c" "M"))
      (should-not (memq (lookup-key global-map (kbd k))
                        '(egfx-browser-tab-resolve-activity
                          egfx-browser-session-menu))))
    (let* ((events nil)
           (egfx-browser-status-hook (list (lambda (ev) (push ev events))))
           (buf (egfx-browser-open "https://sso.example/auth")))
      (with-current-buffer buf
        (egfx-browser-tab-set-activity "blocked" "auth" "Scan 2FA QR" t buf)
        (let ((st (egfx-browser-state buf))
              (hl (egfx-browser-test--header-line nil buf)))
          (should (equal (plist-get st :act-state) "blocked"))
          (should (equal (plist-get st :act-kind) "auth"))
          (should (equal (plist-get st :act-msg) "Scan 2FA QR"))
          (should (eq (plist-get st :need-human) t))
          (should (string-match-p "Scan 2FA QR" hl)))
        (should (= (length events) 1))
        (should (eq (plist-get (car events) :need-human) t))
        ;; Resolve clears `need-human', updates header-line, and notifies status hook
        (should (egfx-browser-tab-resolve-activity buf))
        (let ((st2 (egfx-browser-state buf))
              (hl2 (egfx-browser-test--header-line nil buf)))
          (should (equal (plist-get st2 :act-state) "idle"))
          (should-not (plist-get st2 :need-human))
          (should-not (string-match-p "Scan 2FA QR" hl2)))
        (should (= (length events) 2))
        (should-not (plist-get (car events) :need-human)))
      ;; Remote Control toggle obeys disabled server policy without spawning processes
      (should (eq (egfx-browser-remote-control-toggle 1) t))
      (should egfx-browser-remote-control)
      (should-not (egfx-browser-remote-control-toggle -1))
      (should-not egfx-browser-remote-control)
      (let ((srv-st (egfx-browser-server-status)))
        (should (null (plist-get srv-st :connected)))))))

(ert-deftest egfx-browser-test-local-first-remote-restore-history-and-preload ()
  (egfx-browser-test--with-profile
    (egfx-browser-test--with-native-harness calls emit
      ;; 1. Stale broker detector catches missing/old `protocol_rev'
      (should (egfx-browser--client-broker-stale-p '((version . 1) (pid . 123))))
      (should-not
       (egfx-browser--client-broker-stale-p
        `((protocol_rev . ,egfx-browser--client-min-protocol-rev)
          (started_at . ,(+ (float-time) 60)))))

      ;; 2. `document-start' preload UserScript covers both `localStorage' and
      ;;    `__egfx_ss__:' `sessionStorage' BEFORE `load-url' (zero page reload).
      (let ((pdir (egfx-browser--profile-dir-for "remote-lightos")))
        (make-directory pdir t)
        (clrhash egfx-browser--pending-origin-storage)
        (egfx-browser--stage-remote-storage-origins
         pdir '((http://127.0.0.1:8088 . ((token . "jwt_live_99")
                                          (__egfx_ss__:tab_tok . "ss_42")))))
        (let ((preload (egfx-browser--import-build-profile-storage-preload-js pdir)))
          (should (string-match-p "jwt_live_99" preload))
          (should (string-match-p "__egfx_ss__:tab_tok" preload))
          (should (string-match-p "sessionStorage\\.setItem" preload))
          (should (string-match-p "__egfxPreloadingStorage=true" preload)))
        (setq calls nil)
        (let ((buf (egfx-browser-open-in-profile
                    "remote-lightos" "http://127.0.0.1:8088/workspace")))
          (unwind-protect
              (let ((script-calls
                     (cl-remove-if-not (lambda (c) (eq (nth 1 c) 'set-user-scripts))
                                       calls)))
                (should script-calls)
                (should (cl-some (lambda (c)
                                   (string-match-p "jwt_live_99"
                                                   (or (car (nth 2 c)) "")))
                                 script-calls))
                ;; Must load natively via `load-url' (never stripped `load-html')
                (should (cl-some (lambda (c)
                                   (and (eq (nth 1 c) 'load-url)
                                        (equal (car (nth 2 c))
                                               "http://127.0.0.1:8088/workspace")))
                                 calls)))
            (when (buffer-live-p buf) (kill-buffer buf)))))

      ;; 3. Cross-restart per-tab `history_json' virtual Back (`l') & Forward (`r')
      ;;    plus page-boot `(0, 0)' scroll guard (`egfx-browser--ckpt-guard-until').
      (let* ((entry '(:tab-id "tab_hist_01"
                      :url "https://site.example/page-2"
                      :title "Page 2"
                      :scroll-x 0
                      :scroll-y 1280
                      :scroll-ratio 0.65
                      :history-json "[{\"url\":\"https://site.example/page-2\",\"title\":\"Page 2\"},{\"url\":\"https://site.example/page-1\",\"title\":\"Page 1\"}]"
                      :drafts-json "{\"#note\":\"draft text\",\"#role\":\"__sel__:admin:2\"}"
                      :active t))
             (rbuf (egfx-browser--open-restored-tab entry nil)))
        (unwind-protect
            (with-current-buffer rbuf
              (should (eq (plist-get (egfx-browser-state rbuf) :can-back) t))
              (should-not (plist-get (egfx-browser-state rbuf) :can-forward))
              (should (= (plist-get (egfx-browser-state rbuf) :tab-history-count) 2))
              ;; Transient page-boot `egfx:scroll:0:0:0.0000' must NOT clobber `1280'
              (funcall emit rbuf (list :type 'web-message
                                       :message "egfx:scroll:0:0:0.0000"))
              (should (= egfx-browser--scroll-y 1280))
              ;; Pressing Back (`egfx-browser-back') crosses restart boundary to Page 1
              (setq calls nil)
              (should (egfx-browser-back))
              (should (equal egfx-browser--url "https://site.example/page-1"))
              (should-not egfx-browser--can-back)
              (should egfx-browser--can-forward)
              ;; Pressing Back again at oldest page returns nil instead of looping
              (should-not (egfx-browser-back))
              ;; Pressing Forward (`egfx-browser-forward') returns to Page 2
              (should (egfx-browser-forward))
              (should (equal egfx-browser--url "https://site.example/page-2"))
              (should egfx-browser--can-back)
              (should-not egfx-browser--can-forward))
          (when (buffer-live-p rbuf) (kill-buffer rbuf))))

      ;; 4. Non-destructive remote diff-reconcile preserves unchanged live WebViews
      ;;    (zero reload), kills remotely closed tabs, and preserves tabs offline.
      (egfx-browser-session-switch "remote:lightos")
      (let ((b-keep (egfx-browser--open-restored-tab
                     '(:tab-id "tab_keep"
                       :url "https://bilibili.com/"
                       :title "Old Title"
                       :profile "remote-lightos"
                       :active t)
                     nil))
            (b-drop (egfx-browser--open-restored-tab
                     '(:tab-id "tab_drop"
                       :url "https://closed-on-server.example/"
                       :title "Closed"
                       :profile "remote-lightos")
                     t)))
        (unwind-protect
            (progn
              (setq calls nil)
              ;; Offline cached reconcile must NOT kill `b-drop' when `remote-tabs' is empty
              (egfx-browser--reconcile-remote-session-tabs
               "remote:lightos" "remote-lightos" "socks5h://127.0.0.1:1080"
               "split" nil t nil)
              (should (buffer-live-p b-keep))
              (should (buffer-live-p b-drop))
              ;; Authoritative online reconcile updates `b-keep' title with ZERO `load-url'
              ;; reload while killing `b-drop' and adding new remote `tab_new'!
              (setq calls nil)
              (egfx-browser--reconcile-remote-session-tabs
               "remote:lightos" "remote-lightos" "socks5h://127.0.0.1:1080"
               "split"
               '(((tab_id . "tab_keep")
                  (url . "https://bilibili.com/")
                  (title . "哔哩哔哩")
                  (profile . "remote-lightos")
                  (active . t))
                 ((tab_id . "tab_new")
                  (url . "https://emacs-china.org/")
                  (title . "Emacs China")
                  (profile . "remote-lightos")))
               nil nil)
              (should (buffer-live-p b-keep))
              (should-not (buffer-live-p b-drop))
              (should (equal (plist-get (egfx-browser-state b-keep) :title) "哔哩哔哩"))
              ;; Unchanged active tab `b-keep' must NOT have received any `load-url' or `reload'!
              (should-not (cl-some (lambda (c)
                                     (memq (nth 1 c) '(load-url reload reload-bypass-cache)))
                                   calls))
              (should (buffer-live-p (egfx-browser--client-find-buffer-by-tab-id "tab_new")))
              ;; 5. Non-ASCII (`·' + Chinese) checkpoint & storage preload must produce
              ;;    multibyte UTF-8 strings and dispatch `restoreCheckpoint' without error.
              (with-current-buffer b-keep
                (setq egfx-browser--scroll-y 1160
                      egfx-browser--anchor-json "{\"id\":\"sec\",\"h\":\"哔哩哔哩 · 章节\"}"
                      egfx-browser--drafts-json "{\"#note\":\"中文细粒度草稿 · 测试\"}")
                (let ((ckpt (egfx-browser--build-restore-checkpoint-json b-keep)))
                  (should (multibyte-string-p ckpt))
                  (setq egfx-browser--pending-checkpoint ckpt)
                  (setq calls nil)
                  (egfx-browser--handle-native-event
                   b-keep '(:type nav-changed :url "https://bilibili.com/" :loading nil))
                  (should (cl-some (lambda (c)
                                     (let ((js (car-safe (cdr-safe (nth 2 c)))))
                                       (and (eq (nth 1 c) 'eval-js)
                                            (stringp js)
                                            (string-match-p "restoreCheckpoint" js)
                                            (string-match-p "中文细粒度草稿" js))))
                                   calls)))))
          (mapc #'kill-buffer (copy-sequence (egfx-browser--all-buffers)))
          (egfx-browser-session-switch "default"))))))

(ert-deftest egfx-browser-test-first-bookmark-open-broker-attach-and-delayed-toast ()
  "Regression test for first-time bookmark open against a running broker:
1. Opening the first bookmark when `egfx-browserd' already holds historical
   `session.synced' events from a previous Emacs session must anchor `last-seq'
   to `client.hello''s `latest_seq' rather than replaying `since_seq=0' and
   killing the newly opened bookmark buffer.
2. Delayed startup session restore toast (`delay > 0') must keep
   `egfx-browser--session-toast-pending' active so continuous WAL autosave does
   not wipe the saved SQLite session during the delay window before toast show.
3. Elisp `egfx-browser--client-code-fingerprint' matches Python
   `server.protocol.server_code_fingerprint' 1-to-1, and offline restore of a
   stale `worker'/`headless' entry heals back to `embedded'."
  (egfx-browser-test--with-profile
    ;; Seed a saved 2-tab session in SQLite before simulating a fresh Emacs start
    (let ((s1 (egfx-browser-open "https://prev-one.example/"))
          (s2 (egfx-browser-open "https://prev-two.example/")))
      (should (= (egfx-browser-session-save "default") 2))
      (kill-buffer s1)
      (kill-buffer s2))
    (should (null (egfx-browser--all-buffers)))

    ;; Add a bookmark and simulate first-time bookmark open with:
    ;; - `egfx-browser-auto-save-session' = t
    ;; - `egfx-browser-restore-session-on-startup' = 'ask
    ;; - `egfx-browser--startup-session-toast-delay' = 0.15 (delayed timer!)
    ;; - a pre-existing broker at `latest_seq = 55' holding stale `seq = 40'
    (egfx-browser-bookmark-add "https://github.com/emacs-gfx" "Emacs GFX")
    (let ((noninteractive nil)
          (egfx-browser-auto-save-session t)
          (egfx-browser--force-continuous-autosave t)
          (egfx-browser-restore-session-on-startup 'ask)
          (egfx-browser--startup-session-checked nil)
          (egfx-browser--startup-session-toast-delay 0.15)
          (egfx-browser--session-toast-pending nil)
          (egfx-browser-server-policy 'on-demand)
          (egfx-browser--client-last-seq 0)
          (egfx-browser--client-broker-epoch nil)
          (egfx-browser--client-proc nil)
          (egfx-browser--client-authed nil)
          (subscribed-since nil)
          (toast-timers nil))
      (unwind-protect
          (cl-letf (((symbol-function 'run-at-time)
                     (lambda (time repeat fn &rest args)
                       (if (and (numberp time) (> time 0) (null repeat))
                           (progn (push (cons fn args) toast-timers) 'mock-timer)
                         (apply fn args)
                         'mock-timer)))
                    ((symbol-function 'egfx-browser--client-ensure-watch-timer)
                     #'ignore)
                    ((symbol-function 'egfx-browser--client-read-broker-info)
                     (lambda ()
                       `((version . 1)
                         (protocol_rev . ,egfx-browser--client-min-protocol-rev)
                         (code_fingerprint . ,(egfx-browser--client-code-fingerprint))
                         (pid . 42424)
                         (transport . "unix")
                         (address . "/tmp/mock-broker.sock")
                         (token . "tok")
                         (started_at . 1700000000.0))))
                    ((symbol-function 'make-network-process)
                     (lambda (&rest _) 'mock-proc))
                    ((symbol-function 'process-live-p)
                     (lambda (p) (eq p 'mock-proc)))
                    ((symbol-function 'delete-process) #'ignore)
                    ((symbol-function 'accept-process-output)
                     (lambda (&rest _) t))
                    ((symbol-function 'egfx-browser--client-rpc)
                     (lambda (method params &optional on-ok _on-err)
                       (pcase method
                         ("client.hello"
                          (when on-ok
                            (funcall on-ok
                                     `((protocol_rev . ,egfx-browser--client-min-protocol-rev)
                                       (latest_seq . 55)))))
                         ("events.subscribe"
                          (let ((since (alist-get "since_seq" params nil nil #'equal)))
                            (setq subscribed-since since)
                            (when on-ok
                              (funcall on-ok
                                       `((subscribed . t)
                                         (latest_seq . 55)
                                         (resync_required . nil)
                                         ;; If buggy client passed since_seq=0,
                                         ;; broker would replay old seq=40 and kill tab!
                                         (replayed
                                          . ,(if (<= (or since 0) 0)
                                                 `[((seq . 40)
                                                    (topic . "session.synced")
                                                    (data . ((session_id . "default")
                                                             (source_client . "cli_old")
                                                             (tabs . [((tab_id . "tab_old1")
                                                                       (url . "https://prev-one.example/")
                                                                       (title . "Prev"))]))))]
                                               [])))))))))))
            ;; Perform the exact Hub primary bookmark open action on the FIRST try
            (let ((bm (car (egfx-browser-bookmark-list))))
              (should bm)
              (egfx-browser--hub-perform-action
               (egfx-browser--hub-primary-action 'bookmarks bm)
               (selected-window)))
            ;; 1. Bookmark buffer MUST be live and displayed in selected window on FIRST open!
            (let ((cur (window-buffer (selected-window))))
              (should (buffer-live-p cur))
              (with-current-buffer cur
                (should (derived-mode-p 'egfx-browser-mode))
                (should (equal egfx-browser--url "https://github.com/emacs-gfx"))))
            ;; 2. Client subscribed at `latest_seq = 55', NOT `0'!
            (should (eql subscribed-since 55))
            (should (eql egfx-browser--client-last-seq 55))
            ;; 3. During the 0.15s toast delay window, saved SQLite session is NOT clobbered!
            (should egfx-browser--session-toast-pending)
            (let ((on-disk (mapcar (lambda (e) (plist-get e :url))
                                   (egfx-browser--store-session-load "default"))))
              (should (equal on-disk
                             '("https://prev-one.example/" "https://prev-two.example/"))))
            ;; 4. Dismissing the pending toast flushes the new bookmark tab cleanly to WAL
            (egfx-browser--session-toast-close)
            (should-not egfx-browser--session-toast-pending)
            (let ((flushed (mapcar (lambda (e) (plist-get e :url))
                                   (egfx-browser--store-session-load "default"))))
              (should (equal flushed '("https://github.com/emacs-gfx")))))
        (setq egfx-browser--session-toast-pending nil
              egfx-browser--client-proc nil
              egfx-browser--client-authed nil
              egfx-browser--client-broker-epoch nil
              egfx-browser--client-last-seq 0)
        (mapc #'kill-buffer (copy-sequence (egfx-browser--all-buffers)))))

    ;; 5. Offline restore of stale `worker'/`headless' entry heals to `embedded'
    (cl-letf (((symbol-function 'egfx-browser--client-read-broker-info)
               (lambda () nil)))
      (let ((rbuf (egfx-browser--open-restored-tab
                   '(:tab-id "tab_stale_wrk"
                     :url "https://healed.example/"
                     :title "Healed"
                     :host-mode "headless"
                     :owner-client "worker")
                   t)))
        (unwind-protect
            (with-current-buffer rbuf
              (should (equal egfx-browser--host-mode "embedded"))
              (should (equal egfx-browser--owner-client ""))
              (should egfx-browser--pending-load))
          (when (buffer-live-p rbuf) (kill-buffer rbuf)))))

    ;; 6. Elisp SHA-256 `code_fingerprint' matches Python `server_code_fingerprint' 1:1
    (when-let* ((py (egfx-browser--client-find-python))
                (root (egfx-browser--package-root))
                (el-fp (egfx-browser--client-code-fingerprint root)))
      (let ((py-fp
             (string-trim
              (with-output-to-string
                (call-process
                 py nil standard-output nil "-c"
                 (format "import sys; sys.path.insert(0, %S); from pathlib import Path; from server.protocol import server_code_fingerprint; print(server_code_fingerprint(Path(%S)))"
                         root root))))))
        (should (equal el-fp py-fp))))))

(ert-deftest egfx-browser-test-remote-profile-binding-hook-order-and-auth-barrier ()
  "Regression test for cross-restart remote session tab & login persistence:
1. `kill-emacs-hook' runs `egfx-browser--session-on-kill-emacs' BEFORE
   `egfx-browser-server-disconnect' so final tab/cookie flushes reach the broker.
2. Attaching to `remote:<slug>' binds `egfx-browser--active-profile-name' to
   `remote-<slug>' so newly opened tabs (`egfx-browser-open' / `t') mount in the
   remote profile store rather than leaking logins into \"default\".
3. Closing the final open tab in `remote:<slug>' flushes 0 tabs to SQLite WAL
   (both v4 `session_tabs' and v3 `sessions') instead of resurrecting it.
4. `egfx-browser--stage-remote-profile-cookies' enforces a pre-navigation write
   barrier before `load-url', and `egfx-browser--stage-remote-storage-origins'
   normalizes JSON alist symbol keys cleanly."
  (egfx-browser-test--with-profile
    ;; 1. Verify `kill-emacs-hook' ordering
    (let ((pos-save (cl-position #'egfx-browser--session-on-kill-emacs kill-emacs-hook))
          (pos-disc (cl-position #'egfx-browser-server-disconnect kill-emacs-hook)))
      (should (integerp pos-save))
      (should (integerp pos-disc))
      (should (< pos-save pos-disc)))

    ;; 2. Verify automatic remote profile binding & clean revert to "default"
    (let ((egfx-browser-auto-save-session t)
          (egfx-browser--force-continuous-autosave t))
      (egfx-browser-session-switch "remote:lightos")
      (should (equal (egfx-browser--active-session) "remote:lightos"))
      (should (equal (egfx-browser--active-profile-name) "remote-lightos"))
      (let ((b1 (egfx-browser-open "https://logged-in.example/dashboard")))
        (with-current-buffer b1
          (should (equal egfx-browser--profile-name "remote-lightos"))
          (should (string-suffix-p "remote-lightos"
                                   (directory-file-name egfx-browser--profile-dir))))
        (should (= (length (egfx-browser--store-session-load "remote:lightos")) 1))
        ;; 3. Closing the final tab in `remote:lightos' persists 0 tabs (no resurrection)
        (egfx-browser-close)
        (should (null (egfx-browser--all-buffers)))
        (should (null (egfx-browser--store-session-load "remote:lightos"))))
      (egfx-browser-session-switch "default")
      (should (equal (egfx-browser--active-profile-name) "default")))

    ;; 4. Verify pre-navigation cookie barrier & JSON symbol-key storage staging
    (let* ((pdir (egfx-browser--profile-dir-for "remote-lightos"))
           (call-order nil))
      (make-directory pdir t)
      (clrhash egfx-browser--pending-profile-cookies)
      (clrhash egfx-browser--inflight-cookie-barriers)
      (clrhash egfx-browser--pending-origin-storage)
      (egfx-browser--stage-remote-storage-origins
       pdir '((http://127.0.0.1:8088 . ((token . "jwt_secret_42")))))
      (should (equal (gethash (egfx-browser--import-storage-key
                               pdir "http://127.0.0.1:8088")
                              egfx-browser--pending-origin-storage)
                     '(("token" . "jwt_secret_42"))))
      (egfx-browser--stage-remote-profile-cookies
       pdir [((name . "SID") (value . "v1") (domain . ".example.com")
              (path . "/") (httpOnly . t) (expires . 0))])
      (cl-letf (((symbol-function 'egfx-browser--call)
                 (lambda (_cv method &rest args)
                   (push (cons method args) call-order)
                   t)))
        (egfx-browser-session-switch "remote:lightos")
        (let ((b2 (egfx-browser-open "https://app.example.com/")))
          (unwind-protect
              (let ((methods (mapcar #'car (nreverse call-order))))
                ;; `set-cookies' MUST precede `load-url'!
                (should (memq 'set-cookies methods))
                (should (memq 'load-url methods))
                (should (< (cl-position 'set-cookies methods)
                           (cl-position 'load-url methods))))
            (when (buffer-live-p b2) (kill-buffer b2))
            (egfx-browser-session-switch "default")))))

    ;; 5. Interactive `egfx-browser-remote-connect' prompts ONLY once (host)
    ;;    by default so connecting never accidentally opens a stale history URL.
    (let ((prompts nil)
          (current-prefix-arg nil))
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (prompt &rest _)
                   (push prompt prompts)
                   "lightos"))
                ((symbol-function 'read-string)
                 (lambda (prompt &rest _)
                   (push prompt prompts)
                   "http://should-not-be-asked")))
        (let ((spec (cadr (interactive-form #'egfx-browser-remote-connect))))
          (should (equal (eval spec t) '("lightos" nil "default")))
          (should (= (length prompts) 1)))))))

(ert-deftest egfx-browser-test-remote-dev-workflow-omnibar-upload-and-downloads ()
  "Verify remote dev-port Omnibar candidates, auto file-chooser, and remote downloads."
  (egfx-browser-test--with-profile
    (let ((egfx-browser--client-remote-health (make-hash-table :test #'equal))
          (egfx-browser--downloads nil)
          (egfx-browser--download-seq 0)
          (egfx-browser--remote-download-key-map (make-hash-table :test #'equal))
          (rpc-calls nil))
      (cl-letf (((symbol-function 'egfx-browser--client-read-live-remotes)
                 (lambda ()
                   '(((host . "lightos")
                      (slug . "lightos")
                      (session_id . "remote:lightos")
                      (profile . "remote-lightos")
                      (link_state . "connected")
                      (proxy . "socks5h://127.0.0.1:1089")
                      (dev_ports . [((port . 5173)
                                     (process . "vite")
                                     (bind . "127.0.0.1")
                                     (url . "http://localhost:5173"))])))))
                ((symbol-function 'egfx-browser--client-rpc-sync)
                 (lambda (method &optional params _timeout)
                   (push (cons method params) rpc-calls)
                   (pcase method
                     ("remote.download_cancel" '((ok . t)))
                     ("remote.download_start"
                      '((id . "rdl_auto_1")
                        (host . "lightos")
                        (url . "https://huggingface.co/model.bin")
                        (filename . "model.bin")
                        (path . "/home/geekinney/Downloads/model.bin")
                        (state . "started")))
                     (_ '((ok . t)))))))
        ;; 1. Omnibar surfaces `[REMOTE lightos:5173 · vite]' candidate
        (let* ((built (egfx-browser--omnibar-candidates t))
               (cands (car built))
               (meta-tbl (cdr built))
               (hit (cl-find-if (lambda (c) (string-match-p "5173.*lightos" c)) cands)))
          (should hit)
          (let ((m (gethash hit meta-tbl)))
            (should (eq (plist-get m :kind) 'remote-port))
            (should (= (plist-get m :port) 5173))
            (should (equal (plist-get m :profile) "remote-lightos"))))

        ;; 2. `auto' file-chooser resolves to `'native' locally and `'emacs' on remote tabs
        (let ((egfx-browser-file-chooser-style 'auto))
          (should (eq (egfx-browser--effective-file-chooser-style "default" "default")
                      'native))
          (should (eq (egfx-browser--effective-file-chooser-style
                       "remote-lightos" "remote:lightos")
                      'emacs)))

        ;; 3. Remote download events populate progress badge, TRAMP path, and remote cancel
        (let* ((rec (egfx-browser--downloads-record-remote
                     '((id . "rdl_99")
                       (host . "lightos")
                       (url . "https://example.org/weights.safetensors")
                       (filename . "weights.safetensors")
                       (path . "/home/geekinney/Downloads/weights.safetensors")
                       (state . "progress")
                       (received . 524288)
                       (total . 1048576))))
               (gid (plist-get rec :id)))
          (should (equal (egfx-browser--downloads-active-summary) " ↓1 50%"))
          (should (equal (egfx-browser--downloads-tramp-or-local-path rec)
                         "/ssh:lightos:/home/geekinney/Downloads/weights.safetensors"))
          (should (egfx-browser-download-cancel gid))
          (should (assoc "remote.download_cancel" rpc-calls)))

        ;; 4. `egfx-browser-remote-download-target' = `'remote' auto-redirects WebView downloads
        (let ((egfx-browser-remote-download-target 'remote)
              (canceled-nids nil))
          (egfx-browser-session-switch "remote:lightos")
          (let ((rbuf (egfx-browser-open "https://huggingface.co/repo")))
            (unwind-protect
                (cl-letf (((symbol-function 'egfx-browser-server-connect) #'ignore)
                          ((symbol-function 'egfx-browser--export-buffer-cookies-async)
                           (lambda (_b cb) (funcall cb nil)))
                          ((symbol-function 'egfx-browser--call)
                           (lambda (_cv method &rest args)
                             (when (eq method 'download-cancel)
                               (push (car args) canceled-nids))
                             t)))
                  (setq rpc-calls nil)
                  (egfx-browser--handle-native-event
                   rbuf '(:type download-updated
                          :id 77
                          :state started
                          :url "https://huggingface.co/model.bin"
                          :filename "model.bin"))
                  (should (equal canceled-nids '(77)))
                  (should (assoc "remote.download_start" rpc-calls)))
              (when (buffer-live-p rbuf) (kill-buffer rbuf))
              (egfx-browser-session-switch "default"))))))))

(ert-deftest egfx-browser-test-l1-l3-web-runtime-kernel-commands-and-keymaps ()
  "Verify L1-L3 Web Runtime Kernel commands, I/O bus loader, and zero global key pollution."
  (egfx-browser-test--with-profile
    ;; 1. Customization & public commands exist without polluting `global-map'
    (should (boundp 'egfx-browser-memory-auto-index))
    (dolist (cmd '(egfx-browser-keep-alive-toggle
                   egfx-browser-process-list
                   egfx-browser-process-bg
                   egfx-browser-process-fg
                   egfx-browser-memory-search
                   egfx-browser-memory-diff
                   egfx-browser-watch-add
                   egfx-browser-watch-list
                   egfx-browser-syscall-record
                   egfx-browser-syscall-run))
      (should (commandp cmd))
      (should-not (where-is-internal cmd (list (current-global-map)))))

    ;; Productized `M' menu contains zero leaky internal jargon
    (let ((layout-str (format "%S" (get 'egfx-browser-session-menu 'transient--layout))))
      (dolist (jargon '("L1-L3" "WebSyscall" "FTS5" "SERVER_LIVE" "Broker & lease"))
        (should-not (string-search jargon layout-str))))

    ;; 2. `egfx-io-bus.js' lazy bundle loader caches cleanly and registers `page.io_bus'
    (should (stringp (egfx-browser--io-bus-source)))
    (should (string-match-p "__egfxIoBus" (egfx-browser--io-bus-source)))
    (should (functionp (gethash "page.io_bus" egfx-browser--client-action-handlers)))

    ;; 3. Exercise L1 WebProcess (`ps`/`bg`/`fg`) & L3 (`memory`/`watch`/`syscall`) RPC flows
    (let ((rpc-log nil)
          (buf (egfx-browser-open "https://docs.example/runtime")))
      (unwind-protect
          (cl-letf (((symbol-function 'egfx-browser--export-buffer-cookies-async)
                     (lambda (_b cb) (funcall cb nil)))
                    ((symbol-function 'egfx-browser--io-bus-eval)
                     (lambda (expr _req-clip cb)
                       (cond
                        ((string-match-p "startTrace" expr)
                         (funcall cb t "{\"ok\":true,\"active\":true}"))
                        ((string-match-p "stopTrace" expr)
                         (funcall cb t "{\"started_at\":1.0,\"page_url\":\"https://docs.example/runtime\",\"inputs\":[{\"value\":\"rust\"}],\"entries\":[{\"method\":\"GET\",\"url\":\"https://docs.example/api?q=rust\",\"status\":200,\"gesture_epoch\":1}]}"))
                        ((string-match-p "extract_region" expr)
                         (funcall cb t "{\"ok\":true,\"text\":\"Build: Passing\",\"anchor\":{\"css_hint\":\"#status\",\"key_label\":\"Build\"}}"))
                        (t
                         (funcall cb t "{\"ok\":true,\"url\":\"https://docs.example/runtime\",\"title\":\"Runtime\",\"markdown\":\"# Runtime\",\"blocks\":[]}")))))
                    ((symbol-function 'egfx-browser--client-rpc-sync)
                     (lambda (method params &optional _timeout)
                       (push (cons method params) rpc-log)
                       (pcase method
                         ("proc.ps"
                          `((ok . t) (host . "lightos") (server_live_count . 1)
                            (processes . [((tab_id . "tab_rt1")
                                           (title . "Runtime")
                                           (url . "https://docs.example/runtime")
                                           (process_state . ((state . "server_live"))))])))
                         ("proc.bg"
                          `((ok . t) (host . "lightos")
                            (tab . ((tab_id . ,(alist-get "tab_id" params nil nil #'equal))
                                    (url . "https://docs.example/runtime")
                                    (title . "Runtime")
                                    (act_state . "working")
                                    (act_kind . "server-live")))))
                         ("proc.fg"
                          `((ok . t) (host . "lightos")
                            (tab . ((tab_id . ,(alist-get "tab_id" params nil nil #'equal))
                                    (url . "https://docs.example/runtime")
                                    (title . "Runtime")
                                    (act_state . "idle")))))
                         ("cookies.sync" `((ok . t) (cookies . [])))
                         ("memory.search"
                          `((ok . t) (count . 1)
                            (hits . [((doc_id . 7) (title . "Runtime")
                                      (url . "https://docs.example/runtime")
                                      (snippet . "Distributed Web Runtime"))])))
                         ("memory.diff"
                          `((ok . t) (older_doc_id . 6) (newer_doc_id . 7)
                            (changes . [((change . "modified")
                                         (heading_path . ["Runtime"])
                                         (before . "v1")
                                         (after . "v2"))])))
                         ("watch.add"
                          `((ok . t) (host . "lightos")
                            (watcher . ((watch_id . "watch_01") (name . "#status")))))
                         ("watch.list"
                          `((ok . t) (count . 1)
                            (watchers . [((watch_id . "watch_01") (name . "#status")
                                          (url . "https://docs.example/runtime")
                                          (interval_sec . 30))])))
                         ("watch.events" `((ok . t) (count . 0) (events . [])))
                         ("syscall.compile"
                          `((ok . t)
                            (syscall . ((name . "query-docs")
                                        (params . [((name . "q") (default_value . "rust"))])
                                        (steps . [((method . "GET"))])))))
                         ("syscall.run"
                          `((ok . t) (status . 200) (mode_used . "fast-http")
                            (elapsed_ms . 12)
                            (body_json . ((answer . "ok")))))))))
            (with-current-buffer buf
              (should (equal (alist-get 'host (egfx-browser-process-list)) "lightos"))
              ;; Single-key Keep Alive toggle (OFF -> ON -> OFF)
              (should-not (egfx-browser--keep-alive-p buf))
              (should (equal (alist-get 'host (egfx-browser-keep-alive-toggle)) "lightos"))
              (should (egfx-browser--keep-alive-p buf))
              (should (alist-get 'ok (egfx-browser-keep-alive-toggle)))
              (should-not (egfx-browser--keep-alive-p buf))
              ;; Omnibar integrates Page Memory recall dynamically
              (cl-letf (((symbol-function 'egfx-browser--client-memory-search-fast)
                         (lambda (q &optional _lim)
                           (when (string-search "Merkle" q)
                             '(((doc_id . 7)
                                (title . "Runtime")
                                (url . "https://docs.example/runtime")
                                (snippet . "Merkle block noise masking")
                                (captured_at . 1700000000.0)))))))
                (let* ((built (egfx-browser--omnibar-candidates t))
                       (cands (egfx-browser--omnibar-with-memory
                               "Merkle" (car built) (cdr built))))
                  (should (cl-some (lambda (c) (string-search "Merkle" c)) cands))))
              (should (= (alist-get 'count (egfx-browser-memory-search "Runtime")) 1))
              (should (= (length (alist-get 'changes (egfx-browser-memory-diff "https://docs.example/runtime"))) 1))
              (should (equal (alist-get 'watch_id (alist-get 'watcher (egfx-browser-watch-add "#status" 30 "contains:Passing")))
                             "watch_01"))
              (should (= (length (alist-get 'watchers (egfx-browser-watch-list))) 1))
              ;; Two-phase WebSyscall record (start -> stop/compile) + run
              (should (equal (egfx-browser-syscall-record) '(:recording t)))
              (should egfx-browser--syscall-recording)
              (let ((compiled (egfx-browser-syscall-record "query-docs")))
                (should-not egfx-browser--syscall-recording)
                (should (equal (alist-get 'name (alist-get 'syscall compiled)) "query-docs")))
              (let ((ran (egfx-browser-syscall-run "query-docs" '(("q" . "elisp")))))
                (should (= (alist-get 'status ran) 200))
                (should (equal (alist-get 'mode_used ran) "fast-http")))))
        (when (buffer-live-p buf) (kill-buffer buf))))))

(ert-deftest egfx-browser-test-header-tab-click-minibuffer-and-cg-escape ()
  (egfx-browser-test--with-profile
    (let* ((egfx-browser-tab-style 'fixed)
           (b1 (egfx-browser-open "https://tab-one.example/"))
           (b2 (egfx-browser-open "https://tab-two.example/"))
           (win (selected-window)))
      (unwind-protect
          (with-current-buffer b2
            (set-window-buffer win b2)
            ;; 1. Stray `help-echo' during inactive tab `down-mouse-1' must NOT
            ;;    terminate `track-mouse' early or drop the real `mouse-1' click.
            (let* ((hl (egfx-browser-test--header-line win b2))
                   (tab1-pos (string-match "tab-one" hl))
                   (tmap (get-text-property tab1-pos 'local-map hl))
                   (down-cmd (lookup-key tmap [header-line down-mouse-1]))
                   (down-ev `(down-mouse-1 (,win header-line (40 . 10) 0 nil 0 (0 . 0) nil (0 . 0) (1 . 1))))
                   (up-ev `(mouse-1 (,win header-line (40 . 10) 0 nil 0 (0 . 0) nil (0 . 0) (1 . 1))))
                   (queue (list `(help-echo ,(selected-frame) "tooltip" ,win nil 0)
                                '(focus-in)
                                up-ev)))
              (should (functionp down-cmd))
              (cl-letf (((symbol-function 'read-event)
                         (lambda (&rest _) (pop queue)))
                        ((symbol-function 'mouse-pixel-position)
                         (lambda () (cons (selected-frame) (cons 40 10)))))
                (funcall down-cmd down-ev))
              ;; Queue fully consumed including `up-ev', and window switched cleanly to b1.
              (should (null queue))
              (should (eq (window-buffer win) b1)))
            ;; 2. Clicking an inactive tab while this frame's minibuffer is active
            ;;    aborts the active minibuffer cleanly instead of calling `select-window'
            ;;    and leaving an orphaned non-selected minibuffer, then switches tabs.
            (set-window-buffer win b2)
            (let* ((hl (egfx-browser-test--header-line win b2))
                   (tab1-pos (string-match "tab-one" hl))
                   (tmap (get-text-property tab1-pos 'local-map hl))
                   (down-cmd (lookup-key tmap [header-line down-mouse-1]))
                   (down-ev `(down-mouse-1 (,win header-line (40 . 10) 0 nil 0 (0 . 0) nil (0 . 0) (1 . 1))))
                   (up-ev `(mouse-1 (,win header-line (40 . 10) 0 nil 0 (0 . 0) nil (0 . 0) (1 . 1))))
                   (queue (list up-ev))
                   (mbw (minibuffer-window (selected-frame)))
                   (mb-depth 1)
                   (aborted nil)
                   (select-during-mb nil)
                   (deferred nil))
              (cl-letf (((symbol-function 'read-event)
                         (lambda (&rest _) (pop queue)))
                        ((symbol-function 'mouse-pixel-position)
                         (lambda () (cons (selected-frame) (cons 40 10))))
                        ((symbol-function 'minibuffer-depth)
                         (lambda () mb-depth))
                        ((symbol-function 'active-minibuffer-window)
                         (lambda () (when (> mb-depth 0) mbw)))
                        ((symbol-function 'select-window)
                         (let ((orig (symbol-function 'select-window)))
                           (lambda (w &optional norecord)
                             (when (> mb-depth 0)
                               (setq select-during-mb t))
                             (funcall orig w norecord))))
                        ((symbol-function 'run-at-time)
                         (lambda (_sec _rep fn &rest args)
                           (setq deferred (lambda () (apply fn args)))
                           'fake-timer))
                        ((symbol-function 'abort-recursive-edit)
                         (lambda ()
                           (setq aborted t mb-depth 0)
                           (throw 'test-abort 'aborted))))
                (should (eq (catch 'test-abort (funcall down-cmd down-ev) 'no-abort)
                            'aborted))
                (should aborted)
                (should-not select-during-mb)
                (should (functionp deferred))
                (funcall deferred)
                (should (eq (window-buffer win) b1))))
            ;; 3a. In `fixed' tab style, clicking the active tab does NOT open the
            ;;     URL minibuffer (only `O' / `s-l' edits URL), while still aborting
            ;;     any active minibuffer cleanly.
            (set-window-buffer win b2)
            (let* ((hl (egfx-browser-test--header-line win b2))
                   (tab2-pos (string-match "tab-two" hl))
                   (amap (get-text-property tab2-pos 'local-map hl))
                   (click-cmd (lookup-key amap [header-line mouse-1]))
                   (sgl-ev `(mouse-1 (,win header-line (140 . 10) 0 nil 0 (0 . 0) nil (0 . 0) (1 . 1))))
                   (edit-calls 0))
              (should (functionp click-cmd))
              (cl-letf (((symbol-function 'egfx-browser-edit-url)
                         (lambda () (interactive) (cl-incf edit-calls))))
                (funcall click-cmd sgl-ev)
                (should (= edit-calls 0))))
            ;; 3b. In `compact' style (address pill), double-clicking the active URL
            ;;     pill does NOT invoke `egfx-browser-edit-url', and single-clicking
            ;;     while URL edit is already open dismisses the URL minibuffer cleanly.
            (set-window-buffer win b2)
            (setq egfx-browser--title "TabTwo")
            (let* ((egfx-browser-tab-style 'compact)
                   (hl (egfx-browser-test--header-line win b2))
                   (tab2-pos (string-match "TabTwo" hl))
                   (amap (get-text-property tab2-pos 'local-map hl))
                   (click-cmd (lookup-key amap [header-line mouse-1]))
                   (dbl-ev `(double-mouse-1 (,win header-line (140 . 10) 0 nil 0 (0 . 0) nil (0 . 0) (1 . 1))))
                   (sgl-ev `(mouse-1 (,win header-line (140 . 10) 0 nil 0 (0 . 0) nil (0 . 0) (1 . 1))))
                   (edit-calls 0)
                   (mbw (minibuffer-window (selected-frame)))
                   (aborted nil)
                   (deferred nil))
              (should (functionp click-cmd))
              (cl-letf (((symbol-function 'egfx-browser-edit-url)
                         (lambda () (interactive) (cl-incf edit-calls))))
                (funcall click-cmd dbl-ev)
                (should (= edit-calls 0)))
              (let ((egfx-browser--editing-url b2))
                (cl-letf (((symbol-function 'minibuffer-depth) (lambda () 1))
                          ((symbol-function 'active-minibuffer-window) (lambda () mbw))
                          ((symbol-function 'run-at-time)
                           (lambda (_sec _rep fn &rest args)
                             (setq deferred (lambda () (apply fn args)))
                             'fake-timer))
                          ((symbol-function 'abort-recursive-edit)
                           (lambda ()
                             (setq aborted t)
                             (throw 'test-abort 'aborted)))
                          ((symbol-function 'egfx-browser-edit-url)
                           (lambda () (interactive) (cl-incf edit-calls))))
                  (should (eq (catch 'test-abort (funcall click-cmd sgl-ev) 'no-abort)
                              'aborted))
                  (should aborted)
                  (should (null deferred))
                  (should (= edit-calls 0)))))
            ;; 4. Pressing `C-g' (`egfx-browser-quit-or-clear-find') inside a browser
            ;;    buffer while an orphaned minibuffer is active aborts the minibuffer.
            (set-window-buffer win b2)
            (let ((mbw (minibuffer-window (selected-frame)))
                  (aborted nil))
              (cl-letf (((symbol-function 'minibuffer-depth) (lambda () 1))
                        ((symbol-function 'active-minibuffer-window) (lambda () mbw))
                        ((symbol-function 'abort-recursive-edit)
                         (lambda ()
                           (setq aborted t)
                           (throw 'test-abort 'aborted))))
                (should (eq (catch 'test-abort (egfx-browser-quit-or-clear-find) 'no-abort)
                            'aborted))
                (should aborted))))
        (when (buffer-live-p b2) (kill-buffer b2))
        (when (buffer-live-p b1) (kill-buffer b1))))))

;; ---------------------------------------------------------------------------
;; P1 fixes: HTTP Auth security (#23), CodeMirror 5/6 Edit (#24), Clipping (#28)
;; ---------------------------------------------------------------------------

(ert-deftest egfx-browser-test-secure-url-and-loopback-userinfo ()
  (dolist (ok-url '("https://example.com/login"
                    "HTTPS://ACCOUNTS.EXAMPLE.COM/"
                    "http://localhost:8080/app"
                    "http://localhost"
                    "http://127.0.0.1:3000/"
                    "http://[::1]:8000/"))
    (should (egfx-browser--secure-url-p ok-url)))
  (dolist (bad-url '("http://example.com/"
                     "http://localhost.evil.io/"
                     "http://127.0.0.1.evil.io/"
                     "http://localhost:80@evil.example/"
                     "http://127.0.0.1:1@evil.example/"
                     "http://[::1]@evil.example/"
                     "https://"
                     "file:///tmp/index.html"
                     "about:blank"
                     ""
                     nil))
    (should-not (egfx-browser--secure-url-p bad-url)))
  (egfx-browser-test--with-profile
    (with-current-buffer (egfx-browser-open "https://example.com/")
      (egfx-browser-goto "http://localhost:8080/test")
      (should (eq (plist-get (egfx-browser-state) :security) 'local))
      (egfx-browser-goto "http://localhost:80@evil.example/")
      (should (eq (plist-get (egfx-browser-state) :security) 'insecure))
      (egfx-browser-goto "https://example.com/")
      (should (eq (plist-get (egfx-browser-state) :security) 'secure)))))

(ert-deftest egfx-browser-test-http-auth-confirmation-port-filter-and-gating ()
  ;; Real `.authinfo' file test: non-HTTP ports (SSH 22, Postgres 5432) MUST be excluded.
  (let* ((auth-file (make-temp-file "egfx-auth-"))
         (auth-sources (list auth-file))
         (auth-source-cache-expiry nil))
    (unwind-protect
        (progn
          (with-temp-file auth-file
            (insert "machine intranet.example.com port 22 login root password ssh-secret\n"
                    "machine intranet.example.com port 5432 login pg password db-secret\n"
                    "machine intranet.example.com port https login webuser password web-secret\n"))
          (egfx-browser-test--with-profile
            (egfx-browser-test--with-native-harness calls emit
              (let ((buf (egfx-browser-open "https://intranet.example.com/app"))
                    (confirms nil)
                    (typed nil)
                    (confirm-ans t))
                (cl-letf (((symbol-function 'egfx-browser--defer-interactive)
                           (lambda (b fn &optional on-abort)
                             (with-current-buffer b
                               (let ((done nil))
                                 (unwind-protect (progn (funcall fn) (setq done t))
                                   (unless done (when on-abort (funcall on-abort))))))))
                          ((symbol-function 'y-or-n-p)
                           (lambda (prompt)
                             (push prompt confirms)
                             (if (functionp confirm-ans) (funcall confirm-ans) confirm-ans)))
                          ((symbol-function 'read-string)
                           (lambda (prompt &rest _) (push prompt typed) "manual-u"))
                          ((symbol-function 'read-passwd)
                           (lambda (prompt &rest _) (push prompt typed) "manual-p")))
                  ;; 1. Single HTTPS entry confirmed -> sent; SSH/DB entries excluded.
                  (setq calls nil confirms nil typed nil confirm-ans t)
                  (funcall emit buf '(:type auth-requested :id 11
                                            :host "intranet.example.com" :realm "Corp"))
                  (should (= (length confirms) 1))
                  (should (string-match-p "webuser@intranet\\.example\\.com:https (Corp)" (car confirms)))
                  (should-not typed)
                  (let ((resp (cl-find-if (lambda (c) (eq (nth 1 c) 'auth-respond)) calls)))
                    (should (equal (nth 2 resp) '(11 t "webuser" "web-secret"))))
                  ;; 2. Declining confirmation falls back to manual prompt.
                  (setq calls nil confirms nil typed nil confirm-ans nil)
                  (funcall emit buf '(:type auth-requested :id 12
                                            :host "intranet.example.com" :realm "Corp"))
                  (should (= (length confirms) 1))
                  (should (= (length typed) 2))
                  (let ((resp (cl-find-if (lambda (c) (eq (nth 1 c) 'auth-respond)) calls)))
                    (should (equal (nth 2 resp) '(12 t "manual-u" "manual-p"))))
                  ;; 3. Quitting (C-g) cancels challenge without manual prompt.
                  (setq calls nil confirms nil typed nil
                        confirm-ans (lambda () (signal 'quit nil)))
                  (funcall emit buf '(:type auth-requested :id 13
                                            :host "intranet.example.com" :realm ""))
                  (should-not typed)
                  (let ((resp (cl-find-if (lambda (c) (eq (nth 1 c) 'auth-respond)) calls)))
                    (should (equal (nth 2 resp) '(13 nil "" ""))))
                  ;; 4. Page navigation during prompt blocks stale credential send.
                  (setq calls nil confirms nil typed nil
                        confirm-ans (lambda ()
                                      (setq egfx-browser--url "https://other.example/")
                                      t))
                  (funcall emit buf '(:type auth-requested :id 14
                                            :host "intranet.example.com" :realm ""))
                  (should (= (length typed) 2))
                  (let ((resp (cl-find-if (lambda (c) (eq (nth 1 c) 'auth-respond)) calls)))
                    (should (equal (nth 2 resp) '(14 t "manual-u" "manual-p"))))
                  ;; 5. Third-party host, insecure page, mixed-content URI, and proxy skip auth-source.
                  (with-current-buffer buf
                    (setq egfx-browser--url "https://intranet.example.com/app"))
                  (dolist (ev '((:type auth-requested :id 15 :host "evil.other.net" :realm "")
                                (:type auth-requested :id 16 :host "intranet.example.com.evil.io" :realm "")
                                (:type auth-requested :id 17 :host "http://sub.intranet.example.com/" :realm "")
                                (:type auth-requested :id 18 :host "intranet.example.com" :proxy t :realm "")))
                    (setq calls nil confirms nil typed nil confirm-ans t)
                    (funcall emit buf ev)
                    (should-not confirms)
                    (should (= (length typed) 2)))
                  (with-current-buffer buf
                    (setq egfx-browser--url "http://intranet.example.com/plain"))
                  (setq calls nil confirms nil typed nil confirm-ans t)
                  (funcall emit buf '(:type auth-requested :id 19
                                            :host "intranet.example.com" :realm ""))
                  (should-not confirms)
                  (should (= (length typed) 2)))
                (kill-buffer buf)))))
      (when (file-exists-p auth-file)
        (delete-file auth-file)))))

(ert-deftest egfx-browser-test-http-auth-multiple-entries-pick ()
  (egfx-browser-test--with-profile
    (egfx-browser-test--with-native-harness calls emit
      (let ((buf (egfx-browser-open "https://sub.example.com/"))
            (picks nil)
            (typed nil)
            (pick-fn #'cadr))
        (cl-letf (((symbol-function 'egfx-browser--defer-interactive)
                   (lambda (b fn &optional _abort) (with-current-buffer b (funcall fn))))
                  ((symbol-function 'auth-source-search)
                   (lambda (&rest spec)
                     (pcase (plist-get spec :host)
                       ("sub.example.com"
                        (list (list :host "sub.example.com" :user "alice" :port "443"
                                    :secret (lambda () "pw-a"))))
                       ("example.com"
                        (list (list :host "example.com" :user "bob" :port nil
                                    :secret (lambda () "pw-b")))))))
                  ((symbol-function 'completing-read)
                   (lambda (_prompt table &rest _)
                     (let ((cands (all-completions "" table)))
                       (push cands picks)
                       (funcall pick-fn cands))))
                  ((symbol-function 'read-string)
                   (lambda (p &rest _) (push p typed) "typed-u"))
                  ((symbol-function 'read-passwd)
                   (lambda (p &rest _) (push p typed) "typed-p")))
          (setq calls nil)
          (funcall emit buf '(:type auth-requested :id 21 :host "sub.example.com" :realm "R"))
          (should (equal (car picks)
                         '("alice@sub.example.com:443" "bob@example.com" "Type credentials manually")))
          (should-not typed)
          (let ((resp (cl-find-if (lambda (c) (eq (nth 1 c) 'auth-respond)) calls)))
            (should (equal (nth 2 resp) '(21 t "bob" "pw-b"))))
          ;; Picking manual option falls through to read-string/read-passwd.
          (setq calls nil typed nil pick-fn (lambda (c) (car (last c))))
          (funcall emit buf '(:type auth-requested :id 22 :host "sub.example.com" :realm "R"))
          (should (= (length typed) 2))
          (let ((resp (cl-find-if (lambda (c) (eq (nth 1 c) 'auth-respond)) calls)))
            (should (equal (nth 2 resp) '(22 t "typed-u" "typed-p")))))
        (kill-buffer buf)))))

(ert-deftest egfx-browser-test-edit-codemirror-scripts-and-recovery ()
  (let ((pick-js (egfx-browser--edit-pick-script))
        (push-js (egfx-browser--edit-push-script "edit_1" "line1\nline2" t t)))
    (dolist (needle '(".CodeMirror" ".cm-editor" "cmView" "state.doc.toString"
                      "cm6-noview" "cm5-noapi" "lastLine"))
      (should (string-match-p (regexp-quote needle) pick-js))
      (should (string-match-p (regexp-quote needle) push-js))))
  (egfx-browser-test--with-profile
    (with-current-buffer (egfx-browser-open "https://github.com/o/r/edit/main/README.md")
      (let ((browser (current-buffer))
            (egfx-browser-edit-focus-web-on-commit nil)
            (notes nil)
            (reply nil)
            (opened nil)
            (kill-ring nil)
            (kill-ring-yank-pointer nil)
            (interprogram-cut-function nil))
        (cl-letf (((symbol-function 'egfx-browser-eval-js)
                   (lambda (_script &optional cb) (when cb (funcall cb t reply)) 1))
                  ((symbol-function 'egfx-browser--notify)
                   (lambda (fmt &rest args) (push (apply #'format fmt args) notes)))
                  ((symbol-function 'egfx-browser--edit-open-buffer)
                   (lambda (&rest _) (setq opened t))))
          ;; Refusal messages on pick never open an edit buffer.
          (dolist (case '(("{\"found\":false,\"reason\":\"cm6-noview\"}"
                           "Code editor's text cannot be reached (no CodeMirror 6 view)")
                          ("{\"found\":false,\"reason\":\"cm5-noapi\"}"
                           "Code editor's text cannot be reached (no CodeMirror 5 API)")
                          ("{\"found\":false,\"reason\":\"editor-error\"}"
                           "Code editor raised an error; text was not read or written")
                          ("{\"found\":false}"
                           "No editable textarea or input field found on page")))
            (setq reply (car case) notes nil opened nil)
            (with-current-buffer browser (egfx-browser-edit-field))
            (should-not opened)
            (should (equal notes (list (cadr case)))))
          ;; Failed commit copies text to kill-ring; successful commit does not.
          (dolist (case '((egfx-browser-edit-commit "{\"ok\":false,\"reason\":\"cm6-noview\"}"
                           "Code editor's text cannot be reached (no CodeMirror 6 view); text copied to kill ring" t)
                          (egfx-browser-edit-commit "{\"ok\":false,\"reason\":\"readonly\"}"
                           "Code editor is read-only; text not written; text copied to kill ring" t)
                          (egfx-browser-edit-commit "{\"ok\":false,\"reason\":\"missing\"}"
                           "Web field no longer exists in page; text copied to kill ring" t)
                          (egfx-browser-edit-commit "{\"ok\":true,\"len\":12}"
                           "Updated web field (12 chars)" nil)
                          (egfx-browser-edit-sync "{\"ok\":false,\"reason\":\"readonly\"}"
                           "Code editor is read-only; text not written" nil)))
            (setq reply (nth 1 case) notes nil kill-ring nil kill-ring-yank-pointer nil)
            (let ((ebuf (generate-new-buffer "*egfx-edit-cm-test*")))
              (unwind-protect
                  (with-current-buffer ebuf
                    (insert "edited-value")
                    (setq egfx-browser-edit--target-buffer browser
                          egfx-browser-edit--field-id "T")
                    (egfx-browser-edit-mode 1)
                    (funcall (nth 0 case)))
                (when (buffer-live-p ebuf) (kill-buffer ebuf))))
            (should (equal notes (list (nth 2 case))))
            (should (equal kill-ring (and (nth 3 case) '("edited-value"))))))))))

(ert-deftest egfx-browser-test-clip-engine-sanitizes-ol-start-and-promotes-diagrams ()
  (let* ((root (egfx-browser--package-root))
         (engine-file (expand-file-name "assets/egfx-clip-engine.js" root))
         (src (with-temp-buffer
                (insert-file-contents engine-file)
                (buffer-string))))
    (should (string-match-p "function sanitizeOrderedListStarts" src))
    (should (string-match-p "function promoteDiagramContainers" src))
    (should (string-match-p "function promoteAriaTables" src))
    (should (string-match-p "function resolveArticleMetadata" src))
    (should (string-match-p "foucRevealed" src))
    (should (string-match-p "CLUTTER_IMAGE_WRAPPER_RE" src))
    (should (string-match-p "sanitizeOrderedListStarts(workDoc)" src))
    (should (string-match-p "sanitizeOrderedListStarts(holder)" src))
    (should (string-match-p "table,\\[role=\"table\"\\],\\[role=\"grid\"\\]"
                            (egfx-browser--hints-collect-script 'table "asdf")))))

(ert-deftest egfx-browser-test-keybindings-customization-and-dynamic-menu ()
  "Verify Issue #20 keybinding customization, style-switch survival, and dynamic `?' mirror."
  (egfx-browser-test--with-profile
    (let ((orig-style egfx-browser-keymap-style)
          (orig-kb egfx-browser-keybindings)
          (b1 nil))
      (unwind-protect
          (progn
            ;; 1. Declarative `egfx-browser-keybindings' overrides on top of `vimium',
            ;;    preserving sibling prefix keys (`g g' / `g t'), allowing unbinds (`nil'),
            ;;    and refusing bare ESC.
            (customize-set-variable 'egfx-browser-keymap-style 'vimium)
            (customize-set-variable
             'egfx-browser-keybindings
             '(("h"        . egfx-browser-back)
               ("l"        . egfx-browser-forward)
               ("DEL"      . egfx-browser-back)
               ("<"        . egfx-browser-scroll-top)
               (">"        . egfx-browser-scroll-bottom)
               ("w"        . egfx-browser-copy-url)
               ("g x"      . egfx-browser-close)
               ("C-s"      . nil)
               ("<escape>" . egfx-browser-close)
               ("ESC"      . egfx-browser-close)))
            (setq b1 (egfx-browser-open "https://example.org/keys"))
            (with-current-buffer b1
              (should (eq (current-local-map) egfx-browser-mode-map))
              (should (eq (lookup-key egfx-browser-mode-map (kbd "h")) #'egfx-browser-back))
              (should (eq (lookup-key egfx-browser-mode-map (kbd "l")) #'egfx-browser-forward))
              (should (eq (lookup-key egfx-browser-mode-map (kbd "DEL")) #'egfx-browser-back))
              (should (eq (lookup-key egfx-browser-mode-map (kbd "<")) #'egfx-browser-scroll-top))
              (should (eq (lookup-key egfx-browser-mode-map (kbd ">")) #'egfx-browser-scroll-bottom))
              (should (eq (lookup-key egfx-browser-mode-map (kbd "w")) #'egfx-browser-copy-url))
              ;; Multi-key override `g x' preserves sibling `g g' & `g t'
              (should (eq (lookup-key egfx-browser-mode-map (kbd "g x")) #'egfx-browser-close))
              (should (eq (lookup-key egfx-browser-mode-map (kbd "g g")) #'egfx-browser-scroll-top))
              (should (eq (lookup-key egfx-browser-mode-map (kbd "g t")) #'egfx-browser-tab-next))
              ;; Unbound key `C-s' is removed from the preset (falls through cleanly)
              (should-not (lookup-key egfx-browser-mode-map (kbd "C-s")))
              ;; Bare ESC remains strictly unbound (and Meta prefix stays intact)
              (should-not (lookup-key egfx-browser-mode-map (kbd "<escape>")))
              (should-not (eq (lookup-key egfx-browser-mode-map (kbd "ESC"))
                              #'egfx-browser-close))
              (should (eq (lookup-key egfx-browser-mode-map (kbd "M-i"))
                          #'egfx-browser-focus-input))
              ;; Base preset keymap stays unmutated
              (should (eq (lookup-key egfx-browser-vimium-mode-map (kbd "h"))
                          #'egfx-browser-scroll-left)))
            ;; Sidebar inherits custom overrides through `egfx-browser-mode-map'
            (should (eq (lookup-key egfx-browser-tabs-mode-map (kbd "h")) #'egfx-browser-back))
            (should (eq (lookup-key egfx-browser-tabs-mode-map (kbd "w")) #'egfx-browser-copy-url))

            ;; 2. Dynamic `?' transient menu mirrors overridden keys and resolves
            ;;    cross-column `<' vs `< <' prefix collisions cleanly.
            (let* ((groups (egfx-browser--menu-resolve-groups egfx-browser--vimium-menu-specs))
                   (flat (apply #'append groups))
                   (by-cmd (mapcar (lambda (sp) (cons (egfx-browser--menu-spec-command sp) (car sp)))
                                   flat)))
              (should (equal (alist-get 'egfx-browser-back by-cmd) "h"))
              (should (equal (alist-get 'egfx-browser-forward by-cmd) "l"))
              (should (equal (alist-get 'egfx-browser-scroll-top by-cmd) "<"))
              (should (equal (alist-get 'egfx-browser-scroll-bottom by-cmd) ">"))
              (should (equal (alist-get 'egfx-browser-copy-url by-cmd) "w"))
              ;; `< <' was shadowed by `<' -> falls back to `[ T' without colliding
              (should (equal (alist-get 'egfx-browser-tab-move-left by-cmd) "[ T"))
              (should (equal (alist-get 'egfx-browser-tab-move-right by-cmd) "] T")))

            ;; 3. Direct `keymap-set' on `egfx-browser-mode-map' works in BOTH styles
            ;;    and survives live `egfx-browser-keymap-style' switches.
            (customize-set-variable 'egfx-browser-keybindings nil)
            (unwind-protect
                (progn
                  (keymap-set egfx-browser-mode-map "w" #'egfx-browser-copy-url)
                  (should (eq (lookup-key egfx-browser-mode-map (kbd "w")) #'egfx-browser-copy-url))
                  (customize-set-variable 'egfx-browser-keymap-style 'default)
                  (should (eq (lookup-key egfx-browser-mode-map (kbd "w")) #'egfx-browser-copy-url))
                  (customize-set-variable 'egfx-browser-keymap-style 'vimium)
                  (should (eq (lookup-key egfx-browser-mode-map (kbd "w")) #'egfx-browser-copy-url)))
              (keymap-unset egfx-browser-mode-map "w" t))

            ;; 4. Plain `setq' (without `setopt') is picked up automatically on sync.
            (setq egfx-browser-keybindings '(("h" . egfx-browser-back)))
            (egfx-browser--active-mode-map)
            (should (eq (lookup-key egfx-browser-mode-map (kbd "h")) #'egfx-browser-back)))
        (when (buffer-live-p b1) (kill-buffer b1))
        (customize-set-variable 'egfx-browser-keybindings orig-kb)
        (customize-set-variable 'egfx-browser-keymap-style orig-style)))))

(ert-deftest egfx-browser-test-cookie-export-formats-roundtrip-and-api ()
  "Verify Issue #29 cookie export formats, 0600 permissions, round-trip import, and API."
  (egfx-browser-test--with-profile
    (let* ((tmp-dir (make-temp-file "egfx-ck-exp-" t))
           (future (+ (truncate (float-time)) 86400))
           (sample-raw
            (list `((name . "SID") (value . "tok_secret_1") (domain . ".github.com")
                    (path . "/") (expires . ,future) (secure . t) (httpOnly . t)
                    (session . :false) (sameSite . "Lax"))
                  `((name . "XSESSION") (value . "sess_val") (domain . "api.github.com")
                    (path . "/v1") (expires . 0) (secure . :false) (httpOnly . :false)
                    (session . t) (sameSite . "None"))
                  `((name . "XSECURE") (value . "x_ok") (domain . ".github.com")
                    (path . "/") (expires . ,future) (secure . t) (httpOnly . :false)
                    (session . :false) (sameSite . "None"))
                  `((name . "OTHER") (value . "other_site") (domain . ".example.org")
                    (path . "/") (expires . ,future) (secure . t) (httpOnly . t)
                    (session . :false) (sameSite . "Strict"))))
           (sample-origins
            '(((origin . "https://github.com")
               (localStorage . (((name . "jwt") (value . "eyJ_mock_token")))))))
           (b-pub nil)
           (b-priv nil))
      (unwind-protect
          (progn
            ;; 1. Pure serializer invariants & round-trip through `egfx-browser--import-parse-file'
            (let* ((canon (egfx-browser--cookies-canonicalize sample-raw))
                   (ss-file (expand-file-name "state.json" tmp-dir))
                   (js-file (expand-file-name "cookies.json" tmp-dir))
                   (ns-file (expand-file-name "cookies.txt" tmp-dir))
                   (ss-txt (egfx-browser--cookies-serialize canon 'storage-state sample-origins))
                   (js-txt (egfx-browser--cookies-serialize canon 'json))
                   (ns-txt (egfx-browser--cookies-serialize canon 'netscape)))
              (egfx-browser--write-secret-file ss-file ss-txt)
              (egfx-browser--write-secret-file js-file js-txt)
              (egfx-browser--write-secret-file ns-file ns-txt)
              ;; Check 0600 permissions on POSIX
              (unless (memq system-type '(windows-nt ms-dos))
                (should (= (logand (file-modes ss-file) #o777) #o600)))
              ;; Playwright storageState schema: session expires == -1, insecure SameSite=None -> Lax
              (let* ((parsed-ss (json-parse-string ss-txt :object-type 'alist
                                                   :array-type 'list :false-object :false))
                     (pw-cks (alist-get 'cookies parsed-ss))
                     (pw-xsess (cl-find "XSESSION" pw-cks :key (lambda (c) (alist-get 'name c)) :test #'equal))
                     (pw-xsec (cl-find "XSECURE" pw-cks :key (lambda (c) (alist-get 'name c)) :test #'equal)))
                (should (= (alist-get 'expires pw-xsess) -1))
                (should (equal (alist-get 'sameSite pw-xsess) "Lax"))
                (should (equal (alist-get 'sameSite pw-xsec) "None"))
                (should (= (length (alist-get 'origins parsed-ss)) 1)))
              ;; Netscape format starts with canonical header and `#HttpOnly_' prefix
              (should (string-prefix-p "# Netscape HTTP Cookie File\n" ns-txt))
              (should (string-match-p "^#HttpOnly_\\.github\\.com\tTRUE\t/\tTRUE\t" ns-txt))
              ;; Round-trip import verification across all 3 formats
              (let ((rt-ss (egfx-browser--import-parse-file ss-file))
                    (rt-js (egfx-browser--import-parse-file js-file))
                    (rt-ns (egfx-browser--import-parse-file ns-file)))
                (should (eq (plist-get rt-ss :format) 'storage-state))
                (should (= (length (plist-get rt-ss :cookies)) 4))
                (should (= (length (plist-get rt-ss :origins)) 1))
                (should (eq (plist-get rt-js :format) 'json-array))
                (should (= (length (plist-get rt-js :cookies)) 4))
                (should (eq (plist-get rt-ns :format) 'netscape))
                (should (= (length (plist-get rt-ns :cookies)) 4))
                (let ((sid (cl-find "SID" (plist-get rt-ns :cookies)
                                    :key (lambda (c) (plist-get c :name)) :test #'equal)))
                  (should (plist-get sid :http-only))
                  (should (equal (plist-get sid :value) "tok_secret_1")))))

            ;; 2. Public async & file export API with domain filtering + private-tab guard
            (setq b-pub (egfx-browser-open "https://gist.github.com/u/1"))
            (setq b-priv (egfx-browser-open-private "https://github.com/secret"))
            (let ((egfx-browser--export-cookies-test-hook
                   (lambda (_target _buf) sample-raw))
                  (cb-res nil)
                  (out-path (expand-file-name "gh-export.json" tmp-dir)))
              ;; Refuses ephemeral private tabs
              (with-current-buffer b-priv
                (should-error (egfx-browser-export-cookies-async #'ignore) :type 'user-error))
              ;; Default scope on gist.github.com exports github.com + api.github.com (3 cookies, excludes example.org)
              (with-current-buffer b-pub
                (egfx-browser-export-cookies
                 out-path 'storage-state 'current-site nil
                 (lambda (ok res err) (setq cb-res (list ok res err)))))
              (should (car cb-res))
              (should (= (plist-get (cadr cb-res) :count) 3))
              (should (file-exists-p out-path))
              ;; `all' scope exports all 4 cookies across domains
              (setq cb-res nil)
              (with-current-buffer b-pub
                (egfx-browser-export-cookies-async
                 (lambda (ok data err) (setq cb-res (list ok data err)))
                 'all nil))
              (should (car cb-res))
              (should (= (length (plist-get (cadr cb-res) :cookies)) 4))
              ;; Privacy menu exposes `E' -> `egfx-browser-export-cookies'
              (should (string-match-p
                       "egfx-browser-export-cookies"
                       (format "%S" (get 'egfx-browser-privacy-menu 'transient--layout))))))
        (when (buffer-live-p b-priv) (kill-buffer b-priv))
        (when (buffer-live-p b-pub) (kill-buffer b-pub))
        (when (file-directory-p tmp-dir)
          (ignore-errors (delete-directory tmp-dir t)))))))

(ert-deftest egfx-browser-test-mode-hook-and-hide-mode-line ()
  "Verify Issue #32 `egfx-browser-mode-hook' fires and preserves hidden `mode-line-format'."
  (egfx-browser-test--with-profile
    (let* ((ran nil)
           (hide-ml (lambda ()
                      (push (current-buffer) ran)
                      (setq-local mode-line-format nil)))
           (egfx-browser-mode-hook (cons hide-ml egfx-browser-mode-hook))
           (buf nil))
      (should (boundp 'egfx-browser-mode-hook))
      (unwind-protect
          (progn
            (setq buf (egfx-browser-open "https://example.com/hook-test"))
            (should (memq buf ran))
            (with-current-buffer buf
              (should (derived-mode-p 'egfx-browser-mode))
              (should (local-variable-p 'mode-line-format))
              (should (null mode-line-format))
              ;; Simulate PiP entering and closing: saved local `nil' must remain `nil'
              (setq egfx-browser--pip-saved-mode-line
                    (cons (local-variable-p 'mode-line-format) mode-line-format))
              (setq-local mode-line-format '(:eval (egfx-browser--pip-mode-line)))
              (setq egfx-browser--pip-buffer buf)
              (egfx-browser-pip-close)
              (should (local-variable-p 'mode-line-format))
              (should (null mode-line-format))))
        (when (buffer-live-p buf) (kill-buffer buf))))))

(ert-deftest egfx-browser-test-direct-entry-start-page-and-session-restore ()
  "Verify `egfx-browser', built-in offline start page, and `M r' session restore."
  (egfx-browser-test--with-profile
    (let ((egfx-browser--start-session-dismissed nil)
          (loaded-html nil)
          (loaded-urls nil))
      (cl-letf (((symbol-function 'egfx-browser--call)
                 (lambda (_cv action &rest args)
                   (pcase action
                     ('load-html (setq loaded-html (car args)) t)
                     ('load-url (push (car args) loaded-urls) t)
                     (_ t)))))
        ;; Seed a bookmark, a distinct history item, and a saved session
        (egfx-browser--store-bookmark-put "https://docs.example/guide" "Guide Docs" "Work")
        (egfx-browser--store-record-visit "https://docs.example/guide" "Guide Docs" t)
        (egfx-browser--store-record-visit "https://news.example/today" "Daily News" nil)
        (let ((s1 (egfx-browser-open "https://alpha.example/one"))
              (s2 (egfx-browser-open "https://beta.example/two")))
          (with-current-buffer s1 (setq egfx-browser--title "Alpha One"))
          (with-current-buffer s2 (setq egfx-browser--title "Beta Two"))
          (should (= (egfx-browser-session-save "default") 2))
          (kill-buffer s1)
          (kill-buffer s2))
        (should (null (egfx-browser--all-buffers)))

        ;; 1. `egfx-browser' opens built-in offline start page without prompting
        (let* ((egfx-browser-home-url "about:start")
               (egfx-browser-restore-session-on-startup 'ask)
               (egfx-browser--startup-session-checked nil)
               (start-buf (egfx-browser)))
          (unwind-protect
              (progn
                (should (buffer-live-p start-buf))
                (should (equal (plist-get (egfx-browser-state start-buf) :url) "about:start"))
                (should (equal (plist-get (egfx-browser-state start-buf) :title) "New Tab"))
                (should (string-match-p "New Tab" (buffer-name start-buf)))
                (should (stringp loaded-html))
                ;; Start page includes search form, bookmarks, deduplicated history,
                ;; engine chips, shortcut hints, and previous-session restore banner.
                (should (string-match-p "data-egfx-start='1'" loaded-html))
                (should (string-match-p "Guide Docs" loaded-html))
                (should (string-match-p "Daily News" loaded-html))
                (should (string-match-p "Restore previous session" loaded-html))
                (should (string-match-p "2 tabs" loaded-html))
                (should (string-match-p "Alpha One" loaded-html))
                ;; Bookmarking start page is rejected; session save skips start page
                (with-current-buffer start-buf
                  (should-error (egfx-browser-bookmark-toggle) :type 'user-error)
                  (should (= (egfx-browser-session-save "tmp-empty") 0)))
                ;; Calling `egfx-browser' again switches to existing tab without opening another
                (let ((other (get-buffer-create "*egfx-browser-test-scratch*")))
                  (unwind-protect
                      (progn
                        (switch-to-buffer other)
                        (should (eq (egfx-browser) start-buf))
                        (should (= (length (egfx-browser--all-buffers)) 1)))
                    (when (buffer-live-p other) (kill-buffer other))))
                ;; Prefix arg (`C-u') opens a fresh start-page tab
                (let ((second (egfx-browser '(4))))
                  (should (buffer-live-p second))
                  (should-not (eq second start-buf))
                  (should (equal (plist-get (egfx-browser-state second) :url) "about:start"))
                  (kill-buffer second))
                ;; `egfx-browser-edit-url' starts with empty initial text on start page
                (let ((seen-init :unset))
                  (cl-letf (((symbol-function 'read-string)
                             (lambda (_p &optional init &rest _)
                               (setq seen-init init)
                               "")))
                    (with-current-buffer start-buf
                      (egfx-browser-edit-url))
                    (should (equal seen-init ""))))
                ;; Bridge `egfx:start:open-bg:' opens background tab; foreign pages are blocked
                (with-current-buffer start-buf
                  (egfx-browser--handle-web-message "egfx:start:open-bg:https://bg.example/"))
                (let ((bg-buf (cl-find-if
                               (lambda (b)
                                 (equal (plist-get (egfx-browser-state b) :url)
                                        "https://bg.example/"))
                               (egfx-browser--all-buffers))))
                  (should (buffer-live-p bg-buf))
                  (with-current-buffer bg-buf
                    ;; Must ignore spoofed `egfx:start:*' from non-start URL
                    (egfx-browser--handle-web-message "egfx:start:open:https://evil.example/")
                    (should (equal egfx-browser--url "https://bg.example/")))
                  (kill-buffer bg-buf))
                ;; Bridge `egfx:start:restore' restores saved tabs and closes sole empty start tab
                (with-current-buffer start-buf
                  (egfx-browser--handle-web-message "egfx:start:restore"))
                (should-not (buffer-live-p start-buf))
                (let ((urls (mapcar (lambda (b) (plist-get (egfx-browser-state b) :url))
                                    (egfx-browser--ordered-tabs))))
                  (should (= (length urls) 2))
                  (should (member "https://alpha.example/one" urls))
                  (should (member "https://beta.example/two" urls))))
            (mapc #'kill-buffer (copy-sequence (egfx-browser--all-buffers)))))

        ;; 2. `M' session menu exposes `r'/`v'/`l'/`X' with zero collisions,
        ;;    and single-session interactive `egfx-browser-session-restore' needs no prompt.
        (let ((layout-str (format "%S" (get 'egfx-browser-session-menu 'transient--layout))))
          (should (string-match-p "egfx-browser-session-restore" layout-str))
          (should (string-match-p "egfx-browser-session-save" layout-str))
          (should (string-match-p "egfx-browser-session-list" layout-str))
          (should (string-match-p "egfx-browser-session-delete" layout-str)))
        (let ((toast-buf (car (egfx-browser--session-toast-render 2 #'ignore 38))))
          (unwind-protect
              (with-current-buffer toast-buf
                (should (string-match-p "M r" (buffer-string))))
            (when (buffer-live-p toast-buf) (kill-buffer toast-buf))))
        (egfx-browser-session-delete "tmp-empty")
        (let ((prompted nil))
          (cl-letf (((symbol-function 'completing-read)
                     (lambda (&rest _) (setq prompted t) "default")))
            (let ((start-only (egfx-browser)))
              (should (buffer-live-p start-only))
              (call-interactively #'egfx-browser-session-restore)
              (should-not prompted)
              (should-not (buffer-live-p start-only))
              (should (= (length (egfx-browser--ordered-tabs)) 2))
              (mapc #'kill-buffer (copy-sequence (egfx-browser--all-buffers))))))))))

(ert-deftest egfx-browser-test-kernel-capability-gate-and-fallback-upgrade ()
  "Verify Issue #33 root fixes: capability gating before Quick Action recording,
Python fallback upgrade detection, and `egfx-browser-doctor' kernel reporting."
  (egfx-browser-test--with-profile
    (egfx-browser-test--with-native-harness _calls _emit
      (let* ((buf (egfx-browser-open "https://example.com/quick-action"))
             (trace-started nil)
             (egfx-browser--client-proc nil)
             (egfx-browser--client-authed nil)
             (egfx-browser--client-engine nil)
             (egfx-browser--client-capabilities nil)
             (process-environment
              (cons "EGFX_BROWSER_FORCE_PYTHON_CTL=1" process-environment)))
        (unwind-protect
            (progn
              ;; 1. Under Python fallback, `egfx-browser-syscall-record' fails fast BEFORE
              ;;    invoking `startTrace()' and never leaves `egfx-browser--syscall-recording' set.
              (cl-letf (((symbol-function 'egfx-browser--io-bus-eval)
                         (lambda (expr _req-clip cb)
                           (when (string-match-p "startTrace" expr)
                             (setq trace-started t))
                           (funcall cb t "{\"ok\":true}")))
                        ((symbol-function 'egfx-browser--client-rpc-sync)
                         (lambda (method _params &optional _timeout)
                           (pcase method
                             ("server.status"
                              '((engine . "python-fallback")
                                (protocol_rev . 13)
                                (capabilities . ["sessions" "tabs" "remote"])))
                             (_ (error "Unexpected RPC on fallback: %s" method))))))
                (with-current-buffer buf
                  (let ((err (should-error (egfx-browser-syscall-record) :type 'user-error)))
                    (should (string-match-p "egfx-meshd" (error-message-string err)))
                    (should (string-match-p "egfx-install-native" (error-message-string err))))
                  (should-not trace-started)
                  (should-not egfx-browser--syscall-recording)
                  (should-error (egfx-browser-memory-search "rust") :type 'user-error)
                  (should-error (egfx-browser-watch-list) :type 'user-error)
                  (should-error (egfx-browser-process-list) :type 'user-error)))

              ;; 2. Stale check upgrades running Python fallback once a Rust kernel exists.
              (let ((fake-bin (make-temp-file
                               "egfx-meshd-stub-" nil
                               (if (eq system-type 'windows-nt) ".exe" ""))))
                (unwind-protect
                    (progn
                      (set-file-modes fake-bin #o755)
                      (let ((process-environment
                             (cons (concat "EGFX_BROWSER_KERNEL_BIN=" fake-bin)
                                   (cl-remove-if
                                    (lambda (s) (string-prefix-p "EGFX_BROWSER_FORCE_PYTHON_CTL=" s))
                                    process-environment))))
                        (should (equal (egfx-browser--client-rust-daemon-bin nil nil) fake-bin))
                        (should (egfx-browser--client-broker-stale-p
                                 `((engine . "python-fallback")
                                   (protocol_rev . 13)
                                   (code_fingerprint . ,(egfx-browser--client-code-fingerprint))
                                   (started_at . ,(+ (float-time) 60)))))
                        (should (egfx-browser--client-broker-stale-p
                                 `((version . 1)
                                   (protocol_rev . 13)
                                   (code_fingerprint . ,(egfx-browser--client-code-fingerprint))
                                   (started_at . ,(+ (float-time) 60)))))
                        (should-not (egfx-browser--client-broker-stale-p
                                     `((engine . "rust-kernel")
                                       (protocol_rev . 14)
                                       (code_fingerprint . ,(egfx-browser--client-code-fingerprint))
                                       (started_at . ,(+ (float-time) 60)))))))
                  (ignore-errors (delete-file fake-bin))))

              ;; 3. `egfx-browser-doctor' surfaces runtime kernel & headless host diagnostics.
              (let ((doc (egfx-browser-doctor)))
                (should (plist-member doc :kernel-engine))
                (should (plist-member doc :kernel-binary))
                (should (plist-member doc :headless-host-binary))
                (should (cl-some (lambda (item)
                                   (string-match-p "Rust runtime kernel" (car item)))
                                 (plist-get doc :optional)))
                (should (cl-some (lambda (item)
                                   (string-match-p "egfx-install-native RET egfx-browser-host" (nth 2 item)))
                                 (plist-get doc :optional)))))
          (when (buffer-live-p buf) (kill-buffer buf)))))))

(ert-deftest egfx-browser-test-syscall-httponly-cookie-sync-and-headless-host-gate ()
  "Verify Quick Action save flushes HttpOnly cookies, and headless-host gating works."
  (egfx-browser-test--with-profile
    (egfx-browser-test--with-native-harness _calls _emit
      (let* ((buf (egfx-browser-open "https://auth.example/app"))
             (priv-buf (egfx-browser-open-private "https://auth.example/private"))
             (rpc-seq nil)
             (egfx-browser--client-proc nil)
             (egfx-browser--client-authed nil)
             (egfx-browser--client-engine nil)
             (egfx-browser--client-capabilities nil)
             (fake-cookies
              '(((name . "SESSION") (value . "secret_http_only")
                 (domain . "auth.example") (path . "/")
                 (httpOnly . t) (secure . :json-false)))))
        (unwind-protect
            (progn
              ;; 1. Non-private Quick Action save pushes HttpOnly cookies BEFORE `syscall.compile'.
              (cl-letf (((symbol-function 'egfx-browser--export-buffer-cookies-async)
                         (lambda (_b cb) (funcall cb fake-cookies)))
                        ((symbol-function 'egfx-browser--io-bus-eval)
                         (lambda (expr _req-clip cb)
                           (if (string-match-p "startTrace" expr)
                               (funcall cb t "{\"ok\":true}")
                             (funcall cb t "{\"started_at\":1.0,\"page_url\":\"https://auth.example/app\",\"inputs\":[],\"entries\":[{\"method\":\"GET\",\"url\":\"https://auth.example/api\",\"status\":200,\"gesture_epoch\":1}]}"))))
                        ((symbol-function 'egfx-browser--client-rpc-sync)
                         (lambda (method params &optional _timeout)
                           (push (cons method params) rpc-seq)
                           (pcase method
                             ("server.status"
                              '((engine . "rust-kernel")
                                (protocol_rev . 14)
                                (capabilities . ["sessions" "tabs" "remote" "proc" "syscall"])))
                             ("remote.push_cookies" '((ok . t) (count . 1)))
                             ("syscall.compile"
                              '((ok . t) (syscall . ((name . "authed-call") (params . []) (steps . [((method . "GET"))])))))))))
                (with-current-buffer buf
                  (should (equal (egfx-browser-syscall-record) '(:recording t)))
                  (let ((compiled (egfx-browser-syscall-record "authed-call")))
                    (should (alist-get 'ok compiled))))
                (let* ((ordered (nreverse (copy-sequence rpc-seq)))
                       (methods (mapcar #'car ordered))
                       (push-pos (cl-position "remote.push_cookies" methods :test #'equal))
                       (comp-pos (cl-position "syscall.compile" methods :test #'equal))
                       (push-params (cdr (assoc "remote.push_cookies" ordered))))
                  (should (integerp push-pos))
                  (should (integerp comp-pos))
                  (should (< push-pos comp-pos))
                  (should (= (length (alist-get "cookies" push-params nil nil #'equal)) 1))))

              ;; 2. Private tab recording never pushes cookies into persistent OriginVault.
              (setq rpc-seq nil)
              (cl-letf (((symbol-function 'egfx-browser--export-buffer-cookies-async)
                         (lambda (_b _cb) (error "Private tab must not export cookies")))
                        ((symbol-function 'egfx-browser--io-bus-eval)
                         (lambda (expr _req-clip cb)
                           (if (string-match-p "startTrace" expr)
                               (funcall cb t "{\"ok\":true}")
                             (funcall cb t "{\"started_at\":1.0,\"page_url\":\"https://auth.example/private\",\"inputs\":[],\"entries\":[{\"method\":\"GET\",\"url\":\"https://auth.example/api\",\"status\":200,\"gesture_epoch\":1}]}"))))
                        ((symbol-function 'egfx-browser--client-rpc-sync)
                         (lambda (method params &optional _timeout)
                           (push (cons method params) rpc-seq)
                           (pcase method
                             ("server.status"
                              '((engine . "rust-kernel")
                                (protocol_rev . 14)
                                (capabilities . ["sessions" "tabs" "remote" "proc" "syscall"])))
                             ("syscall.compile"
                              '((ok . t) (syscall . ((name . "priv-call") (params . []) (steps . [((method . "GET"))])))))))))
                (with-current-buffer priv-buf
                  (should (equal (egfx-browser-syscall-record) '(:recording t)))
                  (should (alist-get 'ok (egfx-browser-syscall-record "priv-call"))))
                (should-not (assoc "remote.push_cookies" rpc-seq)))

              ;; 3. Local Keep Alive (`proc.bg`) & force-browser Quick Action fail fast
              ;;    when `headless-host' capability is absent, with actionable hint & grammar.
              (cl-letf (((symbol-function 'egfx-browser--active-online-remote-entry)
                         (lambda (&optional _b) nil))
                        ((symbol-function 'egfx-browser--client-headless-host-bin)
                         (lambda (&optional _r _allow) nil))
                        ((symbol-function 'egfx-browser--client-rpc-sync)
                         (lambda (method _params &optional _timeout)
                           (pcase method
                             ("server.status"
                              '((engine . "rust-kernel")
                                (protocol_rev . 14)
                                (worker_available . nil)
                                (capabilities . ["sessions" "tabs" "remote" "proc" "syscall"])))
                             (_ (error "Unexpected RPC without headless-host: %s" method))))))
                (with-current-buffer buf
                  (let ((err-bg (should-error (egfx-browser-process-bg) :type 'user-error))
                        (err-fb (should-error (egfx-browser-syscall-run "authed-call" nil t)
                                              :type 'user-error)))
                    (should (string-match-p "24/7 Keep Alive requires `egfx-browser-host'"
                                            (error-message-string err-bg)))
                    (should (string-match-p "egfx-install-native RET egfx-browser-host"
                                            (error-message-string err-bg)))
                    (should (string-match-p "Browser-mode Quick Actions require `egfx-browser-host'"
                                            (error-message-string err-fb))))))

              ;; 4. Cached `egfx-browser-host' is discovered under `<XDG_CACHE_HOME>/emacs-gfx/native/egfx-browser-host/2/'.
              (let* ((tmp-xdg (make-temp-file "egfx-host-xdg-" t))
                     (tmp-pkg (make-temp-file "egfx-host-pkg-" t))
                     (sfx (if (eq system-type 'windows-nt) ".exe" ""))
                     (cached-host (expand-file-name
                                   (concat "emacs-gfx/native/egfx-browser-host/2/egfx-browser-host" sfx)
                                   tmp-xdg)))
                (unwind-protect
                    (progn
                      (make-directory (file-name-directory cached-host) t)
                      (write-region "#!/bin/sh\necho egfx-browser-host\n" nil cached-host nil 'silent)
                      (set-file-modes cached-host #o755)
                      (let ((process-environment
                             (cons (concat "XDG_CACHE_HOME=" tmp-xdg)
                                   (cl-remove-if
                                    (lambda (s) (string-prefix-p "EGFX_BROWSER_HOST_BIN=" s))
                                    process-environment))))
                        (should (equal (egfx-browser--client-headless-host-bin tmp-pkg nil)
                                       cached-host))))
                  (ignore-errors (delete-directory tmp-xdg t))
                  (ignore-errors (delete-directory tmp-pkg t)))))
          (when (buffer-live-p buf) (kill-buffer buf))
          (when (buffer-live-p priv-buf) (kill-buffer priv-buf)))))))

(ert-deftest egfx-browser-test-scratch-session-gc-and-start-close-preserves-default ()
  "Verify dead `scratch-<pid>' sessions are pruned/hidden and closing empty start page keeps `default'."
  (egfx-browser-test--with-profile
    (let* ((dead-sid "scratch-99999999")
           (live-sid (format "scratch-%d" (emacs-pid)))
           (b1 (egfx-browser-open "https://keep-me.example/1"))
           (b2 (egfx-browser-open "https://keep-me.example/2")))
      (should (= (egfx-browser-session-save "default") 2))
      (should (= (egfx-browser-session-save dead-sid) 2))
      (should (= (egfx-browser-session-save live-sid) 2))
      (kill-buffer b1)
      (kill-buffer b2)
      ;; Simulate a v4 session with 0 tabs that still had a stale v3 `sessions' row
      (egfx-browser--store-v4-ensure-session "remote:ghost" "remote:ghost" "named" "")
      (when-let* ((db (egfx-browser--store-db)))
        (sqlite-execute
         db
         "INSERT OR REPLACE INTO sessions
            (name, position, url, title, zoom, pinned, scroll_x, scroll_y, active, profile, saved_at)
          VALUES ('remote:ghost', 0, 'https://ghost.example/', 'Ghost', 1.0, 0, 0, 0, 1, 'default', 1.0)"))
      ;; 1. Listing sessions prunes dead `scratch-<pid>', hides live `scratch-<pid>',
      ;;    and refuses to resurrect 0-tab v4 sessions from legacy `sessions' rows.
      (let ((names (egfx-browser--store-session-names))
            (all-with-scratch (egfx-browser--store-session-names t)))
        (should (equal names '("default")))
        (should-not (member dead-sid all-with-scratch))
        (should (member live-sid all-with-scratch))
        (should (null (egfx-browser--store-session-load "remote:ghost")))
        (should (null (egfx-browser--store-session-load dead-sid))))
      ;; 2. `egfx-browser--session-on-kill-emacs' removes active ephemeral `scratch-<pid>'
      (let ((egfx-browser--active-session-id live-sid)
            (egfx-browser--exiting-emacs nil))
        (egfx-browser--session-on-kill-emacs)
        (should-not (member live-sid (egfx-browser--store-session-names t))))
      ;; 3. Closing a sole empty `about:start' tab never wipes saved `default' session
      (let ((egfx-browser-home-url "about:start")
            (egfx-browser--active-session-id "default")
            (egfx-browser--force-continuous-autosave t)
            (egfx-browser--exiting-emacs nil))
        (let ((start-buf (egfx-browser)))
          (should (buffer-live-p start-buf))
          (egfx-browser--close-buffer start-buf)
          (should-not (buffer-live-p start-buf))
          (should (= (length (egfx-browser--store-session-load "default")) 2)))))))

(ert-deftest egfx-browser-test-session-remote-isolation-and-restore-semantics ()
  "Verify strict isolation between local sessions and federated `remote:*' hosts:
1. `remote:*' workspaces are excluded from `egfx-browser-session-list' and `M r'
   (`egfx-browser-session-restore') while remaining available to `M S' (`session-switch').
2. Restoring a different local session via `egfx-browser-session-restore' switches
   workspaces cleanly instead of appending tabs into the current session, and never
   steals `tab_id' rows from the source session.
3. Restoring a `remote:*' session via `egfx-browser-session-restore' is rejected;
   interactive `egfx-browser-session-switch' on `remote:*' delegates to
   `egfx-browser-remote-connect'.
4. SQLite WAL refuses to persist `remote-*' profile tabs into local sessions or
   hijack `tab_id's owned by another session, and `remote:*' keeps `scope = \"remote\"'.
5. `about:start' never falls back from an empty remote or named workspace to \"default\"."
  (egfx-browser-test--with-profile
    (let ((egfx-browser-auto-save-session t)
          (egfx-browser--force-continuous-autosave t))
      ;; Seed two local sessions (`default' and `work') plus one remote workspace (`remote:lightos')
      (let ((d1 (egfx-browser-open "https://local-a.example/"))
            (d2 (egfx-browser-open "https://local-b.example/")))
        (should (buffer-live-p d1))
        (should (buffer-live-p d2))
        (should (= (egfx-browser-session-save "default") 2)))
      (egfx-browser-session-switch "work")
      (let ((w1 (egfx-browser-open "https://work-only.example/")))
        (should (buffer-live-p w1))
        (should (= (egfx-browser-session-save "work") 1)))
      (egfx-browser-session-switch "remote:lightos")
      (let ((r1 (egfx-browser-open "https://remote-bili.example/")))
        (with-current-buffer r1
          (should (equal egfx-browser--profile-name "remote-lightos")))
        (egfx-browser--session-flush-now "remote:lightos")
        ;; Verify `remote:lightos' persists with canonical `scope = "remote"'
        (let ((meta (cl-find-if (lambda (s)
                                  (equal (plist-get s :session-id) "remote:lightos"))
                                (egfx-browser--store-v4-list-sessions))))
          (should meta)
          (should (equal (plist-get meta :scope) "remote")))
        ;; Cannot manually save a local snapshot or fork while attached to a remote host
        (should-error (egfx-browser-session-save "bad-local") :type 'user-error)
        (should-error (egfx-browser-session-fork "bad-fork") :type 'user-error)
        ;; Simulate fresh Emacs attached to `remote:lightos' with 0 mounted buffers
        ;; while 1 cached remote tab exists on disk.
        (let ((egfx-browser--switching-session t))
          (kill-buffer r1)))

      ;; Switching away from 0-buffer `remote:lightos' back to `default' MUST preserve
      ;; `remote:lightos' on disk (never wipe its cached remote tabs).
      (egfx-browser-session-switch "default")
      (should (= (length (egfx-browser--store-session-load "remote:lightos")) 1))
      (should (= (length (egfx-browser--ordered-tabs)) 2))

      ;; 1. `session-list' and default `store-session-names' exclude `remote:lightos';
      ;;    `include-remote = t' includes it for workspace switching (`M S').
      (let ((local-names (egfx-browser-session-list))
            (all-names (egfx-browser--store-session-names nil t)))
        (should (member "default" local-names))
        (should (member "work" local-names))
        (should-not (member "remote:lightos" local-names))
        (should (member "remote:lightos" all-names)))

      ;; 2. `egfx-browser-session-restore' rejects `remote:*' and `session-save' rejects `remote:*'
      (should-error (egfx-browser-session-restore "remote:lightos") :type 'user-error)
      (should-error (egfx-browser-session-save "remote:other") :type 'user-error)
      (should-error (egfx-browser-session-fork "remote:other") :type 'user-error)

      ;; 3. Restoring a DIFFERENT local session (`work') while `default' is open switches
      ;;    cleanly (isolated) without mixing `default' tabs or stealing `tab_id's.
      (let ((restored (egfx-browser-session-restore "work")))
        (should (equal (egfx-browser--active-session) "work"))
        (should (= (length restored) 1))
        (should (equal (mapcar (lambda (b) (plist-get (egfx-browser-state b) :url))
                               (egfx-browser--ordered-tabs))
                       '("https://work-only.example/")))
        ;; `default' and `remote:lightos' remain completely intact on disk
        (should (= (length (egfx-browser--store-session-load "default")) 2))
        (should (= (length (egfx-browser--store-session-load "remote:lightos")) 1)))

      ;; 4. Restoring the SAME local session (`default') when 1 of its tabs is open restores
      ;;    only the missing tab in background without duplicating open tabs.
      (egfx-browser-session-switch "default")
      (let ((to-close (cl-find-if (lambda (b)
                                    (equal (plist-get (egfx-browser-state b) :url)
                                           "https://local-b.example/"))
                                  (egfx-browser--ordered-tabs))))
        (should (buffer-live-p to-close))
        ;; Save `default' with both URLs, then kill one without autosave wiping disk
        (let ((egfx-browser--switching-session t))
          (kill-buffer to-close))
        (should (= (length (egfx-browser--ordered-tabs)) 1))
        (let ((added (egfx-browser-session-restore "default")))
          (should (= (length added) 1))
          (should (equal (plist-get (egfx-browser-state (car added)) :url)
                         "https://local-b.example/"))
          (should (= (length (egfx-browser--ordered-tabs)) 2))))

      ;; 5. Interactive `egfx-browser-session-switch' to `remote:lightos' delegates to
      ;;    `egfx-browser-remote-connect' (full tunnel + vault + Mesh sync).
      (let ((connect-args nil))
        (cl-letf (((symbol-function 'egfx-browser-remote-connect)
                   (lambda (host &optional url rsess)
                     (interactive)
                     (setq connect-args (list host url rsess))
                     'delegated)))
          (should (eq (funcall-interactively #'egfx-browser-session-switch "remote:lightos")
                      'delegated))
          (should (equal connect-args '("lightos" nil "default")))))

      ;; 6. SQLite storage layer refuses both `remote-*' profile leakage into `default'
      ;;    and cross-session `tab_id' theft.
      (let* ((rem-entry (car (egfx-browser--store-session-load "remote:lightos")))
             (rem-tid (plist-get rem-entry :tab-id))
             (work-entry (car (egfx-browser--store-session-load "work")))
             (work-tid (plist-get work-entry :tab-id)))
        (should (stringp rem-tid))
        (should (stringp work-tid))
        (egfx-browser--store-v4-sync-tabs
         "default"
         (list (list :tab-id "tab_local_keep" :url "https://local-keep.example/"
                     :title "Local" :profile "default" :active t)
               ;; Attempt to sneak a `remote-lightos' tab into `default'
               (list :tab-id rem-tid :url "https://remote-bili.example/"
                     :title "Remote Bili" :profile "remote-lightos")
               ;; Attempt to pass `work''s `tab_id' with a local profile into `default'
               (list :tab-id work-tid :url "https://work-copy.example/"
                     :title "Work Copy" :profile "default")))
        (let ((def-tabs (egfx-browser--store-session-load "default"))
              (rem-tabs (egfx-browser--store-session-load "remote:lightos"))
              (work-tabs (egfx-browser--store-session-load "work")))
          ;; `remote-lightos' entry was stripped from `default'
          (should (= (length def-tabs) 2))
          (should-not (cl-some (lambda (e) (equal (plist-get e :profile) "remote-lightos"))
                               def-tabs))
          ;; Neither `remote:lightos' nor `work' had its `tab_id' stolen!
          (should (= (length rem-tabs) 1))
          (should (equal (plist-get (car rem-tabs) :tab-id) rem-tid))
          (should (= (length work-tabs) 1))
          (should (equal (plist-get (car work-tabs) :tab-id) work-tid))
          (should-not (cl-some (lambda (e) (equal (plist-get e :tab-id) work-tid))
                               def-tabs)))
        ;; Even if a legacy dirty `remote-*' row exists directly inside SQLite under
        ;; `default', loading `default' strips it on read so it never resurrects locally.
        (when-let* ((db (egfx-browser--store-db)))
          (sqlite-execute
           db
           "INSERT OR REPLACE INTO session_tabs
              (tab_id, session_id, position, url, title, profile, pinned, zoom,
               scroll_x, scroll_y, scroll_ratio, muted, host_mode, owner_client,
               act_state, act_kind, act_msg, need_human, updated_at)
            VALUES ('tab_legacy_dirty', 'default', 99, 'https://leaked-remote.example/',
                    'Leaked', 'remote-lightos', 0, 1.0, 0, 0, 0.0, 0,
                    'embedded', '', 'idle', '', '', 0, 1.0)")
          (let ((loaded (egfx-browser--store-session-load "default")))
            (should-not (cl-some (lambda (e) (equal (plist-get e :tab-id) "tab_legacy_dirty"))
                                 loaded)))))

      ;; 7. `about:start' on an empty remote or empty named workspace NEVER falls back to `default'
      (egfx-browser-session-switch "remote:emptybox")
      (should (null (egfx-browser--start-restorable-session)))
      (egfx-browser-session-switch "empty-local-ws")
      (should (null (egfx-browser--start-restorable-session)))

      ;; 8. Switching from `remote:lightos' to local `work' syncs Mesh node back to `local'
      ;;    without `egfx-browser--on-mesh-node-changed' bouncing the session back to `default'.
      (let ((mesh-node "lightos"))
        (cl-letf (((symbol-function 'egfx-mesh-current-node) (lambda () mesh-node))
                  ((symbol-function 'egfx-mesh-set-active-node)
                   (lambda (n)
                     (setq mesh-node n)
                     (egfx-browser--on-mesh-node-changed n))))
          (egfx-browser-session-switch "remote:lightos")
          (should (equal mesh-node "lightos"))
          (egfx-browser-session-switch "work")
          (should (equal mesh-node "local"))
          (should (equal (egfx-browser--active-session) "work"))))

      (mapc #'kill-buffer (copy-sequence (egfx-browser--all-buffers))))))

(ert-deftest egfx-browser-test-butler-lifecycle-spaces-and-bookmark-tree ()
  (skip-unless (and (fboundp 'sqlite-available-p) (sqlite-available-p)))
  (egfx-browser-test--with-profile
    (let ((egfx-browser-auto-stack t)
          (egfx-browser-auto-stack-children-threshold 2)
          (egfx-browser-auto-stack-domain-threshold 3)
          (egfx-browser-auto-suspend-minutes 30)
          (egfx-browser-auto-archive-hours 12)
          (egfx-browser--tab-groups nil)
          (egfx-browser--space-baseline-profile nil)
          (egfx-browser--space-baseline-proxy :unset))
      ;; 1. Pinned Dock home-URL anchor, accidental-`q' protection & background audio mute.
      (let ((pin-buf (egfx-browser-open "https://mail.example/inbox"))
            (doc-buf (egfx-browser-open "https://docs.example/guide")))
        (with-current-buffer pin-buf
          (egfx-browser-toggle-pin)
          (should egfx-browser--pinned)
          (should (equal egfx-browser--pinned-home-url "https://mail.example/inbox"))
          (setq egfx-browser--playing-audio t)
          ;; 1-click mute on background pinned buffer without changing active buffer.
          (with-current-buffer doc-buf
            (should (eq (egfx-browser-toggle-mute-buffer pin-buf) t)))
          (should egfx-browser--muted)
          ;; Navigate pinned tab away from home URL -> `egfx-browser-close' snaps home!
          (egfx-browser-goto "https://mail.example/thread/42")
          (should (equal egfx-browser--url "https://mail.example/thread/42"))
          (egfx-browser-close)
          (should (buffer-live-p pin-buf))
          (should (equal egfx-browser--url "https://mail.example/inbox"))
          ;; Pressing `egfx-browser-close' again at home switches away without killing.
          (egfx-browser-close)
          (should (buffer-live-p pin-buf))
          ;; Explicit `FORCE' (`C-u q') closes pinned tab when requested.
          (let ((tmp-pin (egfx-browser-open "https://chat.example/")))
            (with-current-buffer tmp-pin
              (egfx-browser-toggle-pin)
              (egfx-browser-close t))
            (should-not (buffer-live-p tmp-pin))))

        ;; 2. Adjacent Child Growth + Return-to-Parent on Close + Parent Auto-Stacking.
        (let* ((tail-buf (egfx-browser-open "https://news.example/"))
               (c1 (egfx-browser--open-with-options
                    "https://docs.example/api-1" :parent-buffer doc-buf :background t))
               (c2 (egfx-browser--open-with-options
                    "https://docs.example/api-2" :parent-buffer doc-buf :background t)))
          (let ((ord (egfx-browser--ordered-tabs)))
            ;; Children grew immediately adjacent to `doc-buf', BEFORE `tail-buf'!
            (should (< (cl-position doc-buf ord) (cl-position c1 ord)))
            (should (< (cl-position c1 ord) (cl-position c2 ord)))
            (should (< (cl-position c2 ord) (cl-position tail-buf ord))))
          ;; >= 2 children from `doc-buf' auto-bundled parent + children into a stack!
          (let ((gid (buffer-local-value 'egfx-browser--group-id doc-buf)))
            (should (not (string-empty-p gid)))
            (should (equal gid (buffer-local-value 'egfx-browser--group-id c1)))
            (should (equal gid (buffer-local-value 'egfx-browser--group-id c2)))
            (should (egfx-browser-group-toggle-collapse gid))
            (should (plist-get (egfx-browser--group-get gid) :collapsed))
            (should-not (egfx-browser-group-toggle-collapse gid)))
          ;; Closing foreground child returns focus directly to parent `doc-buf'.
          (switch-to-buffer c2)
          (egfx-browser-close)
          (should-not (buffer-live-p c2))
          (should (eq (window-buffer (selected-window)) doc-buf))
          (should (eq (current-buffer) doc-buf))
          (kill-buffer c1)
          (kill-buffer tail-buf))

        ;; 3. Same-Domain Auto-Stacking (>= 3 GitHub tabs) + Group ⇄ Bookmark Folder Tree.
        (let* ((gh1 (egfx-browser-open "https://github.com/emacs-gfx/egfx"))
               (gh2 (egfx-browser-open "https://github.com/emacs-gfx/egaf"))
               (gh3 (egfx-browser-open "https://github.com/emacs-gfx/egfx-browser"))
               (gh-gid (buffer-local-value 'egfx-browser--group-id gh1))
               (gh-grp (egfx-browser--group-get gh-gid)))
          (should (not (string-empty-p gh-gid)))
          (should gh-grp)
          (should (equal (plist-get gh-grp :title) "GitHub"))
          (should (equal gh-gid (buffer-local-value 'egfx-browser--group-id gh2)))
          (should (equal gh-gid (buffer-local-value 'egfx-browser--group-id gh3)))
          ;; WAL sync persists `tab_groups' cleanly to SQLite.
          (egfx-browser--session-flush-now nil t)
          (should (cl-find gh-gid (egfx-browser--store-groups-list "default")
                           :key (lambda (g) (plist-get g :group-id))
                           :test #'equal))
          ;; 1-click archive stack -> hierarchical bookmark folder & closes stack tabs.
          (let ((archived-n (egfx-browser-group-archive-to-bookmarks gh-gid "Archived/GitHub")))
            (should (= archived-n 3))
            (should-not (buffer-live-p gh1))
            (should-not (buffer-live-p gh2))
            (should-not (buffer-live-p gh3))
            (should (member "Archived" (egfx-browser-bookmark-folders)))
            (should (member "Archived/GitHub" (egfx-browser-bookmark-folders)))
            (should (= (length (egfx-browser--store-bookmark-list-under-folder "Archived")) 3))
            (should (egfx-browser-bookmark-tree))
            ;; Rename hierarchical folder subtree and reopen as a live colored stack!
            (should (= (egfx-browser-bookmark-move-folder
                        "Archived/GitHub" "Research/2026/GitHub")
                       3))
            (should (member "Research/2026/GitHub" (egfx-browser-bookmark-folders)))
            (let* ((reopened-bufs (egfx-browser-bookmark-open-folder-as-group
                                   "Research/2026/GitHub"))
                   (reopened-gid (buffer-local-value 'egfx-browser--group-id
                                                     (car reopened-bufs)))
                   (reopened-grp (egfx-browser--group-get reopened-gid)))
              (should (= (length reopened-bufs) 3))
              (should reopened-grp)
              (should (equal (plist-get reopened-grp :title) "GitHub")))))

        ;; 4. Two-Stage Time Decay (30m RAM suspend with exemptions + 12h `Earlier' drawer).
        (let* ((now 1000000.0)
               (audio-tab (egfx-browser-open "https://music.example/live"))
               (idle-35m (egfx-browser-open "https://blog.example/post-1"))
               (stale-14h (egfx-browser-open "https://old.example/ref")))
          (switch-to-buffer doc-buf)
          (with-current-buffer pin-buf
            (setq egfx-browser--last-active (- now (* 20 3600.0))))
          (with-current-buffer audio-tab
            (setq egfx-browser--playing-audio t
                  egfx-browser--muted nil
                  egfx-browser--last-active (- now (* 20 3600.0))))
          (with-current-buffer idle-35m
            (setq egfx-browser--last-active (- now (* 35 60.0))))
          (with-current-buffer stale-14h
            (setq egfx-browser--last-active (- now (* 14 3600.0))))
          (let ((counts (egfx-browser--butler-decay-tick now)))
            (should (>= (car counts) 1))
            (should (>= (cdr counts) 1)))
          ;; Exemptions: pinned tab and audible tab were neither suspended nor archived!
          (should-not (buffer-local-value 'egfx-browser--suspended pin-buf))
          (should-not (buffer-local-value 'egfx-browser--archived-earlier pin-buf))
          (should-not (buffer-local-value 'egfx-browser--suspended audio-tab))
          (should-not (buffer-local-value 'egfx-browser--archived-earlier audio-tab))
          ;; 35m tab suspended (`0 MB') in place; 14h tab folded into `Earlier' drawer.
          (should (buffer-local-value 'egfx-browser--suspended idle-35m))
          (should-not (buffer-local-value 'egfx-browser--archived-earlier idle-35m))
          (should (buffer-local-value 'egfx-browser--suspended stale-14h))
          (should (buffer-local-value 'egfx-browser--archived-earlier stale-14h))
          (should (memq stale-14h (egfx-browser--earlier-tabs)))
          (should-not (memq stale-14h (egfx-browser--ordered-tabs)))
          ;; Restoring from `Earlier' brings it back to the active tab list.
          (egfx-browser-earlier-restore stale-14h)
          (should-not (buffer-local-value 'egfx-browser--archived-earlier stale-14h))
          (should (memq stale-14h (egfx-browser--ordered-tabs)))
          (egfx-browser-earlier-archive stale-14h)
          (should (= (egfx-browser-earlier-clear) 1))
          (should-not (buffer-live-p stale-14h)))

        ;; 5. Spaces 3-in-1 (`Tabs + Cookie Profile + Proxy/Route' atomic switch).
        (should (equal egfx-browser-active-profile "default"))
        (should (null egfx-browser-proxy))
        (egfx-browser-space-create "corp-dev" "corp-sso" "socks5://127.0.0.1:1080" "#38bdf8")
        (egfx-browser-space-configure "corp-dev" :label "公司研发")
        (should (equal (egfx-browser--active-session) "corp-dev"))
        (should (equal egfx-browser-active-profile "corp-sso"))
        (should (equal egfx-browser-proxy "socks5://127.0.0.1:1080"))
        (let ((corp-tab (egfx-browser-open "https://jira.corp.example/board")))
          (should (buffer-live-p corp-tab))
          (should (cl-find "corp-dev" (egfx-browser-space-list)
                           :key (lambda (s) (plist-get s :session-id))
                           :test #'equal)))
        ;; Switching back to `default' restores baseline profile, proxy, and default tabs!
        (egfx-browser-space-switch "default")
        (should (equal (egfx-browser--active-session) "default"))
        (should (equal egfx-browser-active-profile "default"))
        (should (null egfx-browser-proxy))
        (should (cl-some (lambda (b)
                           (equal (buffer-local-value 'egfx-browser--url b)
                                  "https://mail.example/inbox"))
                         (egfx-browser--all-buffers))))
      (mapc #'kill-buffer (copy-sequence (egfx-browser--all-buffers))))))

(ert-deftest egfx-browser-test-egaf-fluid-shell-responsive-split-and-omni-pointer ()
  (skip-unless (and (fboundp 'sqlite-available-p) (sqlite-available-p)))
  (egfx-browser-test--with-profile
    (let ((egfx-default-backend 'mock)
          (egaf-motion-enabled nil)
          (egfx-browser-chrome-engine 'egaf)
          (egfx-browser--force-egaf-shell t)
          (egfx-browser--shell-sidebar-expanded nil)
          (egfx-browser--shell-earlier-expanded nil)
          (egfx-browser--split-secondary-buffer nil)
          (egfx-browser--tab-groups nil)
          (orig-canvas (symbol-function 'egfx-canvas))
          (canvas-cbs (make-hash-table :test #'eq)))
      (save-window-excursion
        (cl-letf (((symbol-function 'egfx-canvas)
                   (lambda (&rest args)
                     (let ((cv (apply orig-canvas args)))
                       (puthash cv
                                (list :down (plist-get args :on-pointer-down)
                                      :up (plist-get args :on-pointer-up)
                                      :click (plist-get args :on-click)
                                      :hover (plist-get args :on-hover)
                                      :resize (plist-get args :on-resize))
                                canvas-cbs)
                       cv))))
          (unwind-protect
              (let* ((pin-b (egfx-browser-open "https://mail.example/"))
                     (gh1 (egfx-browser-open "https://github.com/emacs-gfx/egfx"))
                     (gh2 (egfx-browser-open "https://github.com/emacs-gfx/egaf"))
                     (gh3 (egfx-browser-open "https://github.com/emacs-gfx/egfx-browser"))
                     (old-b (egfx-browser--open-with-options
                             "https://archive.example/2025" :background t)))
                (delete-other-windows)
                (set-window-buffer (selected-window) gh3)
                (with-current-buffer pin-b
                  (egfx-browser-toggle-pin)
                  (setq egfx-browser--playing-audio t))
                (egfx-browser-earlier-archive old-b)
                (egfx-browser-bookmark-add "https://orgmode.org/manual/"
                                           "Org Manual" "Docs/Emacs" "org")
                (egfx-browser--shell-sync t)

                ;; 1. `header-line-format' is cleanly removed when EGAF fluid shell is active.
                (dolist (b (list pin-b gh1 gh2 gh3))
                  (should (null (buffer-local-value 'header-line-format b))))

                ;; 2. Verify 3-State Adaptive Geometry (`1280px', `860px', `500px') + Split View.
                (let ((g-top (egfx-browser--compute-shell-geometry
                              0 0 1280 800 :show-chrome t :sidebar-open nil))
                      (g-sb (egfx-browser--compute-shell-geometry
                             0 0 1280 800 :show-chrome t :sidebar-open t))
                      (g-860 (egfx-browser--compute-shell-geometry
                              0 0 860 760 :show-chrome t :sidebar-open t))
                      (g-500 (egfx-browser--compute-shell-geometry
                              0 0 500 760 :show-chrome t :sidebar-open t))
                      (g-split (egfx-browser--compute-shell-geometry
                                0 0 1280 800 :show-chrome t :sidebar-open t
                                :split-active t :split-ratio 0.5)))
                  ;; Wide default: 40px spacious native-styled top bar
                  (should (eq (plist-get g-top :mode) 'topbar))
                  (should (equal (plist-get g-top :chrome-rect) '(0 0 1280 40)))
                  (should (equal (plist-get g-top :primary-rect) '(0 40 1280 760)))
                  ;; Wide sidebar: 260px left sidebar with ZERO top bar (y=0, h=800!)
                  (should (eq (plist-get g-sb :mode) 'sidebar))
                  (should (equal (plist-get g-sb :chrome-rect) '(0 0 260 800)))
                  (should (equal (plist-get g-sb :primary-rect) '(260 0 1020 800)))
                  ;; Medium 860px & Narrow 500px splits: floating drawer, 100% WebView width!
                  (should (eq (plist-get g-860 :mode) 'drawer))
                  (should (consp (plist-get g-860 :drawer-rect)))
                  (should (equal (plist-get g-860 :primary-rect) '(0 40 860 720)))
                  (should (eq (plist-get g-500 :mode) 'drawer))
                  (should (consp (plist-get g-500 :drawer-rect)))
                  (should (equal (plist-get g-500 :primary-rect) '(0 40 500 720)))
                  ;; Wide sidebar + Dual-WebView Split View: two side-by-side WebViews at y=0!
                  (should (equal (plist-get g-split :primary-rect) '(260 0 509 800)))
                  (should (equal (plist-get g-split :secondary-rect) '(771 0 509 800))))

                ;; 3. Dispatch REAL pointer events on EGAF Top Bar (`1280x40' and `500x40'),
                ;;    Full-Height Sidebar (`260x800'), and In-Card Omni-Switcher (`740x456').
                (let ((app (egfx-browser--shell-ensure-app)))
                  (should (egaf-live-p app))
                  (cl-labels
                      ((resize-app (a w h)
                         (let* ((cv (egaf-canvas-of a))
                                (cbs (gethash cv canvas-cbs))
                                (rfn (plist-get cbs :resize)))
                           (egfx-configure cv :width w :height h)
                           (when (functionp rfn)
                             (funcall rfn cv w h))))
                       (click-id (a id &optional btn)
                         (let* ((b (or btn 'left))
                                (r (egaf-layout-rect a id))
                                (cv (egaf-canvas-of a))
                                (cbs (gethash cv canvas-cbs)))
                           (should r)
                           (let ((cx (+ (nth 0 r) (* 0.5 (nth 2 r))))
                                 (cy (+ (nth 1 r) (* 0.5 (nth 3 r)))))
                             (funcall (plist-get cbs :down)
                                      (list :type 'pointer-down :button b :x cx :y cy))
                             (funcall (plist-get cbs :up)
                                      (list :type 'pointer-up :button b :x cx :y cy))
                             (funcall (plist-get cbs :click)
                                      (list :type 'click :button b :x cx :y cy))))))
                    ;; 3a. Wide `1280x40' Top Bar real clicks + zero-jitter consolidated Page Controls & HUD
                    (resize-app app 1280 40)
                    (with-current-buffer gh3
                      (setq egfx-browser--passthrough t
                            egfx-browser--zoom 1.25
                            egfx-browser--find-query "egfx"
                            egfx-browser--find-count 4
                            egfx-browser--find-index 1))
                    (egfx-browser--shell-sync t)
                    (should (egaf-layout-rect app 'shell-transient-hud))
                    (should (egaf-layout-rect app 'shell-badge-pass))
                    (should (egaf-layout-rect app 'shell-btn-find))
                    ;; Topbar consolidates Zoom into fixed 28dp Page Controls dot (0.0px tab jitter!)
                    (should-not (egaf-layout-rect app 'shell-btn-zoom))
                    (should (egaf-layout-rect app 'shell-badge-lock-dot))
                    ;; In `minimal' (single address-bar) mode, Zoom pill renders and click resets to 100%!
                    (let ((egfx-browser-chrome-layout 'minimal))
                      (egfx-browser--shell-sync t)
                      (should (egaf-layout-rect app 'shell-btn-zoom))
                      (click-id app 'shell-btn-zoom)
                      (should (< (abs (- (buffer-local-value 'egfx-browser--zoom gh3) 1.0)) 0.01)))
                    (with-current-buffer gh3
                      (setq egfx-browser--passthrough nil
                            egfx-browser--find-query nil))
                    (egfx-browser--shell-sync t)
                    (should-not (egaf-layout-rect app 'shell-badge-lock-dot))
                    (should-not (egaf-layout-rect app 'shell-transient-hud))

                    (let* ((pin-tid (egfx-browser--ensure-tab-id pin-b))
                           (gh1-tid (egfx-browser--ensure-tab-id gh1))
                           (gid (buffer-local-value 'egfx-browser--group-id gh1)))
                      ;; Real click on pinned audio badge mutes background pinned tab!
                      (click-id app (intern (format "shell-pin-mute-%s" pin-tid)))
                      (should (buffer-local-value 'egfx-browser--muted pin-b))
                      (should (eq (window-buffer (selected-window)) gh3))
                      ;; Real click on background tab pill `gh1' activates `gh1'
                      (click-id app (intern (format "shell-tab-%s" gh1-tid)))
                      (should (eq (window-buffer (selected-window)) gh1))
                      ;; Real middle-click on temporary tab closes it immediately!
                      (let* ((tmp-b (egfx-browser--open-with-options
                                     "https://temp-close.example/" :background t))
                             (tmp-tid (egfx-browser--ensure-tab-id tmp-b)))
                        (egfx-browser--shell-sync t)
                        (click-id app (intern (format "shell-tab-%s" tmp-tid)) 'middle)
                        (should-not (buffer-live-p tmp-b)))
                      ;; Real click on Auto-Stack group chip collapses/expands stack
                      (click-id app (intern (format "shell-grp-%s" gid)))
                      (should (plist-get (egfx-browser--group-get gid) :collapsed))
                      (click-id app (intern (format "shell-grp-%s" gid)))
                      (should-not (plist-get (egfx-browser--group-get gid) :collapsed))
                      ;; Real click on Split View button pairs two tabs side-by-side; swap & close
                      (click-id app 'shell-btn-split)
                      (should (buffer-live-p egfx-browser--split-secondary-buffer))
                      (let ((prev-pri (window-buffer (selected-window)))
                            (prev-sec egfx-browser--split-secondary-buffer))
                        (egfx-browser-split-swap)
                        (should (eq (window-buffer (selected-window)) prev-sec))
                        (should (eq egfx-browser--split-secondary-buffer prev-pri)))
                      (click-id app 'shell-btn-split)
                      (should (null egfx-browser--split-secondary-buffer)))

                    ;; 3b. Narrow `500x40' Top Bar responsive layout check (zero overlap)
                    (resize-app app 500 40)
                    (let ((r-sb (egaf-layout-rect app 'shell-btn-sidebar))
                          (r-omni (egaf-layout-rect app 'shell-btn-omni))
                          (r-menu (egaf-layout-rect app 'shell-btn-menu)))
                      (should r-sb)
                      (should r-omni)
                      (should r-menu)
                      ;; Bookmark star hides below 560px so tab scroll area stays roomy
                      (should-not (egaf-layout-rect app 'shell-btn-bookmark))
                      (should (<= (+ (nth 0 r-omni) (nth 2 r-omni)) (+ (nth 0 r-menu) 0.5))))

                    ;; 3c. Medium `860x40' Top Bar responsive layout check
                    (resize-app app 860 40)
                    (should (egaf-layout-rect app 'shell-btn-bookmark))

                    ;; 3d. Full-height `260x800' EGAF Sidebar real pointer clicks
                    (resize-app app 260 800)
                    (should (egaf-layout-rect app 'sb-pinned-grid))
                    (should (egaf-layout-rect app 'sb-addr-pill))
                    (should (egaf-layout-rect app 'sb-earlier-toggle))
                    (should (egaf-layout-rect app 'sb-space-default))
                    ;; Real click on `Earlier' drawer expands & restores `old-b'!
                    (let ((old-tid (egfx-browser--ensure-tab-id old-b)))
                      (click-id app 'sb-earlier-toggle)
                      (should egfx-browser--shell-earlier-expanded)
                      (click-id app (intern (format "sb-earlier-%s" old-tid)))
                      (should-not (buffer-local-value 'egfx-browser--archived-earlier old-b))
                      (should (eq (window-buffer (selected-window)) old-b)))
                    ;; Sidebar group header has `+` (new tab in group) & `⋯` (menu), NOT misleading "Archive"!
                    (let ((gid (buffer-local-value 'egfx-browser--group-id gh2)))
                      (should-not (egaf-layout-rect app (intern (format "sb-grp-arch-%s" gid))))
                      (should (egaf-layout-rect app (intern (format "sb-grp-menu-%s" gid))))
                      (let ((before-cnt (length (egfx-browser--ordered-tabs))))
                        (click-id app (intern (format "sb-grp-new-%s" gid)))
                        (should (= (length (egfx-browser--ordered-tabs)) (1+ before-cnt)))
                        (let ((new-g (window-buffer (selected-window))))
                          (should (equal (buffer-local-value 'egfx-browser--group-id new-g) gid))
                          (kill-buffer new-g)))
                      ;; Archiving via command / group menu still exports cleanly to bookmarks!
                      (egfx-browser-group-archive-to-bookmarks gid)
                      (should (member "Archived/GitHub" (egfx-browser-bookmark-folders))))

                    ;; 3e. In-Card EGAF Omni-Switcher (`740x456'): direct typing into
                    ;;     `omni-search-input' (zero minibuffer!), scope cycle & Split View!
                    (let ((omni (egfx-browser-omni-switcher)))
                      (should (egaf-live-p omni))
                      (should (egaf-layout-rect omni 'omni-search))
                      (should (egaf-layout-rect omni 'omni-row-0))
                      (dolist (ch '("O" "r" "g"))
                        (should (egaf-dispatch-key omni ch)))
                      (should (equal (egaf-get omni :query) "Org"))
                      (should (egaf-dispatch-key omni "TAB"))
                      (should (eq (egaf-get omni :scope) 'tabs))
                      (should (egaf-dispatch-key omni "<backtab>"))
                      (should (eq (egaf-get omni :scope) 'all))
                      (should (egaf-layout-rect omni 'omni-row-0))
                      (click-id omni 'omni-btn-split)
                      (should (buffer-live-p egfx-browser--split-secondary-buffer))
                      (should (equal (buffer-local-value 'egfx-browser--url
                                                         egfx-browser--split-secondary-buffer)
                                     "https://orgmode.org/manual/"))))))
            (mapc #'kill-buffer (copy-sequence (egfx-browser--all-buffers)))
            (egfx-browser--shell-teardown-if-idle)))))))

(ert-deftest egfx-browser-test-adaptive-favicon-legacy-settings-and-modal-paging ()
  "Verify adaptive monochrome PNG inversion, all legacy tab defcustoms, and modal paging."
  (skip-unless (and (fboundp 'sqlite-available-p) (sqlite-available-p)))
  (egfx-browser-test--with-profile
    ;; 1. Pure-Elisp adaptive PNG contrast inverter (zero external tools; requires Emacs zlib)
    (when (and (fboundp 'zlib-available-p) (zlib-available-p)
               (fboundp 'zlib-decompress-region))
      (let* ((tmp-dir (make-temp-file "egfx-fav-adapt-" t))
             (make-rgba
              (lambda (w h fill-fn)
                (let ((buf (make-vector (* w h 4) 0)))
                  (dotimes (y h)
                    (dotimes (x w)
                      (pcase-let ((`(,r ,g ,b ,a) (funcall fill-fn x y))
                                  (off (* (+ (* y w) x) 4)))
                        (aset buf off r)
                        (aset buf (+ off 1) g)
                        (aset buf (+ off 2) b)
                        (aset buf (+ off 3) a))))
                  buf)))
             (dark-mono (expand-file-name "github-mono.png" tmp-dir))
             (dark-tile (expand-file-name "dark-tile.png" tmp-dir))
             (color-ico (expand-file-name "color-ico.png" tmp-dir)))
        (unwind-protect
            (progn
              ;; Dark monochrome silhouette on transparent background (like GitHub Octocat)
              (should (egfx-browser--favicon-write-rgba-png
                       dark-mono 16 16
                       (funcall make-rgba 16 16
                                (lambda (x y)
                                  (if (and (>= x 3) (<= x 12) (>= y 3) (<= y 12))
                                      '(36 41 46 255)
                                    '(0 0 0 0))))))
              ;; Opaque dark square tile (like etaf.top)
              (should (egfx-browser--favicon-write-rgba-png
                       dark-tile 16 16
                       (funcall make-rgba 16 16 (lambda (_x _y) '(22 27 34 255)))))
              ;; Colorful vibrant icon on transparent background
              (should (egfx-browser--favicon-write-rgba-png
                       color-ico 16 16
                       (funcall make-rgba 16 16
                                (lambda (x y)
                                  (if (and (>= x 2) (<= x 13) (>= y 2) (<= y 13))
                                      '(48 168 245 255)
                                    '(0 0 0 0))))))
              (let* ((res-mono (egfx-browser--favicon-adapt-png dark-mono t))
                     (inv-file (plist-get res-mono :path))
                     (res-tile (egfx-browser--favicon-adapt-png dark-tile t))
                     (res-col (egfx-browser--favicon-adapt-png color-ico t)))
                (should (eq (plist-get res-mono :style) 'normal))
                (should (string-suffix-p "-dark.png" inv-file))
                (should (file-exists-p inv-file))
                ;; Verify decoded inverted PNG kept transparency and became crisp off-white
                (let* ((dec (egfx-browser--favicon-decode-png-rgba inv-file))
                       (rgba (plist-get dec :rgba))
                       (corner-a (aref rgba 3))
                       (center-off (* (+ (* 8 16) 8) 4))
                       (center-r (aref rgba center-off))
                       (center-a (aref rgba (+ center-off 3))))
                  (should (= corner-a 0))
                  (should (= center-a 255))
                  (should (>= center-r 220)))
                ;; Opaque dark tile stays intact with `dark-opaque' subtle-rim style
                (should (eq (plist-get res-tile :style) 'dark-opaque))
                (should (equal (plist-get res-tile :path) dark-tile))
                ;; Colorful icon stays untouched with `normal' style
                (should (eq (plist-get res-col :style) 'normal))
                (should (equal (plist-get res-col :path) color-ico))))
          (when (file-directory-p tmp-dir)
            (ignore-errors (delete-directory tmp-dir t))))))

    ;; 2. Legacy `defcustom' settings honored directly by EGAF shell geometry & render
    (let ((egfx-default-backend 'mock)
          (egaf-motion-enabled nil)
          (egfx-browser-chrome-engine 'egaf)
          (egfx-browser--force-egaf-shell t)
          (egfx-browser--shell-sidebar-expanded nil)
          (egfx-browser--tab-groups nil)
          (egfx-browser-show-header-line t)
          (egfx-browser-header-height nil)
          (egfx-browser-tab-style 'compact)
          (egfx-browser-tab-max-width '(dp . 140))
          (egfx-browser-pinned-tab-style 'icon-only)
          (egfx-browser-sidebar-side 'left)
          (egfx-browser-sidebar-width 28)
          (egfx-browser-sidebar-pixel-width '(dp . 260)))
      (save-window-excursion
        (unwind-protect
            (let* ((b1 (egfx-browser-open "https://one.example/alpha"))
                   (b2 (egfx-browser-open "https://two.example/beta"))
                   (b3 (egfx-browser-open "https://three.example/gamma"))
                   (b4 (egfx-browser-open "https://four.example/delta"))
                   (b5 (egfx-browser-open "https://five.example/epsilon"))
                   (b6 (egfx-browser-open "https://six.example/zeta"))
                   (b7 (egfx-browser-open "https://seven.example/eta")))
              (delete-other-windows)
              (set-window-buffer (selected-window) b1)
              (with-current-buffer b1 (egfx-browser-toggle-pin))
              ;; `egfx-browser-header-height' typed `(dp . N)' / `(px . N)' / lines int
              (let ((egfx-browser-header-height '(dp . 48)))
                (should (= (egfx-browser--shell-effective-topbar-height) 48)))
              (let ((egfx-browser-header-height '(px . 32)))
                (should (= (egfx-browser--shell-effective-topbar-height) 32)))
              (let ((egfx-browser-header-height 2))
                (should (= (egfx-browser--shell-effective-topbar-height) 32)))
              ;; `egfx-browser-show-header-line' = nil hides chrome completely
              (let ((g (egfx-browser--compute-shell-geometry 0 0 1280 800 :show-chrome nil)))
                (should (eq (plist-get g :mode) 'none))
                (should (null (plist-get g :chrome-rect)))
                (should (equal (plist-get g :primary-rect) '(0 0 1280 800))))
              ;; `egfx-browser-tab-style' = 'sidebar & `egfx-browser-sidebar-side' = 'right
              (let ((egfx-browser-tab-style 'sidebar)
                    (egfx-browser-sidebar-side 'right)
                    (egfx-browser-sidebar-width 42))
                (should (egfx-browser--shell-sidebar-open-p))
                (let* ((sw (egfx-browser--shell-effective-sidebar-width))
                       (g (egfx-browser--compute-shell-geometry
                           0 0 1280 800 :show-chrome t
                           :sidebar-open (egfx-browser--shell-sidebar-open-p))))
                  (should (> sw 260))
                  (should (eq (plist-get g :mode) 'sidebar))
                  (should (equal (plist-get g :chrome-rect) (list (- 1280 sw) 0 sw 800)))
                  (should (equal (plist-get g :primary-rect) (list 0 0 (- 1280 sw) 800)))))
              ;; `egfx-browser-tab-style' = 'fixed with `tab-max-width' (columns) & `icon-title'
              (let ((app (egfx-browser--shell-ensure-app)))
                (egfx-configure (egaf-canvas-of app) :width 1280 :height 40)
                (let ((egfx-browser-tab-style 'fixed)
                      (egfx-browser-tab-max-width 14)
                      (egfx-browser-pinned-tab-style 'icon-title))
                  (egfx-browser--shell-sync t)
                  (let* ((pin-tid (egfx-browser--ensure-tab-id b1))
                         (b2-tid (egfx-browser--ensure-tab-id b2))
                         (r-pin (egaf-layout-rect app (intern (format "shell-pin-%s" pin-tid))))
                         (r-b2 (egaf-layout-rect app (intern (format "shell-tab-%s" b2-tid)))))
                    (should r-pin)
                    ;; `icon-title' renders a wider pinned pill than 30px icon-only
                    (should (> (nth 2 r-pin) 50.0))
                    (should r-b2)
                    (should (<= (nth 2 r-b2) 150.0))))
                ;; `egfx-browser-tab-style' = 'popover / 'none renders minimal address bar
                (let ((egfx-browser-tab-style 'popover))
                  (egfx-browser--shell-sync t)
                  (should (egaf-layout-rect app 'shell-addr-bar))
                  (should (egaf-layout-rect app 'shell-btn-omni)))
                (let ((egfx-browser-tab-style 'none))
                  (egfx-browser--shell-sync t)
                  (should (egaf-layout-rect app 'shell-addr-bar))
                  (should-not (egaf-layout-rect app 'shell-btn-sidebar))
                  (should-not (egaf-layout-rect app 'shell-btn-omni)))

                ;; 3. Omni-Switcher top-priority `emulation-mode-map-alists' routing:
                ;;    arrows, PageDown/PageUp, C-v/M-v, Home/End, TAB, ASCII & CJK IME
                ;;    all work without closing the modal; ESC closes cleanly!
                (let ((omni (egfx-browser-omni-switcher)))
                  (should egfx-browser--omni-open-p)
                  (should (eq (car emulation-mode-map-alists)
                              'egfx-browser--omni-emulation-alist))
                  (cl-labels ((run-key (k)
                                (let* ((vec (if (vectorp k) k (kbd k)))
                                       (cmd (key-binding vec t)))
                                  (should (commandp cmd))
                                  (let ((last-command-event (aref vec (1- (length vec)))))
                                    (call-interactively cmd)))))
                    (should (= (egaf-get omni :selected-idx) 0))
                    (run-key "<down>")
                    (should egfx-browser--omni-open-p)
                    (should (= (egaf-get omni :selected-idx) 1))
                    (run-key "<next>")
                    (should egfx-browser--omni-open-p)
                    (should (> (egaf-get omni :selected-idx) 1))
                    (run-key "<prior>")
                    (should egfx-browser--omni-open-p)
                    (should (= (egaf-get omni :selected-idx) 0))
                    (run-key "C-v")
                    (should egfx-browser--omni-open-p)
                    (should (> (egaf-get omni :selected-idx) 0))
                    (run-key "M-v")
                    (should egfx-browser--omni-open-p)
                    (should (= (egaf-get omni :selected-idx) 0))
                    (run-key "<end>")
                    (should egfx-browser--omni-open-p)
                    (should (= (egaf-get omni :selected-idx) 6))
                    (run-key "<home>")
                    (should egfx-browser--omni-open-p)
                    (should (= (egaf-get omni :selected-idx) 0))
                    (run-key "TAB")
                    (should egfx-browser--omni-open-p)
                    (should (eq (egaf-get omni :scope) 'tabs))
                    (run-key "<backtab>")
                    (should (eq (egaf-get omni :scope) 'all))
                    ;; ASCII + CJK IME character routed directly without closing
                    (run-key [?a])
                    (run-key [?\x4e2d])
                    (should egfx-browser--omni-open-p)
                    (should (equal (egaf-get omni :query) "a中"))
                    (run-key "<escape>")
                    (should-not egfx-browser--omni-open-p)
                    (should-not (memq 'egfx-browser--omni-emulation-alist
                                      emulation-mode-map-alists))))

                ;; 4. Live dark <-> light theme switch updates EGAF tokens with ZERO errors!
                (let ((egfx-browser-chrome-theme 'dark)
                      (egfx-browser--chrome-palette-cache nil)
                      (egfx-browser--shell-last-style-sig nil))
                  (egfx-browser--shell-sync-app-styles)
                  (should (plist-get egfx-browser--shell-last-style-sig :dark))
                  (let ((dark-bg (plist-get egfx-browser--shell-last-style-sig :surface-chrome)))
                    (setq egfx-browser-chrome-theme 'light
                          egfx-browser--chrome-palette-cache nil)
                    (egfx-browser--shell-sync-app-styles)
                    (should-not (plist-get egfx-browser--shell-last-style-sig :dark))
                    (should-not (equal (plist-get egfx-browser--shell-last-style-sig :surface-chrome)
                                       dark-bg))
                    (setq egfx-browser-chrome-theme 'dark
                          egfx-browser--chrome-palette-cache nil)
                    (egfx-browser--shell-sync-app-styles)
                    (should (plist-get egfx-browser--shell-last-style-sig :dark))))

                ;; 5. Unified 6-section EGAF Hub (`B`/`H`/`D`), Page Info (`I`), and Session Toast!
                (egfx-browser--store-bookmark-put "https://unified.example/bm" "Unified BM" "Docs")
                (egfx-browser--store-record-visit "https://unified.example/hist" "Unified Hist" nil)
                (egfx-browser--hub-open 'bookmarks t)
                (should egfx-browser--omni-open-p)
                (should (eq (egaf-get egfx-browser--omni-app :scope) 'bookmarks))
                (egfx-browser--hub-open 'history t)
                (should egfx-browser--omni-open-p)
                (should (eq (egaf-get egfx-browser--omni-app :scope) 'history))
                (egfx-browser--hub-open 'downloads t)
                (should (eq (egaf-get egfx-browser--omni-app :scope) 'downloads))
                (egfx-browser--omni-close)
                ;; Page Info (`I') routes through EGAF with top-priority key routing
                (let ((ran-act nil))
                  (egfx-browser--popup-show-info-card
                   :title "Page Info"
                   :subtitle "https://one.example/alpha"
                   :sections '(("Security" ("Connection" "HTTPS" ok)))
                   :actions (list (list "w" "Copy URL" (lambda () (setq ran-act t)))))
                  (should (egfx-browser--info-egaf-live-p))
                  (should (eq (car emulation-mode-map-alists)
                              'egfx-browser--info-egaf-emulation-alist))
                  (call-interactively (key-binding (kbd "<next>") t))
                  (should (egfx-browser--info-egaf-live-p))
                  (call-interactively (key-binding (kbd "w") t))
                  (should ran-act)
                  (call-interactively (key-binding (kbd "<escape>") t))
                  (should-not (egfx-browser--info-egaf-live-p)))
                ;; Session Restore Toast routes through EGAF
                (egfx-browser--popup-show-session-toast 3 #'ignore nil 0)
                (should (egfx-browser--toast-egaf-live-p))
                (should (egaf-layout-rect egfx-browser--toast-egaf-app 'toast-btn-restore))
                (egfx-browser--session-toast-close t)
                (should-not (egfx-browser--toast-egaf-live-p))
                ;; Default Space is English "Default" and offline `remote:*' is hidden
                (egfx-browser--store-v4-ensure-session "remote:stalebox" "stalebox" "remote")
                (let* ((spaces (egfx-browser-space-list))
                       (def-sp (cl-find "default" spaces
                                        :key (lambda (s) (plist-get s :session-id))
                                        :test #'equal)))
                  (should (equal (plist-get def-sp :display-label) "Default"))
                  (should-not (cl-find "remote:stalebox" spaces
                                       :key (lambda (s) (plist-get s :session-id))
                                       :test #'equal))))
              (ignore b3 b4 b5 b6 b7))
          (egfx-browser--omni-close)
          (egfx-browser--info-egaf-close)
          (egfx-browser--toast-egaf-close t)
          (mapc #'kill-buffer (copy-sequence (egfx-browser--all-buffers t)))
          (egfx-browser--shell-teardown-if-idle))))))

(ert-deftest egfx-browser-test-zero-jitter-topbar-flat-spaces-groups-warm-switch-echo ()
  "Verify zero-shift topbar clicks, flat-wrapping Spaces, Tab Groups UX, warm Space switch, and echo auto-clear."
  (egfx-browser-test--with-profile
    (egfx-browser-test--with-native-harness _calls _emit
      (let* ((egfx-browser--force-egaf-shell t)
             (egfx-browser-chrome-engine 'egaf)
             (egfx-browser-tab-style 'compact)
             (egfx-browser--shell-sidebar-expanded nil)
             (egfx-browser--shell-earlier-expanded nil)
             (egfx-browser-auto-stack nil))
        (unwind-protect
            (let* ((b-start (egfx-browser-open "about:start"))
                   (b-alpha (egfx-browser-open "https://alpha.example/docs"))
                   (b-beta (egfx-browser-open "https://beta.example/app"))
                   (tid-s (plist-get (egfx-browser-state b-start) :tab-id))
                   (tid-a (plist-get (egfx-browser-state b-alpha) :tab-id))
                   (tid-b (plist-get (egfx-browser-state b-beta) :tab-id))
                   (app (egfx-browser--shell-ensure-app)))
              ;; 1. Zero-layout-shift Topbar across Start Page & Web tab switches!
              (let ((measure-topbar
                     (lambda ()
                       (egfx-configure (egaf-canvas-of app) :width 1200 :height 40)
                       (setf (egaf-app-width app) 1200.0
                             (egaf-app-height app) 40.0)
                       (egaf-update app :rev #'1+)
                       (egaf-refresh app)
                       (mapcar (lambda (id) (cons id (egaf-layout-rect app id)))
                               (list (intern (format "shell-tab-%s" tid-s))
                                     (intern (format "shell-tab-%s" tid-a))
                                     (intern (format "shell-tab-%s" tid-b))
                                     'shell-btn-new
                                     'shell-badge-lock
                                     'shell-btn-bookmark
                                     'shell-btn-split
                                     'shell-btn-omni
                                     'shell-btn-menu)))))
                (switch-to-buffer b-start)
                (let ((r-start (funcall measure-topbar)))
                  (dolist (pair r-start)
                    (should (cdr pair)))
                  ;; Switch active tab: start -> alpha -> beta; assert 0.0px delta on ALL controls!
                  (switch-to-buffer b-alpha)
                  (let ((r-alpha (funcall measure-topbar)))
                    (cl-loop for (id . rect0) in r-start
                             for (_ . rect1) in r-alpha
                             do (should rect1)
                             do (cl-loop for v0 in rect0 for v1 in rect1
                                         do (should (< (abs (- (float v0) (float v1))) 0.1)))))
                  (switch-to-buffer b-beta)
                  (let ((r-beta (funcall measure-topbar)))
                    (cl-loop for (id . rect0) in r-start
                             for (_ . rect2) in r-beta
                             do (should rect2)
                             do (cl-loop for v0 in rect0 for v2 in rect2
                                         do (should (< (abs (- (float v0) (float v2))) 0.1)))))))

              ;; 2. Discoverable Tab Groups: keybindings, menu, create/add/color/new-tab/remove!
              (should (eq (lookup-key egfx-browser-default-mode-map (kbd "s"))
                          #'egfx-browser-group-menu))
              (should (eq (lookup-key egfx-browser-default-mode-map (kbd "s-g"))
                          #'egfx-browser-group-menu))
              (should (eq (lookup-key egfx-browser-vimium-mode-map (kbd "s"))
                          #'egfx-browser-group-menu))
              (should (eq (lookup-key egfx-browser-vimium-mode-map (kbd "s-g"))
                          #'egfx-browser-group-menu))
              (should (memq 'egfx-browser-group-menu egfx-browser--menu-prefixes))
              (let* ((grp (egfx-browser-group-create "Research" (list b-alpha)))
                     (gid (plist-get grp :group-id)))
                (should (equal (buffer-local-value 'egfx-browser--group-id b-alpha) gid))
                (egfx-browser-group-add-tab gid b-beta)
                (should (equal (buffer-local-value 'egfx-browser--group-id b-beta) gid))
                (should (equal (egfx-browser-group-set-color gid "Green (#98c379)") "#98c379"))
                (should (equal (plist-get (egfx-browser--group-get gid) :color) "#98c379"))
                (let ((gnew (egfx-browser-group-new-tab gid "https://gamma.example/")))
                  (should (buffer-live-p gnew))
                  (should (equal (buffer-local-value 'egfx-browser--group-id gnew) gid))
                  (egfx-browser-group-remove-tab gnew)
                  (should (equal (buffer-local-value 'egfx-browser--group-id gnew) ""))
                  (kill-buffer gnew)))

              ;; 3. Flat Auto-Wrapping Space Grid in Sidebar (zero horizontal scroll!)
              (egfx-browser--store-v4-ensure-session "work" "Work" "named")
              (egfx-browser--store-v4-ensure-session "research" "Research" "named")
              (egfx-browser--store-v4-ensure-session "reading" "Reading" "named")
              (egfx-configure (egaf-canvas-of app) :width 260 :height 720)
              (setf (egaf-app-width app) 260.0
                    (egaf-app-height app) 720.0)
              (egaf-update app :rev #'1+)
              (egaf-refresh app)
              (should (egaf-layout-rect app 'sb-btn-new-group))
              (should (egaf-layout-rect app 'sb-spaces-grid))
              (should (egaf-layout-rect app 'sb-space-add))
              (let ((ys nil))
                (dolist (sid '("default" "work" "research" "reading"))
                  (let ((r (egaf-layout-rect app (intern (format "sb-space-%s" sid)))))
                    (should r)
                    (should (>= (nth 0 r) 0.0))
                    (should (<= (+ (nth 0 r) (nth 2 r)) 260.0))
                    (push (round (nth 1 r)) ys)))
                ;; 4 Spaces inside 260px sidebar wrap cleanly across >= 2 visible rows!
                (should (>= (length (delete-dups ys)) 2)))

              ;; 4. Zero-Reload Instant Space Switching preserves exact `eq' live buffers!
              (let ((def-tabs-before (egfx-browser--ordered-tabs)))
                (should (memq b-alpha def-tabs-before))
                (should (memq b-beta def-tabs-before))
                (egfx-browser-session-switch "work")
                (should (equal (egfx-browser--active-session) "work"))
                ;; Default Space buffers remain live in memory (zero kill-buffer!)
                (should (buffer-live-p b-alpha))
                (should (buffer-live-p b-beta))
                ;; Work Space sees only its own tabs
                (should-not (memq b-alpha (egfx-browser--ordered-tabs)))
                (let ((w1 (egfx-browser-open "https://work-app.example/dashboard")))
                  (should (buffer-live-p w1))
                  (should (equal (buffer-local-value 'egfx-browser--space-id w1) "work"))
                  ;; Switch back to Default -> EXACT same `eq' buffers & group preserved!
                  (let ((back-def (egfx-browser-session-switch "default")))
                    (should (memq b-alpha back-def))
                    (should (memq b-beta back-def))
                    (should (eq (cl-find b-alpha (egfx-browser--ordered-tabs)) b-alpha))
                    (should (buffer-live-p w1)))
                  ;; Switch back to Work -> EXACT same `eq' w1 preserved!
                  (let ((back-work (egfx-browser-session-switch "work")))
                    (should (equal back-work (list w1)))
                    (should (eq (car (egfx-browser--ordered-tabs)) w1)))
                  ;; Deleting "work" cleans up its warm live buffer and returns to "default"
                  (egfx-browser-session-delete "work")
                  (should-not (buffer-live-p w1))
                  (should (equal (egfx-browser--active-session) "default"))))

              ;; 5. Echo-area auto-clear fires for EGAF pointer callbacks too!
              (let ((egfx-browser--force-echo-clear t)
                    (fake-echo nil))
                (unwind-protect
                    (cl-letf (((symbol-function 'current-message)
                               (lambda () fake-echo)))
                      (when (timerp egfx-browser--echo-clear-timer)
                        (cancel-timer egfx-browser--echo-clear-timer)
                        (setq egfx-browser--echo-clear-timer nil))
                      (egfx-browser--shell-call-in-browser
                       (lambda () (setq fake-echo "Echo test notice")))
                      (should (timerp egfx-browser--echo-clear-timer))
                      (should (equal egfx-browser--last-echo-text "Echo test notice")))
                  (when (timerp egfx-browser--echo-clear-timer)
                    (cancel-timer egfx-browser--echo-clear-timer)
                    (setq egfx-browser--echo-clear-timer nil)))))
          (egfx-browser--omni-close)
          (egfx-browser--info-egaf-close)
          (egfx-browser--toast-egaf-close t)
          (mapc #'kill-buffer (copy-sequence (egfx-browser--all-buffers t)))
          (egfx-browser--shell-teardown-if-idle))))))

(ert-deftest egfx-browser-test-ivy-safe-completing-read-and-cursor-tab-drag ()
  "Verify Ivy-safe pure-string `completing-read' across all group/tab commands and 120 FPS topbar/sidebar tab drag."
  (egfx-browser-test--with-profile
    (egfx-browser-test--with-native-harness _calls _emit
      (let* ((egfx-browser--force-egaf-shell t)
             (egfx-browser-chrome-engine 'egaf)
             (egfx-browser-tab-style 'compact)
             (egfx-browser--shell-sidebar-expanded nil)
             (egfx-browser--shell-earlier-expanded nil)
             (egfx-browser--split-secondary-buffer nil)
             (egfx-browser--tab-groups nil)
             (egfx-browser--drag-tab-state nil)
             (egfx-browser-auto-stack nil)
             (orig-canvas (symbol-function 'egfx-canvas))
             (canvas-cbs (make-hash-table :test #'eq)))
        (save-window-excursion
          (cl-letf (((symbol-function 'egfx-canvas)
                     (lambda (&rest args)
                       (let ((cv (apply orig-canvas args)))
                         (puthash cv
                                  (list :down (plist-get args :on-pointer-down)
                                        :up (plist-get args :on-pointer-up)
                                        :click (plist-get args :on-click)
                                        :drag (plist-get args :on-drag)
                                        :resize (plist-get args :on-resize))
                                  canvas-cbs)
                         cv))))
            (unwind-protect
                (let* ((b1 (egfx-browser-open "https://one.example/"))
                       (b2 (egfx-browser-open "https://two.example/"))
                       (b3 (egfx-browser-open "https://three.example/"))
                       (b4 (egfx-browser-open "https://four.example/"))
                       (tid1 (egfx-browser--ensure-tab-id b1))
                       (tid2 (egfx-browser--ensure-tab-id b2))
                       (tid4 (egfx-browser--ensure-tab-id b4))
                       (app (egfx-browser--shell-ensure-app)))
                  (delete-other-windows)
                  (set-window-buffer (selected-window) b1)

                  ;; 1. Strict Ivy-style `completing-read' check: reject raw alists!
                  (let* ((cr-calls 0)
                         (cr-pick-idx 0)
                         (assert-pure-strings
                          (lambda (_prompt coll &rest _)
                            (cl-incf cr-calls)
                            (should (listp coll))
                            (should coll)
                            (dolist (item coll)
                              ;; Ivy crashes with (void-function nil) on raw (STR . VAL) cons!
                              (should (stringp item)))
                            (nth (min cr-pick-idx (1- (length coll))) coll))))
                    (let* ((b-arch (egfx-browser--open-with-options
                                    "https://arch-group.example/" :background t))
                           (g1 (egfx-browser-group-create "Video" (list b2)))
                           (g2 (egfx-browser-group-create "Video" (list b-arch)))
                           (gid1 (plist-get g1 :group-id))
                           (gid2 (plist-get g2 :group-id)))
                      ;; Duplicate group titles disambiguate cleanly in read-group-alist
                      (let ((al (egfx-browser--read-group-alist (egfx-browser-group-list) t)))
                        (should (= (length al) 3))
                        (should (not (equal (caar al) (caadr al)))))
                      (cl-letf (((symbol-function 'completing-read) assert-pure-strings)
                                ((symbol-function 'read-string)
                                 (lambda (&rest _) "RenamedVideo"))
                                ((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
                        ;; `s a` (`egfx-browser-group-add-tab`)
                        (set-window-buffer (selected-window) b4)
                        (setq cr-calls 0 cr-pick-idx 0)
                        (call-interactively #'egfx-browser-group-add-tab)
                        (should (= cr-calls 1))
                        (should (equal (buffer-local-value 'egfx-browser--group-id b4) gid1))
                        ;; `s C` (`egfx-browser-group-set-color`) with C-u forces group prompt too
                        (setq cr-calls 0 cr-pick-idx 1)
                        (let ((current-prefix-arg '(4)))
                          (call-interactively #'egfx-browser-group-set-color))
                        (should (= cr-calls 2))
                        ;; `s t` (`egfx-browser-group-new-tab`)
                        (setq cr-calls 0 cr-pick-idx 0)
                        (let ((current-prefix-arg '(4)))
                          (let ((new-b (call-interactively #'egfx-browser-group-new-tab)))
                            (should (= cr-calls 1))
                            (should (buffer-live-p new-b))
                            (kill-buffer new-b)))
                        ;; `s c` (`egfx-browser-group-toggle-collapse`)
                        (setq cr-calls 0 cr-pick-idx 0)
                        (let ((current-prefix-arg '(4)))
                          (call-interactively #'egfx-browser-group-toggle-collapse))
                        (should (= cr-calls 1))
                        (should (plist-get (egfx-browser--group-get gid1) :collapsed))
                        (egfx-browser-group-toggle-collapse gid1)
                        ;; `s R` (`egfx-browser-group-rename`)
                        (setq cr-calls 0 cr-pick-idx 1)
                        (let ((current-prefix-arg '(4)))
                          (call-interactively #'egfx-browser-group-rename))
                        (should (= cr-calls 1))
                        (should (equal (plist-get (egfx-browser--group-get gid2) :title)
                                       "RenamedVideo"))
                        ;; `s A` (`egfx-browser-group-archive-to-bookmarks`)
                        (setq cr-calls 0 cr-pick-idx 1)
                        (let ((current-prefix-arg '(4)))
                          (call-interactively #'egfx-browser-group-archive-to-bookmarks))
                        (should (= cr-calls 1))
                        (should-not (egfx-browser--group-get gid2))
                        ;; `egfx-browser-split-view`
                        (set-window-buffer (selected-window) b1)
                        (setq cr-calls 0 cr-pick-idx 0)
                        (call-interactively #'egfx-browser-split-view)
                        (should (= cr-calls 1))
                        (should (buffer-live-p egfx-browser--split-secondary-buffer))
                        (egfx-browser-split-close)
                        ;; `egfx-browser-earlier-restore`
                        (let ((eb (egfx-browser--open-with-options
                                   "https://earlier.example/" :background t)))
                          (egfx-browser-earlier-archive eb)
                          (setq cr-calls 0 cr-pick-idx 0)
                          (call-interactively #'egfx-browser-earlier-restore)
                          (should (= cr-calls 1))
                          (should-not (buffer-local-value 'egfx-browser--archived-earlier eb))
                          (kill-buffer eb))
                        ;; `s u` (`egfx-browser-group-ungroup`) + `s X` (`egfx-browser-group-close`)
                        (let ((tmp-b (egfx-browser--open-with-options
                                      "https://closegrp.example/" :background t)))
                          (egfx-browser-group-create "CloseMe" (list tmp-b))
                          (setq cr-calls 0 cr-pick-idx 1)
                          (let ((current-prefix-arg '(4)))
                            (call-interactively #'egfx-browser-group-close))
                          (should (= cr-calls 1))
                          (should-not (buffer-live-p tmp-b)))
                        (setq cr-calls 0 cr-pick-idx 0)
                        (let ((current-prefix-arg '(4)))
                          (call-interactively #'egfx-browser-group-ungroup))
                        (should (= cr-calls 1))
                        (should (null (egfx-browser-group-list))))))

                  ;; 2. Real Topbar 120 FPS Cursor-Following Tab Drag + Bold Group Trays
                  ;; Also create a warm background Space to ensure reorder preserves it!
                  (egfx-browser--store-v4-ensure-session "warm-bg" "WarmBG" "named")
                  (egfx-browser-session-switch "warm-bg")
                  (let ((warm-b (egfx-browser-open "https://warm-bg.example/")))
                    (egfx-browser-session-switch "default")
                    (set-window-buffer (selected-window) b1)
                    ;; Clean reset order to [b1, b2, b3, b4]
                    (setq egfx-browser--tab-order (list b1 b2 b3 b4 warm-b))
                    (cl-labels
                        ((resize-app (a w h)
                           (let* ((cv (egaf-canvas-of a))
                                  (cbs (gethash cv canvas-cbs))
                                  (rfn (plist-get cbs :resize)))
                             (egfx-configure cv :width w :height h)
                             (when (functionp rfn)
                               (funcall rfn cv w h))))
                         (send-drag (a ty x y &optional btn)
                           (let* ((cv (egaf-canvas-of a))
                                  (cbs (gethash cv canvas-cbs))
                                  (dfn (plist-get cbs :drag)))
                             (should (functionp dfn))
                             (funcall dfn (list :type ty :button (or btn 'left) :x x :y y)))))
                      (resize-app app 1400 40)
                      ;; 2a. Right-button drag is ignored
                      (let* ((r1 (egaf-layout-rect app (intern (format "shell-tab-%s" tid1))))
                             (cx (+ (nth 0 r1) (* 0.5 (nth 2 r1))))
                             (cy (+ (nth 1 r1) (* 0.5 (nth 3 r1)))))
                        (send-drag app 'drag-start cx cy 'right)
                        (should (null egfx-browser--drag-tab-state))
                        (send-drag app 'drag-end cx cy 'right))

                      ;; 2b. Left drag b1 rightward past b2 midpoint -> ghost follows cursor & swaps!
                      (let* ((r1 (egaf-layout-rect app (intern (format "shell-tab-%s" tid1))))
                             (r2 (egaf-layout-rect app (intern (format "shell-tab-%s" tid2))))
                             (c1x (+ (nth 0 r1) (* 0.5 (nth 2 r1))))
                             (c1y (+ (nth 1 r1) (* 0.5 (nth 3 r1))))
                             (c2x (+ (nth 0 r2) (* 0.5 (nth 2 r2)))))
                        (send-drag app 'drag-start c1x c1y 'left)
                        (should (eq (plist-get egfx-browser--drag-tab-state :buf) b1))
                        ;; Ghost exists immediately on drag-start
                        (let ((gr0 (egaf-layout-rect app 'shell-drag-ghost)))
                          (should gr0)
                          (should (< (abs (- (nth 0 gr0) (nth 0 r1))) 1.5)))
                        ;; Small move (before midpoint) moves ghost smoothly without swapping yet
                        (send-drag app 'drag-move (+ c1x 40.0) c1y 'left)
                        (let ((gr1 (egaf-layout-rect app 'shell-drag-ghost)))
                          (should gr1)
                          (should (> (nth 0 gr1) (+ (nth 0 r1) 35.0))))
                        (should (equal (egfx-browser--ordered-tabs) (list b1 b2 b3 b4)))
                        ;; Move past b2 midpoint -> swaps to [b2, b1, b3, b4] & keeps warm-b!
                        (send-drag app 'drag-move (+ c2x 20.0) c1y 'left)
                        (should (equal (egfx-browser--ordered-tabs) (list b2 b1 b3 b4)))
                        (should (memq warm-b egfx-browser--tab-order))
                        ;; Release clears drag state & removes ghost
                        (send-drag app 'drag-end (+ c2x 20.0) c1y 'left)
                        (should (null egfx-browser--drag-tab-state))
                        (should-not (egaf-layout-rect app 'shell-drag-ghost)))

                      ;; 2c. Bold Group Tray: 0.0px click shift + cross group + drop on badge + detach!
                      (let* ((grp (egfx-browser-group-create "Docs" (list b3 b4)))
                             (gid (plist-get grp :group-id)))
                        (egfx-browser--shell-sync t)
                        (resize-app app 1400 40)
                        (let ((tray-r (egaf-layout-rect app (intern (format "shell-tray-%s" gid))))
                              (chip-r (egaf-layout-rect app (intern (format "shell-grp-%s" gid)))))
                          (should tray-r)
                          (should chip-r)
                          ;; Verify `+` (`shell-btn-new`) hugs the rightmost tray tightly (no phantom gap!)
                          (let* ((btn-r (egaf-layout-rect app 'shell-btn-new))
                                 (tray-right (+ (nth 0 tray-r) (nth 2 tray-r)))
                                 (gap (- (nth 0 btn-r) tray-right)))
                            (should btn-r)
                            (should (>= gap 2.0))
                            (should (<= gap 10.0)))
                          ;; Verify 0.0px topbar click shift with active bold group tray
                          (let ((before-tray tray-r)
                                (before-b1 (egaf-layout-rect app (intern (format "shell-tab-%s" tid1)))))
                            (set-window-buffer (selected-window) b3)
                            (resize-app app 1400 40)
                            (let ((after-tray (egaf-layout-rect app (intern (format "shell-tray-%s" gid))))
                                  (after-b1 (egaf-layout-rect app (intern (format "shell-tab-%s" tid1)))))
                              (cl-loop for v0 in before-tray for v1 in after-tray
                                       do (should (< (abs (- (float v0) (float v1))) 0.1)))
                              (cl-loop for v0 in before-b1 for v1 in after-b1
                                       do (should (< (abs (- (float v0) (float v1))) 0.1)))))
                          ;; Drag ungrouped b1 rightward past expanded member b3 -> smoothly joins Docs!
                          (let* ((rb1 (egaf-layout-rect app (intern (format "shell-tab-%s" tid1))))
                                 (tid3 (egfx-browser--ensure-tab-id b3))
                                 (rb3 (egaf-layout-rect app (intern (format "shell-tab-%s" tid3))))
                                 (c1x (+ (nth 0 rb1) (* 0.5 (nth 2 rb1))))
                                 (c1y (+ (nth 1 rb1) (* 0.5 (nth 3 rb1))))
                                 (c3x (+ (nth 0 rb3) (* 0.5 (nth 2 rb3)))))
                            (send-drag app 'drag-start c1x c1y 'left)
                            (send-drag app 'drag-move (+ c3x 20.0) c1y 'left)
                            (send-drag app 'drag-end (+ c3x 20.0) c1y 'left)
                            (should (equal (buffer-local-value 'egfx-browser--group-id b1) gid))
                            (should (equal (egfx-browser--ordered-tabs) (list b2 b3 b1 b4))))
                          ;; Drag first member b3 leftward past Docs pill -> pops cleanly out!
                          (resize-app app 1400 40)
                          (let* ((tid3 (egfx-browser--ensure-tab-id b3))
                                 (rb3 (egaf-layout-rect app (intern (format "shell-tab-%s" tid3))))
                                 (cr (egaf-layout-rect app (intern (format "shell-grp-%s" gid))))
                                 (s3x (+ (nth 0 rb3) (* 0.5 (nth 2 rb3))))
                                 (s3y (+ (nth 1 rb3) (* 0.5 (nth 3 rb3))))
                                 (chip-mid (+ (nth 0 cr) (* 0.5 (nth 2 cr)))))
                            (send-drag app 'drag-start s3x s3y 'left)
                            (send-drag app 'drag-move (- chip-mid 12.0) s3y 'left)
                            (send-drag app 'drag-end (- chip-mid 12.0) s3y 'left)
                            (should (equal (buffer-local-value 'egfx-browser--group-id b3) "")))
                          ;; Drag b3 past collapsed Docs tray -> hops cleanly without expanding!
                          (set-window-buffer (selected-window) b2)
                          (egfx-browser-group-toggle-collapse gid)
                          (resize-app app 1400 40)
                          (let* ((tid3 (egfx-browser--ensure-tab-id b3))
                                 (rb3 (egaf-layout-rect app (intern (format "shell-tab-%s" tid3))))
                                 (ctray (egaf-layout-rect app (intern (format "shell-tray-%s" gid))))
                                 (s3x (+ (nth 0 rb3) (* 0.5 (nth 2 rb3))))
                                 (s3y (+ (nth 1 rb3) (* 0.5 (nth 3 rb3))))
                                 (ctray-r (+ (nth 0 ctray) (nth 2 ctray))))
                            (send-drag app 'drag-start s3x s3y 'left)
                            (send-drag app 'drag-move (+ ctray-r 24.0) s3y 'left)
                            (send-drag app 'drag-end (+ ctray-r 24.0) s3y 'left)
                            (should (plist-get (egfx-browser--group-get gid) :collapsed))
                            (should (equal (buffer-local-value 'egfx-browser--group-id b3) ""))
                            (should (equal (car (last (egfx-browser--ordered-tabs))) b3)))
                          ;; Expand Docs, drag b2 onto group badge -> joins group on drop!
                          (egfx-browser-group-toggle-collapse gid)
                          (resize-app app 1400 40)
                          (let* ((rb2 (egaf-layout-rect app (intern (format "shell-tab-%s" tid2))))
                                 (cr (egaf-layout-rect app (intern (format "shell-grp-%s" gid))))
                                 (s2x (+ (nth 0 rb2) (* 0.5 (nth 2 rb2))))
                                 (s2y (+ (nth 1 rb2) (* 0.5 (nth 3 rb2))))
                                 (tx (+ (nth 0 cr) (* 0.5 (nth 2 cr))))
                                 (ty (+ (nth 1 cr) (* 0.5 (nth 3 cr)))))
                            (send-drag app 'drag-start s2x s2y 'left)
                            (send-drag app 'drag-move tx ty 'left)
                            (should (equal (plist-get egfx-browser--drag-tab-state :hover-group) gid))
                            (send-drag app 'drag-end tx ty 'left)
                            (should (equal (buffer-local-value 'egfx-browser--group-id b2) gid)))
                          ;; Drag grouped b4 rightward past ungrouped b3 -> detaches b4 cleanly!
                          (resize-app app 1400 40)
                          (let* ((tid3 (egfx-browser--ensure-tab-id b3))
                                 (rb4 (egaf-layout-rect app (intern (format "shell-tab-%s" tid4))))
                                 (rb3 (egaf-layout-rect app (intern (format "shell-tab-%s" tid3))))
                                 (s4x (+ (nth 0 rb4) (* 0.5 (nth 2 rb4))))
                                 (s4y (+ (nth 1 rb4) (* 0.5 (nth 3 rb4))))
                                 (c3x (+ (nth 0 rb3) (* 0.5 (nth 2 rb3)))))
                            (send-drag app 'drag-start s4x s4y 'left)
                            (send-drag app 'drag-move (+ c3x 24.0) s4y 'left)
                            (send-drag app 'drag-end (+ c3x 24.0) s4y 'left)
                            (should (equal (buffer-local-value 'egfx-browser--group-id b4) ""))
                            (should (equal (car (last (egfx-browser--ordered-tabs))) b4))))

                        ;; 3. Real Sidebar Vertical Drag, 0.0px Aa-Badge Zero-Jitter & SPACES `+` Click!
                        (resize-app app 260 760)
                        (should (egaf-layout-rect app (intern (format "sb-grp-box-%s" gid))))
                        (should (egaf-layout-rect app (intern (format "sb-grp-%s" gid))))
                        (should (egaf-layout-rect app (intern (format "sb-grp-new-%s" gid))))
                        (should (egaf-layout-rect app (intern (format "sb-grp-menu-%s" gid))))
                        (should-not (egaf-layout-rect app (intern (format "sb-grp-arch-%s" gid))))
                        ;; 3a. 0.0px Sidebar vertical stability when `Aa` / `PRIV` / `READ` badges appear!
                        (let* ((gbox-id (intern (format "sb-grp-box-%s" gid)))
                               (measure-sb
                                (lambda ()
                                  (resize-app app 260 760)
                                  (list (egaf-layout-rect app 'sb-addr-pill)
                                        (egaf-layout-rect app gbox-id)
                                        (egaf-layout-rect app (intern (format "sb-tab-%s" tid4)))))))
                          (set-window-buffer (selected-window) b3)
                          (let ((s-plain (funcall measure-sb)))
                            (should-not (egaf-layout-rect app 'sb-addr-badges))
                            ;; Activate `Aa` font badge + `READ` badge on b4 and switch to b4!
                            (with-current-buffer b4
                              (setq egfx-browser--reader-active t
                                    egfx-browser--private t))
                            (cl-letf (((symbol-function 'egfx-browser--font-override-effective)
                                       (lambda (b) (eq b b4))))
                              (set-window-buffer (selected-window) b4)
                              (let ((s-badged (funcall measure-sb)))
                                (should (egaf-layout-rect app 'sb-addr-badges))
                                ;; Address pill height & EVERY tab/group Y position stays EXACT 0.0px!
                                (cl-loop for r0 in s-plain for r1 in s-badged do
                                         (should r0) (should r1)
                                         (cl-loop for v0 in r0 for v1 in r1 do
                                                  (should (< (abs (- (float v0) (float v1))) 0.1))))))
                            (with-current-buffer b4
                              (setq egfx-browser--reader-active nil
                                    egfx-browser--private nil))
                            (set-window-buffer (selected-window) b3)
                            (resize-app app 260 760)))
                        ;; 3b. Real pointer click on `SPACES +` (`sb-space-add`) invokes
                        ;;     `egfx-browser-space-create' interactively (even for CJK name!)
                        (let* ((add-r (egaf-layout-rect app 'sb-space-add))
                               (ax (+ (nth 0 add-r) (* 0.5 (nth 2 add-r))))
                               (ay (+ (nth 1 add-r) (* 0.5 (nth 3 add-r))))
                               (cv (egaf-canvas-of app))
                               (cbs (gethash cv canvas-cbs))
                               (ans '("工作" "default" "")))
                          (should add-r)
                          (cl-letf (((symbol-function 'read-string)
                                     (lambda (_p &optional _init _h def)
                                       (or (pop ans) def ""))))
                            (funcall (plist-get cbs :down)
                                     (list :type 'pointer-down :button 'left :x ax :y ay))
                            (funcall (plist-get cbs :up)
                                     (list :type 'pointer-up :button 'left :x ax :y ay))
                            (funcall (plist-get cbs :click)
                                     (list :type 'click :button 'left :x ax :y ay)))
                          (should (equal (egfx-browser--active-session) "工作"))
                          (resize-app app 260 760)
                          (should (egaf-layout-rect app (intern "sb-space-工作")))
                          ;; Switch back to default & clean up new Space
                          (egfx-browser-session-delete "工作")
                          (should (equal (egfx-browser--active-session) "default"))
                          (resize-app app 260 760))
                        ;; 3c. Drag ungrouped b3 downward past ungrouped b4 in sidebar!
                        (let* ((tid3 (egfx-browser--ensure-tab-id b3))
                               (r-b3 (egaf-layout-rect app (intern (format "sb-tab-%s" tid3))))
                               (r-b4 (egaf-layout-rect app (intern (format "sb-tab-%s" tid4))))
                               (x3 (+ (nth 0 r-b3) (* 0.5 (nth 2 r-b3))))
                               (y3 (+ (nth 1 r-b3) (* 0.5 (nth 3 r-b3))))
                               (y4 (+ (nth 1 r-b4) (* 0.5 (nth 3 r-b4)))))
                          (should r-b3)
                          (should r-b4)
                          (send-drag app 'drag-start x3 y3 'left)
                          (should (egaf-layout-rect app 'sb-drag-ghost))
                          (send-drag app 'drag-move x3 (+ y4 14.0) 'left)
                          (let ((sgr (egaf-layout-rect app 'sb-drag-ghost)))
                            (should sgr)
                            (should (> (nth 1 sgr) (nth 1 r-b3))))
                          (send-drag app 'drag-end x3 (+ y4 14.0) 'left)
                          (should (null egfx-browser--drag-tab-state))
                          (should-not (egaf-layout-rect app 'sb-drag-ghost))
                          (should (equal (car (last (egfx-browser--ordered-tabs))) b3))))))))
              (setq egfx-browser--drag-tab-state nil)
              (egfx-browser--omni-close)
              (egfx-browser--info-egaf-close)
              (egfx-browser--toast-egaf-close t)
              (mapc #'kill-buffer (copy-sequence (egfx-browser--all-buffers t)))
              (egfx-browser--shell-teardown-if-idle)))))))

(ert-deftest egfx-browser-test-flush-topbar-zero-jitter-nav-config-and-cmd-palette ()
  "Verify Scheme A flush-fit Topbar, 0px Sidebar nav anchor, crisp arc reload,
orthogonal 4-variable config + aliases, and EGAF GPU Command Palette."
  (egfx-browser-test--with-profile
    (let* ((egfx-browser-chrome-engine 'egaf)
           (egfx-browser--force-egaf-shell t)
           (egfx-browser-chrome-layout 'topbar)
           (egfx-browser-topbar-height 'auto)
           (egfx-browser-sidebar-width 'auto)
           (egfx-browser-sidebar-side 'left)
           (egfx-browser-tab-max-width 'auto)
           (egfx-browser--shell-sidebar-expanded nil)
           (canvas-cbs (make-hash-table :test #'eq)))
      (cl-letf*
          (((symbol-function 'egfx-available-p) (lambda (&rest _) t))
           ((symbol-function 'egfx-canvas)
            (let ((orig (symbol-function 'egfx-canvas)))
              (lambda (&rest args)
                (let* ((plist (if (and (consp args) (not (keywordp (car args))))
                                  (cdr args) args))
                       (cv (apply orig args)))
                  (when (and cv (plist-get plist :on-click))
                    (puthash cv (list :click (plist-get plist :on-click)
                                      :down (plist-get plist :on-pointer-down)
                                      :up (plist-get plist :on-pointer-up)
                                      :resize (plist-get plist :on-resize))
                             canvas-cbs))
                  cv))))
           ((symbol-function 'egfx-browser--canvas-of) (lambda (_b) nil))
           ((symbol-function 'egfx-browser--mount-in-window) (lambda (_b _w) nil))
           ((symbol-function 'egfx-browser--backend-present-p) (lambda () t))
           ((symbol-function 'egfx-browser--primary-browser-window)
            (lambda (&optional _f) (selected-window)))
           ((symbol-function 'egfx-browser--window-shell-geometry)
            (lambda (_win)
              (egfx-browser--compute-shell-geometry
               0 0 1280 800
               :show-chrome t
               :sidebar-open (egfx-browser--shell-sidebar-open-p)
               :split-active nil))))
        (cl-flet ((click-node (app id)
                    (let* ((r (egaf-layout-rect app id))
                           (x (+ (nth 0 r) (* 0.5 (nth 2 r))))
                           (y (+ (nth 1 r) (* 0.5 (nth 3 r))))
                           (cbs (gethash (egaf-canvas-of app) canvas-cbs)))
                      (should r)
                      (should cbs)
                      (funcall (plist-get cbs :down)
                               (list :type 'pointer-down :button 'left :x x :y y))
                      (funcall (plist-get cbs :up)
                               (list :type 'pointer-up :button 'left :x x :y y))
                      (funcall (plist-get cbs :click)
                               (list :type 'click :button 'left :x x :y y))))
                  (resize-app (app w h)
                    (let* ((cv (egaf-canvas-of app))
                           (cbs (gethash cv canvas-cbs))
                           (rfn (plist-get cbs :resize)))
                      (egfx-configure cv :width w :height h)
                      (when (functionp rfn)
                        (funcall rfn cv w h)))))
          (unwind-protect
              (progn
                ;; 1. Crisp 1:1 analytical `:arc` reload icon (zero segmented polyline!)
                (let* ((node (egfx-browser--vec-reload "#f1f3f4"))
                       (rfn (plist-get (egaf-node-props node) :render))
                       (cmds (funcall rfn 16.0 16.0)))
                  (should (= (float (plist-get (egaf-node-props node) :width)) 16.0))
                  (should (cl-some (lambda (c) (eq (car c) :arc)) cmds))
                  (should (cl-some (lambda (c) (eq (car c) :triangle)) cmds))
                  (should-not (cl-some (lambda (c) (eq (car c) :polyline)) cmds)))
                ;; 2. Orthogonal 4 variables & obsolete aliases work seamlessly
                (should (eq (indirect-variable 'egfx-browser-header-height)
                            'egfx-browser-topbar-height))
                (should (eq (indirect-variable 'egfx-browser-sidebar-pixel-width)
                            'egfx-browser-sidebar-width))
                (should (eq (indirect-variable 'egfx-browser-show-header-line)
                            'egfx-browser-show-chrome))
                (let ((egfx-browser-sidebar-width '(dp . 300)))
                  (should (= (egfx-browser--shell-effective-sidebar-width) 300)))
                (let ((egfx-browser-sidebar-width 30))
                  (should (= (egfx-browser--shell-effective-sidebar-width) 270)))
                (should (eq (egfx-browser-chrome-layout-set 'minimal) 'minimal))
                (should (eq (egfx-browser--effective-chrome-layout) 'minimal))
                (should (eq (egfx-browser-chrome-layout-set 'topbar) 'topbar))
                (should (eq (egfx-browser--effective-chrome-layout) 'topbar))
                ;; 3. Scheme A Flush-Fit Group & 0.0px Topbar<->Sidebar nav anchor!
                (let* ((b1 (egfx-browser-open "https://one.example/"))
                       (b2 (egfx-browser-open "https://two.example/"))
                       (b3 (egfx-browser-open "https://three.example/"))
                       (grp (egfx-browser-group-create "emacs" (list b1 b2) "#e5c07b"))
                       (gid (plist-get grp :group-id))
                       (tid1 (egfx-browser--ensure-tab-id b1))
                       (tid2 (egfx-browser--ensure-tab-id b2)))
                  (ignore b3)
                  (set-window-buffer (selected-window) b1)
                  (egfx-browser--shell-sync t)
                  (let ((app egfx-browser--shell-app))
                    (should (egaf-live-p app))
                    (resize-app app 1280 40)
                    ;; Verify Scheme A flush-fit: 0.0px top/bottom/left gutter inside tray!
                    (let* ((tray-r (egaf-layout-rect app (intern (format "shell-tray-%s" gid))))
                           (grp-r  (egaf-layout-rect app (intern (format "shell-grp-%s" gid))))
                           (t1-r   (egaf-layout-rect app (intern (format "shell-tab-%s" tid1))))
                           (t2-r   (egaf-layout-rect app (intern (format "shell-tab-%s" tid2)))))
                      (should tray-r) (should grp-r) (should t1-r) (should t2-r)
                      (should (< (abs (- (nth 0 grp-r) (nth 0 tray-r))) 0.1))
                      (should (< (abs (- (nth 1 grp-r) (nth 1 tray-r))) 0.1))
                      (should (< (abs (- (nth 3 grp-r) (nth 3 tray-r))) 0.1))
                      (should (< (abs (- (nth 1 t1-r)  (nth 1 tray-r))) 0.1))
                      (should (< (abs (- (nth 3 t1-r)  (nth 3 tray-r))) 0.1))
                      (should (< (abs (- (nth 1 t2-r)  (nth 1 tray-r))) 0.1))
                      (should (< (abs (- (nth 3 t2-r)  (nth 3 tray-r))) 0.1)))
                    ;; Capture exact Topbar nav button positions
                    (let ((tb-rects
                           (mapcar (lambda (id) (egaf-layout-rect app id))
                                   '(shell-btn-sidebar shell-btn-back shell-btn-fwd shell-btn-reload))))
                      ;; Toggle Sidebar open & re-render at 260x800
                      (setq egfx-browser--shell-sidebar-expanded t)
                      (egfx-browser--shell-sync t)
                      (resize-app app 260 800)
                      (let ((sb-rects
                             (mapcar (lambda (id) (egaf-layout-rect app id))
                                     '(sb-btn-collapse sb-btn-back sb-btn-fwd sb-btn-reload))))
                        ;; Exact 0.0px delta across ALL 4 nav buttons (zero toggle jump!)
                        (cl-loop for tr in tb-rects for sr in sb-rects do
                                 (should tr) (should sr)
                                 (cl-loop for a in tr for b in sr do
                                          (should (< (abs (- (float a) (float b))) 0.1))))))
                    ;; 4. EGAF GPU Command Palette (`egfx-browser-menu' / sub-views / prefix / search)
                    (setq egfx-browser--shell-sidebar-expanded nil)
                    (egfx-browser--shell-sync t)
                    (egfx-browser-menu)
                    (should (egfx-browser--cmd-egaf-live-p))
                    (let ((capp egfx-browser--cmd-egaf-app))
                      (should (egaf-layout-rect capp 'cmd-quick-toggles))
                      (should (egaf-layout-rect capp 'cmd-sub-group))
                      (should (egaf-layout-rect capp 'cmd-sub-session))
                      (should (egaf-layout-rect capp 'cmd-sub-privacy))
                      (should (egaf-layout-rect capp 'cmd-sub-tools))
                      ;; Click `s` sub-workspace card -> switches in-place to `group' view!
                      (click-node capp 'cmd-sub-group)
                      (should (eq (egaf-untracked (egaf-get capp :view)) 'group))
                      (should (egaf-layout-rect capp 'cmd-btn-back))
                      ;; Click Back -> returns to `main' view
                      (click-node capp 'cmd-btn-back)
                      (should (eq (egaf-untracked (egaf-get capp :view)) 'main))
                      ;; Keymap prefix (`y') opens live continuation strip
                      (let ((y-fn (lookup-key egfx-browser--cmd-egaf-emulation-map (kbd "y"))))
                        (should (functionp y-fn))
                        (funcall y-fn)
                        (should (equal (egaf-untracked (egaf-get capp :key-prefix)) "y"))
                        (should (egaf-layout-rect capp 'cmd-prefix-strip))
                        ;; ESC cancels prefix without closing palette
                        (funcall (lookup-key egfx-browser--cmd-egaf-emulation-map (kbd "<escape>")))
                        (should (equal (egaf-untracked (egaf-get capp :key-prefix)) ""))
                        (should (egfx-browser--cmd-egaf-live-p)))
                      ;; `C-u' toggles prefix-arg pill
                      (funcall (lookup-key egfx-browser--cmd-egaf-emulation-map (kbd "C-u")))
                      (should (egaf-untracked (egaf-get capp :prefix-arg)))
                      (should (egaf-layout-rect capp 'cmd-pfx-pill))
                      ;; `SPC' enters live fuzzy search across ALL 65+ commands
                      (funcall (lookup-key egfx-browser--cmd-egaf-emulation-map (kbd "SPC")))
                      (should (egaf-untracked (egaf-get capp :search-mode)))
                      (should (egaf-layout-rect capp 'cmd-search-input))
                      (egaf-app-set-input capp 'cmd-search-input "proxy")
                      (should (equal (egaf-untracked (egaf-get capp :query)) "proxy"))
                      (should (egaf-layout-rect capp 'cmd-res-0))
                      (let ((hits (egfx-browser--cmd-egaf-search-candidates "proxy" b1)))
                        (should (cl-some (lambda (it)
                                           (eq (plist-get it :cmd) 'egfx-browser-set-proxy))
                                         hits)))
                      ;; Close cleanly removes emulation map & hides scrim
                      (should (egfx-live-p egfx-browser--modal-scrim-canvas))
                      (should (egfx-browser--modal-scrim-active-target))
                      ;; Clicking the dimmed backdrop scrim dismisses the open modal!
                      (let ((scv egfx-browser--modal-scrim-canvas))
                        (egfx--canvas-handle-event
                         scv 'pointer-down
                         (list :type 'pointer-down :button 'left :x 10.0 :y 10.0)))
                      (should-not (egfx-browser--cmd-egaf-live-p))
                      (should-not (egfx-browser--modal-scrim-active-target))
                      (should-not (memq 'egfx-browser--cmd-egaf-emulation-alist
                                        emulation-mode-map-alists)))
                    ;; Verify TTY/`text' fallback routing remains intact
                    (let ((egfx-browser-chrome-engine 'text))
                      (should-not (egfx-browser--menu-use-egaf-p 'egfx-browser-menu))))))
            (egfx-browser--cmd-egaf-close)
            (egfx-browser--omni-close)
            (egfx-browser--info-egaf-close)
            (egfx-browser--toast-egaf-close t)
            (mapc #'kill-buffer (copy-sequence (egfx-browser--all-buffers t)))
            (egfx-browser--shell-teardown-if-idle)))))))

(ert-deftest egfx-browser-test-scroll-spa-replace-state-and-cursor-suppression ()
  "Verify scroll-spy `replaceState' skips mid-scroll teardown/JS/SQLite churn
and buffer-local hooks keep `cursor-type' nil even after modal-mode overrides."
  (egfx-browser-test--with-profile
    (egfx-browser-test--with-native-harness calls emit
      (let ((buf (egfx-browser-open "https://emacs-china.org/t/egfx-browser-emacs/32244/16")))
        (unwind-protect
            (with-current-buffer buf
              ;; Complete initial document load
              (funcall emit buf '(:type nav-changed
                                  :url "https://emacs-china.org/t/egfx-browser-emacs/32244/16"
                                  :loading nil :progress 1.0 :can-back nil :can-forward nil))
              (funcall emit buf '(:type title-changed :title "egfx-browser Showcase"))
              ;; Simulate active user selection + scroll activity
              (setq egfx-browser--selection-active t
                    egfx-browser--clip-engine-ready t
                    egfx-browser--io-bus-ready t)
              (funcall emit buf '(:type web-message :message "egfx:scroll:0:640:0.1850"))
              (setq calls nil)
              ;; Same-origin in-document SPA `history.replaceState' while scrolling
              (funcall emit buf '(:type nav-changed
                                  :url "https://emacs-china.org/t/egfx-browser-emacs/32244/17"
                                  :loading nil :progress 1.0 :can-back nil :can-forward nil))
              (should (equal egfx-browser--url
                             "https://emacs-china.org/t/egfx-browser-emacs/32244/17"))
              (should (equal (plist-get (car egfx-browser--tab-history) :url)
                             "https://emacs-china.org/t/egfx-browser-emacs/32244/17"))
              ;; Live DOM state must NOT be torn down and zero mid-scroll JS re-injected
              (should egfx-browser--selection-active)
              (should egfx-browser--clip-engine-ready)
              (should egfx-browser--io-bus-ready)
              (should-not (cl-some (lambda (c) (eq (nth 1 c) 'eval-js)) calls))
              ;; Simulate a global modal minor mode overwriting `cursor-type' to `bar'
              (setq-local cursor-type 'bar
                          cursor-in-non-selected-windows t)
              (run-hook-with-args 'pre-redisplay-functions (selected-window))
              (should-not cursor-type)
              (should-not cursor-in-non-selected-windows))
          (when (buffer-live-p buf)
            (kill-buffer buf)))))))

(ert-deftest egfx-browser-test-native-split-window-zero-pingpong ()
  "Verify native `C-x 3' / `C-x 2' splits never ping-pong WebView or chrome
when moving focus into the duplicate split window, and cleanly support
two distinct browser buffers side by side plus host re-anchoring."
  (egfx-browser-test--with-profile
    (egfx-browser-test--with-native-harness _calls _emit
      (let* ((egfx-browser-chrome-engine 'egaf)
             (egfx-browser--force-egaf-shell t)
             (egfx-browser-chrome-layout 'topbar)
             (egfx-browser-topbar-height 40)
             (egfx-browser--shell-sidebar-expanded nil)
             (w1 (selected-window))
             (w2 nil)
             (b1 nil)
             (b2 nil))
        (unwind-protect
            (cl-letf (((symbol-function 'egfx-available-p) (lambda (&rest _) t))
                      ((symbol-function 'frame-visible-p) (lambda (&rest _) t)))
              (delete-other-windows)
              (setq w1 (selected-window))
              (setq b1 (egfx-browser-open "https://one.example/"))
              (set-window-buffer w1 b1)
              (select-window w1)
              (setq egfx-browser--last-browser-window w1)
              (with-current-buffer b1
                (setq egfx-browser--host-window w1))
              ;; 1. Native `split-window-right' clones b1 into w2; move focus to w2
              (setq w2 (split-window-right))
              (should (eq (window-buffer w1) b1))
              (should (eq (window-buffer w2) b1))
              (select-window w2)
              (egfx-browser--on-window-buffer-change (selected-frame))
              ;; Must remain anchored on w1 — ZERO ping-pong to w2!
              (should (eq egfx-browser--last-browser-window w1))
              (should (eq (egfx-browser--primary-browser-window) w1))
              (should (eq (egfx-browser--target-browser-window) w1))
              (should (eq (egfx-browser--buffer-host-window b1) w1))
              (should (eq (plist-get (egfx-browser--shell-webview-rect b1) :window) w1))
              ;; Even if global last-browser-window was cleared, buffer-local host still pins w1
              (let ((egfx-browser--last-browser-window nil))
                (should (eq (egfx-browser--primary-browser-window) w1))
                (should (eq (egfx-browser--target-browser-window) w1))
                (should (eq (plist-get (egfx-browser--shell-webview-rect b1) :window) w1)))
              ;; 2. Switch w2 to *scratch*: b1 stays peacefully on w1
              (set-window-buffer w2 (get-buffer-create "*scratch*"))
              (egfx-browser--on-window-buffer-change (selected-frame))
              (should (eq (egfx-browser--primary-browser-window) w1))
              (should (eq (plist-get (egfx-browser--shell-webview-rect b1) :window) w1))
              ;; 3. Display distinct second browser buffer b2 in w2 while w1 keeps b1
              (setq b2 (egfx-browser--open-with-options "https://two.example/" :background t))
              (set-window-buffer w2 b2)
              (select-window w2)
              (with-current-buffer b2 (setq egfx-browser--host-window w2))
              (egfx-browser--on-window-buffer-change (selected-frame))
              (should (eq (egfx-browser--primary-browser-window) w2))
              (let ((r1 (egfx-browser--shell-webview-rect b1))
                    (r2 (egfx-browser--shell-webview-rect b2))
                    (e1 (window-inside-pixel-edges w1)))
                (should (eq (plist-get r1 :window) w1))
                (should (eq (plist-get r2 :window) w2))
                ;; Non-primary browser window w1 gets full window height (no phantom 40px topbar gap)
                (should (= (plist-get r1 :y) (nth 1 e1))))
              ;; 4. When w1 switches away from b1 while w2 shows b1, b1 cleanly re-anchors to w2
              (set-window-buffer w2 b1)
              (set-window-buffer w1 (get-buffer-create "*scratch*"))
              (egfx-browser--on-window-buffer-change (selected-frame))
              (should (eq (egfx-browser--buffer-host-window b1) w2))
              (should (eq (egfx-browser--primary-browser-window) w2))
              (should (eq (plist-get (egfx-browser--shell-webview-rect b1) :window) w2)))
          (when (window-live-p w2) (delete-window w2))
          (mapc (lambda (b) (when (buffer-live-p b) (kill-buffer b)))
                (list b1 b2))
          (egfx-browser--shell-teardown-if-idle))))))

(ert-deftest egfx-browser-test-topbar-chrome-shrink-to-fit-and-nil-fill ()
  "Verify `tab-max-width = nil' fills exact visible tab area with 0px overflow,
custom integer cap >240px works, and Chrome-style 4-tier shrink-to-fit fits
many tabs with zero horizontal scroll and 0.0px click jitter."
  (egfx-browser-test--with-profile
    (let* ((egfx-browser-chrome-engine 'egaf)
           (egfx-browser--force-egaf-shell t)
           (egfx-browser-chrome-layout 'topbar)
           (egfx-browser-topbar-height 40)
           (egfx-browser-tab-max-width 188)
           (egfx-browser--shell-sidebar-expanded nil)
           (canvas-cbs (make-hash-table :test #'eq)))
      (cl-letf*
          (((symbol-function 'egfx-available-p) (lambda (&rest _) t))
           ((symbol-function 'egfx-canvas)
            (let ((orig (symbol-function 'egfx-canvas)))
              (lambda (&rest args)
                (let* ((plist (if (and (consp args) (not (keywordp (car args))))
                                  (cdr args) args))
                       (cv (apply orig args)))
                  (when (and cv (plist-get plist :on-click))
                    (puthash cv (list :click (plist-get plist :on-click)
                                      :down (plist-get plist :on-pointer-down)
                                      :up (plist-get plist :on-pointer-up)
                                      :resize (plist-get plist :on-resize))
                             canvas-cbs))
                  cv))))
           ((symbol-function 'egfx-browser--canvas-of) (lambda (_b) nil))
           ((symbol-function 'egfx-browser--mount-in-window) (lambda (_b _w) nil))
           ((symbol-function 'egfx-browser--backend-present-p) (lambda () t))
           ((symbol-function 'egfx-browser--primary-browser-window)
            (lambda (&optional _f) (selected-window)))
           ((symbol-function 'egfx-browser--window-shell-geometry)
            (lambda (_win)
              (egfx-browser--compute-shell-geometry
               0 0 1280 800
               :show-chrome t :sidebar-open nil :split-active nil))))
        (cl-flet ((resize-app (app w h)
                    (let* ((cv (egaf-canvas-of app))
                           (cbs (gethash cv canvas-cbs))
                           (rfn (plist-get cbs :resize)))
                      (egfx-configure cv :width w :height h)
                      (when (functionp rfn) (funcall rfn cv w h)))))
          (unwind-protect
              (progn
                ;; A. `tab-max-width = nil` with pinned + expanded group + collapsed group + ungrouped:
                ;; Must fill exact visible tab strip with ZERO horizontal overflow!
                (let* ((p1 (egfx-browser-open "https://pin.example/"))
                       (g1a (egfx-browser-open "https://g1a.example/"))
                       (g1b (egfx-browser-open "https://g1b.example/"))
                       (g2a (egfx-browser-open "https://g2a.example/"))
                       (u1 (egfx-browser-open "https://u1.example/"))
                       (egfx-browser-tab-max-width nil))
                  (with-current-buffer p1 (setq egfx-browser--pinned t))
                  (egfx-browser-group-create "Work" (list g1a g1b) "#61afef")
                  (let ((g2 (egfx-browser-group-create "Read" (list g2a) "#e5c07b")))
                    (egfx-browser-group-toggle-collapse (plist-get g2 :group-id)))
                  (set-window-buffer (selected-window) u1)
                  (egfx-browser--shell-sync t)
                  (let ((app egfx-browser--shell-app))
                    (resize-app app 1280 40)
                    (let* ((sr (egaf-layout-rect app 'shell-top-tabs))
                           (s-right (+ (nth 0 sr) (nth 2 sr)))
                           (r-g1a (egaf-layout-rect app (intern (format "shell-tab-%s" (egfx-browser--ensure-tab-id g1a)))))
                           (r-g1b (egaf-layout-rect app (intern (format "shell-tab-%s" (egfx-browser--ensure-tab-id g1b)))))
                           (r-u1  (egaf-layout-rect app (intern (format "shell-tab-%s" (egfx-browser--ensure-tab-id u1)))))
                           (u1-right (+ (nth 0 r-u1) (nth 2 r-u1))))
                      (should sr) (should r-g1a) (should r-g1b) (should r-u1)
                      ;; All visible regular tabs equal width & zero horizontal overflow!
                      (should (< (abs (- (nth 2 r-g1a) (nth 2 r-g1b))) 0.5))
                      (should (< (abs (- (nth 2 r-g1a) (nth 2 r-u1))) 0.5))
                      (should (<= u1-right (+ s-right 1.0)))
                      ;; Fills the visible strip cleanly (at least 95% of strip width)
                      (should (>= (- u1-right (nth 0 sr)) (* 0.95 (nth 2 sr))))))
                  (mapc #'kill-buffer (list p1 g1a g1b g2a u1)))
                ;; B. Typed `(dp . 300)' cap is honored (no silent 240px clamp!)
                (let* ((a1 (egfx-browser-open "https://wide1.example/"))
                       (a2 (egfx-browser-open "https://wide2.example/"))
                       (egfx-browser-tab-max-width '(dp . 300)))
                  (set-window-buffer (selected-window) a1)
                  (egfx-browser--shell-sync t)
                  (let ((app egfx-browser--shell-app))
                    (resize-app app 1280 40)
                    (let ((ra1 (egaf-layout-rect app (intern (format "shell-tab-%s" (egfx-browser--ensure-tab-id a1))))))
                      (should ra1)
                      (should (< (abs (- (nth 2 ra1) 300.0)) 0.5))))
                  (mapc #'kill-buffer (list a1 a2)))
                ;; C. Chrome 4-Stage Shrink-to-Fit at default `tab-max-width = 'auto' (188 dp):
                ;; 12 tabs (Compact), 16 tabs (Micro-Title), 24 tabs (Favicon-Only), 40 tabs (Floor + Badge)
                (let ((egfx-browser-tab-max-width 'auto)
                      (bufs nil))
                  (dotimes (i 12)
                    (push (egfx-browser-open (format "https://tab%d.example/" i)) bufs))
                  (setq bufs (nreverse bufs))
                  (set-window-buffer (selected-window) (car bufs))
                  (egfx-browser--shell-sync t)
                  (let ((app egfx-browser--shell-app))
                    ;; 12 tabs -> Compact tier (68..95px): zero scroll, active has x, inactive hides x, 0px click shift!
                    (resize-app app 1280 40)
                    (let* ((sr (egaf-layout-rect app 'shell-top-tabs))
                           (s-right (+ (nth 0 sr) (nth 2 sr)))
                           (tid0 (egfx-browser--ensure-tab-id (nth 0 bufs)))
                           (tid1 (egfx-browser--ensure-tab-id (nth 1 bufs)))
                           (tid-last (egfx-browser--ensure-tab-id (car (last bufs))))
                           (r0 (egaf-layout-rect app (intern (format "shell-tab-%s" tid0))))
                           (r1 (egaf-layout-rect app (intern (format "shell-tab-%s" tid1))))
                           (rl (egaf-layout-rect app (intern (format "shell-tab-%s" tid-last)))))
                      (should sr) (should r0) (should r1) (should rl)
                      (should (<= (+ (nth 0 rl) (nth 2 rl)) (+ s-right 1.0)))
                      (should (and (>= (nth 2 r0) 68.0) (< (nth 2 r0) 96.0)))
                      (should (egaf-layout-rect app (intern (format "shell-close-%s" tid0))))
                      (should-not (egaf-layout-rect app (intern (format "shell-close-%s" tid1))))
                      ;; Switch active tab -> exact 0.0px layout shift!
                      (set-window-buffer (selected-window) (nth 1 bufs))
                      (egfx-browser--shell-sync t)
                      (let ((r0-after (egaf-layout-rect app (intern (format "shell-tab-%s" tid0))))
                            (r1-after (egaf-layout-rect app (intern (format "shell-tab-%s" tid1)))))
                        (should (< (abs (- (nth 0 r0) (nth 0 r0-after))) 0.1))
                        (should (< (abs (- (nth 2 r0) (nth 2 r0-after))) 0.1))
                        (should (< (abs (- (nth 0 r1) (nth 0 r1-after))) 0.1))
                        (should (egaf-layout-rect app (intern (format "shell-close-%s" tid1))))
                        (should-not (egaf-layout-rect app (intern (format "shell-close-%s" tid0))))))
                    ;; Add 4 more -> 16 tabs -> Micro-Title tier (48..67px): zero scroll, no close icons
                    (dotimes (i 4)
                      (setq bufs (append bufs (list (egfx-browser-open (format "https://tab%d.example/" (+ 12 i)))))))
                    (egfx-browser--shell-sync t)
                    (resize-app app 1280 40)
                    (let* ((sr (egaf-layout-rect app 'shell-top-tabs))
                           (s-right (+ (nth 0 sr) (nth 2 sr)))
                           (tid-act (egfx-browser--ensure-tab-id (nth 1 bufs)))
                           (tid-last (egfx-browser--ensure-tab-id (car (last bufs))))
                           (ra (egaf-layout-rect app (intern (format "shell-tab-%s" tid-act))))
                           (rl (egaf-layout-rect app (intern (format "shell-tab-%s" tid-last)))))
                      (should (<= (+ (nth 0 rl) (nth 2 rl)) (+ s-right 1.0)))
                      (should (and (>= (nth 2 ra) 48.0) (< (nth 2 ra) 68.0)))
                      (should-not (egaf-layout-rect app (intern (format "shell-close-%s" tid-act)))))
                    ;; Add 8 more -> 24 tabs -> Favicon-Only tier (28..47px): ALL 24 fit with ZERO scroll!
                    (dotimes (i 8)
                      (setq bufs (append bufs (list (egfx-browser-open (format "https://tab%d.example/" (+ 16 i)))))))
                    (egfx-browser--shell-sync t)
                    (resize-app app 1280 40)
                    (let* ((sr (egaf-layout-rect app 'shell-top-tabs))
                           (s-right (+ (nth 0 sr) (nth 2 sr)))
                           (tid0 (egfx-browser--ensure-tab-id (nth 0 bufs)))
                           (tid-last (egfx-browser--ensure-tab-id (car (last bufs))))
                           (r0 (egaf-layout-rect app (intern (format "shell-tab-%s" tid0))))
                           (rl (egaf-layout-rect app (intern (format "shell-tab-%s" tid-last)))))
                      (should (<= (+ (nth 0 rl) (nth 2 rl)) (+ s-right 1.0)))
                      (should (and (>= (nth 2 r0) 28.0) (< (nth 2 r0) 48.0))))
                    ;; Add 16 more -> 40 tabs -> hits 28px floor & widens Omni-Switcher badge `[search 40]`
                    (dotimes (i 16)
                      (setq bufs (append bufs (list (egfx-browser-open (format "https://tab%d.example/" (+ 24 i)))))))
                    (egfx-browser--shell-sync t)
                    (resize-app app 1280 40)
                    (let* ((tid0 (egfx-browser--ensure-tab-id (nth 0 bufs)))
                           (r0 (egaf-layout-rect app (intern (format "shell-tab-%s" tid0))))
                           (ro (egaf-layout-rect app 'shell-btn-omni)))
                      (should (< (abs (- (nth 2 r0) 28.0)) 0.5))
                      (should ro)
                      (should (> (nth 2 ro) 32.0))))
                  (mapc #'kill-buffer bufs)))
            (mapc #'kill-buffer (copy-sequence (egfx-browser--all-buffers t)))
            (egfx-browser--shell-teardown-if-idle)))))))

(ert-deftest egfx-browser-test-live-setopt-chrome-variables ()
  "Verify live `:set' handlers on `egfx-browser-show-chrome',
`egfx-browser-show-favicons', `egfx-browser-show-load-progress', and
`egfx-browser-narrow-drawer-threshold' apply immediately to open tabs."
  (egfx-browser-test--with-profile
    (egfx-browser-test--with-native-harness _calls _emit
      (let ((orig-chrome egfx-browser-show-chrome)
            (orig-fav egfx-browser-show-favicons)
            (orig-prog egfx-browser-show-load-progress)
            (orig-thresh egfx-browser-narrow-drawer-threshold)
            (buf (egfx-browser-open "https://setopt.example/")))
        (unwind-protect
            (progn
              (should (buffer-local-value 'egfx-browser--show-header-line buf))
              (custom-set-variables '(egfx-browser-show-chrome nil))
              (should-not (buffer-local-value 'egfx-browser--show-header-line buf))
              (custom-set-variables '(egfx-browser-show-chrome t))
              (should (buffer-local-value 'egfx-browser--show-header-line buf))
              (custom-set-variables '(egfx-browser-show-favicons nil)
                                    '(egfx-browser-show-load-progress 'percent)
                                    '(egfx-browser-narrow-drawer-threshold 85))
              (should-not egfx-browser-show-favicons)
              (should (eq egfx-browser-show-load-progress 'percent))
              (should (= egfx-browser-narrow-drawer-threshold 85)))
          (custom-set-variables
           `(egfx-browser-show-chrome ,orig-chrome)
           `(egfx-browser-show-favicons ,orig-fav)
           `(egfx-browser-show-load-progress ',orig-prog)
           `(egfx-browser-narrow-drawer-threshold ',orig-thresh))
          (when (buffer-live-p buf) (kill-buffer buf)))))))

(ert-deftest egfx-browser-test-egaf-ui-scale-and-idiomatic-dimensions ()
  "Verify `egfx-browser' inherits `egaf-scale' with zero double-scaling and
resolves all 5 `'auto' Emacs-idiomatic dimension variables cleanly."
  ;; 1. Canonical defaults are `'inherit' / `'auto' (zero hardcoded bare pixels).
  (should (eq (default-value 'egfx-browser-ui-scale) 'inherit))
  (should (eq (default-value 'egfx-browser-topbar-height) 'auto))
  (should (eq (default-value 'egfx-browser-sidebar-width) 'auto))
  (should (eq (default-value 'egfx-browser-tab-max-width) 'auto))
  (should (eq (default-value 'egfx-browser-narrow-drawer-threshold) 'auto))
  (should (eq (default-value 'egfx-browser-pip-frame-size) 'auto))
  ;; 2. Global `egaf-scale' scales all boundary pixel geometry 1.5x automatically.
  (let ((egaf-scale 1.5)
        (egfx-browser-ui-scale 'inherit)
        (egfx-browser-topbar-height 'auto)
        (egfx-browser-sidebar-width 'auto)
        (egfx-browser-tab-max-width 'auto)
        (egfx-browser-narrow-drawer-threshold 'auto)
        (egfx-browser-pip-frame-size 'auto))
    (should (= (egfx-browser--shell-effective-topbar-height) 60))
    (should (= (egfx-browser--shell-effective-sidebar-width) 390))
    (should (= (egfx-browser--shell-effective-narrow-threshold) 1350))
    (should (equal (egfx-browser--resolve-pip-size) '(720 . 405)))
    (should (equal (egfx-browser--shell-modal-size 780 496) '(1170 . 744)))
    ;; Logical `dp' tab max stays 188.0 dp (ZERO double-scaling because GPU scales 1.5x!).
    (should (< (abs (- (egfx-browser--shell-effective-tab-max-width 900.0 1200.0) 188.0)) 0.1))
    ;; Raw `(px . 300)' divides cleanly by 1.5x to 200.0 dp -> 300.0 physical px!
    (let ((egfx-browser-tab-max-width '(px . 300)))
      (should (< (abs (- (egfx-browser--shell-effective-tab-max-width 900.0 1200.0) 200.0)) 0.1)))
    ;; Strip ratio `0.25' resolves to exact 25% of logical strip width!
    (let ((egfx-browser-tab-max-width 0.25))
      (should (< (abs (- (egfx-browser--shell-effective-tab-max-width 800.0 1200.0) 200.0)) 0.1)))
    ;; Per-browser override composes on top of `egaf-scale', or locks via `(:fixed . N)'.
    (let ((egfx-browser-ui-scale 1.2))
      (should (< (abs (- (egfx-browser--ui-scale) 1.8)) 0.001)))
    (let ((egfx-browser-ui-scale '(:fixed . 1.0)))
      (should (= (egfx-browser--ui-scale) 1.0))
      (should (= (egfx-browser--shell-effective-topbar-height) 40))))
  ;; 3. Mounted EGAF shell, Omni-Switcher, and Command Palette inherit 1.5x GPU root scale!
  (egfx-browser-test--with-profile
    (let* ((egaf-scale 1.5)
           (egfx-browser-ui-scale 'inherit)
           (egfx-browser-chrome-engine 'egaf)
           (egfx-browser--force-egaf-shell t)
           (egfx-browser-chrome-layout 'topbar)
           (egfx-browser-topbar-height 'auto)
           (egfx-browser-tab-max-width 'auto)
           (egfx-browser--shell-sidebar-expanded nil))
      (cl-letf (((symbol-function 'egfx-available-p) (lambda (&rest _) t))
                ((symbol-function 'egfx-browser--canvas-of) (lambda (_b) nil))
                ((symbol-function 'egfx-browser--mount-in-window) (lambda (_b _w) nil))
                ((symbol-function 'egfx-browser--backend-present-p) (lambda () t))
                ((symbol-function 'egfx-browser--primary-browser-window)
                 (lambda (&optional _f) (selected-window)))
                ((symbol-function 'egfx-browser--window-shell-geometry)
                 (lambda (_win)
                   (egfx-browser--compute-shell-geometry 0 0 1800 1000 :show-chrome t))))
        (unwind-protect
            (let* ((b1 (egfx-browser-open "https://scale-a.example/"))
                   (b2 (egfx-browser-open "https://scale-b.example/")))
              (set-window-buffer (selected-window) b1)
              (egfx-browser--shell-sync t)
              ;; Shell app mounted at 1.5x GPU scale, logical tab width stays 188 dp (zero double-scale!)
              (let* ((app egfx-browser--shell-app)
                     (tid1 (egfx-browser--ensure-tab-id b1))
                     (r1 (egaf-layout-rect app (intern (format "shell-tab-%s" tid1)))))
                (should (= (egaf-app-effective-scale app) 1.5))
                (should (> (egaf--scene-root-gid (egaf-app-scene app)) 0))
                (should r1)
                (should (< (abs (- (nth 2 r1) 188.0)) 0.5)))
              ;; Omni-Switcher (`V`) mounted at 1.5x GPU scale with scaled physical canvas (1170x744)
              ;; and exact logical 780x496 dp interior!
              (let ((omni (egfx-browser-omni-switcher)))
                (should (= (egaf-app-effective-scale omni) 1.5))
                (should (> (egaf--scene-root-gid (egaf-app-scene omni)) 0))
                (should (= (round (car (egfx-canvas-size (egaf-canvas-of omni)))) 1170))
                (should (= (round (egaf-app-width omni)) 780))
                (egfx-browser--omni-close))
              ;; Command Palette (`?`) mounted at 1.5x GPU scale with scaled physical canvas (1152x714)
              ;; and exact logical 768x476 dp interior!
              (let ((cmd (egfx-browser--cmd-egaf-open 'main)))
                (should (= (egaf-app-effective-scale cmd) 1.5))
                (should (> (egaf--scene-root-gid (egaf-app-scene cmd)) 0))
                (should (= (round (car (egfx-canvas-size (egaf-canvas-of cmd)))) 1152))
                (should (= (round (egaf-app-width cmd)) 768))
                (egfx-browser--cmd-egaf-close))
              (mapc #'kill-buffer (list b1 b2)))
          (mapc #'kill-buffer (copy-sequence (egfx-browser--all-buffers t)))
          (egfx-browser--shell-teardown-if-idle))))))

(ert-deftest egfx-browser-test-windows-w32-font-and-dpi-shell-sync ()
  "Windows CP936/GBK font names decode cleanly and 1.5x DPI sync preserves logical dp."
  (let* ((gbk-yahei (encode-coding-string "微软雅黑" 'gbk))
         (mixed-yahei (concat "Consolas, " gbk-yahei)))
    (dlet ((w32-ansi-code-page 936)
           (locale-coding-system 'utf-8)
           (default-file-name-coding-system 'utf-8))
      ;; Direct `egfx-browser--font-family-name' decoding for raw Win32 `LOGFONTA' bytes.
      (should (equal (egfx-browser--font-family-name gbk-yahei) "微软雅黑"))
      (should (equal (egfx-browser--font-family-name (intern gbk-yahei)) "微软雅黑"))
      (should (equal (egfx-browser--font-family-name mixed-yahei) "Consolas, 微软雅黑"))
      ;; `egfx-browser--shell-font-spec' emits valid UTF-8 with zero raw eight-bit bytes.
      (cl-letf (((symbol-function 'display-graphic-p) (lambda (&optional _) t))
                ((symbol-function 'face-attribute)
                 (lambda (face attr &rest _)
                   (if (and (eq face 'default) (eq attr :family)) "Consolas" 'unspecified)))
                ((symbol-function 'font-at)
                 (lambda (&rest _) (intern gbk-yahei))))
        (let* ((fspec (egfx-browser--shell-font-spec))
               (fstack (car fspec)))
          (should (string-match-p "Consolas" fstack))
          (should (string-match-p "微软雅黑" fstack))
          (should-not (string-match-p "[^\x00-\xd7ff\xe000-\x10ffff]" fstack))))))
  ;; Verify `egfx-browser--shell-sync' at 1.5x DPI keeps `egaf-app-width'/`height'
  ;; in logical `dp' (1200x40), never clobbering them with raw pixels (1800x60).
  (egfx-browser-test--with-profile
    (let* ((egaf-scale '(:fixed . 1.5))
           (egfx-browser-ui-scale 'inherit)
           (egfx-browser-chrome-engine 'egaf)
           (egfx-browser--force-egaf-shell t)
           (egfx-browser-chrome-layout 'topbar)
           (egfx-browser-topbar-height 'auto)
           (egfx-browser--shell-sidebar-expanded nil))
      (cl-letf (((symbol-function 'egfx-available-p) (lambda (&rest _) t))
                ((symbol-function 'egfx-browser--canvas-of) (lambda (_b) nil))
                ((symbol-function 'egfx-browser--mount-in-window) (lambda (_b _w) nil))
                ((symbol-function 'egfx-browser--backend-present-p) (lambda () t))
                ((symbol-function 'egfx-browser--primary-browser-window)
                 (lambda (&optional _f) (selected-window)))
                ((symbol-function 'egfx-browser--window-shell-geometry)
                 (lambda (_win)
                   (egfx-browser--compute-shell-geometry 0 0 1800 1000 :show-chrome t))))
        (unwind-protect
            (let ((b1 (egfx-browser-open "https://win-dpi.example/")))
              (set-window-buffer (selected-window) b1)
              (egfx-browser--shell-sync t)
              (let ((app egfx-browser--shell-app))
                (should (egaf-live-p app))
                ;; Mirror live `egfx-refresh' sizing the chrome canvas to 1800x60 raw px.
                (egfx-configure (egaf-canvas-of app) :width 1800 :height 60)
                (egaf-refresh app)
                ;; Raw crect is 1800x60 px; logical dp width/height MUST be 1200x40!
                (let ((crect (egfx-browser--shell-chrome-rect)))
                  (should (= (plist-get crect :w) 1800))
                  (should (= (plist-get crect :h) 60)))
                ;; Re-syncing (even before bump flush) must NOT clobber dp to 1800/60.
                (cl-letf (((symbol-function 'egfx-browser--shell-bump) #'ignore))
                  (egfx-browser--shell-sync t)
                  (should (< (abs (- (egaf-app-width app) 1200.0)) 0.5))
                  (should (< (abs (- (egaf-app-height app) 40.0)) 0.5)))
                (let ((pre-rc (egaf-app-render-count app)))
                  (egfx-browser--shell-sync t)
                  (should (< (abs (- (egaf-app-width app) 1200.0)) 0.5))
                  (should (< (abs (- (egaf-app-height app) 40.0)) 0.5))
                  (should (= (egaf-app-render-count app) (1+ pre-rc)))))
              (kill-buffer b1))
          (mapc #'kill-buffer (copy-sequence (egfx-browser--all-buffers t)))
          (egfx-browser--shell-teardown-if-idle))))))

(ert-deftest egfx-browser-test-code-hints ()
  ;; `code' Link Hints mode copies a code block's text.
  (let ((code-js (egfx-browser--hints-collect-script 'code "asdf"))
        (follow-js (egfx-browser--hints-collect-script 'follow "asdf")))
    ;; Code blocks only, through the clip engine's extractor when loaded.
    (should (string-match-p "pre,\\.CodeMirror-code,\\.cm-content" code-js))
    (should (string-match-p "isGutterCode" code-js))
    (should (string-match-p "codeText" code-js))
    ;; One script serves every mode, picked at run time: the copy-mode
    ;; checks run only in copy modes (`code', `table', `element').
    (should (string-match-p "if(isCopyMode){\\(?:.\\|\n\\)*?isGutterCode" follow-js))
    (should (string-suffix-p "})(\"follow\",\"asdf\",\"reposition\");" follow-js))
    ;; Copying needs no scroll: code mode returns before `scrollIntoView'.
    (should (< (string-match "m==='code'" code-js)
               (string-match "scrollIntoView" code-js)))
    ;; A prelude runs first, inside a `try', and the collect script stays
    ;; last so its value is still the reply.
    (should (equal (egfx-browser--hints-script 'code "asdf" "PRELUDE;")
                   (concat "try{\nPRELUDE;\n}catch(e){}\n" code-js)))
    ;; A function prelude sends a probe instead of the source.
    (let ((probe (egfx-browser--hints-script 'code "asdf" #'ignore)))
      (should (string-prefix-p "if(window.__egfxClipEngine&&typeof window.__egfxClipEngine.codeText==='function'){\n" probe))
      (should (string-match-p (regexp-quote code-js) probe))
      (should (string-suffix-p "}else{\"__egfx_need_engine__\"}" probe)))
    (should (equal (egfx-browser--hints-script 'code "asdf" nil) code-js))
    (should (equal (egfx-browser--hints-script 'code "asdf" "") code-js))
    ;; IO Bus script builder must stay synchronized with `__egfxClipEngine.version'.
    (should (string-match-p
             (format "window\\.__egfxClipEngine\\.version!==%d"
                     egfx-browser--clip-engine-version)
             (egfx-browser--io-bus-build-script "window.__egfxIoBus.docOut()" t nil))))
  (egfx-browser-test--with-profile
    (egfx-browser-test--with-native-harness calls emit
      (let ((buf (egfx-browser-open "https://docs.example/code"))
            (egfx-browser-hint-chars "asdfghjkl")
            (notes nil)
            (kill-ring nil) (kill-ring-yank-pointer nil)
            (interprogram-cut-function nil)
            (items "[{\"label\":\"sa\",\"tag\":\"pre\",\"text\":\"a\"},{\"label\":\"sd\",\"tag\":\"pre\",\"text\":\"x\"}]"))
        (cl-letf (((symbol-function 'egfx-browser--notify)
                   (lambda (fmt &rest args) (push (apply #'format fmt args) notes))))
          (with-current-buffer buf
            (cl-flet* ((eval-call (re)
                         (cl-find-if (lambda (c)
                                       (and (eq (nth 1 c) 'eval-js)
                                            (stringp (nth 1 (nth 2 c)))
                                            (string-match-p re (nth 1 (nth 2 c)))))
                                     calls))
                       (start (prelude reply)
                         (setq calls nil notes nil)
                         (let ((hid (egfx-browser--hints-start 'code prelude)))
                           (funcall emit buf (list :type 'js-result :id hid :ok t
                                                   :value reply))
                           hid))
                       (choose (label reply)
                         ;; Type LABEL, then answer its activate call with REPLY.
                         (setq calls nil notes nil)
                         (dolist (ch (string-to-list label))
                           (funcall (lookup-key overriding-terminal-local-map
                                                (char-to-string ch))))
                         (let ((act (eval-call (format "activate(\"%s\",\"code\")" label))))
                           (should act)
                           (funcall emit buf (list :type 'js-result :id (car (nth 2 act))
                                                   :ok t :value reply)))))
              ;; The prelude goes out first in the one collect eval.
              (start "/*ENGINE*/" items)
              (let ((script (nth 1 (nth 2 (eval-call "__egfxHints")))))
                (should (string-prefix-p "try{\n/*ENGINE*/\n}catch(e){}\n" script))
                (should (string-suffix-p
                         (egfx-browser--hints-collect-script 'code "asdfghjkl") script)))
              (should (keymapp overriding-terminal-local-map))
              ;; Choosing a block copies its text and counts its lines.
              (choose "sa" "{\"ok\":true,\"action\":\"code\",\"code\":\"a\\nb\\nc\"}")
              (should (equal (car kill-ring) "a\nb\nc"))
              (should (equal notes '("Copied code block [SA]: 3 lines")))
              (start nil items)
              (choose "sd" "{\"ok\":true,\"action\":\"code\",\"code\":\"x = 1\"}")
              (should (equal (car kill-ring) "x = 1"))
              (should (equal notes '("Copied code block [SD]: 1 line")))
              ;; No text, or no block: the kill ring is left alone.
              (dolist (reply '("{\"ok\":false}" "{\"ok\":true,\"action\":\"code\",\"code\":\"\"}"))
                (start nil items)
                (choose "sa" reply)
                (should (equal kill-ring '("x = 1" "a\nb\nc")))
                (should (equal notes '("Hint [SA] has no code text"))))
              ;; Nothing to badge.
              (start nil "[]")
              (should (equal notes '("No code blocks in viewport")))
              (should-not egfx-browser--hints-state)
              ;; A failed eval says so, not that the page has no blocks.
              (setq calls nil notes nil)
              (let ((hid (egfx-browser--hints-start 'code "throw 1;")))
                (funcall emit buf (list :type 'js-result :id hid :ok nil :value "Error")))
              (should (equal notes '("Link Hints failed on this page")))
              (should-not egfx-browser--hints-state)
              ;; Other modes keep their message.
              (setq notes nil)
              (let ((hid (egfx-browser--hints-start 'follow)))
                (funcall emit buf (list :type 'js-result :id hid :ok t :value "[]")))
              (should (equal notes '("No clickable elements in viewport"))))))))))

(ert-deftest egfx-browser-test-hint-copy-code-command ()
  ;; `y c' in both key styles and both menus, and the clip engine
  ;; injected with the collect script without marking the clipper ready.
  (should (commandp #'egfx-browser-hint-copy-code))
  (dolist (map (list egfx-browser-default-mode-map egfx-browser-vimium-mode-map))
    (should (eq (lookup-key map (kbd "y c")) #'egfx-browser-hint-copy-code)))
  ;; Both `?' menus list it; their columns are resolved from the spec tables.
  (pcase-dolist (`(,specs . ,map)
                 `((,egfx-browser--default-menu-specs . ,egfx-browser-default-mode-map)
                   (,egfx-browser--vimium-menu-specs . ,egfx-browser-vimium-mode-map)))
    (let ((found (cl-loop for sp in (apply #'append
                                           (egfx-browser--menu-resolve-groups specs map))
                          when (equal (car sp) "y c")
                          collect (egfx-browser--menu-spec-command sp))))
      (should (equal found '(egfx-browser-hint-copy-code)))))
  (egfx-browser-test--with-profile
    (egfx-browser-test--with-native-harness calls emit
      (let ((buf (egfx-browser-open "https://docs.example/code"))
            (egfx-browser-hint-chars "asdf"))
        (with-current-buffer buf
          (cl-flet ((collect-script ()
                      (nth 1 (nth 2 (cl-find-if
                                     (lambda (c)
                                       (and (eq (nth 1 c) 'eval-js)
                                            (string-match-p "__egfxHints"
                                                            (nth 1 (nth 2 c)))))
                                     calls)))))
            ;; The first eval only asks whether the page has the engine.
            (setq calls nil)
            (let ((hid (egfx-browser-hint-copy-code)))
              (should (integerp hid))
              (should (equal (collect-script)
                             (egfx-browser--hints-script 'code "asdf" #'ignore)))
              ;; A page that has it answers with items: nothing more is sent.
              (funcall emit buf (list :type 'js-result :id hid :ok t :value "[]"))
              (should (eql (cl-count-if (lambda (c)
                                          (and (eq (nth 1 c) 'eval-js)
                                               (string-match-p "__egfxHints\\.map\\|window\\.__egfxHints="
                                                               (nth 1 (nth 2 c)))))
                                        calls)
                           1)))
            ;; A page without it gets the bundled engine in a second eval.
            (setq calls nil)
            (let ((hid (egfx-browser-hint-copy-code)))
              (setq calls nil)
              (funcall emit buf (list :type 'js-result :id hid :ok t
                                      :value egfx-browser--hints-need-engine))
              (should (string-prefix-p (concat "try{\n" (egfx-browser--clip-engine-source))
                                       (collect-script)))
              (should (string-prefix-p "try{\nif(!window.__egfxClipEngine||window.__egfxClipEngine.version!==4)"
                                       (collect-script))))
            (should-not egfx-browser--clip-engine-ready)
            ;; The next clip still sends Defuddle with the engine.
            (setq calls nil)
            (egfx-browser--clip-engine-eval '((mode . "clip-markdown")) #'ignore)
            (should (cl-some (lambda (c)
                               (and (eq (nth 1 c) 'eval-js)
                                    (string-match-p "window\\.Defuddle" (nth 1 (nth 2 c)))))
                             calls))
            ;; An unreadable asset sends the collect script alone.
            (cl-letf (((symbol-function 'egfx-browser--clip-engine-source) #'ignore))
              (let ((hid (egfx-browser-hint-copy-code)))
                (setq calls nil)
                (funcall emit buf (list :type 'js-result :id hid :ok t
                                        :value egfx-browser--hints-need-engine)))
              (should (equal (collect-script)
                             (egfx-browser--hints-collect-script 'code "asdf")))
              (should-not egfx-browser--clip-engine-ready))
            ;; So does one that signals while it is read.
            (cl-letf (((symbol-function 'egfx-browser--clip-engine-source)
                       (lambda () (error "Read failed"))))
              (let ((hid (egfx-browser-hint-copy-code)))
                (setq calls nil)
                (funcall emit buf (list :type 'js-result :id hid :ok t
                                        :value egfx-browser--hints-need-engine)))
              (should (equal (collect-script)
                             (egfx-browser--hints-collect-script 'code "asdf"))))))))))

(ert-deftest egfx-browser-test-windows-scrim-strips-and-opaque-colors ()
  "Verify Windows `#RRGGBBAA' color compositing and 4-strip scrim hole partitioning."
  ;; 1. Opaque color normalization avoids Win32 `Unable to load color' spam.
  (should (equal (egfx-browser--popup-opaque-color "#00000029" "#ebedf0") "#c5c7c9"))
  (should (equal (egfx-browser--popup-opaque-color "#334155" "#ffffff") "#334155"))
  ;; 2. On `windows-nt', modal scrim partitions veil + shadows into 4 non-overlapping
  ;;    strips around the modal hole with transparent background (`#00000000').
  (let* ((cv (egfx-canvas :in 'detached :backend 'mock :width 1200 :height 800))
         (parent (selected-frame))
         (captured-ops nil))
    (unwind-protect
        (let ((system-type 'windows-nt)
              (egfx-browser--force-egaf-shell nil))
          (cl-letf (((symbol-function 'frame-position)
                     (lambda (_f) '(200 . 100)))
                    ((symbol-function 'frame-pixel-width)
                     (lambda (f) (if (eq f parent) 1200 800)))
                    ((symbol-function 'frame-pixel-height)
                     (lambda (f) (if (eq f parent) 800 500)))
                    ((symbol-function 'framep) (lambda (_f) t))
                    ((symbol-function 'frame-live-p) (lambda (_f) t))
                    ((symbol-function 'egfx-scene-apply)
                     (lambda (_c ops) (setq captured-ops ops) t)))
            (egfx-browser--modal-scrim-paint
             cv (list :parent parent :modal-frame 'fake-modal :radius 8.0)))
          (should (member '(:bg "#00000000") captured-ops))
          (let ((boxes (cl-remove-if-not (lambda (op) (eq (car op) :box)) captured-ops))
                (shadows (cl-remove-if-not (lambda (op) (eq (car op) :shadow)) captured-ops)))
            (should (= (length boxes) 4))
            (should (= (length shadows) 8))
            ;; None of the 4 veil boxes overlap the modal card hole (200..1000, 100..600).
            (dolist (b boxes)
              (let ((bx (plist-get b :x)) (by (plist-get b :y))
                    (bw (plist-get b :w)) (bh (plist-get b :h)))
                (should (or (<= (+ bx bw) 200.0)
                            (>= bx 1000.0)
                            (<= (+ by bh) 100.0)
                            (>= by 600.0)))))
            ;; Every shadow op carries an explicit `:clip' strip outside the hole.
            (dolist (sh shadows)
              (should (listp (plist-get sh :clip))))))
      (when (egfx-live-p cv)
        (egfx-close cv)))))

(ert-deftest egfx-browser-test-auto-suspend-defaults-and-visible-last-active ()
  "Verify auto-suspend/auto-archive default to nil, visible tabs keep
`last-active' fresh so switching away does not immediately suspend them,
and `auto-archive-hours' alone does not destroy live WebViews."
  (should (null (default-value 'egfx-browser-auto-suspend-minutes)))
  (should (null (default-value 'egfx-browser-auto-archive-hours)))
  (egfx-browser-test--with-profile
    (let ((egfx-browser-auto-suspend-minutes nil)
          (egfx-browser-auto-archive-hours nil)
          (egfx-browser-auto-save-session nil)
          (egfx-browser-auto-stack nil)
          (orig-timer egfx-browser--auto-suspend-timer)
          (tab-a nil)
          (tab-b nil))
      (unwind-protect
          (progn
            (setq tab-a (egfx-browser-open "https://keep-alive.example/a")
                  tab-b (egfx-browser-open "https://keep-alive.example/b"))
            ;; 1. Defaults (nil/nil): timer stays inactive and old tabs remain live.
            (egfx-browser--tabs-update-auto-suspend-timer)
            (should-not (timerp egfx-browser--auto-suspend-timer))
            (let ((now 2000000.0))
              (with-current-buffer tab-a
                (setq egfx-browser--last-active (- now (* 24 3600.0))))
              (should (equal (egfx-browser--butler-decay-tick now) '(0 . 0)))
              (should-not (buffer-local-value 'egfx-browser--suspended tab-a))
              (should-not (buffer-local-value 'egfx-browser--archived-earlier tab-a))
              ;; 2. Opt-in auto-suspend: visible tab open >35m refreshes `last-active'
              ;;    on tick, so hiding it 10s later must NOT immediately suspend it!
              (let ((egfx-browser-auto-suspend-minutes 30))
                (set-window-buffer (selected-window) tab-a)
                (with-current-buffer tab-a
                  (setq egfx-browser--last-active (- now (* 35 60.0))))
                (should (equal (egfx-browser--butler-decay-tick now) '(0 . 0)))
                (should (= (buffer-local-value 'egfx-browser--last-active tab-a) now))
                ;; Switch away to tab-b and tick 10 seconds later: tab-a stays alive!
                (set-window-buffer (selected-window) tab-b)
                (should (equal (egfx-browser--butler-decay-tick (+ now 10.0)) '(0 . 0)))
                (should-not (buffer-local-value 'egfx-browser--suspended tab-a))
                ;; After genuinely being hidden for 31 minutes, tab-a suspends cleanly.
                (should (equal (egfx-browser--butler-decay-tick (+ now (* 31 60.0)))
                               '(1 . 0)))
                (should (buffer-local-value 'egfx-browser--suspended tab-a)))
              ;; 3. Opt-in `auto-archive-hours' WITHOUT `auto-suspend-minutes' folds
              ;;    stale hidden tabs into `Earlier' without killing their live WebView.
              (let ((egfx-browser-auto-suspend-minutes nil)
                    (egfx-browser-auto-archive-hours 12)
                    (tab-c (egfx-browser-open "https://archive-only.example/c")))
                (unwind-protect
                    (progn
                      (set-window-buffer (selected-window) tab-b)
                      (with-current-buffer tab-c
                        (setq egfx-browser--last-active (- now (* 14 3600.0))))
                      (should (equal (egfx-browser--butler-decay-tick now) '(0 . 1)))
                      (should (buffer-local-value 'egfx-browser--archived-earlier tab-c))
                      (should-not (buffer-local-value 'egfx-browser--suspended tab-c))
                      (should (egfx-browser--canvas-of tab-c)))
                  (when (buffer-live-p tab-c) (kill-buffer tab-c))))
              ;; 4. Live `:set' starts and cancels the decay timer automatically.
              (let ((saved-susp (default-value 'egfx-browser-auto-suspend-minutes)))
                (unwind-protect
                    (progn
                      (customize-set-variable 'egfx-browser-auto-suspend-minutes 45)
                      (should (timerp egfx-browser--auto-suspend-timer))
                      (customize-set-variable 'egfx-browser-auto-suspend-minutes nil)
                      (should-not (timerp egfx-browser--auto-suspend-timer)))
                  (set-default 'egfx-browser-auto-suspend-minutes saved-susp)
                  (egfx-browser--tabs-update-auto-suspend-timer)))))
        (when (buffer-live-p tab-a) (kill-buffer tab-a))
        (when (buffer-live-p tab-b) (kill-buffer tab-b))
        (when (and (timerp egfx-browser--auto-suspend-timer)
                   (not (eq egfx-browser--auto-suspend-timer orig-timer)))
          (cancel-timer egfx-browser--auto-suspend-timer)
          (setq egfx-browser--auto-suspend-timer orig-timer))))))

(ert-deftest egfx-browser-test-win32-webview2-inline-data-url-navigation ()
  "Ignore WebView2 synthetic `data:text/html;...' nav events on inline pages.
Edge WebView2 emits `NavigationStarting' with a base64 `data:text/html;...'
URI during `NavigateToString' (`load-html').  Ignoring it preserves
`about:start' bridge commands, error-page actions, and `open-html' URLs
without blocking explicit user navigation to a `data:text/html,' URL."
  (egfx-browser-test--with-profile
    (let ((egfx-browser--start-session-dismissed nil)
          (synth-data "data:text/html;charset=utf-8;base64,PCFkb2N0eXBlIGh0bWw+PGh0bWw+PC9odG1sPg==")
          (loaded-urls nil))
      (cl-letf (((symbol-function 'egfx-browser--call)
                 (lambda (_cv action &rest args)
                   (when (eq action 'load-url)
                     (push (car args) loaded-urls))
                   t)))
        ;; Seed a restorable session first.
        (let ((s1 (egfx-browser-open "https://restore.example/one")))
          (with-current-buffer s1 (setq egfx-browser--title "Restore One"))
          (should (= (egfx-browser-session-save "default") 1))
          (kill-buffer s1))
        (setq loaded-urls nil)

        ;; 1. Start page survives WebView2 synthetic data:text/html nav events.
        (let* ((egfx-browser-home-url "about:start")
               (egfx-browser--startup-session-checked t)
               (start-buf (egfx-browser)))
          (unwind-protect
              (progn
                (egfx-browser--handle-native-event
                 start-buf (list :type 'nav-changed :url synth-data :loading t :progress 0.5))
                (egfx-browser--handle-native-event
                 start-buf (list :type 'nav-changed :url "about:blank" :loading nil :progress 1.0))
                (should (equal (buffer-local-value 'egfx-browser--url start-buf) "about:start"))
                ;; Clicking Restore Session still works on Start Page.
                (with-current-buffer start-buf
                  (egfx-browser--handle-web-message "egfx:start:restore"))
                (should-not (buffer-live-p start-buf))
                (should (cl-some
                         (lambda (b)
                           (equal (buffer-local-value 'egfx-browser--url b)
                                  "https://restore.example/one"))
                         (egfx-browser--all-buffers)))
                ;; Open a fresh Start Page, inject synthetic data URL again, then click a tile.
                (let ((start2 (egfx-browser '(4))))
                  (egfx-browser--handle-native-event
                   start2 (list :type 'nav-changed :url synth-data :loading t :progress 0.5))
                  (should (equal (buffer-local-value 'egfx-browser--url start2) "about:start"))
                  (with-current-buffer start2
                    (egfx-browser--handle-web-message
                     "egfx:start:open:https://github.com/emacs-gfx/egfx-browser"))
                  (should (equal (buffer-local-value 'egfx-browser--url start2)
                                 "https://github.com/emacs-gfx/egfx-browser"))
                  (should (equal (car loaded-urls)
                                 "https://github.com/emacs-gfx/egfx-browser"))
                  ;; 2. Error page survives synthetic data:text/html nav event and Retry works.
                  (setq loaded-urls nil)
                  (egfx-browser--handle-native-event
                   start2 (list :type 'load-error
                                :url "https://offline.example/fail"
                                :code 13
                                :message "Host name not resolved"))
                  (egfx-browser--handle-native-event
                   start2 (list :type 'nav-changed :url synth-data :loading t :progress 0.5))
                  (should (buffer-local-value 'egfx-browser--error-page-active start2))
                  (should (equal (buffer-local-value 'egfx-browser--url start2)
                                 "https://offline.example/fail"))
                  (with-current-buffer start2
                    (egfx-browser--handle-web-message "egfx:cmd:reload"))
                  (should (equal (car loaded-urls) "https://offline.example/fail"))
                  (should-not (buffer-local-value 'egfx-browser--error-page-active start2))
                  ;; 3. Explicit user navigation to a data:text/html URL still commits.
                  (let ((user-data "data:text/html,<h1>Explicit</h1>"))
                    (with-current-buffer start2
                      (egfx-browser-goto user-data))
                    (egfx-browser--handle-native-event
                     start2 (list :type 'nav-changed :url user-data :loading nil :progress 1.0))
                    (should (equal (buffer-local-value 'egfx-browser--url start2) user-data)))))
            (mapc #'kill-buffer (copy-sequence (egfx-browser--all-buffers)))))

        ;; 4. `egfx-browser-open-html' ignores WebView2 synthetic data:text/html URI.
        (let ((html-buf (egfx-browser-open-html "<h1>Preview</h1>" :title "Preview")))
          (unwind-protect
              (progn
                (egfx-browser--handle-native-event
                 html-buf (list :type 'nav-changed :url synth-data :loading t :progress 0.5))
                (should (equal (buffer-local-value 'egfx-browser--url html-buf) "about:blank")))
            (when (buffer-live-p html-buf) (kill-buffer html-buf))))))))

(ert-deftest egfx-browser-test-zero-jitter-topbar-all-tab-states ()
  "Verify 0.0px topbar tab-strip jitter when clicking across tabs with audio,
custom font (`Aa'), zoom, reader, adblock-off, private, HTTP, keep-alive,
loading percent, INPUT, PASS, CARET, and in-page Find across wide/narrow/fill."
  (egfx-browser-test--with-profile
    (egfx-browser-test--with-native-harness _calls _emit
      (let* ((egfx-browser--force-egaf-shell t)
             (egfx-browser-chrome-engine 'egaf)
             (egfx-browser-chrome-layout 'topbar)
             (egfx-browser-topbar-height 40)
             (egfx-browser-show-load-progress 'percent)
             (egfx-browser-font-override 'manual)
             (egfx-browser-adblock-enabled t)
             (egfx-browser--shell-sidebar-expanded nil)
             (egfx-browser-auto-stack nil)
             (canvas-cbs (make-hash-table :test #'eq)))
        (cl-letf*
            (((symbol-function 'egfx-canvas)
              (let ((orig (symbol-function 'egfx-canvas)))
                (lambda (&rest args)
                  (let* ((plist (if (and (consp args) (not (keywordp (car args))))
                                    (cdr args) args))
                         (cv (apply orig args)))
                    (when (and cv (plist-get plist :on-click))
                      (puthash cv (list :click (plist-get plist :on-click)
                                        :down (plist-get plist :on-pointer-down)
                                        :up (plist-get plist :on-pointer-up)
                                        :resize (plist-get plist :on-resize))
                               canvas-cbs))
                    cv)))))
          (unwind-protect
              (let* ((b-start (egfx-browser-open "about:start"))
                     (b-plain (egfx-browser-open "https://plain.example/"))
                     (b-media (egfx-browser-open "https://media.example/video"))
                     (b-read  (egfx-browser-open "https://article.example/post"))
                     (b-priv  (egfx-browser-open-private "https://priv.example/vault"))
                     (b-http  (egfx-browser-open "http://legacy.example/"))
                     (b-find  (egfx-browser-open "https://app.example/search"))
                     (b-mode  (egfx-browser-open "https://docs.example/guide"))
                     (all-tabs (list b-start b-plain b-media b-read b-priv b-http b-find b-mode))
                     (tab-ids (mapcar (lambda (b)
                                        (intern (format "shell-tab-%s"
                                                        (egfx-browser--ensure-tab-id b))))
                                      all-tabs))
                     (app (egfx-browser--shell-ensure-app)))
                ;; Configure wildly different per-tab states!
                (with-current-buffer b-media
                  (setq egfx-browser--playing-audio t
                        egfx-browser--zoom 1.25
                        egfx-browser--font-override-local 'on))
                (with-current-buffer b-read
                  (setq egfx-browser--muted t
                        egfx-browser--reader-active t)
                  (egfx-browser-adblock-toggle-site))
                (with-current-buffer b-priv
                  (setq egfx-browser--font-override-local 'on))
                (with-current-buffer b-http
                  (setq egfx-browser--zoom 1.5))
                (with-current-buffer b-find
                  (setq egfx-browser--passthrough t
                        egfx-browser--find-query "jitter"
                        egfx-browser--find-count 7
                        egfx-browser--find-index 2))
                (with-current-buffer b-mode
                  (setq egfx-browser--loading t
                        egfx-browser--progress 0.42
                        egfx-browser--web-focused t
                        egfx-browser--input-active t))
                (cl-flet*
                    ((click-id (a id)
                       (let* ((r (egaf-layout-rect a id))
                              (cv (egaf-canvas-of a))
                              (cbs (gethash cv canvas-cbs)))
                         (should r)
                         (let ((cx (+ (nth 0 r) (* 0.5 (nth 2 r))))
                               (cy (+ (nth 1 r) (* 0.5 (nth 3 r)))))
                           (funcall (plist-get cbs :down) (list :type 'pointer-down :button 'left :x cx :y cy))
                           (funcall (plist-get cbs :up) (list :type 'pointer-up :button 'left :x cx :y cy))
                           (funcall (plist-get cbs :click) (list :type 'click :button 'left :x cx :y cy)))))
                     (measure (vw)
                       (egfx-configure (egaf-canvas-of app) :width vw :height 40)
                       (setf (egaf-app-width app) (float vw)
                             (egaf-app-height app) 40.0)
                       (egaf-update app :rev #'1+)
                       (egaf-refresh app)
                       (mapcar (lambda (id) (cons id (egaf-layout-rect app id)))
                               (append '(shell-btn-sidebar shell-btn-back
                                         shell-btn-fwd shell-btn-reload)
                                       tab-ids
                                       '(shell-btn-new
                                         shell-badge-lock shell-btn-bookmark
                                         shell-btn-split shell-btn-omni shell-btn-menu)))))
                  ;; Test across wide (1280 auto), narrow split (760 auto), and full-fill (1280 nil)!
                  (dolist (cfg '((1280 . auto) (760 . auto) (1280 . nil)))
                    (let ((vw (car cfg))
                          (egfx-browser-tab-max-width (cdr cfg)))
                      (switch-to-buffer b-start)
                      (let ((baseline (measure vw)))
                        (dolist (pair baseline) (should (cdr pair)))
                        (dolist (tab (cdr all-tabs))
                          (switch-to-buffer tab)
                          (let ((cur (measure vw)))
                            ;; Assert 0.0px shift on EVERY nav button, tab, `+`, and fixed right button!
                            (cl-loop for (id . r0) in baseline
                                     for (_ . r1) in cur
                                     do (should r1)
                                     do (cl-loop for v0 in r0 for v1 in r1
                                                 do (should (< (abs (- (float v0) (float v1))) 0.1)))))))))
                  ;; Verify semantic indicators & zero redundant right-side jitter pills!
                  (let ((egfx-browser-tab-max-width 'auto))
                    (switch-to-buffer b-plain)
                    (measure 1280)
                    (should-not (egaf-layout-rect app 'shell-badge-lock-dot))
                    (should-not (egaf-layout-rect app 'shell-transient-hud))
                    (switch-to-buffer b-media)
                    (measure 1280)
                    ;; No duplicate right-side audio/font/zoom pills!
                    (should-not (egaf-layout-rect app 'shell-btn-audio))
                    (should-not (egaf-layout-rect app 'shell-badge-font))
                    (should-not (egaf-layout-rect app 'shell-btn-zoom))
                    ;; Fixed Page Controls button carries override indicator dot!
                    (should (egaf-layout-rect app 'shell-badge-lock))
                    (should (egaf-layout-rect app 'shell-badge-lock-dot))
                    ;; Inline tab speaker button mutes `b-media` on real click with 0px shift!
                    (let ((mut-id (intern (format "shell-mute-%s"
                                                  (egfx-browser--ensure-tab-id b-media)))))
                      (should (egaf-layout-rect app mut-id))
                      (click-id app mut-id)
                      (should (buffer-local-value 'egfx-browser--muted b-media)))
                    ;; Transient HUD renders PASS & Find without moving tabs, and click clears PASS!
                    (switch-to-buffer b-find)
                    (let ((before-tabs (measure 1280)))
                      (should (egaf-layout-rect app 'shell-transient-hud))
                      (should (egaf-layout-rect app 'shell-badge-pass))
                      (should (egaf-layout-rect app 'shell-btn-find))
                      (click-id app 'shell-badge-pass)
                      (should-not (buffer-local-value 'egfx-browser--passthrough b-find))
                      (let ((after-tabs (measure 1280)))
                        (cl-loop for (_ . r0) in before-tabs
                                 for (_ . r1) in after-tabs
                                 do (cl-loop for v0 in r0 for v1 in r1
                                             do (should (< (abs (- (float v0) (float v1))) 0.1))))))
                    ;; Page Info popup actions include 0 (Zoom reset), R (Reader), and m (Mute)!
                    (let ((captured-actions nil))
                      (cl-letf (((symbol-function 'display-graphic-p) (lambda (&rest _) t))
                                ((symbol-function 'egfx-browser--popup-show-info-card)
                                 (lambda (&rest plist)
                                   (setq captured-actions (plist-get plist :actions)))))
                        (with-current-buffer b-media
                          (call-interactively #'egfx-browser-page-info))
                        (let ((keys (mapcar #'car captured-actions)))
                          (should (member "f" keys))
                          (should (member "0" keys))
                          (should (member "R" keys))
                          (should (member "m" keys))))))))
            (mapc #'kill-buffer (copy-sequence (egfx-browser--all-buffers t)))
            (egfx-browser--shell-teardown-if-idle)))))))

(ert-deftest egfx-browser-test-darkreader-css-var-fallback-and-shadow-fixes ()
  "Verify Dark Reader preserves CSS IACVT semantics for unset vars and Shadow DOMs."
  (let* ((root (egfx-browser--package-root))
         (dr-file (expand-file-name "assets/darkreader.js" root))
         (src (with-temp-buffer
                (insert-file-contents dr-file)
                (buffer-string))))
    ;; Never reintroduce the eBay-only hack or opaque #ffffff/#000000 defaultFallback
    ;; on unset CSS custom properties (causes ::before state layers & buttons like
    ;; Bilibili `bili-text-button' to occlude text and breaks text/SVG inheritance).
    (should-not (string-match-p "shouldSetDefaultColor" src))
    (should-not (string-match-p "const defaultFallback =" src))
    ;; Explicit empty fallbacks (`var(--x, )`) remain distinct from omitted fallbacks.
    (should (string-match-p "hasFallback: commaIndex >= 0" src))
    ;; Unresolved constructed color vars (`hsl(var(--x) / 0.1)`, `rgba(var(--r),...)`)
    ;; preserve transparent/inherit/initial instead of fabricating opaque #181a1b.
    (should (string-match-p "return isBg\n[ \t]*\\? \"transparent\"" src))
    ;; Shadow DOM `adoptedStyleSheets' match local variables before initial render.
    (should (string-match-p "variablesStore\\.matchVariablesAndDependents();\n[ \t]*const newManger = createAdoptedStyleSheetOverride" src))
    ;; Safari shorthand regex requires a property boundary so `--foo-background:` does not match.
    (should (string-match-p "new RegExp(`(\\?:\\^|\\[;\\\\\\\\s\\])\\${prop}:" src))
    ;; Already-complete pages do not stall in `darkreader--fallback' when hidden.
    (should (string-match-p "document\\.readyState !== \"complete\"" src))
    ;; Inline `--var` declarations subscribe `element` for late Shadow DOM/style type updates
    ;; and skip Dark Reader's own `--darkreader-*` inline properties.
    (should (string-match-p "!property\\.startsWith(\"--darkreader-\")" src))
    (should (string-match-p "rule\\.element && !rule\\.element\\.isConnected" src))
    ;; Light decorative backdrop `<canvas>` elements behind dark author text (e.g. WebGL
    ;; hero shaders / flow-field backgrounds) receive hue-preserving inversion only while
    ;; Dark Reader is active, without touching interactive/in-flow/already-dark canvases.
    (should (string-match-p "function setupBackdropCanvasAdaptation" src))
    (should (string-match-p "canvas\\[data-darkreader-backdrop=\"1\"\\]" src))
    (should (string-match-p "invert(0\\.92) hue-rotate(180deg)" src))
    (should (string-match-p "probeOriginalColors" src))
    ;; Verify valid JS syntax when Node is available.
    (when (executable-find "node")
      (should (= 0 (call-process "node" nil nil nil "--check" dr-file))))))

(ert-deftest egfx-browser-test-win32-minimize-restore-no-dual-header-flash ()
  "Minimizing (`icon') and restoring on Windows never flashes a second `header-line'."
  (egfx-browser-test--with-profile
    (egfx-browser-test--with-native-harness _calls _emit
      (let ((egfx-browser-chrome-engine 'egaf)
            (egfx-browser-chrome-theme 'dark)
            (egfx--w32-gpu-verified nil)
            (egfx--w32-container-verified nil)
            (vis-state t)
            (probe-val t)
            (gui-frame (selected-frame))
            (daemon-tty-frame (list 'fake-tty-frame)))
        (unwind-protect
            (let ((b1 (egfx-browser-open "https://reddit.com/r/emacs"))
                  (b2 (egfx-browser-open "https://emacs-china.org/")))
              (set-window-buffer (selected-window) b1)
              (let ((noninteractive nil)
                    (system-type 'windows-nt))
                (cl-letf (((symbol-function 'display-graphic-p)
                           (lambda (&optional fr) (not (eq fr daemon-tty-frame))))
                          ((symbol-function 'window-system)
                           (lambda (&optional fr) (if (eq fr daemon-tty-frame) nil 'w32)))
                          ((symbol-function 'frame-visible-p)
                           (lambda (&optional fr) (if (eq fr daemon-tty-frame) nil vis-state)))
                          ((symbol-function 'frame-live-p)
                           (lambda (fr) (or (eq fr gui-frame) (eq fr daemon-tty-frame))))
                          ((symbol-function 'egfx--load-module) (lambda () t))
                          ((symbol-function 'egfx--native-gpu-available-p) (lambda () probe-val))
                          ((symbol-function 'egfx--native-container-available-p) (lambda () probe-val))
                          ((symbol-function 'egfx--native-platform-info)
                           (lambda () '(:platform windows-nt :display w32 :gpu-api d3d11)))
                          ((symbol-function 'egfx-browser--shell-ensure-app)
                           (lambda () egfx-browser--shell-app))
                          ((symbol-function 'egfx-browser--shell-sync-app-styles) #'ignore)
                          ((symbol-function 'egfx-browser--window-shell-geometry)
                           (lambda (_win)
                             (egfx-browser--compute-shell-geometry 0 0 1280 800 :show-chrome t))))
                  (egfx-browser--shell-sync t)
                  (should (null (buffer-local-value 'header-line-format b1)))
                  (should (null (buffer-local-value 'header-line-format b2)))

                  ;; 1. Minimize (`icon'): even if native probe returns nil or a daemon
                  ;;    TTY frame is temporarily selected, `header-line-format' stays nil!
                  (setq vis-state 'icon
                        probe-val nil)
                  (egfx-browser--shell-sync t)
                  (should (eq (egfx-browser--primary-browser-window) (selected-window)))
                  (should (egfx-browser--shell-active-p (egfx-browser--primary-browser-window)))
                  (should (null (buffer-local-value 'header-line-format b1)))
                  (should (null (buffer-local-value 'header-line-format b2)))
                  ;; Chrome & WebView surfaces stay hidden while minimized (`:visible nil').
                  (should-not (plist-get (egfx-browser--shell-chrome-rect) :visible))
                  (should-not (plist-get (egfx-browser--shell-webview-rect b1) :visible))

                  ;; 2. Restore (`t'): first pre-redisplay frame has single EGAF topbar at y=0.
                  (setq vis-state t
                        probe-val t)
                  (let ((crect (egfx-browser--shell-chrome-rect)))
                    (should (plist-get crect :visible))
                    (should (null (buffer-local-value 'header-line-format b1))))

                  ;; 3. Stale `header-line-format' (e.g. tab previously opened on TTY client)
                  ;;    is stripped immediately inside `egfx-browser--shell-chrome-rect' AND
                  ;;    `egfx-browser-toggle-header-line' never turns on text header-line
                  ;;    while EGAF chrome is active.
                  (with-current-buffer b1
                    (setq-local header-line-format '(:eval (egfx-browser--header-line))))
                  (egfx-browser--shell-chrome-rect)
                  (should (null (buffer-local-value 'header-line-format b1)))
                  (with-current-buffer b1
                    (should-not (egfx-browser-toggle-header-line -1))
                    (should (null (buffer-local-value 'header-line-format b1)))
                    (should (eq (egfx-browser-toggle-header-line 1) t))
                    (should (null (buffer-local-value 'header-line-format b1)))))))
          (mapc #'kill-buffer (copy-sequence (egfx-browser--all-buffers t)))
          (egfx-browser--shell-teardown-if-idle))))))

(ert-deftest egfx-browser-test-win32-hub-virtualization-favicon-index-and-modal-routing ()
  "Verify instant virtualized Hub switching on large lists, non-blocking favicon index,
`auto-modal-mode' suppression, and EGAF shell routing without unwanted minibuffer popups."
  (skip-unless (and (fboundp 'sqlite-available-p) (sqlite-available-p)))
  (egfx-browser-test--with-profile
    (egfx-browser-test--with-native-harness _calls _emit
      (let ((egfx-default-backend 'mock)
            (egaf-motion-enabled nil)
            (egfx-browser-chrome-engine 'egaf)
            (egfx-browser--force-egaf-shell t)
            (egfx-browser-show-favicons t)
            (egfx-browser--favicon-disk-index nil)
            (egfx-browser--favicon-disk-index-dir nil)
            (egfx-browser--favicon-adapt-cache (make-hash-table :test #'equal))
            (egfx-browser--favicon-miss-cache (make-hash-table :test #'equal))
            (egfx-browser--favicon-queue nil)
            (egfx-browser--favicon-queue-set (make-hash-table :test #'equal))
            (egfx-browser--favicon-inflight (make-hash-table :test #'equal))
            (sync-spawns 0)
            (completing-calls 0))
        (unwind-protect
            (progn
              ;; 1. `egfx-browser-mode' disables `auto-modal-mode' even when global hooks enable it.
              (let ((fake-auto-modal nil))
                (cl-letf (((symbol-function 'auto-modal-mode)
                           (lambda (&optional arg)
                             (setq fake-auto-modal (if (and (numberp arg) (< arg 0)) nil t))
                             (setq-local auto-modal-mode fake-auto-modal))))
                  (let ((auto-modal-hook
                         (lambda ()
                           (setq-local auto-modal-mode t)
                           (setq fake-auto-modal t))))
                    (add-hook 'after-change-major-mode-hook auto-modal-hook)
                    (unwind-protect
                        (let ((mbuf (egfx-browser-open "https://emacs-china.org/")))
                          (with-current-buffer mbuf
                            (should-not (bound-and-true-p auto-modal-mode))
                            (should-not fake-auto-modal)
                            (should (null cursor-type))
                            ;; Even if an external idle timer flips `auto-modal-mode' back on,
                            ;; `egfx-browser--enforce-no-cursor' immediately turns it off!
                            (setq-local auto-modal-mode t
                                        cursor-type 'box)
                            (egfx-browser--enforce-no-cursor)
                            (should-not auto-modal-mode)
                            (should (null cursor-type))))
                      (remove-hook 'after-change-major-mode-hook auto-modal-hook)))))

              ;; 2. Seed 180 bookmarks (across hierarchical folders) + 220 history items;
              ;;    verify ZERO synchronous `make-process' (`curl') calls during Hub rendering
              ;;    and bounded virtualized layout tree (`< 240' laid-out nodes vs `> 2,500').
              (dotimes (i 180)
                (egfx-browser-bookmark-add
                 (format "https://bm-%03d.example.com/doc" i)
                 (format "Bookmark %03d" i)
                 (cond ((< i 3) "Docs/Emacs")
                       ((< i 5) "Docs")
                       (t "Reading"))
                 "ref"))
              (dotimes (i 220)
                (egfx-browser--store-record-visit
                 (format "https://hist-%03d.github.com/repo" i)
                 (format "History Repo %03d" i)
                 t))
              (cl-letf (((symbol-function 'make-process)
                         (lambda (&rest _args)
                           (cl-incf sync-spawns)
                           (error "Must not spawn curl synchronously on UI render path"))))
                (let ((app (egfx-browser--hub-egaf-open 'bookmarks)))
                  (should (egaf-live-p app))
                  (should (= sync-spawns 0))
                  ;; Cancel deferred background pump timer so temp dir cleanup stays deterministic.
                  (when (timerp egfx-browser--favicon-queue-timer)
                    (cancel-timer egfx-browser--favicon-queue-timer)
                    (setq egfx-browser--favicon-queue-timer nil))
                  ;; Verify hierarchical folder counts (`Docs' includes `Docs/Emacs' = 5 items; `Docs/Emacs' = 3).
                  (let* ((bdata (egfx-browser--omni-bookmarks-data))
                         (counts (car bdata)))
                    (should (equal (cdr (assoc "Docs" counts)) 5))
                    (should (equal (cdr (assoc "Docs/Emacs" counts)) 3))
                    (should (equal (cdr (assoc "Reading" counts)) 175)))
                  ;; Virtualized scroll lays out `omni-row-0' while keeping off-screen `omni-row-150' unmounted!
                  (should (egaf-layout-rect app 'omni-row-0))
                  (should-not (egaf-layout-rect app 'omni-row-150))
                  (should (< (plist-get (egaf-app-stats app) :node-count) 240))
                  ;; Jump to bottom (`M->' / absolute selection) -> `omni-row-150+' mounts smoothly!
                  (egfx-browser--omni-move-selection 175 t)
                  (egaf-refresh app)
                  (should (egaf-layout-rect app 'omni-row-175))
                  ;; Switch across `history' -> `all' -> `tabs' -> resets scroll to top & stays < 240 nodes!
                  (egfx-browser--hub-egaf-open 'history)
                  (when (timerp egfx-browser--favicon-queue-timer)
                    (cancel-timer egfx-browser--favicon-queue-timer)
                    (setq egfx-browser--favicon-queue-timer nil))
                  (should (= sync-spawns 0))
                  (should (egaf-layout-rect app 'omni-row-0))
                  (should (< (plist-get (egaf-app-stats app) :node-count) 240))
                  (egfx-browser--hub-egaf-open 'all)
                  (when (timerp egfx-browser--favicon-queue-timer)
                    (cancel-timer egfx-browser--favicon-queue-timer)
                    (setq egfx-browser--favicon-queue-timer nil))
                  (should (= sync-spawns 0))
                  (should (< (plist-get (egaf-app-stats app) :node-count) 240))
                  (egfx-browser--omni-close)))

              ;; 3. Interactive GUI shell routing: `t' / `egfx-browser-open', `V' / `egfx-browser-switch-tab',
              ;;    `o' / `egfx-browser-goto', and `O' / `egfx-browser-edit-url' NEVER pop up bottom
              ;;    `completing-read' / `read-string' lists when EGAF shell is active!
              (let ((b1 (car (egfx-browser--ordered-tabs))))
                (delete-other-windows)
                (set-window-buffer (selected-window) b1)
                (egfx-browser--shell-sync t)
                (let ((noninteractive nil))
                  (cl-letf (((symbol-function 'completing-read)
                             (lambda (&rest _a)
                               (cl-incf completing-calls)
                               (error "Unexpected completing-read popup")))
                            ((symbol-function 'read-string)
                             (lambda (&rest _a)
                               (cl-incf completing-calls)
                               (error "Unexpected read-string popup"))))
                    ;; `t' (`call-interactively #'egfx-browser-open') opens Start Page directly!
                    (let* ((before-n (length (egfx-browser--ordered-tabs)))
                           (last-command-event ?t)
                           (new-b (with-current-buffer b1
                                    (call-interactively #'egfx-browser-open))))
                      (should (buffer-live-p new-b))
                      (should (= (length (egfx-browser--ordered-tabs)) (1+ before-n)))
                      (should (equal (plist-get (egfx-browser-state new-b) :url)
                                     egfx-browser-home-url))
                      (should (= completing-calls 0)))
                    ;; `V' (`call-interactively #'egfx-browser-switch-tab') opens in-card `'tabs' Hub!
                    (with-current-buffer b1
                      (call-interactively #'egfx-browser-switch-tab))
                    (should egfx-browser--omni-open-p)
                    (should (eq (egaf-get egfx-browser--omni-app :scope) 'tabs))
                    (egfx-browser--omni-close)
                    ;; `o' (`call-interactively #'egfx-browser-goto') opens Hub with `:in-current-tab t',
                    ;; while programmatic `(egfx-browser-goto ...)' still navigates directly!
                    (with-current-buffer b1
                      (egfx-browser-goto "https://gnu.org/software/emacs/")
                      (should (equal egfx-browser--url "https://gnu.org/software/emacs/"))
                      (call-interactively #'egfx-browser-goto))
                    (should egfx-browser--omni-open-p)
                    (should (egaf-get egfx-browser--omni-app :in-current-tab))
                    (egfx-browser--omni-close)
                    ;; `O' / `s-l' (`call-interactively #'egfx-browser-edit-url') pre-fills current URL!
                    (with-current-buffer b1
                      (call-interactively #'egfx-browser-edit-url))
                    (should egfx-browser--omni-open-p)
                    (should (equal (egaf-get egfx-browser--omni-app :query)
                                   "https://gnu.org/software/emacs/"))
                    (should (egaf-get egfx-browser--omni-app :edit-url))
                    (should (= (egaf-get egfx-browser--omni-app :selected-idx) -1))
                    (should (= completing-calls 0))
                    (egfx-browser--omni-close)))))
          (when (timerp egfx-browser--favicon-queue-timer)
            (cancel-timer egfx-browser--favicon-queue-timer)
            (setq egfx-browser--favicon-queue-timer nil))
          (clrhash egfx-browser--favicon-queue-set)
          (setq egfx-browser--favicon-queue nil)
          (mapc #'kill-buffer (copy-sequence (egfx-browser--all-buffers t)))
          (egfx-browser--shell-teardown-if-idle))))))

(ert-deftest egfx-browser-test-auto-stack-live-toggle-dissolves-auto-keeps-manual ()
  "Setting `egfx-browser-auto-stack' to nil dissolves auto stacks in real time and across session restores while keeping manual groups."
  (skip-unless (and (fboundp 'sqlite-available-p) (sqlite-available-p)))
  (egfx-browser-test--with-profile
    (let ((orig-auto-stack (default-value 'egfx-browser-auto-stack))
          (egfx-browser-auto-stack-children-threshold 2)
          (egfx-browser-auto-stack-domain-threshold 3)
          (egfx-browser--tab-groups nil)
          (egfx-browser--space-groups-cache (make-hash-table :test #'equal)))
      (unwind-protect
          (progn
            (setq egfx-browser-auto-stack t)
            (let* ((b1 (egfx-browser-open "https://bilibili.com/v/1"))
                   (b2 (egfx-browser-open "https://bilibili.com/v/2"))
                   (b3 (egfx-browser-open "https://bilibili.com/v/3"))
                   (m1 (egfx-browser-open "https://bilibili.com/v/manual-pinned-topic"))
                   (manual-grp (egfx-browser-group-create "Reading" (list m1)))
                   (manual-gid (plist-get manual-grp :group-id))
                   (auto-gid (buffer-local-value 'egfx-browser--group-id b1)))
              (should (not (string-empty-p auto-gid)))
              (should (plist-get (egfx-browser--group-get auto-gid) :auto-created))
              (should (equal (buffer-local-value 'egfx-browser--group-id m1) manual-gid))
              (should-not (plist-get (egfx-browser--group-get manual-gid) :auto-created))
              ;; Persist while auto group exists on disk so we also test SQLite hydration later.
              (egfx-browser--session-flush-now nil t)
              (let ((saved-entries (egfx-browser--store-session-load "default")))
                ;; 1. Live `(setq egfx-browser-auto-stack nil)' dissolves auto stacks immediately!
                (setq egfx-browser-auto-stack nil)
                (should-not (egfx-browser--group-get auto-gid))
                (should (string-empty-p (buffer-local-value 'egfx-browser--group-id b1)))
                (should (string-empty-p (buffer-local-value 'egfx-browser--group-id b2)))
                (should (string-empty-p (buffer-local-value 'egfx-browser--group-id b3)))
                ;; Manual group stays intact, and child links from manual group still inherit it.
                (should (egfx-browser--group-get manual-gid))
                (should (equal (buffer-local-value 'egfx-browser--group-id m1) manual-gid))
                (let ((m-child (egfx-browser--open-with-options
                                "https://emacs-china.org/t/2" :parent-buffer m1 :background t))
                      (b-child (egfx-browser--open-with-options
                                "https://bilibili.com/v/4" :parent-buffer b1 :background t)))
                  (should (equal (buffer-local-value 'egfx-browser--group-id m-child) manual-gid))
                  (should (string-empty-p (buffer-local-value 'egfx-browser--group-id b-child)))
                  (kill-buffer b-child)
                  (kill-buffer m-child))
                ;; 2. Live `(setq egfx-browser-auto-stack t)' re-bundles open tabs immediately,
                ;;    and `(customize-set-variable ...)' dissolves them again.
                (setq egfx-browser-auto-stack t)
                (let ((re-gid (buffer-local-value 'egfx-browser--group-id b1)))
                  (should (not (string-empty-p re-gid)))
                  (should (plist-get (egfx-browser--group-get re-gid) :auto-created)))
                (customize-set-variable 'egfx-browser-auto-stack nil)
                (should (string-empty-p (buffer-local-value 'egfx-browser--group-id b1)))
                (should (egfx-browser--group-get manual-gid))
                ;; 3. Simulate restoring old saved SQLite entries that carried `auto-gid'
                ;;    while `egfx-browser-auto-stack' is nil: auto group stays dissolved!
                (mapc #'kill-buffer (copy-sequence (egfx-browser--all-buffers t)))
                (setq egfx-browser--tab-groups
                      (list (list :group-id auto-gid :title "Bilibili"
                                  :color "#e5c07b" :collapsed nil :auto-created t)
                            (list :group-id manual-gid :title "Reading"
                                  :color "#61afef" :collapsed nil :auto-created nil)))
                (let ((restored (egfx-browser--restore-session-entries saved-entries t)))
                  (should (= (length restored) 4))
                  (should-not (egfx-browser--group-get auto-gid))
                  (should (egfx-browser--group-get manual-gid))
                  (dolist (rb restored)
                    (if (string-search "manual-pinned-topic" (buffer-local-value 'egfx-browser--url rb))
                        (should (equal (buffer-local-value 'egfx-browser--group-id rb) manual-gid))
                      (should (string-empty-p (buffer-local-value 'egfx-browser--group-id rb)))))))))
        (let ((egfx-browser--auto-stack-syncing t))
          (set-default 'egfx-browser-auto-stack orig-auto-stack))
        (mapc #'kill-buffer (copy-sequence (egfx-browser--all-buffers t)))))))

(ert-deftest egfx-browser-test-modal-scrim-enforces-singleton-and-cleans-orphans ()
  "Ensure `egfx-browser--modal-scrim-ensure' kills any orphan scrim surface
attached to `egfx-browser--modal-scrim-buffer-name' before creating a new one."
  (let ((egfx-browser--force-egaf-shell nil))
    (unwind-protect
        (progn
          (egfx-browser--modal-scrim-teardown)
          ;; Simulate an orphan scrim canvas lingering on the helper buffer while
          ;; `egfx-browser--modal-scrim-canvas' was cleared or never assigned.
          (let* ((obuf (get-buffer-create egfx-browser--modal-scrim-buffer-name))
                 (orphan (egfx-canvas
                          :in (list :buffer obuf :rect-fn #'egfx-browser--modal-scrim-rect)
                          :backend 'mock
                          :transparent t
                          :width 600 :height 400)))
            (should (egfx-live-p orphan))
            (setq egfx-browser--modal-scrim-canvas nil
                  egfx-browser--modal-scrim-buffer nil)
            (let ((egfx-browser--force-egaf-shell t))
              (let ((fresh (egfx-browser--modal-scrim-ensure)))
                (should (egfx-live-p fresh))
                (should-not (eq fresh orphan))
                ;; The orphan attached to the old helper buffer must be closed!
                (should-not (egfx-live-p orphan))))))
      (egfx-browser--modal-scrim-teardown))))

(ert-deftest egfx-browser-test-new-tab-keeps-shell-chrome-and-caches-root ()
  "Opening a new tab initializes `egfx-browser-mode' before displaying it so
`egfx-browser--shell-chrome-rect' never drops to nil mid-switch, and repeated
`egfx-browser--package-root' lookups hit the cache without re-scanning."
  (egfx-browser-test--with-profile
    (egfx-browser-test--with-native-harness calls _emit
      (let* ((egfx-browser--force-egaf-shell t)
             (chrome-nil-seen nil)
             (b1 (egfx-browser-open "https://example.com/one"))
             (b2 nil))
        (unwind-protect
            (progn
              (cl-letf* ((orig-chrome-rect (symbol-function 'egfx-browser--shell-chrome-rect))
                         ((symbol-function 'egfx-browser--shell-chrome-rect)
                          (lambda ()
                            (let ((res (funcall orig-chrome-rect)))
                              (unless res
                                (push (buffer-local-value
                                       'major-mode (window-buffer (selected-window)))
                                      chrome-nil-seen))
                              res)))
                         ;; Simulate `window-buffer-change-functions' checking chrome rect
                         ;; on `switch-to-buffer' (exact hook sequence that hid chrome
                         ;; while the new tab buffer was still in `fundamental-mode').
                         (hook-fn (lambda (&rest _) (egfx-browser--shell-chrome-rect))))
                (add-hook 'window-buffer-change-functions hook-fn)
                (unwind-protect
                    (setq b2 (egfx-browser--open-with-options "https://example.com/two"))
                  (remove-hook 'window-buffer-change-functions hook-fn)))
              (should (buffer-live-p b2))
              (should-not chrome-nil-seen)
              ;; Repeated `egfx-browser--package-root' calls hit cache; rebinding
              ;; `locate-library' invalidates the cache cleanly.
              (let* ((egfx-browser--package-root-cache nil)
                     (locate-calls 0)
                     (fake-el (expand-file-name "egfx-browser.el" default-directory)))
                (cl-letf (((symbol-function 'locate-library)
                           (lambda (name &rest _)
                             (when (member name '("egfx-browser" "egfx-browser.el"))
                               (cl-incf locate-calls)
                               fake-el))))
                  (let ((r1 (egfx-browser--package-root))
                        (r2 (egfx-browser--package-root)))
                    (should (equal r1 r2))
                    (should (<= locate-calls 2))))
                ;; New `locate-library' binding must bypass previous cache entry.
                (let ((locate-calls-2 0))
                  (cl-letf (((symbol-function 'locate-library)
                             (lambda (name &rest _)
                               (when (member name '("egfx-browser" "egfx-browser.el"))
                                 (cl-incf locate-calls-2)
                                 fake-el))))
                    (egfx-browser--package-root)
                    (should (> locate-calls-2 0))))))
          (when (buffer-live-p b2) (kill-buffer b2))
          (when (buffer-live-p b1) (kill-buffer b1)))))))

(ert-deftest egfx-browser-test-zero-flash-theme-bg-spare-tab-and-cold-cover ()
  "Verify zero-flash new-tab architecture:
1. Theme background hex matches `about:start' CSS 1:1 (never hardcoded `#181a1b')
   and is encoded as `bg_color=#rrggbb' into native `init_args'.
2. Pre-warmed `about:start' spare WebView sits at `:z-index -10', marks ready on
   `nav-changed', promotes to `:z-index 0' on new-tab claim without redundant
   `load-html', and is disposed when all tabs close.
3. Cold-tab first-paint cover holds the last rendered tab at `:z-index 1' across
   rapid-fire cold tabs (`b1 -> b2 -> b3') and releases cleanly on first paint."
  (egfx-browser-test--with-profile
    ;; 1. Exact Emacs theme background propagation
    (let ((egfx-browser--chrome-palette-cache nil)
          (egfx-browser-chrome-theme 'auto))
      (cl-letf (((symbol-function 'face-background)
                 (lambda (face &rest _)
                   (if (eq face 'default) "#304046" nil)))
                ((symbol-function 'face-foreground)
                 (lambda (face &rest _)
                   (if (eq face 'default) "#d8dee9" nil))))
        (should (equal (egfx-browser--theme-bg-hex) "#304046"))
        (should (equal (egfx-browser--canvas-bg-color "dark" "about:start")
                       "#304046"))
        (should (equal (egfx-browser--canvas-bg-color "dark" "https://example.com")
                       "#304046"))
        (let ((start-html (egfx-browser--start-page-html))
              (err-html (egfx-browser--build-error-html "https://example.com" -1 "err" nil nil))
              (bundle (car (egfx-browser--compile-user-bundles 'dark 'darkreader nil nil nil))))
          (should (string-search "#304046" start-html))
          (should (string-search "<style id='__egfx_start_css'>" start-html))
          (should-not (string-search "class='darkreader'" start-html))
          (should-not (string-search "color-mix(" start-html))
          (should (string-search "data-egfx-builtin='1'" err-html))
          (should (string-search "<style id='__egfx_error_css'>" err-html))
          (should-not (string-search "class='darkreader'" err-html))
          (should (string-search "#304046" err-html))
          (should (string-search "__egfxExempt" bundle)))
        (let ((encoded (egfx-browser--encode-init-args
                        "/tmp/p" "/tmp/d" 'native nil nil nil
                        "dark" "dark" nil "#304046")))
          (should (string-search "bg_color=#304046" encoded)))))

    ;; 2. Pre-warmed `about:start' spare WebView claim & teardown
    (egfx-browser-test--with-native-harness calls emit
      (let ((egfx-browser--force-egaf-shell t)
            (egfx-browser--force-spare-prewarm t)
            (egfx-browser-prewarm-new-tab t)
            (b1 nil)
            (b2 nil))
        (unwind-protect
            (progn
              (setq b1 (egfx-browser-open "https://example.com/one"))
              (funcall emit b1 '(:type nav-changed :url "https://example.com/one"
                                       :loading nil :progress 1.0))
              (egfx-browser--spare-warm-now)
              (should egfx-browser--spare-webview)
              (let ((spare-cv (plist-get egfx-browser--spare-webview :canvas)))
                (should (egfx-live-p spare-cv))
                (should (eql (plist-get (egfx-canvas-info spare-cv) :z-index) -10))
                (funcall emit spare-cv '(:type nav-changed :url "about:blank"
                                               :loading nil :progress 1.0))
                (should (car (plist-get egfx-browser--spare-webview :ready-cell)))
                (setq calls nil)
                (setq b2 (egfx-browser--open-with-options "about:start"))
                (should (eq (buffer-local-value 'egfx-browser--canvas b2) spare-cv))
                (should (eql (plist-get (egfx-canvas-info spare-cv) :z-index) 0))
                ;; Ready spare already rendered exact `about:start' HTML: 0 extra `load-html'!
                (should-not (cl-find-if (lambda (c)
                                          (and (eq (nth 0 c) spare-cv)
                                               (member (nth 1 c) '(load-html "load-html"))))
                                        calls))
                ;; Warm a second spare and verify closing all tabs disposes it
                (egfx-browser--spare-warm-now)
                (let ((spare-2 (plist-get egfx-browser--spare-webview :canvas)))
                  (should (egfx-live-p spare-2))
                  (kill-buffer b2)
                  (kill-buffer b1)
                  (should-not egfx-browser--spare-webview)
                  (should-not (egfx-live-p spare-2)))))
          (egfx-browser--spare-discard)
          (when (buffer-live-p b2) (kill-buffer b2))
          (when (buffer-live-p b1) (kill-buffer b1)))))

    ;; 3. Cold-tab first-paint transition cover across rapid-fire cold tabs
    (egfx-browser-test--with-native-harness _calls emit
      (let ((egfx-browser--force-egaf-shell t)
            (egfx-browser--force-transition-cover t)
            (egfx-browser-prewarm-new-tab nil)
            (b1 nil)
            (b2 nil)
            (b3 nil))
        (unwind-protect
            (progn
              (setq b1 (egfx-browser-open "https://example.com/root"))
              (funcall emit b1 '(:type nav-changed :url "https://example.com/root"
                                       :loading nil :progress 1.0))
              (should-not (buffer-local-value 'egfx-browser--first-paint-pending b1))
              ;; Open cold `b2': `b1' stays visible at `:z-index 1' covering `b2'
              (setq b2 (egfx-browser--open-with-options "https://example.com/two"))
              (should (eq (plist-get egfx-browser--transition-cover :cover) b1))
              (should (eq (plist-get egfx-browser--transition-cover :target) b2))
              (should (eql (plist-get (egfx-canvas-info
                                       (buffer-local-value 'egfx-browser--canvas b1))
                                      :z-index)
                           1))
              (should (plist-get (egfx-browser--shell-webview-rect b1) :visible))
              ;; Rapid-fire cold `b3' before `b2' finishes first paint: `b1' carries forward!
              (setq b3 (egfx-browser--open-with-options "https://example.com/three"))
              (should (eq (plist-get egfx-browser--transition-cover :cover) b1))
              (should (eq (plist-get egfx-browser--transition-cover :target) b3))
              ;; First paint on `b3' releases cover and hides `b1' atomically
              (funcall emit b3 '(:type nav-changed :url "https://example.com/three"
                                       :loading nil :progress 1.0))
              (should-not egfx-browser--transition-cover)
              (should (eql (plist-get (egfx-canvas-info
                                       (buffer-local-value 'egfx-browser--canvas b1))
                                      :z-index)
                           0))
              (should-not (egfx-browser--shell-webview-rect b1))
              (should (plist-get (egfx-browser--shell-webview-rect b3) :visible)))
          (egfx-browser--transition-cover-clear nil)
          (when (buffer-live-p b3) (kill-buffer b3))
          (when (buffer-live-p b2) (kill-buffer b2))
          (when (buffer-live-p b1) (kill-buffer b1)))))))

(ert-deftest egfx-browser-test-zero-flash-tab-close-and-lazy-switch ()
  "Verify zero-flash tab close, lazy-tab cover handoff, and last-tab spare order:
1. Closing active tab onto a warm tab switches window & commits batched hide
   BEFORE `egfx-close' destroys the outgoing surface.
2. Closing active tab onto a lazy tab detaches outgoing surface as `:owned-canvas'
   cover (`:z-index 1'), mounts target synchronously, and destroys `:owned-canvas'
   only after target finishes first paint.
3. Switching to a suspended/lazy tab mounts synchronously inside the sync batch
   with outgoing tab held at `:z-index 1'.
4. Closing the last tab destroys `:z-index -10' spare BEFORE destroying the
   active `:z-index 0' tab surface."
  (egfx-browser-test--with-profile
    ;; 1 & 4. Warm close ordering + last-tab spare-before-active close ordering
    (egfx-browser-test--with-native-harness _calls emit
      (let ((egfx-browser--force-egaf-shell t)
            (egfx-browser--force-spare-prewarm t)
            (egfx-browser-prewarm-new-tab t)
            (close-log nil)
            (orig-close (symbol-function 'egfx-close))
            (b1 nil)
            (b2 nil))
        (unwind-protect
            (cl-letf (((symbol-function 'egfx-close)
                       (lambda (cv)
                         (push (list :cv cv
                                     :vis (and (egfx-live-p cv)
                                               (plist-get (egfx-canvas-info cv) :visible))
                                     :win-buf (window-buffer (selected-window)))
                               close-log)
                         (funcall orig-close cv))))
              (setq b1 (egfx-browser-open "https://example.com/warm-1"))
              (funcall emit b1 '(:type nav-changed :url "https://example.com/warm-1"
                                       :loading nil :progress 1.0))
              (setq b2 (egfx-browser--open-with-options "https://example.com/warm-2"))
              (funcall emit b2 '(:type nav-changed :url "https://example.com/warm-2"
                                       :loading nil :progress 1.0))
              (let ((cv1 (buffer-local-value 'egfx-browser--canvas b1))
                    (cv2 (buffer-local-value 'egfx-browser--canvas b2)))
                (setq close-log nil)
                (with-current-buffer b2 (egfx-browser-close))
                (should-not (buffer-live-p b2))
                (should (eq (window-buffer (selected-window)) b1))
                (let ((rec (cl-find-if (lambda (r) (eq (plist-get r :cv) cv2)) close-log)))
                  (should rec)
                  ;; Outgoing `cv2' was ALREADY hidden and window ALREADY showed `b1'
                  ;; before `egfx-close' tore down `cv2'!
                  (should-not (plist-get rec :vis))
                  (should (eq (plist-get rec :win-buf) b1)))
                ;; Warm spare behind `b1', then close last tab `b1'
                (egfx-browser--spare-warm-now)
                (let ((spare-cv (plist-get egfx-browser--spare-webview :canvas)))
                  (should (egfx-live-p spare-cv))
                  (setq close-log nil)
                  (with-current-buffer b1 (egfx-browser-close))
                  (should-not (buffer-live-p b1))
                  (should-not (egfx-live-p spare-cv))
                  (should-not (egfx-live-p cv1))
                  (let* ((ordered (nreverse close-log))
                         (p-spare (cl-position-if
                                   (lambda (r) (eq (plist-get r :cv) spare-cv))
                                   ordered))
                         (p-cv1 (cl-position-if
                                 (lambda (r) (eq (plist-get r :cv) cv1))
                                 ordered)))
                    (should p-spare)
                    (should p-cv1)
                    ;; Spare `:z-index -10' closed strictly BEFORE active `cv1'!
                    (should (< p-spare p-cv1))))))
          (egfx-browser--spare-discard)
          (when (buffer-live-p b2) (kill-buffer b2))
          (when (buffer-live-p b1) (kill-buffer b1)))))

    ;; 2 & 3. Lazy-tab switch cover + close-onto-lazy `:owned-canvas' cover handoff
    (egfx-browser-test--with-native-harness _calls emit
      (let ((egfx-browser--force-egaf-shell t)
            (egfx-browser--force-transition-cover t)
            (egfx-browser-prewarm-new-tab nil)
            (b1 nil)
            (b-lazy nil)
            (b3 nil))
        (unwind-protect
            (progn
              (setq b1 (egfx-browser-open "https://example.com/active"))
              (funcall emit b1 '(:type nav-changed :url "https://example.com/active"
                                       :loading nil :progress 1.0))
              (setq b-lazy (egfx-browser--open-with-options
                            "https://example.com/lazy" :background t))
              (should-not (buffer-local-value 'egfx-browser--canvas b-lazy))
              ;; Switch to `b-lazy': mounts synchronously with `b1' held at `:z-index 1'
              (egfx-browser--switch-browser-window-to b-lazy)
              (should (egfx-live-p (buffer-local-value 'egfx-browser--canvas b-lazy)))
              (should (eq (plist-get egfx-browser--transition-cover :cover) b1))
              (should (eq (plist-get egfx-browser--transition-cover :target) b-lazy))
              (funcall emit b-lazy '(:type nav-changed :url "https://example.com/lazy"
                                           :loading nil :progress 1.0))
              (should-not egfx-browser--transition-cover)
              ;; Suspend `b-lazy', open warm `b3', then close `b3' back onto suspended `b-lazy'
              (egfx-browser--switch-browser-window-to b1)
              (egfx-browser--suspend-buffer b-lazy)
              (should-not (buffer-local-value 'egfx-browser--canvas b-lazy))
              (setq b3 (egfx-browser--open-with-options "https://example.com/dying"))
              (funcall emit b3 '(:type nav-changed :url "https://example.com/dying"
                                       :loading nil :progress 1.0))
              (let ((dying-cv3 (buffer-local-value 'egfx-browser--canvas b3)))
                (should (egfx-live-p dying-cv3))
                (egfx-browser--close-buffer b3)
                (should-not (buffer-live-p b3))
                (should (eq (window-buffer (selected-window)) b-lazy))
                (should (egfx-live-p (buffer-local-value 'egfx-browser--canvas b-lazy)))
                ;; `dying-cv3' stays alive as `:owned-canvas' (`:z-index 1') until `b-lazy' paints!
                (should (egfx-live-p dying-cv3))
                (should (eq (plist-get egfx-browser--transition-cover :owned-canvas)
                            dying-cv3))
                (should (eql (plist-get (egfx-canvas-info dying-cv3) :z-index) 1))
                (funcall emit b-lazy '(:type nav-changed :url "https://example.com/lazy"
                                             :loading nil :progress 1.0))
                (should-not egfx-browser--transition-cover)
                (should-not (egfx-live-p dying-cv3))))
          (egfx-browser--transition-cover-clear nil)
          (egfx-browser--flush-deferred-close-canvases)
          (when (buffer-live-p b3) (kill-buffer b3))
          (when (buffer-live-p b-lazy) (kill-buffer b-lazy))
          (when (buffer-live-p b1) (kill-buffer b1)))))))

(ert-deftest egfx-browser-test-system-browser-ux-shell-find-inline-ctx-and-toasts ()
  "Verify system-browser EGAF UX polish with real pointer events & 500px resize.
1. Active-tab single-click is a clean no-op (never opens Omni modal); double-click
   or `<f6>' activates in-place inline URL editing (`shell-inline-url-input').
2. `'classic' 2-row Chrome layout (`74 dp') renders both `shell-top-tabs' and
   `shell-addr-bar', activates inline URL editing on click, and adapts at `500px'.
3. Interactive `egfx-browser-find' under EGAF shell opens non-resizing floating
   Find Bar (`find-bar-input', live typing, `3/17' counter, `Aa', `↑/↓', close).
4. Right-clicking a tab opens EGAF GPU context menu (`ctx-item-*') without
   legacy `x-popup-menu' and executes clicked actions.
5. `permission-requested' and `download-updated' (`completed') render in the
   non-blocking top-right EGAF popover without `y-or-n-p' / `completing-read'."
  (skip-unless (and (fboundp 'sqlite-available-p) (sqlite-available-p)))
  (egfx-browser-test--with-profile
    (egfx-browser-test--with-native-harness calls emit
      (let* ((egfx-browser--force-egaf-shell t)
             (egfx-browser-chrome-engine 'egaf)
             (egfx-browser-chrome-layout 'topbar)
             (orig-egfx-canvas (symbol-function 'egfx-canvas))
             (canvas-cbs (make-hash-table :test #'eq)))
        (dolist (sym '(egfx-browser--shell-app
                       egfx-browser--find-egaf-app
                       egfx-browser--ctx-menu-app
                       egfx-browser--toast-egaf-app))
          (when (and (boundp sym) (egaf-live-p (symbol-value sym)))
            (ignore-errors (egaf-unmount (symbol-value sym)))
            (set sym nil)))
        (cl-letf (((symbol-function 'egfx-canvas)
                   (lambda (&rest plist)
                     (let ((cv (apply orig-egfx-canvas plist)))
                       (when (and cv (plist-get plist :on-click))
                         (puthash cv (list :click (plist-get plist :on-click)
                                           :dblclick (plist-get plist :on-double-click)
                                           :down (plist-get plist :on-pointer-down)
                                           :up (plist-get plist :on-pointer-up)
                                           :resize (plist-get plist :on-resize))
                                  canvas-cbs))
                       cv))))
          (unwind-protect
              (let* ((b1 (egfx-browser-open "https://gnu.org/software/emacs/"))
                     (b2 (egfx-browser--open-with-options "https://emacs-china.org/"))
                     (tid1 (egfx-browser--ensure-tab-id b1))
                     (tid2 (egfx-browser--ensure-tab-id b2))
                     (tab1-sym (intern (format "shell-tab-%s" tid1)))
                     (tab2-sym (intern (format "shell-tab-%s" tid2)))
                     (app (egfx-browser--shell-ensure-app)))
                (delete-other-windows)
                (set-window-buffer (selected-window) b2)
                (egfx-browser--shell-sync t)
                (cl-flet*
                    ((resize-shell (vw vh)
                       (egfx-configure (egaf-canvas-of app) :width vw :height vh)
                       (setf (egaf-app-width app) (float vw)
                             (egaf-app-height app) (float vh))
                       (egaf-update app :rev #'1+)
                       (egaf-refresh app))
                     (click-id (a id &optional button double-p)
                       (let* ((btn (or button 'left))
                              (r (egaf-layout-rect a id))
                              (cv (egaf-canvas-of a))
                              (cbs (gethash cv canvas-cbs)))
                         (should r)
                         (should cbs)
                         (let ((cx (+ (nth 0 r) (* 0.5 (nth 2 r))))
                               (cy (+ (nth 1 r) (* 0.5 (nth 3 r)))))
                           (funcall (plist-get cbs :down)
                                    (list :type 'pointer-down :button btn :x cx :y cy))
                           (funcall (plist-get cbs :up)
                                    (list :type 'pointer-up :button btn :x cx :y cy
                                          :clicks (if double-p 2 1)))
                           (when (eq btn 'left)
                             (funcall (plist-get cbs :click)
                                      (list :type 'click :button 'left :x cx :y cy
                                            :clicks (if double-p 2 1)))
                             (when (and double-p (plist-get cbs :dblclick))
                               (funcall (plist-get cbs :dblclick)
                                        (list :type 'double-click :button 'left
                                              :x cx :y cy :clicks 2))))))))
                  ;; 1. Active-tab single-click is a clean no-op; double-click edits URL in place!
                  (resize-shell 1200 40)
                  (should (eq (window-buffer (selected-window)) b2))
                  (click-id app tab2-sym 'left nil)
                  (should-not egfx-browser--omni-open-p)
                  (should-not egfx-browser--inline-url-open-p)
                  (click-id app tab2-sym 'left t)
                  (should egfx-browser--inline-url-open-p)
                  (should-not egfx-browser--omni-open-p)
                  (egaf-refresh app)
                  (should (egaf-layout-rect app 'shell-inline-url-input))
                  (should (equal (egaf-get app :inline-url) "https://emacs-china.org/"))
                  ;; Type new URL directly into `shell-inline-url-input' and submit (`RET')
                  (egaf-editable-type app 'shell-inline-url-input "https://kernel.org/")
                  (egfx-browser--inline-url-submit nil)
                  (should-not egfx-browser--inline-url-open-p)
                  (should (equal (buffer-local-value 'egfx-browser--url b2)
                                 "https://kernel.org/"))

                  ;; 2. `'classic' 2-row Chrome layout (`74 dp') + `500px' narrow resize
                  (let ((egfx-browser-chrome-layout 'classic))
                    (should (= (egfx-browser--shell-topbar-height-dp app) 74))
                    (resize-shell 1200 74)
                    (should (egaf-layout-rect app 'shell-top-tabs))
                    (should (egaf-layout-rect app 'shell-addr-bar))
                    ;; Test 500px narrow resize in `'classic' mode: all core controls fit cleanly
                    (resize-shell 500 74)
                    (should (egaf-layout-rect app 'shell-top-tabs))
                    (should (egaf-layout-rect app 'shell-addr-bar))
                    (should (egaf-layout-rect app 'shell-btn-back))
                    (should (egaf-layout-rect app 'shell-btn-menu))
                    ;; Clicking `shell-addr-bar' opens `shell-inline-url-input', cancel button closes
                    (click-id app 'shell-addr-bar)
                    (should egfx-browser--inline-url-open-p)
                    (egaf-refresh app)
                    (should (egaf-layout-rect app 'shell-inline-url-input))
                    (click-id app 'shell-inline-url-cancel)
                    (should-not egfx-browser--inline-url-open-p))

                  ;; 3. Live floating top-right EGAF Find Bar (`/' / `egfx-browser-find')
                  (resize-shell 1200 40)
                  (let ((noninteractive nil))
                    (cl-letf (((symbol-function 'read-string)
                               (lambda (&rest _)
                                 (error "Unexpected blocking minibuffer read-string"))))
                      (with-current-buffer b2
                        (call-interactively #'egfx-browser-find))))
                  (should (egfx-browser--find-egaf-live-p))
                  (let ((fapp egfx-browser--find-egaf-app))
                    (egaf-refresh fapp)
                    (should (egaf-layout-rect fapp 'find-bar-input))
                    (setq calls nil)
                    (egaf-editable-type fapp 'find-bar-input "linux")
                    (should (equal (buffer-local-value 'egfx-browser--find-query b2) "linux"))
                    (should (cl-find-if (lambda (c) (member (nth 1 c) '(find "find"))) calls))
                    (funcall emit b2 '(:type find-result :found t :index 3 :count 17))
                    (egaf-refresh fapp)
                    (should (= (buffer-local-value 'egfx-browser--find-index b2) 3))
                    (should (= (buffer-local-value 'egfx-browser--find-count b2) 17))
                    ;; Real pointer clicks on `Aa', `↓', `↑', and `×'
                    (click-id fapp 'find-bar-case)
                    (should (buffer-local-value 'egfx-browser--find-case-sensitive b2))
                    (egaf-refresh fapp)
                    (setq calls nil)
                    (click-id fapp 'find-bar-next)
                    (should (cl-find-if (lambda (c)
                                          (and (member (nth 1 c) '(find "find"))
                                               (equal (nth 0 (nth 2 c)) "linux")
                                               (null (nth 1 (nth 2 c)))))
                                        calls))
                    (setq calls nil)
                    (click-id fapp 'find-bar-prev)
                    (should (cl-find-if (lambda (c)
                                          (and (member (nth 1 c) '(find "find"))
                                               (equal (nth 0 (nth 2 c)) "linux")
                                               (eq (nth 1 (nth 2 c)) t)))
                                        calls))
                    (click-id fapp 'find-bar-close)
                    (should-not (egfx-browser--find-egaf-live-p)))

                  ;; 4. Right-click tab -> EGAF GPU context menu (zero `x-popup-menu')
                  (cl-letf (((symbol-function 'x-popup-menu)
                             (lambda (&rest _)
                               (error "Unexpected Win32/GTK x-popup-menu call"))))
                    (should-not (buffer-local-value 'egfx-browser--pinned b1))
                    (click-id app tab1-sym 'right)
                    (should egfx-browser--ctx-menu-open-p)
                    (should (egaf-live-p egfx-browser--ctx-menu-app))
                    (egaf-refresh egfx-browser--ctx-menu-app)
                    ;; `ctx-item-0' is "Pin Tab"
                    (click-id egfx-browser--ctx-menu-app 'ctx-item-0)
                    (should-not egfx-browser--ctx-menu-open-p)
                    (should (buffer-local-value 'egfx-browser--pinned b1)))

                  ;; 5. Non-blocking permission & download-complete EGAF popovers
                  (cl-letf (((symbol-function 'completing-read)
                             (lambda (&rest _)
                               (error "Unexpected blocking permission prompt"))))
                    (setq calls nil)
                    (funcall emit b2 '(:type permission-requested :id 77
                                             :kind "clipboard-read"
                                             :origin "https://kernel.org"))
                    (should (egfx-browser--toast-egaf-live-p))
                    (should (eq (egaf-get egfx-browser--toast-egaf-app :kind) 'permission))
                    (egaf-refresh egfx-browser--toast-egaf-app)
                    (click-id egfx-browser--toast-egaf-app 'toast-btn-allow)
                    (should-not (egfx-browser--toast-egaf-live-p))
                    (should (cl-find-if (lambda (c)
                                          (and (member (nth 1 c)
                                                       '(permission-respond "permission-respond"))
                                               (eql (nth 0 (nth 2 c)) 77)
                                               (eq (nth 1 (nth 2 c)) t)))
                                        calls)))
                  (let* ((os-opened-file nil)
                         (os-revealed-file nil)
                         (egfx-browser-download-directory
                          (expand-file-name "downloads" egfx-browser--profile-dir))
                         (dl-path (expand-file-name "demo.tar.xz"
                                                    egfx-browser-download-directory)))
                    (make-directory (file-name-directory dl-path) t)
                    (with-temp-file dl-path (insert "ok"))
                    (cl-letf (((symbol-function 'egfx-browser--os-open-file)
                               (lambda (f) (setq os-opened-file f) t))
                              ((symbol-function 'egfx-browser--os-reveal-file)
                               (lambda (f &optional _exists) (setq os-revealed-file f) t)))
                      (funcall emit b2 (list :type 'download-updated :id 91
                                             :url "https://kernel.org/demo.tar.xz"
                                             :path dl-path :state 'in-progress
                                             :received 512 :total 1024))
                      (funcall emit b2 (list :type 'download-updated :id 91
                                             :url "https://kernel.org/demo.tar.xz"
                                             :path dl-path :state 'completed
                                             :received 1024 :total 1024))
                      (should (egfx-browser--toast-egaf-live-p))
                      (should (eq (egaf-get egfx-browser--toast-egaf-app :kind) 'download))
                      (egaf-refresh egfx-browser--toast-egaf-app)
                      (click-id egfx-browser--toast-egaf-app 'toast-btn-dl-open)
                      (should (equal os-opened-file (expand-file-name dl-path)))
                      ;; Re-show download toast to verify `Show in Finder/Folder' button
                      (egfx-browser--toast-egaf-show-download
                       (car (egfx-browser-download-list)))
                      (egaf-refresh egfx-browser--toast-egaf-app)
                      (click-id egfx-browser--toast-egaf-app 'toast-btn-dl-folder)
                      (should (equal os-revealed-file (expand-file-name dl-path)))))))
            (egfx-browser--inline-url-close)
            (egfx-browser--find-egaf-close)
            (egfx-browser--ctx-menu-egaf-close)
            (egfx-browser--toast-egaf-close)
            (mapc #'kill-buffer (copy-sequence (egfx-browser--all-buffers t)))
            (egfx-browser--shell-teardown-if-idle)))))))

(ert-deftest egfx-browser-test-window-mode-line-fullscreen-zoom-and-side-nav ()
  "Verify default `mode-line' preservation, opt-in/fullscreen hide, zoom sync, and side buttons."
  (skip-unless (and (fboundp 'sqlite-available-p) (sqlite-available-p)))
  (should (eq (default-value 'egfx-browser-show-mode-line) t))
  (egfx-browser-test--with-profile
    (egfx-browser-test--with-native-harness calls emit
      (let ((egfx-browser--force-egaf-shell t)
            (egfx-browser-chrome-engine 'egaf)
            (b1 nil))
        (unwind-protect
            (progn
              (delete-other-windows)
              (setq b1 (egfx-browser-open "https://example.com/p1"))
              (set-window-buffer (selected-window) b1)
              (egfx-browser--shell-sync t)
              ;; 1. Default (`egfx-browser-show-mode-line' = t) keeps Emacs `mode-line' visible!
              (should (buffer-local-value 'mode-line-format b1))
              (should-not (window-parameter (selected-window) 'mode-line-format))
              ;; Opt-in `egfx-browser-show-mode-line' = nil hides window `mode-line' (`'none')
              ;; while preserving buffer-local `mode-line-format', and restores on buffer switch!
              (let ((egfx-browser-show-mode-line nil))
                (egfx-browser--shell-sync t)
                (should (buffer-local-value 'mode-line-format b1))
                (should (eq (window-parameter (selected-window) 'mode-line-format) 'none))
                (set-window-buffer (selected-window) (get-buffer-create "*scratch*"))
                (egfx-browser--shell-sync t)
                (should-not (window-parameter (selected-window) 'mode-line-format))
                (set-window-buffer (selected-window) b1)
                (egfx-browser--shell-sync t)
                (should (eq (window-parameter (selected-window) 'mode-line-format) 'none)))
              ;; Returning `egfx-browser-show-mode-line' to t un-hides it immediately
              (egfx-browser--shell-sync t)
              (should-not (window-parameter (selected-window) 'mode-line-format))

              ;; 2. Native `"egfx:fullscreen:1"' / `"egfx:fullscreen:0"' & `<f11>' toggle
              ;;    auto-hide window `mode-line' even when `egfx-browser-show-mode-line' is t!
              (let ((fake-fs nil)
                    (noninteractive nil)
                    (orig-set-fp (symbol-function 'set-frame-parameter)))
                (cl-letf (((symbol-function 'set-frame-parameter)
                           (lambda (fr prop val)
                             (if (eq prop 'fullscreen)
                                 (setq fake-fs val)
                               (funcall orig-set-fp fr prop val)))))
                  (funcall emit b1 '(:type web-message :message "egfx:fullscreen:1"))
                  (should (plist-get (frame-parameter (selected-frame)
                                                      'egfx-browser-fullscreen-state)
                                     :active))
                  (should (plist-get (frame-parameter (selected-frame)
                                                      'egfx-browser-fullscreen-state)
                                     :html5))
                  (should (eq fake-fs 'fullboth))
                  (should (eq (window-parameter (selected-window) 'mode-line-format) 'none))
                  ;; Fullscreen hides EGAF chrome so WebView occupies 100% of window
                  (let ((geom (egfx-browser--compute-shell-geometry
                               0 0 1280 800 :show-chrome nil)))
                    (should (null (plist-get geom :chrome-rect)))
                    (should (equal (plist-get geom :primary-rect) '(0 0 1280 800))))
                  (funcall emit b1 '(:type web-message :message "egfx:fullscreen:0"))
                  (should-not (frame-parameter (selected-frame)
                                               'egfx-browser-fullscreen-state))
                  (should (null fake-fs))
                  (should-not (window-parameter (selected-window) 'mode-line-format))
                  ;; `<f11>' (`egfx-browser-toggle-fullscreen') hides and restores `mode-line' cleanly
                  (with-current-buffer b1 (egfx-browser-toggle-fullscreen))
                  (should (plist-get (frame-parameter (selected-frame)
                                                      'egfx-browser-fullscreen-state)
                                     :active))
                  (should (eq fake-fs 'fullboth))
                  (should (eq (window-parameter (selected-window) 'mode-line-format) 'none))
                  (with-current-buffer b1 (egfx-browser-toggle-fullscreen))
                  (should-not (frame-parameter (selected-frame)
                                               'egfx-browser-fullscreen-state))
                  (should (null fake-fs))
                  (should-not (window-parameter (selected-window) 'mode-line-format))))

              ;; 3. Native `Ctrl+Wheel' zoom sync (`"egfx:zoom:1.3500"') persists without echo loop
              (setq calls nil)
              (funcall emit b1 '(:type web-message :message "egfx:zoom:1.3500"))
              (should (< (abs (- (buffer-local-value 'egfx-browser--zoom b1) 1.35)) 0.001))
              (should (< (abs (- (egfx-browser--store-site-zoom-get "https://example.com")
                                 1.35))
                         0.001))
              ;; Must NOT echo `set-zoom' back onto `b1' itself
              (should-not (cl-find-if (lambda (c)
                                        (and (eq (nth 0 c)
                                                 (buffer-local-value 'egfx-browser--canvas b1))
                                             (member (nth 1 c) '(set-zoom "set-zoom"))))
                                      calls))

              ;; 4. Mouse side-buttons (`"egfx:nav-btn:back|forward"') step virtual tab history!
              (with-current-buffer b1
                (setq egfx-browser--native-nav-depth 0
                      egfx-browser--in-virtual-history nil
                      egfx-browser--virtual-fwd-history nil
                      egfx-browser--tab-history
                      '((:url "https://example.com/v2" :title "V2")
                        (:url "https://example.com/v1" :title "V1"))
                      egfx-browser--can-back t
                      egfx-browser--can-forward nil
                      egfx-browser--url "https://example.com/v2"))
              (funcall emit b1 '(:type web-message :message "egfx:nav-btn:back"))
              (should (equal (buffer-local-value 'egfx-browser--url b1)
                             "https://example.com/v1"))
              (should (buffer-local-value 'egfx-browser--can-forward b1))
              (funcall emit b1 '(:type web-message :message "egfx:nav-btn:forward"))
              (should (equal (buffer-local-value 'egfx-browser--url b1)
                             "https://example.com/v2"))

              ;; Closing last browser tab restores window `mode-line' automatically
              (kill-buffer b1)
              (should-not (window-parameter (selected-window) 'mode-line-format)))
          (when (buffer-live-p b1) (kill-buffer b1))
          (set-window-parameter (selected-window) 'egfx-browser-hid-mode-line nil)
          (set-window-parameter (selected-window) 'mode-line-format nil)
          (egfx-browser--shell-teardown-if-idle))))))

(ert-deftest egfx-browser-test-js-manifest-parity-and-capability-menu-gating ()
  "Verify single-source `assets/manifest.json' parity and dynamic capability UI gating."
  ;; 1. Single-source JS manifest drives Elisp assets + matches Python `server_code_fingerprint'.
  (dolist (sid '("darkreader" "defuddle" "clip-engine" "io-bus" "caret-engine"))
    (let ((p (egfx-browser--asset-path sid)))
      (should (stringp p))
      (should (file-exists-p p)))
    (let ((guarded (egfx-browser--asset-guarded-source sid)))
      (should (stringp guarded))
      (should (> (length guarded) 32))))
  (should (string-match-p "__egfxClipEngine\\.version!==4"
                          (egfx-browser--asset-missing-check-js "clip-engine")))
  (should (string-match-p "__egfxIoBus\\.version!==2"
                          (egfx-browser--asset-missing-check-js "io-bus")))
  (should (string-match-p "__egfxCaret\\.version!==2"
                          (egfx-browser--asset-missing-check-js "caret-engine")))
  (when-let* ((py (egfx-browser--client-find-python)))
    (let* ((app-root (egfx-browser--package-root))
           (py-fp
            (with-temp-buffer
              (let ((default-directory app-root))
                (when (zerop (call-process
                              py nil t nil "-c"
                              "from pathlib import Path; from server.protocol import server_code_fingerprint; print(server_code_fingerprint(Path('.')), end='')"))
                  (buffer-string))))))
      (when (and (stringp py-fp) (not (string-empty-p py-fp)))
        (should (equal (egfx-browser--client-code-fingerprint) py-fp)))))

  ;; 2. Dynamic daemon capability negotiation hides unsupported items from both
  ;;    `'session' sub-panel and global Command Palette search (`egfx-browser#33').
  (egfx-browser-test--with-profile
    (egfx-browser-test--with-native-harness _calls _emit
      (let* ((buf (egfx-browser-open "https://cap-gate.example/"))
             (rust-only-cmds '(egfx-browser-keep-alive-toggle
                               egfx-browser-process-list
                               egfx-browser-memory-search
                               egfx-browser-memory-diff
                               egfx-browser-watch-add
                               egfx-browser-watch-list
                               egfx-browser-syscall-record
                               egfx-browser-syscall-run))
             (collect-cmds
              (lambda (items)
                (mapcar (lambda (it) (plist-get it :cmd)) items))))
        (unwind-protect
            (with-current-buffer buf
              (let ((egfx-browser-server-policy 'on-demand))
                ;; Case A: Python fallback online without Rust kernel binary -> hide all 8 Rust-only items.
                (let ((egfx-browser--client-authed t)
                      (egfx-browser--client-engine "python-fallback")
                      (egfx-browser--client-capabilities '("sessions" "tabs" "remote")))
                  (cl-letf (((symbol-function 'egfx-browser--client-rust-daemon-bin)
                             (lambda (&optional _r _a) nil)))
                    (let ((sess-cmds (funcall collect-cmds
                                              (plist-get (egfx-browser--menu-view-data 'session buf)
                                                         :all-items)))
                          (all-cmds (funcall collect-cmds
                                             (egfx-browser--menu-all-search-items buf))))
                      (should (memq 'egfx-browser-space-switch sess-cmds))
                      (should (memq 'egfx-browser-remote-connect sess-cmds))
                      (dolist (rc rust-only-cmds)
                        (should-not (memq rc sess-cmds))
                        (should-not (memq rc all-cmds))))))

                ;; Case B: Partial capability negotiation (only `"memory"' advertised) ->
                ;;         expose memory search/diff while hiding proc/watch/syscall.
                (let ((egfx-browser--client-authed t)
                      (egfx-browser--client-engine "custom-daemon")
                      (egfx-browser--client-capabilities '("sessions" "tabs" "remote" "memory")))
                  (cl-letf (((symbol-function 'egfx-browser--client-rust-daemon-bin)
                             (lambda (&optional _r _a) nil)))
                    (let ((sess-cmds (funcall collect-cmds
                                              (plist-get (egfx-browser--menu-view-data 'session buf)
                                                         :all-items)))
                          (all-cmds (funcall collect-cmds
                                             (egfx-browser--menu-all-search-items buf))))
                      (should (memq 'egfx-browser-memory-search sess-cmds))
                      (should (memq 'egfx-browser-memory-diff sess-cmds))
                      (should (memq 'egfx-browser-memory-search all-cmds))
                      (dolist (rc '(egfx-browser-keep-alive-toggle
                                    egfx-browser-process-list
                                    egfx-browser-watch-add
                                    egfx-browser-watch-list
                                    egfx-browser-syscall-record
                                    egfx-browser-syscall-run))
                        (should-not (memq rc sess-cmds))
                        (should-not (memq rc all-cmds))))))

                ;; Case C: Full Rust kernel capabilities -> all 8 items visible in session & search.
                (let ((egfx-browser--client-authed t)
                      (egfx-browser--client-engine "rust-kernel")
                      (egfx-browser--client-capabilities
                       '("sessions" "tabs" "remote" "proc" "memory" "watch" "syscall")))
                  (let ((sess-cmds (funcall collect-cmds
                                            (plist-get (egfx-browser--menu-view-data 'session buf)
                                                       :all-items)))
                        (all-cmds (funcall collect-cmds
                                           (egfx-browser--menu-all-search-items buf))))
                    (dolist (rc rust-only-cmds)
                      (should (memq rc sess-cmds))
                      (should (memq rc all-cmds))))))

              ;; Case D: Disconnected with `egfx-browser-server-policy' = `disabled' -> hide daemon items.
              (let ((egfx-browser-server-policy 'disabled)
                    (egfx-browser--client-authed nil)
                    (egfx-browser--client-engine nil)
                    (egfx-browser--client-capabilities nil))
                (let ((sess-cmds (funcall collect-cmds
                                          (plist-get (egfx-browser--menu-view-data 'session buf)
                                                     :all-items))))
                  (dolist (rc rust-only-cmds)
                    (should-not (memq rc sess-cmds))))))
          (when (buffer-live-p buf) (kill-buffer buf)))))))

(ert-deftest egfx-browser-linux-host-selection-bridge-normalizes-and-syncs ()
  "Host selection bridge strips text properties, resolves markers/overlays, and clears on loss."
  (let ((calls nil))
    (cl-letf (((symbol-function 'egfx-browser--native-sync-host-selection)
               (lambda (sel text)
                 (push (cons sel text) calls)
                 t)))
      ;; Propertized string (e.g., copied from Org mode) strips all properties.
      (let ((org-str (propertize "* Heading\n中文测试" 'face 'bold 'org-category "notes")))
        (egfx-browser--sync-host-selection 'CLIPBOARD org-str)
        (should (equal (car calls) (cons "CLIPBOARD" "* Heading\n中文测试")))
        (should-not (text-properties-at 0 (cdar calls))))
      ;; Marker pair and overlay (e.g., active PRIMARY region) resolve live buffer text.
      (with-temp-buffer
        (insert "alpha 换行\nbeta")
        (let ((pair (cons (copy-marker 7) (copy-marker (point-max))))
              (ov (make-overlay 1 6)))
          (egfx-browser--sync-host-selection 'PRIMARY pair)
          (should (equal (car calls) (cons "PRIMARY" "换行\nbeta")))
          (egfx-browser--sync-host-selection 'PRIMARY ov)
          (should (equal (car calls) (cons "PRIMARY" "alpha")))
          (delete-overlay ov)))
      ;; Clearing or losing selection pushes nil; unrelated selections are ignored.
      (egfx-browser--sync-host-selection 'CLIPBOARD nil)
      (should (equal (car calls) (cons "CLIPBOARD" nil)))
      (egfx-browser--on-host-selection-lost 'PRIMARY)
      (should (equal (car calls) (cons "PRIMARY" nil)))
      (let ((before (length calls)))
        (egfx-browser--sync-host-selection 'SECONDARY "ignored")
        (egfx-browser--on-host-selection-lost 'SECONDARY)
        (should (= (length calls) before))))))

(ert-deftest egfx-browser-spa-page-memory-auto-ingest-and-hub-status ()
  "Same-origin SPA pushState schedules Page Memory ingest while scroll-spy skips it."
  (egfx-browser-test--with-profile
    (let ((egfx-browser-memory-auto-index t)
          (egfx-browser-server-policy 'on-demand)
          (noninteractive nil)
          (buf (egfx-browser-open "https://docs.example.org/intro")))
      (unwind-protect
          (with-current-buffer buf
            ;; Simulate initial load finish.
            (egfx-browser--handle-native-event
             buf '(:type nav-changed :url "https://docs.example.org/intro" :loading nil :progress 1.0))
            (when (timerp egfx-browser--memory-ingest-timer)
              (cancel-timer egfx-browser--memory-ingest-timer)
              (setq egfx-browser--memory-ingest-timer nil))
            (setq egfx-browser--last-ingested-url "https://docs.example.org/intro")

            ;; 1. Scroll-spy `replaceState' (< 1.2s after scroll) must NOT schedule ingest.
            (setq egfx-browser--last-scroll-activity-time (float-time))
            (egfx-browser--handle-native-event
             buf '(:type nav-changed :url "https://docs.example.org/intro/2" :loading nil :progress 1.0))
            (should-not (timerp egfx-browser--memory-ingest-timer))

            ;; 2. Real same-origin SPA `pushState' (>= 1.2s after scroll) MUST schedule ingest.
            (setq egfx-browser--last-scroll-activity-time (- (float-time) 5.0))
            (egfx-browser--handle-native-event
             buf '(:type nav-changed :url "https://docs.example.org/guide" :loading nil :progress 1.0))
            (should (timerp egfx-browser--memory-ingest-timer))
            (cancel-timer egfx-browser--memory-ingest-timer)
            (setq egfx-browser--memory-ingest-timer nil)

            ;; 3. Diagnostics surface `:kernel-store-dir', `:memory-docs', and `:last-memory-ingest'.
            (setq egfx-browser--memory-last-ingest
                  (list :status "created" :ingested t :doc-id 7 :url "https://docs.example.org/guide"))
            (let ((doc-pl (egfx-browser-doctor)))
              (should (equal (plist-get (plist-get doc-pl :last-memory-ingest) :status) "created"))
              (should (string-match-p "created (doc #7)"
                                      (egfx-browser--format-memory-last-ingest
                                       (plist-get doc-pl :last-memory-ingest))))))
        (when (buffer-live-p buf) (kill-buffer buf))))))

(ert-deftest egfx-browser-mesh-canonical-uri-bookmarks-and-relative-links ()
  "Canonical `mesh://' and `/mesh:<host>:<path>' URIs persist stably across bookmarks and sessions."
  (egfx-browser-test--with-profile
    (should (equal (egfx-browser--normalize-target "mesh://nas/volume1/docs/index.html")
                   "mesh://nas/volume1/docs/index.html"))
    (should (equal (egfx-browser--normalize-target "/mesh:nas:/volume1/docs/index.html")
                   "mesh://nas/volume1/docs/index.html"))
    (should (equal (egfx-browser--normalize-target "/mesh:nas:~/notes/report.html")
                   "mesh://nas/~/notes/report.html"))
    (let* ((egfx-browser--mesh-url-resolver
            (lambda (host rpath _buf)
              (should (equal host "nas"))
              (should (equal rpath "/volume1/docs/index.html"))
              (list :url "http://127.0.0.1:54321/s/tok123/index.html"
                    :canonical-url "mesh://nas/volume1/docs/index.html"
                    :mount-prefix "http://127.0.0.1:54321/s/tok123/"
                    :mesh-dir-prefix "mesh://nas/volume1/docs/"
                    :title "NAS Docs")))
           (buf (egfx-browser-open "/mesh:nas:/volume1/docs/index.html")))
      (unwind-protect
          (with-current-buffer buf
            (should (equal egfx-browser--url "http://127.0.0.1:54321/s/tok123/index.html"))
            (should (equal egfx-browser--logical-url "mesh://nas/volume1/docs/index.html"))
            (should (equal (egfx-browser--canonical-url buf) "mesh://nas/volume1/docs/index.html"))

            ;; Bookmarking (`b') stores canonical `mesh://' instead of ephemeral port.
            (let ((bm (egfx-browser-bookmark-toggle)))
              (should (equal (plist-get bm :url) "mesh://nas/volume1/docs/index.html"))
              (should (egfx-browser--bookmarked-buffer-p buf)))

            ;; Emacs `bookmark.el' record & jump match open buffer by canonical `mesh://' URI.
            (let ((rec (egfx-browser--bookmark-make-record)))
              (should (equal (alist-get 'location (cdr rec)) "mesh://nas/volume1/docs/index.html"))
              (should (eq (egfx-browser-bookmark-jump rec) buf)))

            ;; Session snapshot persists canonical `mesh://' URI.
            (should (equal (plist-get (egfx-browser--buffer-session-entry buf t) :url)
                           "mesh://nas/volume1/docs/index.html"))

            ;; Relative link navigation within mounted static root updates logical `mesh://' URI.
            (egfx-browser--handle-native-event
             buf '(:type nav-changed :url "http://127.0.0.1:54321/s/tok123/guide/page2.html"
                         :loading nil :progress 1.0))
            (should (equal egfx-browser--logical-url "mesh://nas/volume1/docs/guide/page2.html"))

            ;; Navigating away to external HTTPS clears `mesh://' logical identity.
            (egfx-browser--handle-native-event
             buf '(:type nav-changed :url "https://gnu.org/" :loading nil :progress 1.0))
            (should-not egfx-browser--logical-url)
            (should (equal (egfx-browser--canonical-url buf) "https://gnu.org/")))
        (when (buffer-live-p buf) (kill-buffer buf))))))

(ert-deftest egfx-browser-tier2-site-policy-user-agent-and-auto-passthrough ()
  "Declarative `egfx-browser-site-rules' and SQLite `site_prefs' drive per-site UA and auto-PASS."
  (egfx-browser-test--with-profile
    (let ((egfx-browser-site-rules
           '(("gemini.google.com" :user-agent firefox-desktop)
             ("figma.com" :passthrough t)))
          (b1 nil)
          (b2 nil))
      (unwind-protect
          (progn
            (setq b1 (egfx-browser-open "https://gemini.google.com/app"))
            (with-current-buffer b1
              (should (string-match-p "Firefox/" (or egfx-browser--user-agent "")))
              ;; Interactive per-site override in SQLite takes precedence over `egfx-browser-site-rules'.
              (egfx-browser-set-site-user-agent "chrome-desktop")
              (should (string-match-p "Chrome/" (or egfx-browser--user-agent "")))
              ;; `egfx-browser-reset-site' clears SQLite override back to declarative rule.
              (egfx-browser-reset-site)
              (should (string-match-p "Firefox/" (or egfx-browser--user-agent ""))))

            (setq b2 (egfx-browser-open "https://www.figma.com/file/abc"))
            (with-current-buffer b2
              (should egfx-browser--passthrough)
              ;; Temporary ESC (`egfx-browser-focus-emacs') drops buffer passthrough without erasing site rule.
              (egfx-browser-focus-emacs)
              (should-not egfx-browser--passthrough)
              (should (egfx-browser--effective-site-passthrough-p
                       "https://www.figma.com/file/def" egfx-browser--profile-dir nil))
              ;; Cross-page navigation on the same origin re-applies auto-passthrough.
              (egfx-browser--handle-native-event
               b2 '(:type nav-changed :url "https://www.figma.com/file/def" :loading t :progress 0.2))
              (egfx-browser--handle-native-event
               b2 '(:type nav-changed :url "https://www.figma.com/file/def" :loading nil :progress 1.0))
              (should egfx-browser--passthrough)
              ;; `C-u C-z' (`egfx-browser-site-passthrough-toggle') persists explicit `"off"' override.
              (should-not (egfx-browser-site-passthrough-toggle))
              (should-not egfx-browser--passthrough)
              (should-not (egfx-browser--effective-site-passthrough-p
                           "https://www.figma.com/file/def" egfx-browser--profile-dir nil))))
        (when (buffer-live-p b1) (kill-buffer b1))
        (when (buffer-live-p b2) (kill-buffer b2))))))

(ert-deftest egfx-browser-vimium-zh-zl-and-link-copy-bindings ()
  "Vimium `z H'/`z L' scroll to edges and `y M'/`y O'/`y T'/`y p'/`y a' bind cleanly."
  (egfx-browser-test--with-profile
    (should (eq (lookup-key egfx-browser-vimium-mode-map (kbd "h")) #'egfx-browser-scroll-left))
    (should (eq (lookup-key egfx-browser-vimium-mode-map (kbd "l")) #'egfx-browser-scroll-right))
    (should (eq (lookup-key egfx-browser-vimium-mode-map (kbd "z H")) #'egfx-browser-scroll-left-max))
    (should (eq (lookup-key egfx-browser-vimium-mode-map (kbd "z L")) #'egfx-browser-scroll-right-max))
    (dolist (kmap (list egfx-browser-default-mode-map egfx-browser-vimium-mode-map))
      (should (eq (lookup-key kmap (kbd "y M")) #'egfx-browser-copy-markdown-link))
      (should (eq (lookup-key kmap (kbd "y O")) #'egfx-browser-copy-org-link))
      (should (eq (lookup-key kmap (kbd "y T")) #'egfx-browser-hint-copy-table))
      (should (eq (lookup-key kmap (kbd "y p")) #'egfx-browser-hint-copy-element))
      (should (eq (lookup-key kmap (kbd "y a")) #'egfx-browser-selection-act)))
    (should (commandp (lookup-key egfx-browser-caret-mode-map (kbd "y a"))))
    (let ((buf (egfx-browser-open "https://example.org/docs_(v1)")))
      (unwind-protect
          (with-current-buffer buf
            (setq egfx-browser--title "[FEAT] Smart Copy & Clip")
            (should (equal (egfx-browser-copy-markdown-link)
                           "[\\[FEAT\\] Smart Copy & Clip](https://example.org/docs_%28v1%29)"))
            (should (equal (current-kill 0 t)
                           "[\\[FEAT\\] Smart Copy & Clip](https://example.org/docs_%28v1%29)"))
            (should (equal (egfx-browser-copy-org-link)
                           "[[https://example.org/docs_(v1)][(FEAT) Smart Copy & Clip]]"))
            (should (equal (current-kill 0 t)
                           "[[https://example.org/docs_(v1)][(FEAT) Smart Copy & Clip]]")))
        (when (buffer-live-p buf) (kill-buffer buf))))))

(ert-deftest egfx-browser-test-password-vault-autofill-and-phishing-gates ()
  "Verify `auth-source'/`pass' web port filtering, anti-downgrade, lazy autofill
asset injection, cross-origin `pw-submit' rejection, private-tab isolation,
and post-login redirect survival of the non-blocking `SAVE KEY?' prompt."
  (dolist (kmap (list egfx-browser-default-mode-map egfx-browser-vimium-mode-map))
    (should (eq (lookup-key kmap (kbd "C-c C-p")) #'egfx-browser-password-fill)))
  ;; 1. `auth-source' bridge offers HTTPS web entries, blocks SSH (:port 22)
  ;;    and DB (:port 5432) secrets, and refuses plain HTTP non-loopback pages.
  (cl-letf (((symbol-function 'auth-source-search)
             (lambda (&rest _plist)
               (list (list :host "github.com" :port 22 :user "git" :secret "ssh-secret")
                     (list :host "github.com" :port 5432 :user "db" :secret "db-secret")
                     (list :host "github.com" :port 443 :user "alice"
                           :secret (lambda () "web-pw-42"))))))
    (let ((egfx-browser-password-sources '((auth-source :read t :write nil))))
      (should (null (egfx-browser--pw-auth-source-candidates "http://github.com/login")))
      (let ((cands (egfx-browser--pw-auth-source-candidates "https://github.com/login")))
        (should (= (length cands) 1))
        (should (equal (plist-get (car cands) :username) "alice"))
        (should (equal (funcall (plist-get (car cands) :secret-fn)) "web-pw-42")))))
  ;; 2. Lazy `autofill-engine' bundle injection + anti-phishing `egfx:pw-submit' gate.
  (egfx-browser-test--with-profile
    (egfx-browser-test--with-native-harness calls emit
      (let ((egfx-browser-password-sources '((auth-source :read t :write nil)
                                             (vault :read nil :write t)))
            (egfx-browser-server-policy 'disabled)
            (buf (egfx-browser-open "https://github.com/login"))
            (pbuf (egfx-browser-open-private "https://github.com/login")))
        (unwind-protect
            (progn
              ;; Private tab never stages `SAVE KEY?' on `egfx:pw-submit'.
              (egfx-browser--pw-on-web-message
               pbuf "egfx:pw-submit:{\"origin\":\"https://github.com\",\"username\":\"priv\",\"password\":\"sec\"}")
              (should-not (buffer-local-value 'egfx-browser--pw-pending-save pbuf))

              ;; Spoofed cross-origin `egfx:pw-submit' on normal tab is rejected!
              (egfx-browser--pw-on-web-message
               buf "egfx:pw-submit:{\"origin\":\"https://evil.example\",\"username\":\"alice\",\"password\":\"stolen\"}")
              (should-not (buffer-local-value 'egfx-browser--pw-pending-save buf))

              ;; Legitimate same-origin submission stages `SAVE KEY?' and survives redirect to `/dashboard'!
              (egfx-browser--pw-on-web-message
               buf "egfx:pw-submit:{\"origin\":\"https://github.com\",\"username\":\"alice\",\"password\":\"new-pw\"}")
              (should (equal (plist-get (buffer-local-value 'egfx-browser--pw-pending-save buf) :username)
                             "alice"))
              (should (equal (plist-get (egfx-browser--pw-chrome-badge-state buf) :label)
                             "SAVE KEY?"))
              (egfx-browser--handle-native-event
               buf '(:type nav-changed :url "https://github.com/dashboard" :loading nil :progress 1.0))
              (egfx-browser--pw-on-page-loaded buf)
              (should (egfx-browser--pw-pending-live-p buf))

              ;; Dismiss pending save and test explicit user-gesture autofill via `auth-source'!
              (egfx-browser--pw-dismiss-pending nil buf)
              (should-not (egfx-browser--pw-pending-live-p buf))
              (cl-letf (((symbol-function 'auth-source-search)
                         (lambda (&rest _)
                           (list (list :host "github.com" :port "https" :user "alice"
                                       :secret (lambda () "s3cr3t!"))))))
                (setq calls nil)
                (with-current-buffer buf
                  (setq egfx-browser--url "https://github.com/login")
                  (egfx-browser-password-fill))
                ;; First eval probes sentinel; answering with sentinel injects `assets/egfx-autofill.js' + `af.fill(...)'!
                (let* ((ev1 (cl-find-if (lambda (c) (eq (nth 1 c) 'eval-js)) calls))
                       (id1 (car (nth 2 ev1))))
                  (should ev1)
                  (setq calls nil)
                  (funcall emit buf (list :type 'js-result :id id1 :ok t
                                          :value "__EGFX_NEED_AUTOFILL__"))
                  (let* ((ev2 (cl-find-if (lambda (c) (eq (nth 1 c) 'eval-js)) calls))
                         (script2 (nth 1 (nth 2 ev2))))
                    (should ev2)
                    (should (string-match-p "window\\.__egfxAutofill" script2))
                    (should (string-match-p "\"expectedOrigin\":\"https://github.com\"" script2))
                    (should (string-match-p "\"password\":\"s3cr3t!\"" script2))))))
          (when (buffer-live-p buf) (kill-buffer buf))
          (when (buffer-live-p pbuf) (kill-buffer pbuf)))))))

(ert-deftest egfx-browser-test-e2ee-account-sync-and-peer-device-handoff ()
  "Verify live `egfx-meshd' AEAD Vault + 2-device lock-free `.egfxsync' roundtrip,
SQLite bookmark deletion tombstones, Omni-Switcher `Other Devices' recall,
`Send Tab to Device', and hard isolation of `remote:*' workspaces."
  (let ((rust-bin (egfx-browser--client-rust-daemon-bin nil nil)))
    (skip-unless (and rust-bin (file-executable-p rust-bin)
                      (fboundp 'sqlite-available-p) (sqlite-available-p)))
    (let* ((tmp-root (make-temp-file "egfx-elisp-sync-" t))
           (sync-dir (expand-file-name "cloud-folder" tmp-root))
           (rt-a (expand-file-name "rt-a" tmp-root))
           (st-a (expand-file-name "prof-a" tmp-root))
           (rt-b (expand-file-name "rt-b" tmp-root))
           (st-b (expand-file-name "prof-b" tmp-root))
           (process-environment
            (append (list "EGFX_BROWSER_KEYRING_BACKEND=file")
                    process-environment)))
      (make-directory sync-dir t)
      (cl-flet ((stop-rt (rt st)
                  (ignore-errors
                    (call-process rust-bin nil nil nil
                                  "ctl" "--runtime-dir" rt "--store-dir" st "--json" "stop"))))
        (unwind-protect
            (let ((sync-key nil))
              ;; 1. Machine A: set up E2EE Sync, save password + TOTP, bookmark, and open tab
              (let ((process-environment (cons (concat "EGFX_BROWSER_RUNTIME_DIR=" rt-a)
                                               process-environment))
                    (egfx-browser-profile-directory st-a)
                    (egfx-browser-profiles-root (expand-file-name "profiles-a" tmp-root))
                    (egfx-browser-server-policy 'on-demand))
                (egfx-browser-server-disconnect)
                (let* ((setup (egfx-browser-sync-setup "folder" sync-dir "Mac-Studio"))
                       (tseed "JBSWY3DPEHPK3PXP"))
                  (setq sync-key (alist-get 'sync_key setup))
                  (should (and (stringp sync-key) (string-prefix-p "egfx-sync-v1:" sync-key)))
                  (egfx-browser-password-save
                   "https://emacs-china.org/login" "maple" "vault-pass-99" tseed)
                  (egfx-browser--store-bookmark-put
                   "https://emacs-china.org/t/32244" "egfx-browser thread" "Emacs/Web" "browser" "")
                  (let ((b (egfx-browser-open "https://emacs-china.org/t/32244")))
                    (with-current-buffer b
                      (setq egfx-browser--title "egfx-browser thread"))
                    (egfx-browser--session-flush-now "default" t)
                    (kill-buffer b))
                  (egfx-browser-sync-now)
                  (egfx-browser-server-disconnect)))

              ;; 2. Machine B: join with same Sync Key, verify password + TOTP + bookmark + Omni-Switcher `Other Devices'!
              (let ((process-environment (cons (concat "EGFX_BROWSER_RUNTIME_DIR=" rt-b)
                                               process-environment))
                    (egfx-browser-profile-directory st-b)
                    (egfx-browser-profiles-root (expand-file-name "profiles-b" tmp-root))
                    (egfx-browser-server-policy 'on-demand))
                (egfx-browser-server-disconnect)
                (egfx-browser-sync-join sync-key "folder" sync-dir "ThinkPad-Linux")
                ;; Bookmark arrived into Machine B's SQLite & O(1) cache!
                (should (egfx-browser--store-bookmark-get "https://emacs-china.org/t/32244"))
                ;; Password + 6-digit TOTP arrived and decrypts cleanly on Machine B!
                (let* ((cands (egfx-browser--pw-vault-match-candidates "https://emacs-china.org/login"))
                       (cid (plist-get (car cands) :cred-id))
                       (rev (egfx-browser--client-rpc-sync
                             "vault.reveal"
                             `(("cred_id" . ,cid)
                               ("top_frame_url" . "https://emacs-china.org/login"))
                             3.0)))
                  (should (= (length cands) 1))
                  (should (equal (alist-get 'password rev) "vault-pass-99"))
                  (should (= (length (alist-get 'totp_code rev)) 6)))
                ;; Machine A's open tab appears in Machine B's fast SQLite `Other Devices' reader & Omni-Switcher!
                (egfx-browser--sync-invalidate-peer-cache)
                (let ((ptabs (egfx-browser--sync-peer-tabs-fast)))
                  (should (= (length ptabs) 1))
                  (should (equal (plist-get (car ptabs) :device-name) "Mac-Studio"))
                  (should (equal (plist-get (car ptabs) :url) "https://emacs-china.org/t/32244")))
                (let ((omni-hits (egfx-browser--omni-collect-candidates "Mac-Studio" 'tabs)))
                  (should (cl-some (lambda (it)
                                     (and (eq (plist-get it :kind) 'peer-tab)
                                          (equal (plist-get it :url) "https://emacs-china.org/t/32244")))
                                   omni-hits)))
                ;; Machine B deletes bookmark (SQLite trigger records tombstone!) & sends a tab back to Machine A!
                (egfx-browser--store-bookmark-delete "https://emacs-china.org/t/32244")
                (egfx-browser-send-tab-to-device "Mac-Studio" "https://gnu.org/software/emacs/" "GNU Emacs")
                (egfx-browser-server-disconnect))

              ;; 3. Machine A syncs -> bookmark deleted via tombstone & sent tab opens automatically!
              (let ((process-environment (cons (concat "EGFX_BROWSER_RUNTIME_DIR=" rt-a)
                                               process-environment))
                    (egfx-browser-profile-directory st-a)
                    (egfx-browser-profiles-root (expand-file-name "profiles-a" tmp-root))
                    (egfx-browser-server-policy 'on-demand))
                (unwind-protect
                    (progn
                      (egfx-browser-sync-now)
                      (should-not (egfx-browser--store-bookmark-get "https://emacs-china.org/t/32244"))
                      (should (cl-some (lambda (b)
                                         (equal (buffer-local-value 'egfx-browser--url b)
                                                "https://gnu.org/software/emacs/"))
                                       (egfx-browser--all-buffers))))
                  (mapc #'kill-buffer (copy-sequence (egfx-browser--all-buffers)))
                  (egfx-browser-server-disconnect))))
          (egfx-browser-server-disconnect)
          (stop-rt rt-a st-a)
          (stop-rt rt-b st-b)
          (egfx-browser--store-invalidate-caches)
          (ignore-errors (delete-directory tmp-root t)))))))

(ert-deftest egfx-browser-test-download-os-open-reveal-hub-and-manager ()
  "Verify OS file open, Finder/Explorer/Folder reveal, smart routing, and Hub UI."
  (skip-unless (and (fboundp 'sqlite-available-p) (sqlite-available-p)))
  ;; Default open policy uses the OS default application (`'system').
  (should (eq (default-value 'egfx-browser-download-open-action) 'system))
  ;; 1. Cross-platform OS command specs (macOS `open'/`open -R', Windows, Linux D-Bus/xdg-open)
  (let ((sample "/tmp/繁花 (金宇澄).dmg"))
    (let ((system-type 'darwin))
      (cl-letf (((symbol-function 'executable-find)
                 (lambda (p) (and (equal p "open") "/usr/bin/open"))))
        (should (equal (egfx-browser--os-open-command sample)
                       (list "/usr/bin/open" sample)))
        (should (equal (egfx-browser--os-reveal-command sample t)
                       (list "/usr/bin/open" "-R" sample)))
        (should (equal (egfx-browser--os-reveal-command sample nil)
                       (list "/usr/bin/open" "/tmp/")))
        (should (equal (egfx-browser--download-reveal-label '(:path "/tmp/dfcf.dmg"))
                       "Show in Finder"))))
    ;; Real GNU Emacs `convert-standard-filename' on `windows-nt' preserves `/',
    ;; which `explorer.exe /select,' rejects; verify `/' -> `\' normalization!
    (let ((system-type 'windows-nt))
      (cl-letf (((symbol-function 'convert-standard-filename) #'identity))
        (if (fboundp 'w32-shell-execute)
            (progn
              (should (equal (egfx-browser--os-open-command "C:/Downloads/dfcf.exe")
                             '(:w32-open . "C:\\Downloads\\dfcf.exe")))
              (should (equal (egfx-browser--os-reveal-command "C:/Downloads/dfcf.exe" t)
                             '(:w32-select . "C:\\Downloads\\dfcf.exe"))))
          (should (equal (egfx-browser--os-open-command "C:/Downloads/dfcf.exe")
                         '("explorer.exe" "C:\\Downloads\\dfcf.exe")))
          (should (equal (egfx-browser--os-reveal-command "C:/Downloads/dfcf.exe" t)
                         '("explorer.exe" "/select,C:\\Downloads\\dfcf.exe"))))
        (should (equal (egfx-browser--download-reveal-label '(:path "C:/Downloads/dfcf.exe"))
                       "Show in Explorer"))))
    (let ((system-type 'gnu/linux))
      (cl-letf (((symbol-function 'executable-find)
                 (lambda (p)
                   (pcase p
                     ("xdg-open" "/usr/bin/xdg-open")
                     ("dbus-send" "/usr/bin/dbus-send")))))
        (should (equal (egfx-browser--os-open-command sample)
                       (list "/usr/bin/xdg-open" sample)))
        (let ((rev-cmd (egfx-browser--os-reveal-command sample t)))
          (should (equal (car rev-cmd) "/usr/bin/dbus-send"))
          (should (member "--reply-timeout=1500" rev-cmd))
          (should (cl-some (lambda (arg)
                             (and (stringp arg)
                                  (string-match-p "array:string:file:///tmp/%E7%B9%81%E8%8A%B1%20%28" arg)))
                           rev-cmd)))
        (should (equal (egfx-browser--download-reveal-label '(:path "/tmp/dfcf.AppImage"))
                       "Show in Folder"))))
    (should (equal (egfx-browser--download-reveal-label
                    '(:remote-host "lightos" :remote-path "/tmp/model.bin"))
                   "Show in Dired")))
  ;; 2. End-to-end Manager (`RET'/`C-u RET'/`o'/`e'/`d'), policies, guards & EGAF Hub buttons
  (egfx-browser-test--with-profile
    (egfx-browser-test--with-native-harness _calls emit
      (let* ((egfx-browser--force-egaf-shell t)
             (egfx-browser-chrome-engine 'egaf)
             (orig-egfx-canvas (symbol-function 'egfx-canvas))
             (canvas-cbs (make-hash-table :test #'eq))
             (dl-dir (expand-file-name "downloads" egfx-browser-profile-directory))
             (dmg-path (expand-file-name "dfcf.dmg" dl-dir))
             (csv-path (expand-file-name "report.csv" dl-dir))
             (part-path (expand-file-name "quark.dmg" dl-dir))
             (os-opened nil)
             (os-revealed nil)
             (emacs-opened nil)
             (dired-opened nil))
        (make-directory dl-dir t)
        (with-temp-file dmg-path (insert "DMG-BINARY"))
        (with-temp-file csv-path (insert "col1,col2\n1,2\n"))
        (with-temp-file part-path (insert "PARTIAL"))
        (when (and (boundp 'egfx-browser--omni-app)
                   (egaf-live-p egfx-browser--omni-app))
          (ignore-errors (egaf-unmount egfx-browser--omni-app))
          (setq egfx-browser--omni-app nil))
        (cl-letf (((symbol-function 'egfx-canvas)
                   (lambda (&rest plist)
                     (let ((cv (apply orig-egfx-canvas plist)))
                       (when (and cv (plist-get plist :on-click))
                         (puthash cv (list :click (plist-get plist :on-click)
                                           :down (plist-get plist :on-pointer-down)
                                           :up (plist-get plist :on-pointer-up))
                                  canvas-cbs))
                       cv)))
                  ((symbol-function 'egfx-browser--os-open-file)
                   (lambda (f) (push f os-opened) t))
                  ((symbol-function 'egfx-browser--os-reveal-file)
                   (lambda (f &optional exists) (push (cons f exists) os-revealed) t))
                  ((symbol-function 'find-file)
                   (lambda (f) (push f emacs-opened) nil))
                  ((symbol-function 'dired)
                   (lambda (d) (push d dired-opened) nil)))
          (unwind-protect
              (let ((b1 (egfx-browser-open "https://eastmoney.example/mac")))
                (delete-other-windows)
                (set-window-buffer (selected-window) b1)
                (egfx-browser--shell-sync t)
                ;; Seed completed DMG, completed CSV, remote TRAMP file, and active download
                (funcall emit b1 (list :type 'download-updated :id 101 :state 'completed
                                       :url "https://dl.example/dfcf.dmg"
                                       :filename "dfcf.dmg" :path dmg-path
                                       :received 33135001 :total 33135001))
                (funcall emit b1 (list :type 'download-updated :id 102 :state 'completed
                                       :url "https://dl.example/report.csv"
                                       :filename "report.csv" :path csv-path
                                       :received 263 :total 263))
                (egfx-browser--downloads-record-remote
                 '((id . "rdl_99")
                   (host . "lightos")
                   (state . "completed")
                   (url . "https://dl.example/model.bin")
                   (filename . "model.bin")
                   (path . "/tmp/model.bin")
                   (received . 1024)
                   (total . 1024)))
                (funcall emit b1 (list :type 'download-updated :id 103 :state 'progress
                                       :url "https://dl.example/quark.dmg"
                                       :filename "quark.dmg" :path part-path
                                       :received 100 :total 4000))
                ;; A. `*Browser Downloads*' buffer keybindings & policies
                (let ((dl-buf (egfx-browser-downloads t)))
                  (with-current-buffer dl-buf
                    (should (eq (lookup-key egfx-browser-downloads-mode-map (kbd "RET"))
                                #'egfx-browser-download-open))
                    (should (eq (lookup-key egfx-browser-downloads-mode-map (kbd "o"))
                                #'egfx-browser-download-reveal))
                    (should (eq (lookup-key egfx-browser-downloads-mode-map (kbd "e"))
                                #'egfx-browser-download-open-emacs))
                    (should (eq (lookup-key egfx-browser-downloads-mode-map (kbd "d"))
                                #'egfx-browser-download-dired))
                    ;; Row 1 (`quark.dmg', in progress): `RET' refuses to open half-written DMG,
                    ;; while `o' still reveals the live partial file in Finder/Folder!
                    (goto-char (point-min))
                    (should-error (egfx-browser-download-open) :type 'user-error)
                    (should-not os-opened)
                    (should-not emacs-opened)
                    (egfx-browser-download-reveal)
                    (should (equal (car os-revealed) (cons (expand-file-name part-path) t)))
                    ;; Row 2 (`model.bin', remote `/ssh:lightos:/tmp/model.bin'): falls back to TRAMP
                    (forward-line 1)
                    (egfx-browser-download-open)
                    (should (equal (car emacs-opened) "/ssh:lightos:/tmp/model.bin"))
                    (egfx-browser-download-reveal)
                    (should (equal (car dired-opened) "/ssh:lightos:/tmp/"))
                    ;; Row 3 (`report.csv'): `'system' opens via OS; `'smart' opens CSV in Emacs
                    (forward-line 1)
                    (setq os-opened nil emacs-opened nil)
                    (let ((egfx-browser-download-open-action 'system))
                      (egfx-browser-download-open))
                    (should (equal os-opened (list (expand-file-name csv-path))))
                    (should-not emacs-opened)
                    (setq os-opened nil emacs-opened nil)
                    (let ((egfx-browser-download-open-action 'smart))
                      (egfx-browser-download-open))
                    (should-not os-opened)
                    (should (equal emacs-opened (list csv-path)))
                    ;; Row 4 (`dfcf.dmg'): `'smart' & `'system' open via OS; `e' / `C-u RET' open in Emacs;
                    ;; `'reveal' policy delegates `RET' to OS file-manager reveal
                    (forward-line 1)
                    (setq os-opened nil emacs-opened nil os-revealed nil)
                    (let ((egfx-browser-download-open-action 'smart))
                      (egfx-browser-download-open))
                    (should (equal os-opened (list (expand-file-name dmg-path))))
                    (should-not emacs-opened)
                    (egfx-browser-download-open-emacs)
                    (should (equal emacs-opened (list dmg-path)))
                    (setq emacs-opened nil)
                    (egfx-browser-download-open '(4))
                    (should (equal emacs-opened (list dmg-path)))
                    (let ((egfx-browser-download-open-action 'reveal))
                      (egfx-browser-download-open))
                    (should (equal (car os-revealed) (cons (expand-file-name dmg-path) t)))))
                ;; B. EGAF Browser Hub (`Downloads' tab) real pointer clicks & 500px resize
                (cl-flet
                    ((click-omni (id)
                       (let* ((a egfx-browser--omni-app)
                              (r (egaf-layout-rect a id))
                              (cv (egaf-canvas-of a))
                              (cbs (gethash cv canvas-cbs)))
                         (should r)
                         (should cbs)
                         (let ((cx (+ (nth 0 r) (* 0.5 (nth 2 r))))
                               (cy (+ (nth 1 r) (* 0.5 (nth 3 r)))))
                           (funcall (plist-get cbs :down)
                                    (list :type 'pointer-down :button 'left :x cx :y cy))
                           (funcall (plist-get cbs :up)
                                    (list :type 'pointer-up :button 'left :x cx :y cy :clicks 1))
                           (funcall (plist-get cbs :click)
                                    (list :type 'click :button 'left :x cx :y cy :clicks 1))))))
                  (setq os-opened nil os-revealed nil emacs-opened nil)
                  (egfx-browser--hub-egaf-open 'downloads)
                  (should egfx-browser--omni-open-p)
                  (egaf-refresh egfx-browser--omni-app)
                  ;; Verify narrow 500px resize keeps both `omni-btn-open' and `omni-btn-reveal' laid out
                  (egfx-configure (egaf-canvas-of egfx-browser--omni-app) :width 500 :height 440)
                  (setf (egaf-app-width egfx-browser--omni-app) 500.0
                        (egaf-app-height egfx-browser--omni-app) 440.0)
                  (egaf-update egfx-browser--omni-app :rev #'1+)
                  (egaf-refresh egfx-browser--omni-app)
                  (should (egaf-layout-rect egfx-browser--omni-app 'omni-btn-open))
                  (should (egaf-layout-rect egfx-browser--omni-app 'omni-btn-reveal))
                  ;; Selected idx 0 is `quark.dmg' (in progress): clicking `Open' keeps Hub open!
                  (click-omni 'omni-btn-open)
                  (should egfx-browser--omni-open-p)
                  (should-not os-opened)
                  ;; Filter to `dfcf.dmg' and click `Open' -> launches via OS & closes Hub
                  (egaf-set egfx-browser--omni-app :query "dfcf.dmg")
                  (egaf-set egfx-browser--omni-app :selected-idx 0)
                  (egaf-refresh egfx-browser--omni-app)
                  (click-omni 'omni-btn-open)
                  (should-not egfx-browser--omni-open-p)
                  (should (equal os-opened (list (expand-file-name dmg-path))))
                  ;; Re-open Hub on `dfcf.dmg' and click `Show in Finder/Folder' -> reveals via OS!
                  (egfx-browser--hub-egaf-open 'downloads)
                  (egaf-set egfx-browser--omni-app :query "dfcf.dmg")
                  (egaf-set egfx-browser--omni-app :selected-idx 0)
                  (egaf-refresh egfx-browser--omni-app)
                  (click-omni 'omni-btn-reveal)
                  (should-not egfx-browser--omni-open-p)
                  (should (equal (car os-revealed) (cons (expand-file-name dmg-path) t)))
                  ;; Verify narrow HiDPI (< 500 dp, e.g. 320 dp) collapses right preview pane
                  ;; and exposes compact bottom action strip without crushing candidate list!
                  (egfx-browser--hub-egaf-open 'downloads)
                  (egfx-configure (egaf-canvas-of egfx-browser--omni-app) :width 320 :height 420)
                  (setf (egaf-app-width egfx-browser--omni-app) 320.0
                        (egaf-app-height egfx-browser--omni-app) 420.0)
                  (egaf-update egfx-browser--omni-app :rev #'1+)
                  (egaf-refresh egfx-browser--omni-app)
                  (let ((list-r (egaf-layout-rect egfx-browser--omni-app 'omni-row-0))
                        (open-r (egaf-layout-rect egfx-browser--omni-app 'omni-btn-open)))
                    (should list-r)
                    (should (>= (nth 2 list-r) 280.0))
                    (should open-r))))
            (egfx-browser--omni-close)
            (egfx-browser--toast-egaf-close)
            (when (get-buffer "*Browser Downloads*")
              (kill-buffer "*Browser Downloads*"))
            (mapc #'kill-buffer (copy-sequence (egfx-browser--all-buffers t)))
            (egfx-browser--shell-teardown-if-idle)))))))

(ert-deftest egfx-browser-test-omnibar-style-minibuffer ()
  "Verify `egfx-browser-omnibar-style' `minibuffer' routes `o' and Vimium `O' to minibuffer."
  (let ((egfx-default-backend 'mock)
        (egfx-browser--force-egaf-shell t)
        (egfx-browser-chrome-engine 'egaf)
        (egfx-browser-omnibar-style 'minibuffer)
        (egfx-browser-keymap-style 'vimium)
        (prompted nil)
        (hub-called nil))
    (unwind-protect
        (cl-letf (((symbol-function 'egfx-browser--hub-egaf-open)
                   (lambda (&rest _) (setq hub-called t)))
                  ((symbol-function 'egfx-browser--omnibar-read)
                   (lambda (prompt &rest _)
                     (push prompt prompted)
                     "https://emacs-china.org")))
          (let ((b1 (egfx-browser-open "https://example.com")))
            (with-current-buffer b1
              (let ((noninteractive nil)
                    (current-prefix-arg nil))
                (call-interactively #'egfx-browser-goto)
                (should-not hub-called)
                (should (= (length prompted) 1))
                (should (equal egfx-browser--url "https://emacs-china.org"))
                (let ((last-command-event ?O))
                  (call-interactively #'egfx-browser-open))
                (should-not hub-called)
                (should (= (length prompted) 2))))))
      (mapc #'kill-buffer (copy-sequence (egfx-browser--all-buffers t)))
      (egfx-browser--shell-teardown-if-idle))))

(ert-deftest egfx-browser-test-window-chrome-zeroing-and-full-bleed-shell ()
  "Verify `egfx-browser-mode' clears fringes/margins/scrollbars and bleeds shell to frame edges."
  (let ((egfx-default-backend 'mock)
        (egfx-browser--force-egaf-shell t)
        (egfx-browser-chrome-engine 'egaf)
        (orig-buf (current-buffer))
        (win (selected-window))
        (plain (generate-new-buffer " *egfx-browser-plain*"))
        (b1 nil))
    (unwind-protect
        (progn
          (with-current-buffer plain
            (setq-local left-margin-width 8
                        right-margin-width 8))
          (set-window-buffer win plain)
          (set-window-margins win 8 8)
          (should (equal (window-margins win) '(8 . 8)))
          (setq b1 (egfx-browser-open "https://edge-bleed.example/"))
          (set-window-buffer win b1)
          (egfx-browser--on-window-buffer-change win)
          (with-current-buffer b1
            (should (eql left-fringe-width 0))
            (should (eql right-fringe-width 0))
            (should (eql left-margin-width 0))
            (should (eql right-margin-width 0))
            (should (null vertical-scroll-bar))
            (should (null horizontal-scroll-bar))
            (should (null tab-line-format)))
          (should (equal (window-margins win) '(nil)))
          ;; Simulated GUI frame with `internal-border-width = 10' + fringes/scrollbars:
          ;; both browser chrome topbar and primary WebView bleed flush to `(0 .. 1440)'.
          (cl-letf (((symbol-function 'display-graphic-p) (lambda (&optional _f) t))
                    ((symbol-function 'frame-parent) (lambda (_f) nil))
                    ((symbol-function 'frame-parameter) (lambda (_f _k) nil))
                    ((symbol-function 'window-inside-pixel-edges) (lambda (_w) '(26 10 1407 803)))
                    ((symbol-function 'window-pixel-edges) (lambda (_w) '(10 10 1428 819)))
                    ((symbol-function 'frame-internal-border-width) (lambda (_f) 10))
                    ((symbol-function 'frame-native-width) (lambda (_f) 1440))
                    ((symbol-function 'frame-native-height) (lambda (_f) 847))
                    ((symbol-function 'frame-char-width) (lambda (_f) 7))
                    ((symbol-function 'frame-char-height) (lambda (_f) 16))
                    ((symbol-function 'window-mode-line-height) (lambda (_w) 16))
                    ((symbol-function 'window-bottom-divider-width) (lambda (_w) 0))
                    ((symbol-function 'window-right-divider-width) (lambda (_w) 0))
                    ((symbol-function 'window-at-side-p)
                     (lambda (_w side) (memq side '(left right top)))))
            (let* ((geom (egfx-browser--window-shell-geometry win))
                   (cr (plist-get geom :chrome-rect))
                   (pr (plist-get geom :primary-rect)))
              (should (equal (list (nth 0 cr) (nth 1 cr) (nth 2 cr)) '(0 0 1440)))
              (should (= (nth 0 pr) 0))
              (should (= (nth 2 pr) 1440))
              (should (= (+ (nth 1 pr) (nth 3 pr)) 803))))
          ;; Switching back to `plain' restores its 8-column margins automatically.
          (set-window-buffer win plain)
          (should (equal (window-margins win) '(8 . 8))))
      (when (window-live-p win)
        (set-window-buffer win orig-buf))
      (when (buffer-live-p plain) (kill-buffer plain))
      (mapc #'kill-buffer (copy-sequence (egfx-browser--all-buffers t)))
      (egfx-browser--shell-teardown-if-idle))))

(ert-deftest egfx-browser-test-echo-prefix-ownership-start-zoom-and-remote-profile-switch ()
  "Verify #55 echo prefix/which-key ownership, #54 about:start zoom persistence, and #53 remote profile switch."
  (egfx-browser-test--with-profile
    (egfx-browser-test--with-native-harness _calls _emit
      (let ((egfx-browser--space-baseline-profile nil)
            (b1 nil)
            (b2 nil))
        (unwind-protect
            (progn
              ;; 1. (#55) Active incomplete prefix key or `which-key' popup blocks echo sweep,
              ;;    while completed commands in `post-command-hook' still auto-clear normally.
              (setq b1 (egfx-browser-open "about:start"))
              (switch-to-buffer b1)
              (let ((egfx-browser--force-echo-clear t)
                    (fake-echo "y- -> m clip md  M copy md link")
                    (wk-open nil)
                    (fake-keys []))
                (cl-letf (((symbol-function 'current-message) (lambda () fake-echo))
                          ((symbol-function 'which-key--popup-showing-p) (lambda () wk-open))
                          ((symbol-function 'this-single-command-keys) (lambda () fake-keys)))
                  ;; Prefix key waiting (`this-command' nil, keys `[121]') -> busy!
                  (let ((this-command nil))
                    (setq fake-keys [121])
                    (should (egfx-browser--echo-busy-p))
                    (let ((noninteractive nil))
                      (egfx-browser--echo-idle-sweep))
                    (should (equal fake-echo "y- -> m clip md  M copy md link")))
                  ;; `which-key' showing (side-window/frame OR echo-area `which-key--pages-obj')
                  ;; -> busy even if keys vector were empty (e.g. `which-key-show-top-level')!
                  (let ((this-command nil))
                    (setq fake-keys []
                          wk-open t)
                    (should (egfx-browser--echo-busy-p)))
                  (dlet ((which-key--pages-obj 'mock-pages))
                    (let ((this-command nil))
                      (setq fake-keys []
                            wk-open nil)
                      (should (egfx-browser--echo-busy-p))))
                  ;; Completed command in `post-command-hook' (`this-command' non-nil) -> NOT busy!
                  (let ((this-command 'egfx-browser-copy-url))
                    (setq wk-open nil
                          fake-keys [121 121]
                          fake-echo "Copied URL: about:start")
                    (should-not (egfx-browser--echo-busy-p))
                    (egfx-browser--maybe-schedule-current-echo)
                    (should (equal egfx-browser--last-echo-text "Copied URL: about:start"))
                    (when (timerp egfx-browser--echo-clear-timer)
                      (cancel-timer egfx-browser--echo-clear-timer)
                      (setq egfx-browser--echo-clear-timer nil)))))

              ;; 2. (#54) Zooming `about:start' persists across new tabs & cross-origin returns
              ;;    without recording `about:start' in browsing history, and resets on `G x'.
              (with-current-buffer b1
                (should (equal (plist-get (egfx-browser-state b1) :zoom) 1.0))
                (egfx-browser-zoom-in)
                (egfx-browser-zoom-in)
                (should (< (abs (- (plist-get (egfx-browser-state b1) :zoom) 1.2)) 0.005))
                (should (eq (plist-get (egfx-browser-state b1) :zoom-override) t)))
              ;; `about:start' must NEVER pollute browsing history.
              (should (null (egfx-browser--store-history-list)))
              ;; Opening a fresh `about:start' tab restores saved 1.2 zoom automatically.
              (setq b2 (egfx-browser-open "about:start"))
              (should (< (abs (- (plist-get (egfx-browser-state b2) :zoom) 1.2)) 0.005))
              ;; Navigating `b2' to an external site (zoom 1.5) and returning to `about:start'
              ;; restores `about:start's 1.2 zoom cleanly.
              (with-current-buffer b2
                (egfx-browser-goto "https://zoom-other.example/")
                (egfx-browser--apply-zoom 1.5)
                (should (< (abs (- (plist-get (egfx-browser-state b2) :zoom) 1.5)) 0.005))
                (egfx-browser-goto "about:start")
                (should (< (abs (- (plist-get (egfx-browser-state b2) :zoom) 1.2)) 0.005))
                ;; `egfx-browser-reset-site' (`G x') resets `about:start' zoom across sibling tabs.
                (egfx-browser-reset-site))
              (should (< (abs (- (plist-get (egfx-browser-state b1) :zoom) 1.0)) 0.005))
              (should (< (abs (- (plist-get (egfx-browser-state b2) :zoom) 1.0)) 0.005))
              (should-not (plist-get (egfx-browser-state b1) :zoom-override))

              ;; 3. (#53) `egfx-browser-profile-switch' to `"default"' while attached to
              ;;    `remote:dsm' exits the remote Space so `(egfx-browser--active-profile-name)'
              ;;    and newly opened tabs use `"default"' rather than `"remote-dsm"'.
              (setq egfx-browser--active-session-id "remote:dsm"
                    egfx-browser-active-profile "default")
              (should (equal (egfx-browser--active-profile-name) "remote-dsm"))
              (should (equal (egfx-browser-profile-switch "default") "default"))
              (should (equal (egfx-browser--active-session) "default"))
              (should (equal (egfx-browser--active-profile-name) "default"))
              (should (equal egfx-browser-active-profile "default"))
              (let ((b3 (egfx-browser-open "https://local-default.example/")))
                (unwind-protect
                    (should (equal (plist-get (egfx-browser-state b3) :profile) "default"))
                  (when (buffer-live-p b3) (kill-buffer b3)))))
          (when (buffer-live-p b1) (kill-buffer b1))
          (when (buffer-live-p b2) (kill-buffer b2))
          (mapc #'kill-buffer (copy-sequence (egfx-browser--all-buffers t))))))))

(ert-deftest egfx-browser-test-context-menu-anchor-dismiss-and-event-deferral ()
  "Verify Windows `(frame nil . nil)' right-click anchor, blank-click dismissal, and filter deferral."
  ;; 1. When Windows `(mouse-pixel-position)' returns `(pf nil . nil)' over a native
  ;;    `egfx' surface, `egfx-browser--shell-event-anchor-px' + `egfx-browser--ctx-menu-resolve-pos'
  ;;    use the EGAF pointer coordinates instead of drifting to `x = 40'.
  (let* ((pf (selected-frame))
         (buf (generate-new-buffer " *egfx-browser-anchor-test*"))
         (app (egaf-mount :buffer buf :backend 'mock :width 1200 :height 84
                          :state '(:rev 0)
                          :render (lambda (_a _s vw vh) (egaf-box :width vw :height vh)))))
    (unwind-protect
        (let ((egfx-browser--shell-app app))
          (cl-letf (((symbol-function 'egfx-browser--shell-chrome-rect)
                     (lambda () (list :x 24 :y 10 :w 1200 :h 84)))
                    ((symbol-function 'frame-pixel-width) (lambda (&optional _f) 1400))
                    ((symbol-function 'frame-pixel-height) (lambda (&optional _f) 900))
                    ((symbol-function 'mouse-pixel-position) (lambda () (cons pf (cons nil nil)))))
            (let* ((anch (egfx-browser--shell-event-anchor-px app '(:x 340.0 :y 22.0)))
                   (pos (egfx-browser--ctx-menu-resolve-pos pf 220 180 anch)))
              (should (equal anch '(364 . 36)))
              ;; Menu X stays anchored at 364, never drifting to fallback `x = 40'!
              (should (= (car pos) 364))
              (should (= (cdr pos) 40)))
            ;; Clicking blank chrome on `app' while context menu is open dismisses it immediately:
            (let ((egfx-browser--ctx-menu-open-p t)
                  (egfx-browser--ctx-menu-app nil))
              (egfx--canvas-handle-event
               (egaf-canvas-of app) nil
               '(:type pointer-down :button left :x 100.0 :y 18.0))
              (should-not egfx-browser--ctx-menu-open-p))))
      (when (egaf-live-p app) (egaf-unmount app))
      (when (buffer-live-p buf) (kill-buffer buf))))
  ;; 2. Verify `egfx-browser--run-outside-minibuffer' defers via `run-at-time'
  ;;    when `egfx-in-event-dispatch-p' is true in interactive GUI mode (fixing
  ;;    `Add to New Group…' / `+ Group' minibuffer freeze inside `egfx-events' filter).
  (let ((scheduled nil)
        (ran nil))
    (cl-letf (((symbol-function 'run-at-time)
               (lambda (_sec _rep fn &rest _args) (setq scheduled fn) 'timer)))
      (let ((noninteractive nil)
            (egfx--in-event-dispatch t))
        (egfx-browser--run-outside-minibuffer (selected-window) (lambda () (setq ran t)))
        (should-not ran)
        (should (functionp scheduled))
        (funcall scheduled)
        (should ran))))
  ;; 3. Verify WebView `egfx:click:' dismisses an active context menu immediately.
  (let ((b (let ((egfx-default-backend 'mock))
             (egfx-browser-open "https://ctx-dismiss.example/"))))
    (unwind-protect
        (let ((egfx-browser--ctx-menu-open-p t))
          (with-current-buffer b
            (egfx-browser--handle-web-message "egfx:click:0000")
            (should-not egfx-browser--ctx-menu-open-p)))
      (when (buffer-live-p b) (kill-buffer b)))))

(provide 'egfx-browser-tests)
;;; egfx-browser-tests.el ends here
