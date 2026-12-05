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
          (egfx-browser-dark-mode 'auto)
          (egfx-browser-dark-mode-stylesheet t)
          (egfx-browser-browse-url-rules nil)
          (egfx-browser-browse-url-default-action 'egfx-browser)
          (egfx-browser-browse-url-fallback nil)
          (egfx-browser-clip-org-file nil)
          (egfx-browser-edit-default-mode #'text-mode)
          (egfx-browser-edit-focus-web-on-commit t)
          (egfx-browser-profile-directory
           (make-temp-file "egfx-browser-test-profile-" t))
          (egfx-browser-profiles-root
           (make-temp-file "egfx-browser-test-profiles-" t))
          (egfx-browser-userscripts-directory
           (make-temp-file "egfx-browser-test-uscripts-" t)))
     (unwind-protect
         (progn ,@body)
       (ignore-errors (egfx-browser-close-all t))
       (dolist (b (copy-sequence (buffer-list)))
         (when (and (buffer-live-p b)
                    (or (member (buffer-name b)
                                '("*Browser Bookmarks*" "*Browser History*"
                                  "*Browser Tabs*" "*Browser Downloads*"
                                  "*Browser UserScripts*"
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
        (should (integerp (egfx-browser-scroll-down)))
        (should (integerp (egfx-browser-scroll-up)))
        (should (integerp (egfx-browser-scroll-page-down)))
        (should (integerp (egfx-browser-scroll-page-up)))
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
          (should (string-match-p "Native WebView backend is not available"
                                  (buffer-string))))))))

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
        ;; Header-line escapes literal `%' as `%%' for `format-mode-line'
        (let ((raw (if (and (consp header-line-format)
                            (eq (car header-line-format) :eval))
                       (eval (cadr header-line-format))
                     "")))
          (should (string-match-p "\\[120%%\\]" raw))
          (should (string-match-p "a%%20b" raw))))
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
      ;; Interactive `*Browser Tabs*' manager lists live tabs
      (let ((tbuf (egfx-browser-tabs)))
        (should (buffer-live-p tbuf))
        (with-current-buffer tbuf
          (should (derived-mode-p 'egfx-browser-tabs-mode))
          (should (string-match-p "a.example" (buffer-string)))))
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
        (let ((raw (eval (cadr header-line-format))))
          (should (string-match-p "PRIV" raw)))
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
          (let ((raw (eval (cadr header-line-format))))
            (should (string-match-p "\\[work\\]" raw))))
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
        (let ((raw (eval (cadr header-line-format))))
          (should (string-match-p "AD-OFF" raw)))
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
    (should (eq (lookup-key egfx-browser-mode-map (kbd "M-i")) #'egfx-browser-focus-input))
    (should (eq (lookup-key egfx-browser-mode-map (kbd "[ [")) #'egfx-browser-prev-page))
    (should (eq (lookup-key egfx-browser-mode-map (kbd "] ]")) #'egfx-browser-next-page))
    (should (eq (lookup-key egfx-browser-mode-map (kbd "g")) #'egfx-browser-reload))
    (should (eq (lookup-key egfx-browser-mode-map (kbd "d")) #'egfx-browser-dark-mode-toggle))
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
    ;; Adaptive dark mode: global cycle & per-origin persistence vs private tab
    (let ((buf (egfx-browser-open "https://docs.example/guide")))
      (with-current-buffer buf
        (should (eq (egfx-browser-dark-mode-toggle t) 'always))
        (should (eq (plist-get (egfx-browser-state) :dark-mode) 'dark))
        (should (eq (egfx-browser-dark-mode-toggle t) 'never))
        (should (eq (plist-get (egfx-browser-state) :dark-mode) 'light))
        ;; Per-site override forces dark for docs.example even when global is `never'
        (should (eq (egfx-browser-dark-mode-toggle) 'dark))
        (should (eq (plist-get (egfx-browser-state) :dark-mode) 'dark))
        ;; Reader mode request dispatches cleanly
        (should (integerp (egfx-browser-reader-mode)))
        (should (integerp (egfx-browser-reader-mode t))))
      ;; Second standard tab on same origin inherits persisted per-site dark override
      (let ((buf2 (egfx-browser-open "https://docs.example/other")))
        (should (eq (plist-get (egfx-browser-state buf2) :dark-mode) 'dark))
        (kill-buffer buf2))
      ;; Private tab does not read or overwrite persisted site override
      (let ((priv (egfx-browser-open-private "https://docs.example/secret")))
        (with-current-buffer priv
          (should (eq (plist-get (egfx-browser-state) :dark-mode) 'light))
          (should (eq (egfx-browser-dark-mode-toggle) 'dark))
          (should (eq (plist-get (egfx-browser-state) :dark-mode) 'dark)))
        (kill-buffer priv))
      ;; Global cycle returns cleanly to `auto'
      (should (eq (egfx-browser-dark-mode-toggle t) 'auto)))))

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
        (should (egfx-browser-print))
        (let ((pdf (expand-file-name "out.pdf" egfx-browser-profile-directory))
              (png (expand-file-name "out.png" egfx-browser-profile-directory))
              (html (expand-file-name "out.html" egfx-browser-profile-directory)))
          (should (integerp (egfx-browser-export-pdf pdf #'ignore)))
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
    ;; `?' & `C-c ;' open transient command menu; `h' inherits `describe-mode'
    (should (eq (lookup-key egfx-browser-mode-map (kbd "?")) #'egfx-browser-menu))
    (should (eq (lookup-key egfx-browser-mode-map (kbd "C-c ;")) #'egfx-browser-menu))
    (should (eq (lookup-key egfx-browser-mode-map (kbd "h")) #'describe-mode))
    (should-not (lookup-key egfx-browser-mode-map (kbd "<escape>")))
    ;; Low-frequency actions live in `egfx-browser-menu', not cluttering top-level keys
    (dolist (k '("E" "v" "V" "x" "z" "A" "U" "X" "I" "Q" "G" "s"))
      (should-not (lookup-key egfx-browser-mode-map (kbd k))))
    ;; Transient command menus are registered prefixes & all sub-menu actions are interactive
    (should (commandp #'egfx-browser-menu))
    (should (commandp #'egfx-browser-session-menu))
    (should (commandp #'egfx-browser-privacy-menu))
    (should (commandp #'egfx-browser-adblock-status))
    (should (commandp #'egfx-browser-profile-list))
    (should (commandp #'egfx-browser-session-list))
    (should (get 'egfx-browser-menu 'transient--layout))
    (should (get 'egfx-browser-session-menu 'transient--layout))
    (should (get 'egfx-browser-privacy-menu 'transient--layout))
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
    ;; Smart C-g & passthrough lifecycle
    (let ((buf (egfx-browser-open "https://focus.example/page")))
      (with-current-buffer buf
        ;; Normal state: clean header-line with menu button and without `[EMACS]' noise
        (let ((hl (eval (cadr header-line-format))))
          (should (string-match-p "≡" hl))
          (should-not (string-match-p "EMACS" hl))
          (should-not (string-match-p "INPUT" hl)))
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
        (should (string-match-p "PASS" (eval (cadr header-line-format))))
        (egfx-browser-toggle-passthrough)
        (should-not (plist-get (egfx-browser-state) :passthrough))
        (should-not (plist-get (egfx-browser-state) :web-focused))))))

(provide 'egfx-browser-tests)
;;; egfx-browser-tests.el ends here
