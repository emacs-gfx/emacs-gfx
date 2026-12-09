;;; egfx-browser-privacy.el --- Multi-profile, native content blocking, clear-data, proxy & UA -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Implements privacy, security, and network controls for `egfx-browser':
;;   - Named multi-profile isolation (`default' maps to
;;     `egfx-browser-profile-directory'; additional profiles live under
;;     `egfx-browser-profiles-root' with separate WebView storage and SQLite DB)
;;   - Native content blocking (WebKit Content Blocker JSON compiled on macOS
;;     WKContentRuleListStore & Linux WebKitUserContentFilterStore, and matched
;;     natively in Windows WebView2 WebResourceRequested) with EasyList / hosts
;;     import and per-site allowlist persistence
;;   - Clear browsing data across SQLite and native WebView storage + site
;;     cookie inspection
;;   - Per-buffer and global User-Agent presets & per-profile proxy configuration

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'subr-x)
(require 'url-parse)
(require 'egfx-browser-backend)
(require 'egfx-browser-store)
(require 'egfx-browser-popup)
(require 'egfx-browser-downloads)

(defvar egfx-browser-profile-directory)
(defvar egfx-browser--url)
(defvar egfx-browser--canvas)
(defvar egfx-browser--private)
(defvar egfx-browser--profile-name)
(defvar egfx-browser--profile-dir)
(defvar egfx-browser--proxy)
(defvar egfx-browser--user-agent)
(defvar egfx-browser--zoom)

(declare-function egfx-browser--ensure-buffer "egfx-browser-app" ())
(declare-function egfx-browser--all-buffers "egfx-browser-app" ())
(declare-function egfx-browser--refresh-all-chrome "egfx-browser-app" ())
(declare-function egfx-browser--origin-of "egfx-browser-app" (url))
(declare-function egfx-browser--open-with-options "egfx-browser-app"
                  (url-or-query &rest opts))
(declare-function egfx-browser-eval-js "egfx-browser-app" (script &optional callback))
(declare-function egfx-browser-reload "egfx-browser-app" (&optional ignore-cache))
(declare-function egfx-browser-state "egfx-browser-app" (&optional buffer))
(declare-function egfx-browser--enhance-sync-all "egfx-browser-enhance" (&optional apply-live force))
(declare-function egfx-browser--enhance-sync-origin "egfx-browser-enhance"
                  (origin profile-dir &optional skip-buffer force))
(declare-function egfx-browser--history-refresh-buffer "egfx-browser-library" ())

;; ---------------------------------------------------------------------------
;; Customization Variables
;; ---------------------------------------------------------------------------

(defcustom egfx-browser-profiles-root
  (expand-file-name "egfx-browser/profiles" user-emacs-directory)
  "Parent directory storing named `egfx-browser' profiles other than \"default\"."
  :type 'directory
  :group 'egfx-browser)

(defcustom egfx-browser-active-profile "default"
  "Name of the currently active `egfx-browser' profile.
\"default\" uses `egfx-browser-profile-directory'; other profile names map to
subdirectories under `egfx-browser-profiles-root'."
  :type 'string
  :group 'egfx-browser)

(defcustom egfx-browser-adblock-enabled t
  "When non-nil, enable native content blocking for ads and trackers."
  :type 'boolean
  :group 'egfx-browser)

(defcustom egfx-browser-adblock-custom-rules nil
  "List of custom content-blocking rules (domains, `||domain^', or URL paths).
Rules starting with `@@' add exceptions; lines starting with `!' are ignored."
  :type '(repeat string)
  :group 'egfx-browser)

(defcustom egfx-browser-adblock-allowlist nil
  "List of hostnames where `egfx-browser' content blocking is paused."
  :type '(repeat string)
  :group 'egfx-browser)

(defcustom egfx-browser-user-agent nil
  "Default User-Agent override for new browser buffers, or nil for default."
  :type '(choice (const :tag "Engine default" nil)
                 (string :tag "Custom User-Agent"))
  :group 'egfx-browser)

(defcustom egfx-browser-user-agent-presets
  '(("default"         . nil)
    ("chrome-desktop"  . "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36")
    ("safari-macos"    . "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.1 Safari/605.1.15")
    ("firefox-desktop" . "Mozilla/5.0 (X11; Linux x86_64; rv:133.0) Gecko/20100101 Firefox/133.0")
    ("iphone-safari"   . "Mozilla/5.0 (iPhone; CPU iPhone OS 18_1 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.1 Mobile/15E148 Safari/604.1")
    ("android-chrome"  . "Mozilla/5.0 (Linux; Android 15; Pixel 9) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Mobile Safari/537.36"))
  "Alist of `(NAME . USER-AGENT-STRING)' presets for `egfx-browser-set-user-agent'."
  :type '(alist :key-type string
                :value-type (choice (const :tag "Engine default" nil) string))
  :group 'egfx-browser)

(defcustom egfx-browser-proxy nil
  "Optional proxy URL for new `egfx-browser' views, or nil for system default.
Accepts `nil' (OS default), `\"direct\"' (bypass proxy), or a URL such as
`\"http://127.0.0.1:7890\"' or `\"socks5://127.0.0.1:1080\"'."
  :type '(choice (const :tag "System default" nil)
                 (const :tag "Direct (no proxy)" "direct")
                 (string :tag "Proxy URL"))
  :group 'egfx-browser)

;; ---------------------------------------------------------------------------
;; Multi-Profile Isolation
;; ---------------------------------------------------------------------------

(defun egfx-browser--profile-valid-name-p (name)
  "Return non-nil when NAME is a safe profile identifier."
  (and (stringp name)
       (string-match-p "\\`[[:alnum:]][[:alnum:]_-]*\\'" name)))

(defun egfx-browser--profile-dir-for (name)
  "Return the expanded storage directory for profile NAME."
  (let ((pname (if (and (stringp name) (not (string-empty-p (string-trim name))))
                   (string-trim name)
                 "default")))
    (if (string= pname "default")
        (expand-file-name
         (or (and (boundp 'egfx-browser-profile-directory)
                  (stringp egfx-browser-profile-directory)
                  (not (string-empty-p egfx-browser-profile-directory))
                  egfx-browser-profile-directory)
             (expand-file-name "egfx-browser/profile" user-emacs-directory)))
      (expand-file-name pname (expand-file-name egfx-browser-profiles-root)))))

(defun egfx-browser--active-profile-name ()
  "Return the normalized active profile name."
  (if (and (stringp egfx-browser-active-profile)
           (not (string-empty-p (string-trim egfx-browser-active-profile))))
      (string-trim egfx-browser-active-profile)
    "default"))

(defun egfx-browser--active-profile-dir ()
  "Return the storage directory of the currently active profile."
  (egfx-browser--profile-dir-for (egfx-browser--active-profile-name)))

(defun egfx-browser-profile-list ()
  "Return sorted list of available `egfx-browser' profile names."
  (interactive)
  (let ((names (list "default"))
        (root (expand-file-name egfx-browser-profiles-root)))
    (when (file-directory-p root)
      (dolist (entry (directory-files root nil "\\`[^.]"))
        (when (and (egfx-browser--profile-valid-name-p entry)
                   (file-directory-p (expand-file-name entry root)))
          (cl-pushnew entry names :test #'equal))))
    (let* ((active (egfx-browser--active-profile-name))
           (all (progn
                  (cl-pushnew active names :test #'equal)
                  (cons "default"
                        (sort (cl-remove "default" names :test #'equal) #'string<)))))
      (when (called-interactively-p 'any)
        (message "Profiles (active: %s): %s" active (string-join all ", ")))
      all)))

(defun egfx-browser-profile-create (name)
  "Create a named `egfx-browser' profile directory for NAME and return its path."
  (interactive "sNew browser profile name: ")
  (let ((pname (string-trim (or name ""))))
    (unless (egfx-browser--profile-valid-name-p pname)
      (user-error "Invalid profile name %S (use letters, digits, -, _)" name))
    (let ((dir (egfx-browser--profile-dir-for pname)))
      (make-directory dir t)
      (when (called-interactively-p 'any)
        (message "Created browser profile \"%s\" (%s)" pname dir))
      dir)))

(defun egfx-browser-profile-switch (name)
  "Switch the active `egfx-browser' profile to NAME (creating it if needed).
New tabs, bookmarks, history, and sessions will use profile NAME."
  (interactive
   (progn
     (egfx-browser--prefs-ensure-hydrated)
     (let ((cur (egfx-browser--active-profile-name)))
       (list (completing-read
              (format "Switch browser profile (current: %s): " cur)
              (egfx-browser-profile-list) nil nil nil nil cur)))))
  (let ((pname (string-trim (or name ""))))
    (unless (egfx-browser--profile-valid-name-p pname)
      (user-error "Invalid profile name %S (use letters, digits, -, _)" name))
    (let ((dir (egfx-browser--profile-dir-for pname)))
      (unless (string= pname "default")
        (make-directory dir t))
      (let ((saved (egfx-browser--pref-set 'egfx-browser-active-profile pname)))
        (when (fboundp 'egfx-browser--refresh-all-chrome)
          (egfx-browser--refresh-all-chrome))
        (when (called-interactively-p 'any)
          (message "Active browser profile: %s (%s) [%s]"
                   pname dir (if saved "saved" "session only"))))
      pname)))

(defun egfx-browser-profile-delete (name)
  "Delete named `egfx-browser' profile NAME and its stored data.
Refuses to delete \"default\" or a profile with live open browser buffers."
  (interactive
   (let ((choices (cl-remove "default" (egfx-browser-profile-list) :test #'equal)))
     (unless choices
       (user-error "No removable non-default browser profiles"))
     (let ((pick (completing-read "Delete browser profile: " choices nil t nil nil (car choices))))
       (when (string-empty-p (string-trim (or pick "")))
         (user-error "Profile deletion canceled"))
       (unless (y-or-n-p (format "Permanently delete browser profile \"%s\" and all its data? " pick))
         (user-error "Profile deletion canceled"))
       (list pick))))
  (let ((pname (string-trim (or name ""))))
    (when (string= pname "default")
      (user-error "Cannot delete the \"default\" profile"))
    (unless (egfx-browser--profile-valid-name-p pname)
      (user-error "Invalid profile name %S" name))
    (when (fboundp 'egfx-browser--all-buffers)
      (dolist (b (egfx-browser--all-buffers))
        (when (and (buffer-live-p b)
                   (with-current-buffer b
                     (and (boundp 'egfx-browser--profile-name)
                          (equal egfx-browser--profile-name pname))))
          (user-error "Close open browser buffers using profile \"%s\" first" pname))))
    (let ((dir (egfx-browser--profile-dir-for pname)))
      (egfx-browser--store-close-dir dir)
      (egfx-browser--delete-profile-store dir)
      (when (file-directory-p dir)
        (delete-directory dir t))
      (when (equal (egfx-browser--active-profile-name) pname)
        (egfx-browser--pref-set 'egfx-browser-active-profile "default"))
      (when (called-interactively-p 'any)
        (message "Deleted browser profile \"%s\"" pname))
      t)))

(defun egfx-browser-open-in-profile (profile &optional url-or-query)
  "Open URL-OR-QUERY in a new `egfx-browser' buffer isolated to PROFILE."
  (interactive
   (let ((cur (egfx-browser--active-profile-name)))
     (list (completing-read (format "Open in browser profile [%s]: " cur)
                            (egfx-browser-profile-list) nil nil nil nil cur)
           (read-string "URL or search query: "))))
  (let ((pname (string-trim (or profile ""))))
    (unless (egfx-browser--profile-valid-name-p pname)
      (user-error "Invalid profile name %S" profile))
    (unless (string= pname "default")
      (make-directory (egfx-browser--profile-dir-for pname) t))
    (egfx-browser--open-with-options url-or-query :profile-name pname)))

;; ---------------------------------------------------------------------------
;; Native Content Blocker (Adblock / Tracker Blocking)
;; ---------------------------------------------------------------------------

(defconst egfx-browser--adblock-builtin-domains
  '("doubleclick.net"
    "googlesyndication.com"
    "googleadservices.com"
    "google-analytics.com"
    "googletagmanager.com"
    "googletagservices.com"
    "adservice.google.com"
    "pagead2.googlesyndication.com"
    "ads.youtube.com"
    "connect.facebook.net"
    "an.facebook.com"
    "ads-twitter.com"
    "analytics.twitter.com"
    "ads.linkedin.com"
    "px.ads.linkedin.com"
    "bat.bing.com"
    "amazon-adsystem.com"
    "adnxs.com"
    "criteo.com"
    "criteo.net"
    "taboola.com"
    "outbrain.com"
    "pubmatic.com"
    "rubiconproject.com"
    "openx.net"
    "casalemedia.com"
    "advertising.com"
    "adroll.com"
    "scorecardresearch.com"
    "quantserve.com"
    "hotjar.com"
    "mixpanel.com"
    "segment.io"
    "amplitude.com"
    "fullstory.com"
    "clarity.ms"
    "sentry.io"
    "cpro.baidu.com"
    "pos.baidu.com"
    "hm.baidu.com"
    "eclick.baidu.com"
    "tanx.com"
    "mmstat.com")
  "Compact built-in list of major ad and tracking domains.")

(defconst egfx-browser--adblock-max-rules 25000
  "Safety cap on compiled content-blocker rules to keep compilation fast.")

(defvar egfx-browser--adblock-allowlist-cache (make-hash-table :test #'equal)
  "Map expanded profile dir to `(RAW-META . PARSED-HOST-LIST)'.")

(defvar egfx-browser--adblock-effective-cache (make-hash-table :test #'equal)
  "Map expanded profile dir to `(RAW-META GLOBAL-LIST . SORTED-ALLOWLIST)'.")

(defvar egfx-browser--adblock-json-cache (make-hash-table :test #'equal)
  "Map expanded profile dir to `(CACHE-KEY . COMPILED-JSON)'.")

(defun egfx-browser--adblock-host-of (url-or-host)
  "Extract normalized lowercase hostname from URL-OR-HOST, or nil."
  (let ((s (string-trim (or url-or-host ""))))
    (cond
     ((string-empty-p s) nil)
     ((string-match-p "\\`https?://" s)
      (let ((h (url-host (url-generic-parse-url s))))
        (and (stringp h) (not (string-empty-p h)) (downcase h))))
     ((string-match-p "\\`[[:alnum:].-]+\\'" s)
      (downcase s))
     (t nil))))

(defun egfx-browser--adblock-store-allowlist-get (&optional profile-dir)
  "Read persisted per-profile adblock allowlist from SQLite `meta'."
  (let* ((pdir (expand-file-name (or profile-dir (egfx-browser--active-profile-dir))))
         (egfx-browser--store-dir-override pdir)
         (raw (ignore-errors (egfx-browser--store-meta-get "adblock_allowlist")))
         (cached (gethash pdir egfx-browser--adblock-allowlist-cache)))
    (if (and cached (equal (car cached) raw))
        (cdr cached)
      (let ((parsed (when (and (stringp raw) (not (string-empty-p raw)))
                      (let ((arr (ignore-errors (json-parse-string raw :array-type 'list))))
                        (cl-remove-if-not #'stringp arr)))))
        (puthash pdir (cons raw parsed) egfx-browser--adblock-allowlist-cache)
        parsed))))

(defun egfx-browser--adblock-store-allowlist-set (hosts &optional profile-dir)
  "Persist per-profile adblock allowlist HOSTS into SQLite `meta'."
  (let* ((pdir (expand-file-name (or profile-dir (egfx-browser--active-profile-dir))))
         (egfx-browser--store-dir-override pdir)
         (clean (delete-dups (delq nil (mapcar #'egfx-browser--adblock-host-of hosts))))
         (raw (if clean (json-encode (vconcat clean)) nil)))
    (ignore-errors
      (egfx-browser--store-meta-set "adblock_allowlist" raw))
    (puthash pdir (cons raw clean) egfx-browser--adblock-allowlist-cache)
    (remhash pdir egfx-browser--adblock-effective-cache)
    (remhash pdir egfx-browser--adblock-json-cache)
    clean))

(defun egfx-browser--adblock-effective-allowlist (&optional profile-dir)
  "Return combined global + per-profile allowlisted hostnames."
  (let* ((pdir (expand-file-name (or profile-dir (egfx-browser--active-profile-dir))))
         (egfx-browser--store-dir-override pdir)
         (raw (ignore-errors (egfx-browser--store-meta-get "adblock_allowlist")))
         (cached (gethash pdir egfx-browser--adblock-effective-cache)))
    (if (and cached
             (equal (nth 0 cached) raw)
             (equal (nth 1 cached) egfx-browser-adblock-allowlist))
        (nth 2 cached)
      (let* ((all (append
                   (delq nil (mapcar #'egfx-browser--adblock-host-of egfx-browser-adblock-allowlist))
                   (copy-sequence (egfx-browser--adblock-store-allowlist-get pdir))))
             (sorted (sort (delete-dups all) #'string<)))
        (puthash pdir (list raw (copy-sequence egfx-browser-adblock-allowlist) sorted)
                 egfx-browser--adblock-effective-cache)
        sorted))))

(defun egfx-browser--adblock-site-allowed-p (url-or-host &optional profile-dir)
  "Return non-nil when content blocking is paused for URL-OR-HOST."
  (when-let* ((host (egfx-browser--adblock-host-of url-or-host)))
    (let ((allow (egfx-browser--adblock-effective-allowlist profile-dir)))
      (cl-some (lambda (d)
                 (or (string= host d)
                     (string-suffix-p (concat "." d) host)))
               allow))))

(defun egfx-browser--adblock-rules-file (&optional profile-dir)
  "Return path to the imported EasyList/hosts filter file for PROFILE-DIR."
  (expand-file-name "adblock-rules.txt"
                    (or profile-dir (egfx-browser--active-profile-dir))))

(defun egfx-browser--adblock-regex-escape (str)
  "Escape regex metacharacters in STR for WebKit Content Blocker `url-filter'."
  (let ((out ""))
    (dotimes (i (length str))
      (let ((ch (aref str i)))
        (if (memq ch '(?. ?+ ?? ?^ ?$ ?\( ?\) ?\[ ?\] ?\{ ?\} ?| ?\\ ?*))
            (setq out (concat out "\\" (char-to-string ch)))
          (setq out (concat out (char-to-string ch))))))
    out))

(defun egfx-browser--adblock-domain-to-filter (domain)
  "Convert plain DOMAIN string into a WebKit Content Blocker `url-filter' regex.
Avoids `|' disjunctions, which WebKit's Content Blocker DFA compiler rejects."
  (concat "^https?://+([^:/]+\\.)?"
          (egfx-browser--adblock-regex-escape (downcase domain))
          "[:/?&#]"))

(defun egfx-browser--adblock-parse-line (line)
  "Parse one rule LINE (EasyList, hosts, domain, or URL fragment).
Returns `(block . FILTER-REGEX)', `(allow . HOST)', or nil if ignored."
  (let ((s (string-trim (or line ""))))
    (cond
     ((or (string-empty-p s)
          (string-prefix-p "!" s)
          (string-prefix-p "#" s)
          (string-prefix-p "[" s)
          (string-match-p "##\\|#@#\\|#\\?#" s))
      nil)
     ;; EasyList exception: @@||example.com^
     ((string-prefix-p "@@" s)
      (let ((rest (substring s 2)))
        (when (string-match "\\`\\(?:||\\)?\\([[:alnum:].-]+\\)" rest)
          (cons 'allow (downcase (match-string 1 rest))))))
     ;; Hosts-file line: 0.0.0.0 ads.example.com  or  127.0.0.1 ads.example.com
     ((string-match "\\`\\(?:0\\.0\\.0\\.0\\|127\\.0\\.0\\.1\\)[ \t]+\\([[:alnum:].-]+\\)" s)
      (let ((host (downcase (match-string 1 s))))
        (unless (member host '("localhost" "localhost.localdomain" "broadcasthost" "local"))
          (cons 'block (egfx-browser--adblock-domain-to-filter host)))))
     ;; EasyList domain anchor: ||ads.example.com^ or ||ads.example.com/path
     ((string-prefix-p "||" s)
      (let* ((body (car (split-string (substring s 2) "\\$" t)))
             (clean (replace-regexp-in-string "\\^\\'" "" body)))
        (cond
         ((string-match-p "\\`[[:alnum:].-]+\\'" clean)
          (cons 'block (egfx-browser--adblock-domain-to-filter clean)))
         ((and (stringp clean) (> (length clean) 2) (not (string-match-p "[ \t]" clean)))
          (let* ((escaped (egfx-browser--adblock-regex-escape clean))
                 (pat (replace-regexp-in-string "\\\\\\*" ".*" escaped t t)))
            (cons 'block (concat "^https?://+([^:/]+\\.)?" pat)))))))
     ;; Plain domain name
     ((string-match-p "\\`[[:alnum:]_-]+\\.[[:alpha:]][[:alnum:].-]*\\'" s)
      (cons 'block (egfx-browser--adblock-domain-to-filter s)))
     ;; URL path / substring filter
     ((and (>= (length s) 3) (not (string-match-p "[ \t]" s)))
      (let* ((body (car (split-string s "\\$" t)))
             (escaped (egfx-browser--adblock-regex-escape body))
             (pat (replace-regexp-in-string "\\\\\\*" ".*" escaped t t)))
        (cons 'block pat)))
     (t nil))))

(defun egfx-browser--adblock-unless-entry (host)
  "Format HOST for WebKit Content Blocker `unless-domain'.
Prepends `*' for DNS names to cover subdomains, leaving IPv4 literals exact."
  (if (string-match-p "\\`[0-9.]+\\'" host)
      host
    (concat "*" host)))

(defun egfx-browser--adblock-collect-rules (&optional profile-dir)
  "Collect `(FILTERS . UNLESS-DOMAINS)' for PROFILE-DIR."
  (if (not egfx-browser-adblock-enabled)
      (cons nil nil)
    (let ((filters nil)
          (seen (make-hash-table :test #'equal))
          (unless-list (mapcar #'egfx-browser--adblock-unless-entry
                               (egfx-browser--adblock-effective-allowlist profile-dir)))
          (count 0))
      (cl-flet ((ingest (line)
                  (when (< count egfx-browser--adblock-max-rules)
                    (when-let* ((parsed (egfx-browser--adblock-parse-line line)))
                      (if (eq (car parsed) 'allow)
                          (cl-pushnew (egfx-browser--adblock-unless-entry (cdr parsed))
                                      unless-list :test #'equal)
                        (let ((pat (cdr parsed)))
                          (unless (gethash pat seen)
                            (puthash pat t seen)
                            (push pat filters)
                            (cl-incf count))))))))
        (dolist (d egfx-browser--adblock-builtin-domains)
          (ingest d))
        (dolist (r egfx-browser-adblock-custom-rules)
          (ingest r))
        (let ((rfile (egfx-browser--adblock-rules-file profile-dir)))
          (when (file-readable-p rfile)
            (with-temp-buffer
              (insert-file-contents rfile)
              (goto-char (point-min))
              (while (and (< count egfx-browser--adblock-max-rules) (not (eobp)))
                (ingest (buffer-substring-no-properties
                         (line-beginning-position) (line-end-position)))
                (forward-line 1))))))
      (cons (nreverse filters) (delete-dups unless-list)))))

(defun egfx-browser--adblock-compile-json (&optional profile-dir)
  "Compile active rules for PROFILE-DIR into WebKit Content Blocker JSON.
Returns \"\" when adblocking is disabled or no rules are active."
  (if (not egfx-browser-adblock-enabled)
      ""
    (let* ((pdir (expand-file-name (or profile-dir (egfx-browser--active-profile-dir))))
           (rfile (egfx-browser--adblock-rules-file pdir))
           (attrs (file-attributes rfile))
           (key (list egfx-browser-adblock-custom-rules
                      (egfx-browser--adblock-effective-allowlist pdir)
                      (and attrs (file-attribute-modification-time attrs))
                      (and attrs (file-attribute-size attrs))))
           (cached (gethash pdir egfx-browser--adblock-json-cache)))
      (if (and cached (equal (car cached) key))
          (cdr cached)
        (let* ((collected (egfx-browser--adblock-collect-rules pdir))
               (filters (car collected))
               (unless-doms (cdr collected))
               (json
                (if (null filters)
                    ""
                  (let* ((unless-vec (and unless-doms (vconcat unless-doms)))
                         (entries
                          (mapcar
                           (lambda (pat)
                             (let ((trigger (if unless-vec
                                                `((url-filter . ,pat)
                                                  (unless-domain . ,unless-vec))
                                              `((url-filter . ,pat)))))
                               `((trigger . ,trigger)
                                 (action . ((type . "block"))))))
                           filters)))
                    (json-encode (vconcat entries))))))
          (puthash pdir (cons key json) egfx-browser--adblock-json-cache)
          json)))))

(defun egfx-browser--adblock-apply-to-buffer (buffer)
  "Push compiled content-blocking rules to BUFFER's live WebView."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (when (and (derived-mode-p 'egfx-browser-mode)
                 (boundp 'egfx-browser--canvas)
                 egfx-browser--canvas)
        (let* ((pdir (and (boundp 'egfx-browser--profile-dir) egfx-browser--profile-dir))
               (json-str (egfx-browser--adblock-compile-json pdir)))
          (egfx-browser--call egfx-browser--canvas 'set-content-rules
                              (if (string-empty-p json-str) nil json-str)))))))

(defun egfx-browser--adblock-apply-all ()
  "Push compiled content-blocking rules to all live `egfx-browser' buffers."
  (when (fboundp 'egfx-browser--all-buffers)
    (let ((cache (make-hash-table :test #'equal)))
      (dolist (b (egfx-browser--all-buffers))
        (when (buffer-live-p b)
          (with-current-buffer b
            (when (and (boundp 'egfx-browser--canvas) egfx-browser--canvas)
              (let* ((pdir (or (and (boundp 'egfx-browser--profile-dir)
                                    egfx-browser--profile-dir)
                               (egfx-browser--active-profile-dir)))
                     (json-str (or (gethash pdir cache)
                                   (puthash pdir (egfx-browser--adblock-compile-json pdir) cache))))
                (egfx-browser--call egfx-browser--canvas 'set-content-rules
                                    (if (string-empty-p json-str) nil json-str))))))))))

(defun egfx-browser-adblock-status (&optional url)
  "Return a status plist describing active content-blocking configuration.
Optional URL checks whether that site is currently allowlisted."
  (interactive)
  (let* ((pdir (if (and (derived-mode-p 'egfx-browser-mode)
                        (boundp 'egfx-browser--profile-dir)
                        egfx-browser--profile-dir)
                   egfx-browser--profile-dir
                 (egfx-browser--active-profile-dir)))
         (target (or url (and (derived-mode-p 'egfx-browser-mode)
                              (boundp 'egfx-browser--url)
                              egfx-browser--url)))
         (collected (egfx-browser--adblock-collect-rules pdir))
         (allow (egfx-browser--adblock-effective-allowlist pdir))
         (st (list :enabled (and egfx-browser-adblock-enabled t)
                   :rule-count (length (car collected))
                   :allowlist allow
                   :site-allowed (and target (egfx-browser--adblock-site-allowed-p target pdir) t))))
    (when (called-interactively-p 'any)
      (message "Adblock: %s (%d rules, %d allowlisted%s)"
               (if (plist-get st :enabled) "enabled" "disabled")
               (plist-get st :rule-count)
               (length allow)
               (if (plist-get st :site-allowed) ", paused on this site" "")))
    st))

(defun egfx-browser-adblock-toggle ()
  "Toggle global native content blocking (adblock) across all browser buffers."
  (interactive)
  (egfx-browser--prefs-ensure-hydrated)
  (let* ((next (not egfx-browser-adblock-enabled))
         (saved (egfx-browser--pref-set 'egfx-browser-adblock-enabled next)))
    (egfx-browser--adblock-apply-all)
    (when (fboundp 'egfx-browser--refresh-all-chrome)
      (egfx-browser--refresh-all-chrome))
    (when (called-interactively-p 'any)
      (message "egfx-browser content blocker: %s [%s]"
               (if next "enabled" "disabled")
               (if saved "saved" "session only")))
    next))

(defun egfx-browser--adblock-site-reset (url-or-host &optional profile-dir)
  "Remove persisted per-site adblock allowlist entry for URL-OR-HOST, if any.
Returns non-nil when an entry was removed."
  (when-let* ((h (egfx-browser--adblock-host-of url-or-host)))
    (let* ((pdir (expand-file-name (or profile-dir (egfx-browser--active-profile-dir))))
           (cur (egfx-browser--adblock-store-allowlist-get pdir))
           (matched (cl-find-if (lambda (d)
                                  (or (string= h d)
                                      (string-suffix-p (concat "." d) h)))
                                cur)))
      (when matched
        (egfx-browser--adblock-store-allowlist-set
         (cl-remove matched cur :test #'equal) pdir)
        (egfx-browser--adblock-apply-all)
        t))))

(defun egfx-browser--adblock-site-reset-domain (domain &optional profile-dir)
  "Remove all persisted adblock allowlist entries matching DOMAIN or subdomain.
Return the number of removed entries."
  (let* ((d (egfx-browser--store-host-of-url domain))
         (pdir (expand-file-name (or profile-dir (egfx-browser--active-profile-dir))))
         (cur (and d (egfx-browser--adblock-store-allowlist-get pdir)))
         (kept nil)
         (removed 0))
    (when cur
      (dolist (entry cur)
        (if (or (egfx-browser--store-domain-matches-p entry d)
                (egfx-browser--store-domain-matches-p d entry))
            (cl-incf removed)
          (push entry kept)))
      (when (> removed 0)
        (egfx-browser--adblock-store-allowlist-set (nreverse kept) pdir)
        (egfx-browser--adblock-apply-all)))
    removed))

(defun egfx-browser--adblock-allowlist-clear (&optional profile-dir)
  "Clear all persisted adblock allowlist entries for PROFILE-DIR.
Return the number of removed entries."
  (let* ((pdir (expand-file-name (or profile-dir (egfx-browser--active-profile-dir))))
         (cur (egfx-browser--adblock-store-allowlist-get pdir))
         (cnt (length cur)))
    (when (> cnt 0)
      (egfx-browser--adblock-store-allowlist-set nil pdir)
      (egfx-browser--adblock-apply-all))
    cnt))

(defun egfx-browser-adblock-toggle-site (&optional host)
  "Pause or resume content blocking for HOST (defaults to current page's host).
Returns non-nil when HOST is now allowlisted (paused), nil when blocking."
  (interactive)
  (let* ((in-browser (derived-mode-p 'egfx-browser-mode))
         (_ (when (and in-browser (boundp 'egfx-browser--private) egfx-browser--private)
              (user-error "Cannot save persistent site allowlist from an ephemeral private tab")))
         (pdir (if (and in-browser (boundp 'egfx-browser--profile-dir) egfx-browser--profile-dir)
                   egfx-browser--profile-dir
                 (egfx-browser--active-profile-dir)))
         (h (or (egfx-browser--adblock-host-of host)
                (and in-browser (boundp 'egfx-browser--url)
                     (egfx-browser--adblock-host-of egfx-browser--url)))))
    (unless h
      (user-error "No valid hostname to allowlist"))
    (let* ((cur (egfx-browser--adblock-store-allowlist-get pdir))
           (matched-stored
            (cl-find-if (lambda (d)
                          (or (string= h d)
                              (string-suffix-p (concat "." d) h)))
                        cur))
           (matched-global
            (and (not matched-stored)
                 (cl-find-if (lambda (d)
                               (let ((nd (egfx-browser--adblock-host-of d)))
                                 (and nd (or (string= h nd)
                                             (string-suffix-p (concat "." nd) h)))))
                             egfx-browser-adblock-allowlist))))
      (when matched-global
        (user-error "%s is allowlisted via `egfx-browser-adblock-allowlist' (%s)" h matched-global))
      (let* ((was-allowed (and matched-stored t))
             (target (or matched-stored h))
             (next (if was-allowed
                       (cl-remove target cur :test #'equal)
                     (cons h cur))))
        (egfx-browser--adblock-store-allowlist-set next pdir)
        (egfx-browser--adblock-apply-all)
        (when (fboundp 'egfx-browser--refresh-all-chrome)
          (egfx-browser--refresh-all-chrome))
        (when (and in-browser (called-interactively-p 'any))
          (egfx-browser-reload))
        (when (called-interactively-p 'any)
          (message "Content blocker %s on %s"
                   (if was-allowed "resumed" "paused") target))
        (not was-allowed)))))

(defun egfx-browser-adblock-import-file (file)
  "Import EasyList or hosts-format rules from FILE into the active profile.
Returns the count of active parsed blocking rules."
  (interactive (list (read-file-name "Import adblock filter list (.txt): " nil nil t)))
  (unless (file-readable-p file)
    (user-error "Cannot read filter file: %s" file))
  (let* ((pdir (if (and (derived-mode-p 'egfx-browser-mode)
                        (boundp 'egfx-browser--profile-dir)
                        egfx-browser--profile-dir)
                   egfx-browser--profile-dir
                 (egfx-browser--active-profile-dir)))
         (dest (egfx-browser--adblock-rules-file pdir)))
    (make-directory pdir t)
    (copy-file file dest t)
    (remhash (expand-file-name pdir) egfx-browser--adblock-json-cache)
    (egfx-browser--adblock-apply-all)
    (let ((cnt (length (car (egfx-browser--adblock-collect-rules pdir)))))
      (when (called-interactively-p 'any)
        (message "Imported filter list (%d active blocking rules)" cnt))
      cnt)))

;; ---------------------------------------------------------------------------
;; Clear Browsing Data & Site Cookies
;; ---------------------------------------------------------------------------

(defun egfx-browser--since-to-epoch (since)
  "Convert SINCE spec (`nil', `hour', `day', `week', or epoch) to Unix seconds."
  (cond
   ((null since) 0.0)
   ((eq since 'all) 0.0)
   ((eq since 'hour) (- (float-time) 3600.0))
   ((eq since 'day) (- (float-time) 86400.0))
   ((eq since 'week) (- (float-time) (* 7.0 86400.0)))
   ((numberp since) (max 0.0 (float since)))
   (t 0.0)))

(defun egfx-browser--since-to-days (since)
  "Convert SINCE spec to days for SQLite history clearing, or nil for all."
  (cond
   ((or (null since) (eq since 'all)) nil)
   ((eq since 'hour) (/ 1.0 24.0))
   ((eq since 'day) 1.0)
   ((eq since 'week) 7.0)
   ((and (numberp since) (> since 0.0))
    (max 0.0001 (/ (- (float-time) (float since)) 86400.0)))
   (t nil)))

(defun egfx-browser--same-dir-p (dir-a dir-b)
  "Return non-nil when DIR-A and DIR-B refer to the same directory."
  (and (stringp dir-a) (stringp dir-b)
       (not (string-empty-p dir-a))
       (not (string-empty-p dir-b))
       (let ((a (directory-file-name (expand-file-name dir-a)))
             (b (directory-file-name (expand-file-name dir-b))))
         (or (equal a b)
             (and (memq system-type '(windows-nt ms-dos cygwin))
                  (string-equal-ignore-case a b))
             (and (file-exists-p a)
                  (file-exists-p b)
                  (file-equal-p a b))))))

;; ---------------------------------------------------------------------------
;; Async Native Privacy Callbacks, Root Domain Helpers & Site Data Cleanup
;; ---------------------------------------------------------------------------

(defvar egfx-browser--next-privacy-req-id 0
  "Monotonic request counter for async native site-data and cookie queries.")

(defvar egfx-browser--site-data-callbacks (make-hash-table :test #'eql)
  "Map pending `clear-site-data' request IDs to completion callbacks `(OK ERR)'.")

(defvar egfx-browser--cookies-list-callbacks (make-hash-table :test #'eql)
  "Map pending `get-cookies' request IDs to completion callbacks `(OK JSON ERR)'.")

(defconst egfx-browser--multi-part-tlds
  '("co.uk" "org.uk" "ac.uk" "gov.uk"
    "com.cn" "net.cn" "org.cn" "gov.cn" "edu.cn"
    "com.hk" "org.hk" "edu.hk"
    "com.tw" "org.tw" "edu.tw"
    "co.jp" "ne.jp" "or.jp" "ac.jp"
    "com.au" "net.au" "org.au" "edu.au"
    "co.kr" "or.kr" "com.sg" "com.br" "co.in")
  "Common two-label public suffixes for root-domain extraction.")

(defun egfx-browser--privacy-root-domain (host-or-url)
  "Extract the registrable root domain from HOST-OR-URL, or nil."
  (when-let* ((h (egfx-browser--store-host-of-url host-or-url)))
    (cond
     ((or (string-match-p "\\`[0-9.]+\\'" h)
          (string-match-p ":" h)
          (not (string-match-p "\\." h)))
      h)
     (t
      (let* ((parts (split-string h "\\." t))
             (n (length parts)))
        (cond
         ((<= n 2) h)
         ((and (>= n 3)
               (member (concat (nth (- n 2) parts) "." (nth (- n 1) parts))
                       egfx-browser--multi-part-tlds))
          (mapconcat #'identity (last parts 3) "."))
         (t
          (mapconcat #'identity (last parts 2) "."))))))))

(defun egfx-browser--handle-site-data-cleared (ev)
  "Dispatch native `site-data-cleared' event EV to its waiting callback."
  (let* ((id (plist-get ev :id))
         (ok (and (plist-get ev :ok) t))
         (err (or (plist-get ev :error) ""))
         (cb (and (integerp id) (gethash id egfx-browser--site-data-callbacks))))
    (when (integerp id)
      (remhash id egfx-browser--site-data-callbacks))
    (when (functionp cb)
      (funcall cb ok err))))

(defun egfx-browser--handle-cookies-list (ev)
  "Dispatch native `cookies-list' event EV to its waiting callback."
  (let* ((id (plist-get ev :id))
         (ok (and (plist-get ev :ok) t))
         (json (or (plist-get ev :json) "[]"))
         (err (or (plist-get ev :error) ""))
         (cb (and (integerp id) (gethash id egfx-browser--cookies-list-callbacks))))
    (when (integerp id)
      (remhash id egfx-browser--cookies-list-callbacks))
    (when (functionp cb)
      (funcall cb ok json err))))

(defun egfx-browser--resolve-site-target (&optional target default-root)
  "Resolve TARGET (URL, origin, host, or nil for current page) to a site plist.
When DEFAULT-ROOT is non-nil and TARGET is omitted, `:domain' defaults to the
registrable root domain (e.g., `bilibili.com'); otherwise uses exact host."
  (let* ((raw (cond
               ((and (stringp target) (not (string-empty-p (string-trim target))))
                (string-trim target))
               ((and (derived-mode-p 'egfx-browser-mode)
                     (boundp 'egfx-browser--url)
                     (stringp egfx-browser--url))
                egfx-browser--url)
               (t nil)))
         (host (and raw (egfx-browser--store-host-of-url raw)))
         (dom (when host
                (if (and default-root (null target))
                    (egfx-browser--privacy-root-domain host)
                  host)))
         (origin (cond
                  ((and raw (string-match-p "\\`https?://" raw)
                        (fboundp 'egfx-browser--origin-of))
                   (egfx-browser--origin-of raw))
                  ((and (derived-mode-p 'egfx-browser-mode)
                        (boundp 'egfx-browser--url)
                        (stringp egfx-browser--url)
                        (string-match-p "\\`https?://" egfx-browser--url)
                        dom
                        (egfx-browser--store-domain-matches-p egfx-browser--url dom)
                        (fboundp 'egfx-browser--origin-of))
                   (egfx-browser--origin-of egfx-browser--url))
                  (dom (concat "https://" dom))
                  (t nil))))
    (when dom
      (list :domain dom :host host :origin origin))))

(defun egfx-browser--dispatch-clear-site-data (pdir private-buf origin domain csv &optional on-done)
  "Dispatch native `clear-site-data' for ORIGIN/DOMAIN across active views in PDIR.
When PRIVATE-BUF is non-nil, targets only that ephemeral tab.  Invokes ON-DONE
with `(OK ERR)' once all dispatched native requests settle.  Returns a plist
`(:status ok|failed|no-live-view :dispatched N :req-ids LIST)'."
  (let* ((targets nil)
         (tried nil)
         (req-ids nil))
    (if (and private-buf (buffer-live-p private-buf))
        (with-current-buffer private-buf
          (when (and (boundp 'egfx-browser--canvas) egfx-browser--canvas)
            (setq targets (list private-buf))))
      (let* ((cur (current-buffer))
             (all-bufs (and (fboundp 'egfx-browser--all-buffers)
                            (egfx-browser--all-buffers)))
             (ordered (if (memq cur all-bufs)
                          (cons cur (delq cur (copy-sequence all-bufs)))
                        all-bufs))
             (by-proxy (make-hash-table :test #'equal)))
        (dolist (b ordered)
          (when (buffer-live-p b)
            (with-current-buffer b
              (when (and (boundp 'egfx-browser--canvas) egfx-browser--canvas
                         (not (and (boundp 'egfx-browser--private) egfx-browser--private))
                         (egfx-browser--same-dir-p
                          (and (boundp 'egfx-browser--profile-dir) egfx-browser--profile-dir)
                          pdir))
                (let ((pkey (or (and (boundp 'egfx-browser--proxy) egfx-browser--proxy) "")))
                  (puthash pkey (append (gethash pkey by-proxy) (list b)) by-proxy))))))
        (maphash (lambda (_k blist) (push blist targets)) by-proxy)))
    (let* ((pending 0)
           (any-ok nil)
           (last-err "")
           (finished nil)
           (finish-once
            (lambda ()
              (unless finished
                (setq finished t)
                (when (functionp on-done)
                  (funcall on-done any-ok last-err))))))
      (cl-flet ((try-buf (b)
                  (with-current-buffer b
                    (let ((rid (cl-incf egfx-browser--next-privacy-req-id)))
                      (setq tried t)
                      (puthash rid
                               (lambda (ok err)
                                 (when ok (setq any-ok t))
                                 (when (and (not ok) (stringp err) (not (string-empty-p err)))
                                   (setq last-err err))
                                 (setq pending (1- pending))
                                 (when (<= pending 0)
                                   (funcall finish-once)))
                               egfx-browser--site-data-callbacks)
                      (if (egfx-browser--call egfx-browser--canvas
                                              'clear-site-data rid (or origin "") domain csv)
                          (progn
                            (setq pending (1+ pending))
                            (push rid req-ids)
                            t)
                        (remhash rid egfx-browser--site-data-callbacks)
                        nil)))))
        (if (and private-buf (buffer-live-p private-buf))
            (dolist (b targets) (try-buf b))
          (dolist (blist targets)
            (ignore (cl-some #'try-buf blist)))))
      (cond
       ((> pending 0)
        (let ((rids (copy-sequence req-ids)))
          (run-at-time 5.0 nil
                       (lambda ()
                         (unless finished
                           (dolist (r rids)
                             (remhash r egfx-browser--site-data-callbacks))
                           (unless any-ok
                             (setq last-err "Timed out waiting for native clear-site-data"))
                           (funcall finish-once)))))
        (list :status 'ok :dispatched pending :req-ids (nreverse req-ids)))
       (tried
        (funcall finish-once)
        (list :status 'failed :dispatched 0 :req-ids nil))
       (t
        (funcall finish-once)
        (list :status 'no-live-view :dispatched 0 :req-ids nil))))))

(defun egfx-browser--context-profile-info ()
  "Return `(PROFILE-NAME . PROFILE-DIR)' for the current tab or active profile."
  (if (and (derived-mode-p 'egfx-browser-mode)
           (boundp 'egfx-browser--profile-dir)
           egfx-browser--profile-dir)
      (cons (or (and (boundp 'egfx-browser--profile-name) egfx-browser--profile-name)
                "default")
            egfx-browser--profile-dir)
    (cons (egfx-browser--active-profile-name)
          (egfx-browser--active-profile-dir))))

(defun egfx-browser-clear-site-data (&optional target types)
  "Clear website data (cookies, cache, storage) for a single site TARGET.
Unlike `egfx-browser-clear-data' (which clears the entire active profile) and
`egfx-browser-forget-site' (which also removes browsing history and browser
overrides), this command clears only site-owned data for TARGET (defaults to
the current page's registrable root domain).  TYPES is `all' or a list from
`(cookies cache storage)'.  Returns a summary plist."
  (interactive
   (let* ((info (egfx-browser--context-profile-info))
          (pname (car info))
          (in-priv (and (derived-mode-p 'egfx-browser-mode)
                        (boundp 'egfx-browser--private)
                        egfx-browser--private))
          (def-pl (egfx-browser--resolve-site-target nil t))
          (def-dom (or (plist-get def-pl :domain) ""))
          (input (string-trim
                  (read-string
                   (if (string-empty-p def-dom)
                       "Clear site data for domain or URL: "
                     (format "Clear site data for domain [%s]: " def-dom))
                   nil nil def-dom))))
     (when (string-empty-p input)
       (user-error "Site domain cannot be empty"))
     (let ((resolved (egfx-browser--resolve-site-target input nil)))
       (unless resolved
         (user-error "Invalid domain or URL: %s" input))
       (unless (y-or-n-p
                (format "Clear cookies, cache, and storage for \"%s\" (%s)? "
                        (plist-get resolved :domain)
                        (if in-priv "this private tab"
                          (format "profile \"%s\"" pname))))
         (user-error "Clear site data canceled"))
       (list input 'all))))
  (let* ((resolved (egfx-browser--resolve-site-target target (null target)))
         (_ (unless resolved
              (user-error "No valid HTTP(S) site to clear")))
         (dom (plist-get resolved :domain))
         (orig (plist-get resolved :origin))
         (info (egfx-browser--context-profile-info))
         (pname (car info))
         (pdir (cdr info))
         (in-priv (and (null target)
                       (derived-mode-p 'egfx-browser-mode)
                       (boundp 'egfx-browser--private)
                       egfx-browser--private))
         (priv-buf (and in-priv (current-buffer)))
         (cur-buf (and (derived-mode-p 'egfx-browser-mode) (current-buffer)))
         (interactive-p (called-interactively-p 'any))
         (want-all (or (null types) (eq types 'all) (memq 'all (if (listp types) types nil))))
         (tlist (if want-all '(cookies cache storage)
                  (if (listp types) types (list types))))
         (csv (if want-all
                  "all"
                (mapconcat #'identity
                           (delq nil
                                 (list (and (memq 'cookies tlist) "cookies")
                                       (and (memq 'cache tlist) "cache")
                                       (and (memq 'storage tlist) "storage")))
                           ",")))
         (dispatch
          (egfx-browser--dispatch-clear-site-data
           pdir priv-buf orig dom (if (string-empty-p csv) "all" csv)
           (when interactive-p
             (lambda (ok err)
               (if ok
                   (progn
                     (message "Cleared site data for %s (%s)"
                              dom (if in-priv "private tab" (format "profile \"%s\"" pname)))
                     (when (and cur-buf (buffer-live-p cur-buf))
                       (with-current-buffer cur-buf
                         (when (and (boundp 'egfx-browser--url)
                                    (egfx-browser--store-domain-matches-p egfx-browser--url dom))
                           (egfx-browser-reload t)))))
                 (when (and (stringp err) (not (string-empty-p err)))
                   (message "WARNING: Failed to clear site data for %s: %s" dom err)))))))
         (status (plist-get dispatch :status)))
    (when interactive-p
      (pcase status
        ('failed
         (message "WARNING: Native clear-site-data failed for %s (run C-u M-x egfx-install-native if module is outdated)"
                  dom))
        ('no-live-view
         (message "Skipped native clear-site-data for %s (no open non-private tab in profile \"%s\")"
                  dom pname))))
    (list :domain dom
          :origin orig
          :profile pname
          :profile-directory pdir
          :types tlist
          :native-cleared (eq status 'ok)
          :native-status status)))

(defun egfx-browser-forget-site (&optional target)
  "Completely forget TARGET site/domain in the active profile.
Equivalent to Firefox's \"Forget About This Site\": clears website data
\(cookies including HttpOnly, cache, localStorage/IndexedDB/ServiceWorkers),
all browsing history for the domain and its subdomains, and all persisted
browser overrides (zoom, dark mode, custom font, permissions, adblock
allowlist).  TARGET defaults to the current page's registrable root domain.
Returns a summary plist."
  (interactive
   (let* ((info (egfx-browser--context-profile-info))
          (pname (car info))
          (def-pl (egfx-browser--resolve-site-target nil t))
          (def-dom (or (plist-get def-pl :domain) ""))
          (input (string-trim
                  (read-string
                   (if (string-empty-p def-dom)
                       "Forget site (domain or URL): "
                     (format "Forget site [%s]: " def-dom))
                   nil nil def-dom))))
     (when (string-empty-p input)
       (user-error "Forget site canceled"))
     (let ((resolved (egfx-browser--resolve-site-target input nil)))
       (unless resolved
         (user-error "Invalid domain or URL: %s" input))
       (unless (y-or-n-p
                (format "Forget \"%s\" in profile \"%s\" (cookies, cache, storage, history, site overrides)? "
                        (plist-get resolved :domain) pname))
         (user-error "Forget site canceled"))
       (list input))))
  (let* ((resolved (egfx-browser--resolve-site-target target (null target)))
         (_ (unless resolved
              (user-error "No valid HTTP(S) site to forget")))
         (dom (plist-get resolved :domain))
         (orig (plist-get resolved :origin))
         (info (egfx-browser--context-profile-info))
         (pname (car info))
         (pdir (cdr info))
         (cur-buf (and (derived-mode-p 'egfx-browser-mode) (current-buffer)))
         (interactive-p (called-interactively-p 'any))
         (egfx-browser--store-dir-override pdir)
         (hist-n (egfx-browser--store-history-delete-domain dom))
         (cleared-origins (egfx-browser--store-site-reset-domain dom))
         (ab-n (egfx-browser--adblock-site-reset-domain dom pdir))
         (ov-n (length cleared-origins)))
    (when (fboundp 'egfx-browser--history-refresh-buffer)
      (egfx-browser--history-refresh-buffer))
    ;; Live-sync zoom, dark mode, and fonts on open tabs matching DOMAIN.
    (when (fboundp 'egfx-browser--all-buffers)
      (dolist (b (egfx-browser--all-buffers))
        (when (and (buffer-live-p b)
                   (not (buffer-local-value 'egfx-browser--private b)))
          (let ((b-url (buffer-local-value 'egfx-browser--url b))
                (b-pdir (buffer-local-value 'egfx-browser--profile-dir b)))
            (when (and (egfx-browser--same-dir-p b-pdir pdir)
                       (egfx-browser--store-domain-matches-p b-url dom))
              (with-current-buffer b
                (when (and (boundp 'egfx-browser--zoom)
                           (> (abs (- (or egfx-browser--zoom 1.0) 1.0)) 0.01))
                  (setq egfx-browser--zoom 1.0)
                  (when egfx-browser--canvas
                    (egfx-browser--call egfx-browser--canvas 'set-zoom 1.0))))
              (when (and (fboundp 'egfx-browser--enhance-sync-origin)
                         (fboundp 'egfx-browser--origin-of))
                (when-let* ((bo (egfx-browser--origin-of b-url)))
                  (egfx-browser--enhance-sync-origin bo pdir nil t))))))))
    (dolist (co cleared-origins)
      (when (fboundp 'egfx-browser--enhance-sync-origin)
        (egfx-browser--enhance-sync-origin co pdir nil t)))
    (when (fboundp 'egfx-browser--refresh-all-chrome)
      (egfx-browser--refresh-all-chrome))
    (let* ((dispatch
            (egfx-browser--dispatch-clear-site-data
             pdir nil orig dom "all"
             (when interactive-p
               (lambda (ok err)
                 (if ok
                     (progn
                       (message "Forgot %s (history=%d overrides=%d adblock=%d native=ok)"
                                dom hist-n ov-n ab-n)
                       (when (and cur-buf (buffer-live-p cur-buf))
                         (with-current-buffer cur-buf
                           (when (and (not (and (boundp 'egfx-browser--private) egfx-browser--private))
                                      (boundp 'egfx-browser--url)
                                      (egfx-browser--store-domain-matches-p egfx-browser--url dom))
                             (egfx-browser-reload t)))))
                   (when (and (stringp err) (not (string-empty-p err)))
                     (message "Forgot SQLite data for %s (history=%d overrides=%d adblock=%d), WARNING: native clear-site-data failed: %s"
                              dom hist-n ov-n ab-n err)))))))
           (status (plist-get dispatch :status)))
      (when interactive-p
        (pcase status
          ('failed
           (message "Forgot SQLite data for %s (history=%d overrides=%d adblock=%d), WARNING: native clear-site-data FAILED (cookies/cache/storage not cleared)"
                    dom hist-n ov-n ab-n))
          ('no-live-view
           (message "Forgot SQLite data for %s (history=%d overrides=%d adblock=%d), native=skipped (no open non-private tab in profile \"%s\")"
                    dom hist-n ov-n ab-n pname))))
      (list :domain dom
            :origin orig
            :profile pname
            :profile-directory pdir
            :history hist-n
            :site-overrides ov-n
            :adblock ab-n
            :native-cleared (eq status 'ok)
            :native-status status))))

(defun egfx-browser-clear-data (&optional types since)
  "Clear browsing data TYPES from the active profile since SINCE.
TYPES is `all' or a list of symbols from `(history cookies cache storage
downloads permissions zoom site-prefs)'.  When TYPES is `all', also clears
persisted adblock site allowlist entries for the profile.  SINCE is
`nil'/`all' (everything), `hour', `day', `week', or a Unix epoch timestamp.
Returns a summary plist."
  (interactive
   (let* ((pname (car (egfx-browser--context-profile-info)))
          (scopes '("cookies+cache+storage" "cache" "cookies" "history"
                    "storage" "downloads" "permissions" "zoom" "site-prefs" "all"))
          (ranges '("last hour" "last 24 hours" "last 7 days" "all time"))
          (scope-tbl (lambda (str pred action)
                       (if (eq action 'metadata)
                           '(metadata (display-sort-function . identity)
                                      (cycle-sort-function . identity))
                         (complete-with-action action scopes str pred))))
          (range-tbl (lambda (str pred action)
                       (if (eq action 'metadata)
                           '(metadata (display-sort-function . identity)
                                      (cycle-sort-function . identity))
                         (complete-with-action action ranges str pred))))
          (scope (completing-read
                  (format "Clear profile \"%s\" data [cookies+cache+storage]: " pname)
                  scope-tbl nil t nil nil "cookies+cache+storage"))
          (range (completing-read
                  "Time range [last hour]: "
                  range-tbl nil t nil nil "last hour")))
     (when (or (string-empty-p scope) (string-empty-p range))
       (user-error "Clear browsing data canceled"))
     (unless (y-or-n-p (format "Clear %s in profile \"%s\" (%s)? " scope pname range))
       (user-error "Clear browsing data canceled"))
     (list (pcase scope
             ("all" 'all)
             ("cookies+cache+storage" '(cookies cache storage))
             (s (list (intern s))))
           (pcase range
             ("last hour" 'hour)
             ("last 24 hours" 'day)
             ("last 7 days" 'week)
             ("all time" nil)
             (_ (user-error "Unsupported time range: %S" range))))))
  (let* ((want-all (or (null types) (eq types 'all) (memq 'all (if (listp types) types nil))))
         (tlist (if want-all
                    '(history cookies cache storage downloads permissions zoom site-prefs)
                  (if (listp types) types (list types))))
         (pinfo (egfx-browser--context-profile-info))
         (pname (car pinfo))
         (pdir (cdr pinfo))
         (egfx-browser--store-dir-override pdir)
         (hist-n 0)
         (dl-n 0)
         (perm-n 0)
         (zoom-n 0)
         (sp-n 0)
         (ab-n 0)
         (native-cleared nil)
         (native-tried nil)
         (native-status 'not-requested))
    (when (memq 'history tlist)
      (setq hist-n (egfx-browser--store-history-clear (egfx-browser--since-to-days since)))
      (when (fboundp 'egfx-browser--history-refresh-buffer)
        (egfx-browser--history-refresh-buffer)))
    (when (memq 'downloads tlist)
      (setq dl-n (egfx-browser-download-clear)))
    (when (memq 'permissions tlist)
      (setq perm-n (egfx-browser--store-permissions-clear nil)))
    (when (memq 'zoom tlist)
      (setq zoom-n (egfx-browser--store-zoom-clear-all)))
    (when (memq 'site-prefs tlist)
      (setq sp-n (egfx-browser--store-site-pref-clear-keys '(dark-mode font-override)))
      (when (fboundp 'egfx-browser--enhance-sync-all)
        (egfx-browser--enhance-sync-all t t)))
    (when want-all
      (setq ab-n (egfx-browser--adblock-allowlist-clear pdir)))
    ;; Dispatch native OS WebView clear-data for cookies / cache / storage
    ;; across every distinct proxy partition active for this profile.
    (let ((native-parts
           (if want-all
               '("all")
             (delq nil
                   (list (and (memq 'cookies tlist) "cookies")
                         (and (memq 'cache tlist) "cache")
                         (and (memq 'storage tlist) "storage"))))))
      (when native-parts
        (let* ((csv (mapconcat #'identity native-parts ","))
               (epoch (egfx-browser--since-to-epoch since))
               (cur (current-buffer))
               (all-bufs (and (fboundp 'egfx-browser--all-buffers)
                              (egfx-browser--all-buffers)))
               (ordered (if (memq cur all-bufs)
                            (cons cur (delq cur (copy-sequence all-bufs)))
                          all-bufs))
               (cleared-proxies nil))
          (dolist (b ordered)
            (when (buffer-live-p b)
              (with-current-buffer b
                (when (and (boundp 'egfx-browser--canvas) egfx-browser--canvas
                           (not (and (boundp 'egfx-browser--private) egfx-browser--private))
                           (egfx-browser--same-dir-p
                            (and (boundp 'egfx-browser--profile-dir) egfx-browser--profile-dir)
                            pdir))
                  (let ((pkey (or (and (boundp 'egfx-browser--proxy) egfx-browser--proxy) "")))
                    (unless (member pkey cleared-proxies)
                      (setq native-tried t)
                      (when (egfx-browser--call egfx-browser--canvas 'clear-data csv epoch)
                        (setq native-cleared t)
                        (push pkey cleared-proxies))))))))
          (setq native-status (cond
                               (native-cleared 'ok)
                               (native-tried 'failed)
                               (t 'no-live-view))))))
    (let ((summary (list :profile pname
                         :profile-directory pdir
                         :history hist-n
                         :downloads dl-n
                         :permissions perm-n
                         :zoom zoom-n
                         :site-prefs sp-n
                         :adblock ab-n
                         :native-cleared (and native-cleared t)
                         :native-status native-status)))
      (when (called-interactively-p 'any)
        (pcase native-status
          ('failed
           (message "Cleared SQLite data for profile \"%s\" (history=%d downloads=%d perms=%d zoom=%d site-prefs=%d), WARNING: WebView clear-data FAILED (cookies/cache/storage not cleared)"
                    pname hist-n dl-n perm-n zoom-n sp-n))
          ('no-live-view
           (message "Cleared SQLite data for profile \"%s\" (history=%d downloads=%d perms=%d zoom=%d site-prefs=%d), native=skipped (no open non-private tab in this profile)"
                    pname hist-n dl-n perm-n zoom-n sp-n))
          ('ok
           (message "Cleared profile \"%s\" data (history=%d downloads=%d perms=%d zoom=%d site-prefs=%d native=ok)"
                    pname hist-n dl-n perm-n zoom-n sp-n))
          (_
           (message "Cleared profile \"%s\" data (history=%d downloads=%d perms=%d zoom=%d site-prefs=%d)"
                    pname hist-n dl-n perm-n zoom-n sp-n))))
      summary)))

(defun egfx-browser--format-native-cookie-row (c)
  "Format native cookie alist C into a readable summary string."
  (let* ((name (or (alist-get 'name c) ""))
         (dom (or (alist-get 'domain c) ""))
         (ho (eq (alist-get 'httpOnly c) t))
         (sec (eq (alist-get 'secure c) t))
         (sess (eq (alist-get 'session c) t))
         (vlen (or (alist-get 'valueLen c) 0))
         (flags (delq nil (list (and ho "HttpOnly")
                                (and sec "Secure")
                                (and sess "Session")))))
    (format "%s  (%s, %dB)%s"
            name dom vlen
            (if flags (format "  [%s]" (string-join flags ", ")) ""))))

(defun egfx-browser--site-cookies-open-buffer (url domain pname ls ss native-cookies js-pairs)
  "Populate and display `*egfx-browser-cookies*' for current site."
  (with-current-buffer (get-buffer-create "*egfx-browser-cookies*")
    (let ((inhibit-read-only t))
      (erase-buffer)
      (insert "egfx-browser Site Cookies & Storage\n")
      (insert "===================================\n")
      (insert (format "URL:            %s\n" url))
      (when (and (stringp domain) (not (string-empty-p domain)))
        (insert (format "Root domain:    %s\n" domain)))
      (insert (format "Profile:        %s\n" (or pname "default")))
      (insert (format "localStorage:   %s key(s)\n" (if (and (integerp ls) (>= ls 0)) ls "unavailable")))
      (insert (format "sessionStorage: %s key(s)\n\n" (if (and (integerp ss) (>= ss 0)) ss "unavailable")))
      (cond
       ((listp native-cookies)
        (let ((ho-n (cl-count-if (lambda (c) (eq (alist-get 'httpOnly c) t)) native-cookies)))
          (if (null native-cookies)
              (insert "(No cookies stored for this domain in the native cookie store)\n")
            (insert (format "Cookies (%d total, %d HttpOnly):\n" (length native-cookies) ho-n))
            (dolist (c native-cookies)
              (insert "  " (egfx-browser--format-native-cookie-row c) "\n")))))
       (t
        (if (null js-pairs)
            (insert "(No document.cookie entries visible to JavaScript; HttpOnly cookies are hidden)\n")
          (insert (format "Visible cookies (%d; HttpOnly hidden):\n" (length js-pairs)))
          (dolist (p js-pairs)
            (insert "  " p "\n")))))
      (insert "\nCommands:\n")
      (insert "  `M-x egfx-browser-clear-site-data' (`A x')  Clear cookies, cache, storage for this site\n")
      (insert "  `M-x egfx-browser-forget-site'     (`A D')  Forget this domain (data + history + overrides)\n")
      (insert "  `M-x egfx-browser-clear-data'      (`A X')  Clear browsing data for entire active profile\n"))
    (special-mode)
    (goto-char (point-min))
    (egfx-browser--display-panel-buffer (current-buffer))))

(defun egfx-browser-site-cookies (&optional full-buffer)
  "Inspect cookies (including HttpOnly when supported) and Web Storage counts.
When called interactively on a GUI frame with `egfx-browser-panel-style' set
to `popup' and without prefix argument FULL-BUFFER, opens a centered floating
inspector card (press `c' to clear this site's data, `F' to forget this site,
`X' to clear the active profile, or `E' for `*egfx-browser-cookies*')."
  (interactive "P")
  (egfx-browser--ensure-buffer)
  (let* ((buf (current-buffer))
         (url (or egfx-browser--url ""))
         (dom (or (egfx-browser--privacy-root-domain url) ""))
         (in-priv (and (boundp 'egfx-browser--private) egfx-browser--private))
         (pname (if in-priv "private (ephemeral)"
                  (or (and (boundp 'egfx-browser--profile-name) egfx-browser--profile-name)
                      "default")))
         (use-popup (and (not full-buffer)
                         (called-interactively-p 'any)
                         (display-graphic-p)
                         (eq egfx-browser-panel-style 'popup)))
         (js-done nil)
         (native-done nil)
         (native-timer nil)
         (ls -1)
         (ss -1)
         (js-pairs nil)
         (native-cookies :unavailable)
         (rendered-count 0)
         (popup-was-live nil)
         (do-render
          (lambda ()
            (when js-done
              (let* ((has-native (listp native-cookies))
                     (total-n (if has-native (length native-cookies) (length js-pairs)))
                     (ho-n (if has-native
                               (cl-count-if (lambda (c) (eq (alist-get 'httpOnly c) t))
                                            native-cookies)
                             0))
                     (subtitle
                      (if has-native
                          (format "%d cookie%s (%d HttpOnly) · %s"
                                  total-n (if (= total-n 1) "" "s") ho-n pname)
                        (format "%d visible cookie%s · %s"
                                total-n (if (= total-n 1) "" "s") pname)))
                     (cookie-rows
                      (cond
                       (has-native
                        (if (null native-cookies)
                            (list "(No cookies stored for this domain)")
                          (let* ((limit 10)
                                 (shown (if (> (length native-cookies) limit)
                                            (cl-subseq native-cookies 0 limit)
                                          native-cookies))
                                 (rows (mapcar #'egfx-browser--format-native-cookie-row shown)))
                            (if (> (length native-cookies) limit)
                                (append rows (list (format "… +%d more (press E for full list)"
                                                           (- (length native-cookies) limit))))
                              rows))))
                       ((null js-pairs)
                        (list "(No document.cookie visible to JS; HttpOnly cookies are hidden)"))
                       (t js-pairs))))
                (when (or (= rendered-count 0)
                          (not use-popup)
                          (not popup-was-live)
                          (and (fboundp 'egfx-browser--info-card-live-p)
                               (egfx-browser--info-card-live-p)))
                  (setq rendered-count (1+ rendered-count))
                  (if use-popup
                      (progn
                        (egfx-browser--popup-show-info-card
                         :title "Site Cookies & Storage"
                         :subtitle subtitle
                         :sections
                         (list (cons "Site & Storage"
                                     (delq nil
                                           (list (cons "URL" url)
                                                 (unless (string-empty-p dom)
                                                   (cons "Root domain" dom))
                                                 (list "localStorage"
                                                       (if (and (integerp ls) (>= ls 0))
                                                           (format "%d key(s)" ls) "unavailable")
                                                       (if (and (integerp ls) (> ls 0)) :accent :dim))
                                                 (list "sessionStorage"
                                                       (if (and (integerp ss) (>= ss 0))
                                                           (format "%d key(s)" ss) "unavailable")
                                                       (if (and (integerp ss) (> ss 0)) :accent :dim)))))
                               (cons (if has-native
                                         (format "Cookies (%d total, %d HttpOnly)" total-n ho-n)
                                       (format "Visible Cookies (%d)" total-n))
                                     cookie-rows))
                         :actions
                         (list (list "c" "Clear Site Data"
                                     (lambda ()
                                       (egfx-browser--info-card-close)
                                       (when (buffer-live-p buf)
                                         (with-current-buffer buf
                                           (call-interactively #'egfx-browser-clear-site-data)))))
                               (list "F" "Forget Site"
                                     (lambda ()
                                       (egfx-browser--info-card-close)
                                       (when (buffer-live-p buf)
                                         (with-current-buffer buf
                                           (call-interactively #'egfx-browser-forget-site)))))
                               (list "X" "Clear Profile Data"
                                     (lambda ()
                                       (egfx-browser--info-card-close)
                                       (if (buffer-live-p buf)
                                           (with-current-buffer buf
                                             (call-interactively #'egfx-browser-clear-data))
                                         (call-interactively #'egfx-browser-clear-data)))))
                         :buffer-fn
                         (lambda ()
                           (egfx-browser--site-cookies-open-buffer
                            url dom pname ls ss native-cookies js-pairs)))
                        (when (and (fboundp 'egfx-browser--info-card-live-p)
                                   (egfx-browser--info-card-live-p))
                          (setq popup-was-live t)))
                    (egfx-browser--site-cookies-open-buffer
                     url dom pname ls ss native-cookies js-pairs))))))))
    ;; 1. Query native OS cookie store (captures HttpOnly cookies) when supported.
    (if (and (boundp 'egfx-browser--canvas) egfx-browser--canvas
             (not (string-empty-p dom)))
        (let ((rid (cl-incf egfx-browser--next-privacy-req-id)))
          (puthash rid
                   (lambda (ok json _err)
                     (when (timerp native-timer)
                       (cancel-timer native-timer)
                       (setq native-timer nil))
                     (when (and ok (stringp json))
                       (let ((vec (ignore-errors
                                    (json-parse-string json
                                                       :object-type 'alist
                                                       :array-type 'list
                                                       :false-object :false))))
                         (when (listp vec)
                           (setq native-cookies vec))))
                     (setq native-done t)
                     (when (and js-done (listp native-cookies))
                       (funcall do-render)))
                   egfx-browser--cookies-list-callbacks)
          (if (egfx-browser--call egfx-browser--canvas 'get-cookies rid dom)
              (setq native-timer
                    (run-at-time 2.0 nil
                                 (lambda ()
                                   (setq native-timer nil)
                                   (unless native-done
                                     (remhash rid egfx-browser--cookies-list-callbacks)
                                     (setq native-done t)))))
            (remhash rid egfx-browser--cookies-list-callbacks)
            (setq native-done t)))
      (setq native-done t))
    ;; 2. Query JS Web Storage counts (and document.cookie fallback).
    (egfx-browser-eval-js
     "(function(){var c=document.cookie||'';var ls=-1,ss=-1;try{ls=localStorage.length;}catch(e){}try{ss=sessionStorage.length;}catch(e){}return JSON.stringify({cookie:c,localStorage:ls,sessionStorage:ss});})()"
     (lambda (ok val)
       (let* ((parsed (and ok (stringp val)
                           (ignore-errors (json-parse-string val :object-type 'alist))))
              (raw-c (or (alist-get 'cookie parsed) "")))
         (setq ls (or (alist-get 'localStorage parsed) -1)
               ss (or (alist-get 'sessionStorage parsed) -1)
               js-pairs (if (string-empty-p raw-c) nil (split-string raw-c ";[ \t]*" t))
               js-done t))
       (funcall do-render)))))

;; ---------------------------------------------------------------------------
;; User-Agent & Proxy Switching
;; ---------------------------------------------------------------------------

(defun egfx-browser-set-user-agent (user-agent &optional global)
  "Set USER-AGENT for the current `egfx-browser' buffer (nil/\"default\" resets).
With prefix argument GLOBAL, also update `egfx-browser-user-agent' and apply
to all live browser buffers."
  (interactive
   (let* ((names (mapcar #'car egfx-browser-user-agent-presets))
          (pick (completing-read "User-Agent preset or custom string: "
                                 names nil nil nil nil "default"))
          (entry (assoc pick egfx-browser-user-agent-presets))
          (ua (if entry (cdr entry)
                (unless (string-empty-p (string-trim pick)) (string-trim pick)))))
     (list ua current-prefix-arg)))
  (unless global
    (egfx-browser--ensure-buffer))
  (let* ((norm (cond
                ((null user-agent) nil)
                ((assoc user-agent egfx-browser-user-agent-presets)
                 (cdr (assoc user-agent egfx-browser-user-agent-presets)))
                ((and (stringp user-agent) (not (string-empty-p (string-trim user-agent))))
                 (string-trim user-agent))
                (t nil)))
         (saved nil))
    (when global
      (setq saved (egfx-browser--pref-set 'egfx-browser-user-agent norm))
      (when (fboundp 'egfx-browser--all-buffers)
        (dolist (b (egfx-browser--all-buffers))
          (when (buffer-live-p b)
            (with-current-buffer b
              (setq egfx-browser--user-agent norm)
              (when (and (boundp 'egfx-browser--canvas) egfx-browser--canvas)
                (egfx-browser--call egfx-browser--canvas 'set-user-agent norm)))))))
    (when (derived-mode-p 'egfx-browser-mode)
      (setq egfx-browser--user-agent norm)
      (when (and (boundp 'egfx-browser--canvas) egfx-browser--canvas)
        (egfx-browser--call egfx-browser--canvas 'set-user-agent norm))
      (when (called-interactively-p 'any)
        (egfx-browser-reload t)))
    (when (called-interactively-p 'any)
      (message "User-Agent %s: %s"
               (if global
                   (format "(global, %s)" (if saved "saved" "session only"))
                 "(this tab)")
               (or norm "engine default")))
    norm))

(defun egfx-browser-set-proxy (proxy)
  "Configure `egfx-browser-proxy' to PROXY for new browser views.
Accepts nil/\"default\"/\"\" (OS default), \"direct\", or an HTTP/HTTPS/SOCKS5
proxy URL (e.g., \"http://127.0.0.1:7890\" or \"socks5://127.0.0.1:1080\")."
  (interactive
   (progn
     (egfx-browser--prefs-ensure-hydrated)
     (list (read-string
            (format "Proxy URL (empty=system default, \"direct\", http://..., socks5://...) [current: %s]: "
                    (or egfx-browser-proxy "system default"))))))
  (let* ((norm (let ((s (string-trim (or proxy ""))))
                 (cond
                  ((or (string-empty-p s) (string= (downcase s) "default") (string= (downcase s) "system"))
                   nil)
                  ((string= (downcase s) "direct") "direct")
                  ((string-match-p "\\`\\(?:https?\\|socks5h?\\)://[^ \t\n]+\\'" s) s)
                  (t (user-error "Invalid proxy %S (expected \"direct\", http://host:port, or socks5://host:port)" proxy)))))
         (saved (egfx-browser--pref-set 'egfx-browser-proxy norm)))
    (when (called-interactively-p 'any)
      (message "egfx-browser proxy set to %s (applies to new or reopened tabs; %s)"
               (or norm "system default")
               (if saved "saved" "session only")))
    norm))

(provide 'egfx-browser-privacy)
;;; egfx-browser-privacy.el ends here
