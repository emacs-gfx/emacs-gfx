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

(defvar egfx-default-backend)
(defvar egfx-browser-profile-directory)
(defvar egfx-browser-download-directory)
(defvar egfx-browser--url)
(defvar egfx-browser--canvas)
(defvar egfx-browser--private)
(defvar egfx-browser--profile-name)
(defvar egfx-browser--profile-dir)
(defvar egfx-browser--proxy)
(defvar egfx-browser--user-agent)
(defvar egfx-browser--zoom)
(defvar egfx-browser--active-session-id nil)
(defvar egfx-browser--space-baseline-profile nil)
(defvar egfx-browser-download-directory)

(declare-function egfx-browser-session-switch "egfx-browser-session" (&optional session-id))

(declare-function egfx-browser--ensure-buffer "egfx-browser-app" ())
(declare-function egfx-browser--all-buffers "egfx-browser-app" ())
(declare-function egfx-browser--refresh-all-chrome "egfx-browser-app" ())
(declare-function egfx-browser--origin-of "egfx-browser-app" (url))
(declare-function egfx-browser--notify "egfx-browser-app" (fmt &rest args))
(declare-function egfx-browser--open-with-options "egfx-browser-app"
                  (url-or-query &rest opts))
(declare-function egfx-browser-eval-js "egfx-browser-app" (script &optional callback))
(declare-function egfx-browser-reload "egfx-browser-app" (&optional ignore-cache))
(declare-function egfx-browser-state "egfx-browser-app" (&optional buffer))
(declare-function egfx-browser--enhance-sync-all "egfx-browser-enhance" (&optional apply-live force))
(declare-function egfx-browser--enhance-sync-origin "egfx-browser-enhance"
                  (origin profile-dir &optional skip-buffer force))
(declare-function egfx-browser--store-record-forget-tombstone "egfx-browser-store" (domain))
(declare-function egfx-browser--sync-schedule-debounced "egfx-browser-sync" (&optional delay))
(declare-function egfx-browser--history-refresh-buffer "egfx-browser-library" ())
(declare-function egfx-browser--client-remote-entry-for "egfx-browser-client"
                  (&optional profile session-id))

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

(defcustom egfx-browser-site-rules nil
  "Declarative per-site policy alist `(DOMAIN-OR-HOST . PLIST)'.
Each DOMAIN-OR-HOST matches the exact hostname and its subdomains (for
example, `\"gemini.google.com\"' or `\"figma.com\"').  Supported PLIST keys:
  `:user-agent'   Preset name (such as `\"firefox-desktop\"' or
                  `\"chrome-desktop\"') or a full User-Agent string
  `:passthrough'  Non-nil to enter raw-key `PASS' mode automatically on visit
Interactive per-origin overrides saved in SQLite `site_prefs' take precedence
over `egfx-browser-site-rules', and manual per-tab overrides take precedence
over both."
  :type '(alist :key-type (string :tag "Domain or hostname")
                :value-type (plist :options ((:user-agent (choice string symbol))
                                             (:passthrough boolean))))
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
  "Return the normalized active profile name.
When `egfx-browser-active-profile' is \"default\" and this Emacs session is
attached to a federated remote session (`remote:<slug>'), automatically
returns that remote session's isolated profile (`remote-<slug>') so newly
opened tabs share the remote session's WebView data store and tunnel."
  (let ((explicit (if (and (stringp egfx-browser-active-profile)
                           (not (string-empty-p (string-trim egfx-browser-active-profile))))
                      (string-trim egfx-browser-active-profile)
                    "default")))
    (if (not (string= explicit "default"))
        explicit
      (let* ((sid (and (boundp 'egfx-browser--active-session-id)
                       (stringp egfx-browser--active-session-id)
                       egfx-browser--active-session-id))
             (rem-prof
              (and sid
                   (or (when (fboundp 'egfx-browser--client-remote-entry-for)
                         (alist-get 'profile
                                    (egfx-browser--client-remote-entry-for nil sid)))
                       (when (string-prefix-p "remote:" sid)
                         (let ((cand (concat "remote-" (substring sid 7))))
                           (and (egfx-browser--profile-valid-name-p cand)
                                cand)))))))
        (if (and (stringp rem-prof) (not (string-empty-p rem-prof)))
            rem-prof
          "default")))))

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
New tabs, bookmarks, history, and sessions will use profile NAME.  When
currently attached to a federated `remote:*' workspace and switching to a
local profile such as \"default\", automatically returns the active Space to
\"default\" so new tabs are not routed back into the remote session's isolated
profile."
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
    (let* ((prev-sid (and (boundp 'egfx-browser--active-session-id)
                          (stringp egfx-browser--active-session-id)
                          egfx-browser--active-session-id))
           (prev-remote-p (and prev-sid (egfx-browser--store-remote-session-p prev-sid)))
           (prev-rem-prof
            (and prev-remote-p
                 (let ((egfx-browser-active-profile "default"))
                   (egfx-browser--active-profile-name))))
           (exited-remote nil))
      (when egfx-browser--space-baseline-profile
        (setq egfx-browser--space-baseline-profile pname))
      (when (and prev-remote-p (not (equal pname prev-rem-prof)))
        (setq exited-remote prev-sid)
        (if (fboundp 'egfx-browser-session-switch)
            (egfx-browser-session-switch "default")
          (setq egfx-browser--active-session-id "default")))
      (let* ((saved (egfx-browser--pref-set 'egfx-browser-active-profile pname))
             (cur-sid (and (boundp 'egfx-browser--active-session-id)
                           (stringp egfx-browser--active-session-id)
                           egfx-browser--active-session-id)))
        (when (and cur-sid
                   (not (egfx-browser--store-remote-session-p cur-sid))
                   (fboundp 'egfx-browser--store-v4-ensure-session)
                   (fboundp 'egfx-browser--store-space-configure))
          (let* ((meta (ignore-errors (egfx-browser--store-v4-ensure-session cur-sid)))
                 (bound-prof (string-trim (or (plist-get meta :profile) ""))))
            (when (and (not (string-empty-p bound-prof))
                       (not (equal bound-prof pname)))
              (ignore-errors
                (egfx-browser--store-space-configure
                 cur-sid :profile (if (string= pname "default") "" pname))))))
        (let* ((eff (egfx-browser--active-profile-name))
               (dir (egfx-browser--profile-dir-for eff)))
          (unless (string= eff "default")
            (make-directory dir t))
          (when (fboundp 'egfx-browser--refresh-all-chrome)
            (egfx-browser--refresh-all-chrome))
          (when (called-interactively-p 'any)
            (message "Active browser profile: %s (%s) [%s%s]"
                     eff dir
                     (if saved "saved" "session only")
                     (if exited-remote
                         (format "; exited Space %s -> default" exited-remote)
                       "")))
          eff)))))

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
    (egfx-browser--store-record-forget-tombstone dom)
    (when (fboundp 'egfx-browser--sync-schedule-debounced)
      (egfx-browser--sync-schedule-debounced 4.0))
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
      (insert "  `M-x egfx-browser-export-cookies'  (`A E')  Export cookies / storageState.json for AI browsers\n")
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
                         (list (list "e" "Export Cookies"
                                     (lambda ()
                                       (egfx-browser--info-card-close)
                                       (when (buffer-live-p buf)
                                         (with-current-buffer buf
                                           (call-interactively #'egfx-browser-export-cookies)))))
                               (list "c" "Clear Site Data"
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
;; Cookie Export (Playwright storageState.json, Cookie JSON & Netscape)
;; ---------------------------------------------------------------------------

(defvar egfx-browser--export-cookies-test-hook nil
  "Optional test hook `(FN TARGET-DOMAIN BUFFER)' returning mock cookie alists.")

(defun egfx-browser--cookie-normalize-samesite (val &optional default-val)
  "Normalize SameSite string VAL to `Strict', `Lax', `None', or DEFAULT-VAL."
  (let ((s (downcase (string-trim (if (stringp val) val "")))))
    (cond
     ((member s '("strict" "2")) "Strict")
     ((member s '("lax" "1")) "Lax")
     ((member s '("none" "no_restriction" "0")) "None")
     (t (or default-val "")))))

(defun egfx-browser--cookie-normalize-domain-filters (domains)
  "Normalize DOMAINS (string, list, symbol `all', or nil) into lowercase hosts.
Returns `all' for `all'/`\"all\"'/`\"*\"', nil when empty, or a list of hosts."
  (cond
   ((or (eq domains 'all)
        (and (stringp domains)
             (member (downcase (string-trim domains)) '("all" "*"))))
    'all)
   ((null domains) nil)
   (t
    (let ((raw (cond
                ((stringp domains) (split-string domains "[,; \t\n]+" t))
                ((listp domains) domains)
                (t nil)))
          (out nil))
      (dolist (d raw)
        (when (stringp d)
          (let* ((s (downcase (string-trim d)))
                 (s (if (string-match-p "\\`https?://" s)
                        (or (egfx-browser--store-host-of-url s) s)
                      s))
                 (s (if (string-prefix-p "." s) (substring s 1) s)))
            (unless (string-empty-p s)
              (cl-pushnew s out :test #'equal)))))
      (nreverse out)))))

(defun egfx-browser--cookie-domain-matches-filters-p (cookie-domain filters)
  "Return non-nil when COOKIE-DOMAIN matches FILTERS (`all', nil, or host list)."
  (if (or (null filters) (eq filters 'all))
      t
    (let* ((cd (downcase (string-trim (or cookie-domain ""))))
           (cd-bare (if (string-prefix-p "." cd) (substring cd 1) cd)))
      (and (not (string-empty-p cd-bare))
           (cl-some (lambda (flt)
                      (or (string= cd-bare flt)
                          (string-suffix-p (concat "." flt) cd-bare)
                          (string-suffix-p (concat "." cd-bare) flt)))
                    filters)))))

(defun egfx-browser--cookies-canonicalize (raw-cookies)
  "Normalize native exported RAW-COOKIES into canonical cookie alists."
  (let ((out nil))
    (dolist (c raw-cookies)
      (when (listp c)
        (let* ((nm (alist-get 'name c))
               (vl (or (alist-get 'value c) ""))
               (dm (alist-get 'domain c))
               (pt (alist-get 'path c))
               (exp (alist-get 'expires c))
               (sec (eq (alist-get 'secure c) t))
               (ho (eq (alist-get 'httpOnly c) t))
               (sess (or (eq (alist-get 'session c) t)
                         (not (and (numberp exp) (> exp 0)))))
               (ss (egfx-browser--cookie-normalize-samesite (alist-get 'sameSite c) "")))
          (when (and (stringp nm) (not (string-empty-p nm))
                     (stringp dm) (not (string-empty-p dm)))
            (push `((name . ,nm)
                    (value . ,(if (stringp vl) vl (format "%s" vl)))
                    (domain . ,dm)
                    (path . ,(if (and (stringp pt) (not (string-empty-p pt))) pt "/"))
                    (expires . ,(if (and (not sess) (numberp exp) (> exp 0))
                                    (truncate exp)
                                  0))
                    (secure . ,sec)
                    (httpOnly . ,ho)
                    (session . ,sess)
                    (sameSite . ,ss))
                  out)))))
    (nreverse out)))

(defun egfx-browser--json-pretty-encode (obj)
  "Serialize OBJ with `json-serialize' and return pretty-printed UTF-8 JSON."
  (let ((compact (decode-coding-string (json-serialize obj) 'utf-8)))
    (with-temp-buffer
      (insert compact)
      (json-pretty-print-buffer)
      (unless (eq (char-before) ?\n)
        (insert "\n"))
      (buffer-string))))

(defun egfx-browser--cookies-serialize-storage-state (cookies &optional origins)
  "Serialize COOKIES and optional ORIGINS into Playwright `storageState.json'."
  (let ((ck-vec
         (vconcat
          (mapcar
           (lambda (c)
             (let* ((sec (eq (alist-get 'secure c) t))
                    (ho (eq (alist-get 'httpOnly c) t))
                    (sess (eq (alist-get 'session c) t))
                    (exp (or (alist-get 'expires c) 0))
                    (raw-ss (egfx-browser--cookie-normalize-samesite
                             (alist-get 'sameSite c) "Lax"))
                    ;; Playwright rejects SameSite=None unless Secure is true.
                    (ss (if (and (string= raw-ss "None") (not sec)) "Lax" raw-ss)))
               `((name . ,(or (alist-get 'name c) ""))
                 (value . ,(or (alist-get 'value c) ""))
                 (domain . ,(or (alist-get 'domain c) ""))
                 (path . ,(or (alist-get 'path c) "/"))
                 (expires . ,(if (or sess (not (numberp exp)) (<= exp 0))
                                 -1
                               (truncate exp)))
                 (httpOnly . ,(if ho t :false))
                 (secure . ,(if sec t :false))
                 (sameSite . ,ss))))
           cookies)))
        (orig-vec
         (vconcat
          (delq nil
                (mapcar
                 (lambda (o)
                   (let ((orig (alist-get 'origin o))
                         (ls (alist-get 'localStorage o)))
                     (when (and (stringp orig) (not (string-empty-p orig)))
                       `((origin . ,orig)
                         (localStorage
                          . ,(vconcat
                              (mapcar
                               (lambda (kv)
                                 `((name . ,(or (alist-get 'name kv) ""))
                                   (value . ,(or (alist-get 'value kv) ""))))
                               (if (vectorp ls) (append ls nil) ls))))))))
                 origins)))))
    (egfx-browser--json-pretty-encode
     `((cookies . ,ck-vec)
       (origins . ,orig-vec)))))

(defun egfx-browser--cookies-serialize-json (cookies)
  "Serialize COOKIES into a standard Cookie JSON array (CDP / Puppeteer)."
  (let ((ck-vec
         (vconcat
          (mapcar
           (lambda (c)
             (let* ((sec (eq (alist-get 'secure c) t))
                    (ho (eq (alist-get 'httpOnly c) t))
                    (sess (eq (alist-get 'session c) t))
                    (exp (or (alist-get 'expires c) 0))
                    (ss (egfx-browser--cookie-normalize-samesite
                         (alist-get 'sameSite c) "Lax")))
               `((name . ,(or (alist-get 'name c) ""))
                 (value . ,(or (alist-get 'value c) ""))
                 (domain . ,(or (alist-get 'domain c) ""))
                 (path . ,(or (alist-get 'path c) "/"))
                 (expires . ,(if (or sess (not (numberp exp)) (<= exp 0))
                                 0
                               (truncate exp)))
                 (httpOnly . ,(if ho t :false))
                 (secure . ,(if sec t :false))
                 (sameSite . ,ss))))
           cookies))))
    (egfx-browser--json-pretty-encode ck-vec)))

(defun egfx-browser--cookie-netscape-clean (s)
  "Strip tabs and line breaks from Netscape `cookies.txt' field S."
  (replace-regexp-in-string "[\t\r\n]" "" (or s "")))

(defun egfx-browser--cookies-serialize-netscape (cookies)
  "Serialize COOKIES into Netscape `cookies.txt' format (with `#HttpOnly_')."
  (let ((lines (list ""
                     "# Exported by egfx-browser"
                     "# Netscape HTTP Cookie File")))
    (dolist (c cookies)
      (let* ((dom (egfx-browser--cookie-netscape-clean (alist-get 'domain c)))
             (ho (eq (alist-get 'httpOnly c) t))
             (sub (if (string-prefix-p "." dom) "TRUE" "FALSE"))
             (dom-col (if ho (concat "#HttpOnly_" dom) dom))
             (path (egfx-browser--cookie-netscape-clean (or (alist-get 'path c) "/")))
             (sec (if (eq (alist-get 'secure c) t) "TRUE" "FALSE"))
             (sess (eq (alist-get 'session c) t))
             (exp (or (alist-get 'expires c) 0))
             (exp-col (if (or sess (not (numberp exp)) (<= exp 0))
                          "0"
                        (format "%d" (truncate exp))))
             (name (egfx-browser--cookie-netscape-clean (alist-get 'name c)))
             (val (egfx-browser--cookie-netscape-clean (alist-get 'value c))))
        (push (mapconcat #'identity
                         (list dom-col sub (if (string-empty-p path) "/" path)
                               sec exp-col name val)
                         "\t")
              lines)))
    (concat (mapconcat #'identity (nreverse lines) "\n") "\n")))

(defun egfx-browser--cookies-normalize-format (format)
  "Normalize cookie export FORMAT into `storage-state', `json', or `netscape'."
  (let ((f (cond
            ((null format) 'storage-state)
            ((symbolp format) format)
            ((stringp format) (intern (downcase (string-trim format))))
            (t 'storage-state))))
    (pcase f
      ((or 'storage-state 'storage_state 'playwright 'storagestate) 'storage-state)
      ((or 'json 'json-array 'cdp) 'json)
      ((or 'netscape 'cookies.txt 'txt) 'netscape)
      (_ (user-error "Unsupported cookie export format: %S (expected storage-state, json, or netscape)"
                     format)))))

(defun egfx-browser--cookies-serialize (cookies format &optional origins)
  "Serialize COOKIES (and optional ORIGINS) in FORMAT."
  (pcase (egfx-browser--cookies-normalize-format format)
    ('storage-state (egfx-browser--cookies-serialize-storage-state cookies origins))
    ('json (egfx-browser--cookies-serialize-json cookies))
    ('netscape (egfx-browser--cookies-serialize-netscape cookies))))

(defun egfx-browser--write-secret-file (file content)
  "Write sensitive CONTENT to FILE with owner-only `0600' permissions."
  (let* ((dest (expand-file-name file))
         (dir (file-name-directory dest)))
    (when (and dir (not (file-directory-p dir)))
      (make-directory dir t))
    (let ((coding-system-for-write 'utf-8-unix))
      (with-file-modes #o600
        (with-temp-file dest
          (insert content))))
    (ignore-errors (set-file-modes dest #o600))
    dest))

(defun egfx-browser--capture-origin-local-storage (buffer callback)
  "Asynchronously capture `localStorage' entries for BUFFER's current origin.
Calls `(funcall CALLBACK ENTRY)' with `((origin . O) (localStorage . LIST))',
or nil when unavailable or empty."
  (if (or (and (boundp 'egfx-default-backend) (eq egfx-default-backend 'mock))
          (not (and (buffer-live-p buffer)
                    (with-current-buffer buffer
                      (and (derived-mode-p 'egfx-browser-mode)
                           (boundp 'egfx-browser--canvas)
                           egfx-browser--canvas
                           (boundp 'egfx-browser--url)
                           (stringp egfx-browser--url)
                           (string-match-p "\\`https?://" egfx-browser--url))))))
      (funcall callback nil)
    (with-current-buffer buffer
      (let* ((done nil)
             (tm (run-at-time 2.0 nil
                              (lambda ()
                                (unless done
                                  (setq done t)
                                  (funcall callback nil))))))
        (egfx-browser-eval-js
         "(function(){try{if(!location||!/^https?:$/i.test(location.protocol))return \"\";var out=[];for(var i=0;i<localStorage.length;i++){var k=localStorage.key(i);if(k!==null)out.push({name:k,value:String(localStorage.getItem(k)||\"\")});}return JSON.stringify({origin:location.origin,localStorage:out});}catch(e){return \"\";}})()"
         (lambda (ok val)
           (unless done
             (setq done t)
             (when (timerp tm) (cancel-timer tm))
             (let ((entry (and ok (stringp val) (not (string-empty-p val))
                               (ignore-errors
                                 (json-parse-string val
                                                    :object-type 'alist
                                                    :array-type 'list)))))
               (if (and (listp entry)
                        (stringp (alist-get 'origin entry))
                        (listp (alist-get 'localStorage entry))
                        (> (length (alist-get 'localStorage entry)) 0))
                   (funcall callback entry)
                 (funcall callback nil))))))))))

(defun egfx-browser--export-target-buffer (&optional buffer)
  "Return a live non-private `egfx-browser' buffer with a mounted WebView.
Refuses ephemeral private tabs."
  (let ((buf (cond
              ((bufferp buffer) buffer)
              ((derived-mode-p 'egfx-browser-mode) (current-buffer))
              (t (let ((active-dir (egfx-browser--active-profile-dir)))
                   (cl-find-if
                    (lambda (b)
                      (and (buffer-live-p b)
                           (with-current-buffer b
                             (and (boundp 'egfx-browser--canvas)
                                  egfx-browser--canvas
                                  (not (and (boundp 'egfx-browser--private)
                                            egfx-browser--private))
                                  (egfx-browser--same-dir-p
                                   (and (boundp 'egfx-browser--profile-dir)
                                        egfx-browser--profile-dir)
                                   active-dir)))))
                    (and (fboundp 'egfx-browser--all-buffers)
                         (egfx-browser--all-buffers))))))))
    (unless (and (bufferp buf) (buffer-live-p buf))
      (user-error "Open a non-private `egfx-browser' tab in the active profile before exporting cookies"))
    (with-current-buffer buf
      (unless (derived-mode-p 'egfx-browser-mode)
        (user-error "Target buffer %s is not an `egfx-browser-mode' buffer" (buffer-name buf)))
      (when (and (boundp 'egfx-browser--private) egfx-browser--private)
        (user-error "Refusing to export cookies from an ephemeral private tab"))
      (unless (or egfx-browser--export-cookies-test-hook
                  (and (boundp 'egfx-browser--canvas) egfx-browser--canvas))
        (user-error "Browser WebView is not mounted in %s" (buffer-name buf))))
    buf))

(defun egfx-browser-export-cookies-async (callback &optional domains include-storage buffer)
  "Asynchronously export native cookies (including `HttpOnly') to CALLBACK.
CALLBACK is called as `(CALLBACK OK DATA ERR)'.  When OK is non-nil, DATA is a
plist `(:cookies LIST :origins LIST :domains SCOPE :profile PROFILE)'.

DOMAINS selects the export scope:
- nil: defaults to BUFFER's current page registrable root domain;
- `all', `\"all\"', or `\"*\"': all cookies stored in the active profile;
- a domain/URL string, comma-separated domains, or list of domains.

When INCLUDE-STORAGE is non-nil and BUFFER's active URL matches DOMAINS,
also snapshots the active page's `localStorage' into `:origins' (ready for
Playwright `storageState.json').  Refuses ephemeral private tabs and never
logs cookie values."
  (unless (functionp callback)
    (user-error "CALLBACK must be a function"))
  (let* ((buf (egfx-browser--export-target-buffer buffer))
         (info (with-current-buffer buf (egfx-browser--context-profile-info)))
         (pname (car info))
         (cur-url (with-current-buffer buf (or egfx-browser--url "")))
         (cur-host (egfx-browser--store-host-of-url cur-url))
         (cur-root (and cur-host (egfx-browser--privacy-root-domain cur-host)))
         (norm-doms (cond
                     ((null domains)
                      (unless (and cur-root (not (string-empty-p cur-root)))
                        (user-error "Current page has no HTTP(S) host; specify DOMAINS or `all'"))
                      (list cur-root))
                     (t
                      (let ((f (egfx-browser--cookie-normalize-domain-filters domains)))
                        (unless f
                          (user-error "No valid target domain(s) specified for cookie export"))
                        f))))
         (native-target (cond
                         ((eq norm-doms 'all) "")
                         ((= (length norm-doms) 1) (car norm-doms))
                         (t "")))
         (want-storage (and include-storage
                            cur-host
                            (egfx-browser--cookie-domain-matches-filters-p cur-host norm-doms)))
         (finish-with-cookies
          (lambda (raw-cks)
            (let* ((canon (egfx-browser--cookies-canonicalize raw-cks))
                   (filtered (cl-remove-if-not
                              (lambda (c)
                                (egfx-browser--cookie-domain-matches-filters-p
                                 (alist-get 'domain c) norm-doms))
                              canon)))
              (if want-storage
                  (egfx-browser--capture-origin-local-storage
                   buf
                   (lambda (orig-entry)
                     (funcall callback t
                              (list :cookies filtered
                                    :origins (if orig-entry (list orig-entry) nil)
                                    :domains norm-doms
                                    :profile pname)
                              "")))
                (funcall callback t
                         (list :cookies filtered
                               :origins nil
                               :domains norm-doms
                               :profile pname)
                         ""))))))
    (if (functionp egfx-browser--export-cookies-test-hook)
        (funcall finish-with-cookies
                 (funcall egfx-browser--export-cookies-test-hook native-target buf))
      (with-current-buffer buf
        (let* ((rid (cl-incf egfx-browser--next-privacy-req-id))
               (done nil)
               (tm nil))
          (puthash rid
                   (lambda (ok json err)
                     (unless done
                       (setq done t)
                       (when (timerp tm) (cancel-timer tm))
                       (if (not ok)
                           (funcall callback nil nil (or err "Native cookie export failed"))
                         (let ((arr (and (stringp json)
                                         (ignore-errors
                                           (json-parse-string json
                                                              :object-type 'alist
                                                              :array-type 'list
                                                              :false-object :false)))))
                           (funcall finish-with-cookies (if (listp arr) arr nil))))))
                   egfx-browser--cookies-list-callbacks)
          (if (egfx-browser--call egfx-browser--canvas 'export-cookies rid native-target)
              (setq tm (run-at-time
                        5.0 nil
                        (lambda ()
                          (unless done
                            (setq done t)
                            (remhash rid egfx-browser--cookies-list-callbacks)
                            (funcall callback nil nil "Timed out waiting for native export-cookies")))))
            (remhash rid egfx-browser--cookies-list-callbacks)
            (setq done t)
            (funcall callback nil nil
                     "Native backend does not support export-cookies (rebuild native module)")))))))

(defun egfx-browser--export-default-filename (scope domains format)
  "Build a default cookie export filename for SCOPE, DOMAINS, and FORMAT."
  (let* ((dir (file-name-as-directory
               (expand-file-name
                (if (and (boundp 'egfx-browser-download-directory)
                         (stringp egfx-browser-download-directory)
                         (not (string-empty-p egfx-browser-download-directory)))
                    egfx-browser-download-directory
                  default-directory))))
         (slug (cond
                ((eq scope 'all) "egfx-browser-all")
                ((and (listp domains) (stringp (car domains)) (not (string-empty-p (car domains))))
                 (replace-regexp-in-string "[^[:alnum:].-]" "_" (car domains)))
                (t "egfx-browser")))
         (suffix (pcase (egfx-browser--cookies-normalize-format format)
                   ('storage-state "-storage-state.json")
                   ('json "-cookies.json")
                   ('netscape "-cookies.txt"))))
    (expand-file-name (concat slug suffix) dir)))

(defun egfx-browser-export-cookies (&optional file format scope domains callback)
  "Export cookies (including `HttpOnly') from `egfx-browser' to FILE (`0600').
Intended for handing off authenticated sessions to AI browsers (Playwright,
CDP/Puppeteer) or CLI tools (`curl', `yt-dlp').

FORMAT is one of:
- `storage-state' (default): Playwright `storageState.json' (cookies plus
  current page's `localStorage' in `origins');
- `json': standard Cookie JSON array;
- `netscape': Netscape `cookies.txt' with `#HttpOnly_' prefixes.

SCOPE is `current-site' (default), `domains' (using DOMAINS), or `all'
\(entire active profile; requires explicit confirmation interactively).
Writes FILE with owner-only `0600' permissions and never logs cookie values.
Optional CALLBACK is invoked as `(CALLBACK OK RESULT ERR)'."
  (interactive
   (let* ((buf (egfx-browser--export-target-buffer))
          (info (with-current-buffer buf (egfx-browser--context-profile-info)))
          (pname (car info))
          (cur-url (with-current-buffer buf (or egfx-browser--url "")))
          (cur-dom (egfx-browser--privacy-root-domain cur-url))
          (scope-choices
           (delq nil
                 (list (when (and cur-dom (not (string-empty-p cur-dom)))
                         (format "current-site (%s)" cur-dom))
                       "domains (enter comma-separated domains)"
                       (format "all (entire profile \"%s\")" pname))))
          (scope-tbl (lambda (str pred action)
                       (if (eq action 'metadata)
                           '(metadata (display-sort-function . identity)
                                      (cycle-sort-function . identity))
                         (complete-with-action action scope-choices str pred))))
          (scope-pick (completing-read "Cookie export scope: "
                                       scope-tbl nil t nil nil (car scope-choices)))
          (sc (cond
               ((string-prefix-p "current-site" scope-pick) 'current-site)
               ((string-prefix-p "all" scope-pick) 'all)
               (t 'domains)))
          (doms (pcase sc
                  ('current-site (list cur-dom))
                  ('domains
                   (let ((norm (egfx-browser--cookie-normalize-domain-filters
                                (read-string "Domains (comma-separated, e.g. github.com, bilibili.com): "))))
                     (unless (and (listp norm) norm)
                       (user-error "No valid target domain(s) specified"))
                     norm))
                  ('all
                   (unless (y-or-n-p
                            (format "Export ALL cookies (including HttpOnly credentials) from profile \"%s\"? "
                                    pname))
                     (user-error "Cookie export canceled"))
                   'all)))
          (fmt-choices
           '("storage-state (Playwright / AI browsers — cookies + localStorage)"
             "json (Cookie JSON array / CDP / Puppeteer)"
             "netscape (cookies.txt — curl / yt-dlp)"))
          (fmt-tbl (lambda (str pred action)
                     (if (eq action 'metadata)
                         '(metadata (display-sort-function . identity)
                                    (cycle-sort-function . identity))
                       (complete-with-action action fmt-choices str pred))))
          (fmt-pick (completing-read "Export format: "
                                     fmt-tbl nil t nil nil (car fmt-choices)))
          (fmt (cond
                ((string-prefix-p "json" fmt-pick) 'json)
                ((string-prefix-p "netscape" fmt-pick) 'netscape)
                (t 'storage-state)))
          (def-path (egfx-browser--export-default-filename sc doms fmt))
          (out-file (read-file-name "Export cookies to file (0600): "
                                    (file-name-directory def-path)
                                    def-path
                                    nil
                                    (file-name-nondirectory def-path))))
     (when (or (null out-file) (string-empty-p (string-trim out-file)))
       (user-error "Export destination path cannot be empty"))
     (list (expand-file-name out-file) fmt sc doms nil)))
  (let* ((fmt (egfx-browser--cookies-normalize-format format))
         (sc (or scope (if domains 'domains 'current-site)))
         (target-doms (pcase sc
                        ('all 'all)
                        ('current-site (or domains nil))
                        (_ (or domains
                               (user-error "DOMAINS must be provided when SCOPE is `domains'")))))
         (dest (if (and (stringp file) (not (string-empty-p (string-trim file))))
                   (expand-file-name file)
                 (egfx-browser--export-default-filename
                  sc (and (listp target-doms) target-doms) fmt)))
         (interactive-p (called-interactively-p 'any)))
    (egfx-browser-export-cookies-async
     (lambda (ok data err)
       (if (not ok)
           (progn
             (when interactive-p
               (if (fboundp 'egfx-browser--notify)
                   (egfx-browser--notify "Cookie export failed: %s" (or err "unknown error"))
                 (message "Cookie export failed: %s" (or err "unknown error"))))
             (when (functionp callback)
               (funcall callback nil nil err)))
         (let* ((cks (plist-get data :cookies))
                (origs (plist-get data :origins))
                (content (egfx-browser--cookies-serialize cks fmt origs))
                (written (egfx-browser--write-secret-file dest content))
                (res (list :file written
                           :format fmt
                           :count (length cks)
                           :origins (length origs)
                           :domains (plist-get data :domains)
                           :profile (plist-get data :profile))))
           (when interactive-p
             (let ((msg (format "Exported %d cookie(s)%s (%s) to %s [0600]"
                                (length cks)
                                (if (> (length origs) 0)
                                    (format " + %d localStorage origin(s)" (length origs))
                                  "")
                                fmt
                                (abbreviate-file-name written))))
               (if (fboundp 'egfx-browser--notify)
                   (egfx-browser--notify "%s" msg)
                 (message "%s" msg))))
           (when (functionp callback)
             (funcall callback t res "")))))
     target-doms
     (eq fmt 'storage-state))))

;; ---------------------------------------------------------------------------
;; Per-Site Policy Resolution & User-Agent / Proxy Switching
;; ---------------------------------------------------------------------------

(declare-function egfx-browser--origin-of "egfx-browser-app" (url-or-origin))
(declare-function egfx-browser--apply-site-policy "egfx-browser-app"
                  (buf &optional url from-nav-changed))
(defvar egfx-browser--user-agent-tab-override)
(defvar egfx-browser--applied-canvas-ua)

(defun egfx-browser--normalize-user-agent-value (user-agent)
  "Normalize USER-AGENT preset name, symbol, or raw string (nil = default)."
  (let ((raw (cond
              ((null user-agent) nil)
              ((symbolp user-agent) (symbol-name user-agent))
              ((stringp user-agent) (string-trim user-agent))
              (t nil))))
    (cond
     ((or (null raw) (string-empty-p raw) (string= (downcase raw) "default"))
      nil)
     ((assoc raw egfx-browser-user-agent-presets)
      (cdr (assoc raw egfx-browser-user-agent-presets)))
     (t raw))))

(defun egfx-browser--user-agent-short-label (user-agent)
  "Return preset name or compact label for USER-AGENT string."
  (if (or (null user-agent) (and (stringp user-agent) (string-empty-p user-agent)))
      "default"
    (or (car (cl-rassoc user-agent egfx-browser-user-agent-presets :test #'equal))
        (truncate-string-to-width user-agent 24 nil nil "…"))))

(defun egfx-browser--site-rule-for-url (url)
  "Return the most specific matching rule in `egfx-browser-site-rules' for URL."
  (let ((host (downcase (string-trim (or (egfx-browser--store-host-of-url (or url "")) ""))))
        (best nil)
        (best-len -1))
    (when (and (not (string-empty-p host)) (listp egfx-browser-site-rules))
      (dolist (entry egfx-browser-site-rules)
        (when (and (consp entry) (stringp (car entry)))
          (let* ((pat (string-trim (downcase (car entry))))
                 (dom (string-remove-prefix "." pat)))
            (when (and (not (string-empty-p dom))
                       (> (length dom) best-len)
                       (or (string= host dom)
                           (string-suffix-p (concat "." dom) host)))
              (setq best entry
                    best-len (length dom)))))))
    best))

(defun egfx-browser--effective-site-user-agent (url &optional profile-dir private-p tab-override)
  "Resolve effective User-Agent for URL across tab, site, rules, and global."
  (cond
   ((consp tab-override)
    (cdr tab-override))
   (t
    (let* ((sp-ua (and (not private-p)
                       (egfx-browser--store-trackable-url-p url)
                       (fboundp 'egfx-browser--origin-of)
                       (let ((egfx-browser--store-dir-override
                              (or profile-dir egfx-browser--store-dir-override)))
                         (ignore-errors
                           (egfx-browser--store-site-pref-get
                            (egfx-browser--origin-of url) 'user-agent)))))
           (rule (cdr (egfx-browser--site-rule-for-url url)))
           (rule-ua (and (listp rule) (plist-get rule :user-agent))))
      (cond
       ((and (stringp sp-ua) (not (string-empty-p sp-ua)))
        (egfx-browser--normalize-user-agent-value sp-ua))
       (rule-ua
        (egfx-browser--normalize-user-agent-value rule-ua))
       (t
        (egfx-browser--normalize-user-agent-value egfx-browser-user-agent)))))))

(defun egfx-browser--effective-site-passthrough-p (url &optional profile-dir private-p)
  "Return non-nil when URL matches a per-origin or declarative auto-PASS rule."
  (let* ((sp-ps (and (not private-p)
                     (egfx-browser--store-trackable-url-p url)
                     (fboundp 'egfx-browser--origin-of)
                     (let ((egfx-browser--store-dir-override
                            (or profile-dir egfx-browser--store-dir-override)))
                       (ignore-errors
                         (egfx-browser--store-site-pref-get
                          (egfx-browser--origin-of url) 'passthrough)))))
         (rule (cdr (egfx-browser--site-rule-for-url url)))
         (rule-ps (and (listp rule) (plist-get rule :passthrough))))
    (cond
     ((or (eq sp-ps 'off) (equal sp-ps "off")) nil)
     ((or (eq sp-ps 'on) (equal sp-ps "on") (eq sp-ps t)) t)
     (rule-ps t)
     (t nil))))

(defun egfx-browser-set-site-user-agent (&optional user-agent origin)
  "Persist per-origin USER-AGENT override for ORIGIN (`A U', nil resets).
Synchronizes open non-private browser tabs on ORIGIN in the active profile."
  (interactive
   (progn
     (egfx-browser--ensure-buffer)
     (when egfx-browser--private
       (user-error "Per-site User-Agent overrides are not saved in private tabs (use A u for tab override)"))
     (unless (egfx-browser--store-trackable-url-p egfx-browser--url)
       (user-error "Current page has no trackable http(s) origin"))
     (let* ((orig (egfx-browser--origin-of egfx-browser--url))
            (cur (let ((egfx-browser--store-dir-override egfx-browser--profile-dir))
                   (egfx-browser--store-site-pref-get orig 'user-agent)))
            (names (mapcar #'car egfx-browser-user-agent-presets))
            (pick (completing-read
                   (format "User-Agent for %s [current: %s, \"default\" clears]: "
                           orig (egfx-browser--user-agent-short-label cur))
                   names nil nil nil nil "default")))
       (list pick orig))))
  (let* ((in-br (derived-mode-p 'egfx-browser-mode))
         (pdir (if (and in-br egfx-browser--profile-dir)
                   egfx-browser--profile-dir
                 (egfx-browser--active-profile-dir)))
         (orig (cond
                ((and (stringp origin) (not (string-empty-p (string-trim origin))))
                 (egfx-browser--origin-of (string-trim origin)))
                ((and in-br (egfx-browser--store-trackable-url-p egfx-browser--url))
                 (egfx-browser--origin-of egfx-browser--url))
                (t (user-error "No trackable site origin for per-site User-Agent"))))
         (norm (egfx-browser--normalize-user-agent-value user-agent)))
    (when (and in-br egfx-browser--private (null origin))
      (user-error "Per-site User-Agent overrides are not saved in private tabs"))
    (let ((egfx-browser--store-dir-override pdir))
      (egfx-browser--store-site-pref-set orig 'user-agent norm))
    (when (fboundp 'egfx-browser--all-buffers)
      (let ((exp-pdir (expand-file-name pdir)))
        (dolist (b (egfx-browser--all-buffers))
          (when (and (buffer-live-p b)
                     (not (buffer-local-value 'egfx-browser--private b)))
            (let ((b-url (buffer-local-value 'egfx-browser--url b))
                  (b-pdir (buffer-local-value 'egfx-browser--profile-dir b)))
              (when (and (equal (and (stringp b-pdir) (expand-file-name b-pdir)) exp-pdir)
                         (egfx-browser--store-trackable-url-p b-url)
                         (equal (egfx-browser--origin-of b-url) orig))
                (with-current-buffer b
                  (setq egfx-browser--user-agent-tab-override nil)
                  (when (fboundp 'egfx-browser--apply-site-policy)
                    (egfx-browser--apply-site-policy b b-url)))))))))
    (when (and in-br (called-interactively-p 'any))
      (egfx-browser-reload t))
    (when (called-interactively-p 'any)
      (message "Site User-Agent for %s: %s"
               orig
               (if norm
                   (egfx-browser--user-agent-short-label norm)
                 "cleared (follows global/default)")))
    norm))

(defun egfx-browser-set-user-agent (user-agent &optional global)
  "Set USER-AGENT for the current `egfx-browser' buffer (nil resets).
With single prefix argument GLOBAL (`C-u'), update `egfx-browser-user-agent'
and re-sync live browser buffers.  With double prefix (`C-u C-u') or `site',
persist USER-AGENT for the current site's origin in SQLite `site_prefs'."
  (interactive
   (let* ((names (mapcar #'car egfx-browser-user-agent-presets))
          (pick (completing-read "User-Agent preset or custom string: "
                                 names nil nil nil nil "default"))
          (entry (assoc pick egfx-browser-user-agent-presets))
          (ua (if entry (cdr entry)
                (unless (string-empty-p (string-trim pick)) (string-trim pick)))))
     (list ua current-prefix-arg)))
  (if (or (eq global 'site) (equal global '(16)))
      (egfx-browser-set-site-user-agent user-agent)
    (unless global
      (egfx-browser--ensure-buffer))
    (let* ((norm (egfx-browser--normalize-user-agent-value user-agent))
           (saved nil))
      (when global
        (setq saved (egfx-browser--pref-set 'egfx-browser-user-agent norm))
        (when (fboundp 'egfx-browser--all-buffers)
          (dolist (b (egfx-browser--all-buffers))
            (when (buffer-live-p b)
              (with-current-buffer b
                (setq egfx-browser--user-agent-tab-override nil)
                (let ((eff (egfx-browser--effective-site-user-agent
                            egfx-browser--url egfx-browser--profile-dir
                            egfx-browser--private nil)))
                  (setq egfx-browser--user-agent eff
                        egfx-browser--applied-canvas-ua eff)
                  (when (and (boundp 'egfx-browser--canvas) egfx-browser--canvas)
                    (egfx-browser--call egfx-browser--canvas 'set-user-agent eff))))))))
      (when (derived-mode-p 'egfx-browser-mode)
        (unless global
          (setq egfx-browser--user-agent-tab-override (and norm (cons t norm))))
        (let ((eff (if global
                       (egfx-browser--effective-site-user-agent
                        egfx-browser--url egfx-browser--profile-dir
                        egfx-browser--private nil)
                     norm)))
          (setq egfx-browser--user-agent eff
                egfx-browser--applied-canvas-ua eff)
          (when (and (boundp 'egfx-browser--canvas) egfx-browser--canvas)
            (egfx-browser--call egfx-browser--canvas 'set-user-agent eff))
          (when (called-interactively-p 'any)
            (egfx-browser-reload t))))
      (when (called-interactively-p 'any)
        (message "User-Agent %s: %s"
                 (if global
                     (format "(global, %s)" (if saved "saved" "session only"))
                   "(this tab)")
                 (or norm "engine default")))
      norm)))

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
