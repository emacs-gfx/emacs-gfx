;;; egfx-browser-import.el --- External browser cookie, storageState & bookmark import -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Imports existing desktop browser login sessions and bookmarks into
;; `egfx-browser' profiles with zero external third-party dependencies:
;;
;; - Native OS cookie injection (`set-cookies') supporting `HttpOnly',
;;   `Secure', `SameSite', and persistent expiration across macOS
;;   (`WKHTTPCookieStore'), Linux (`WebKitCookieManager'), and Windows
;;   (`ICoreWebView2CookieManager').
;; - Direct on-demand cookie import from Chrome, Arc, Edge, Brave, Chromium,
;;   Vivaldi, Chrome Canary, and Firefox using Emacs 29+'s built-in `sqlite'
;;   and `gnutls' (PBKDF2-HMAC-SHA1 + AES-128-CBC + Chromium 130+ v24 host
;;   SHA-256 prefix stripping).
;; - Universal file import for Netscape `cookies.txt' (`#HttpOnly_' supported),
;;   cookie JSON arrays (EditThisCookie / Cookie-Editor / CDP), and Playwright
;;   `storageState.json' (cookies plus per-origin `localStorage' hydration).
;; - Plain-JSON Chromium bookmark import (no Keychain prompt) into the active
;;   `egfx-browser' profile SQLite store.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'subr-x)
(require 'url-parse)
(require 'egfx-browser-backend)
(require 'egfx-browser-store)

(defvar egfx-browser--url)
(defvar egfx-browser--canvas)
(defvar egfx-browser--private)
(defvar egfx-browser--profile-name)
(defvar egfx-browser--profile-dir)
(defvar egfx-browser--cookie-callbacks)
(defvar egfx-browser--next-cookie-req-id)
(defvar egfx-browser--store-dir-override)

(declare-function egfx-browser--ensure-buffer "egfx-browser-app" ())
(declare-function egfx-browser--all-buffers "egfx-browser-app" ())
(declare-function egfx-browser--open-with-options "egfx-browser-app" (url-or-query &rest opts))
(declare-function egfx-browser-eval-js "egfx-browser-app" (script &optional callback))
(declare-function egfx-browser-reload "egfx-browser-app" (&optional ignore-cache))
(declare-function egfx-browser--active-profile-name "egfx-browser-privacy" ())
(declare-function egfx-browser--active-profile-dir "egfx-browser-privacy" ())

(declare-function sqlite-available-p "sqlite" ())
(declare-function sqlite-open "sqlite" (&optional file))
(declare-function sqlite-close "sqlite" (db))
(declare-function sqlite-select "sqlite" (db query &optional values return-type))

;; ---------------------------------------------------------------------------
;; Customization Variables
;; ---------------------------------------------------------------------------

(defcustom egfx-browser-cookie-import-browser 'auto
  "Default desktop browser used when importing cookies or bookmarks.
When `auto', picks the first installed desktop browser on this machine in
priority order (`chrome', `arc', `edge', `brave', `chromium', `vivaldi',
`chrome-canary', `firefox')."
  :type '(choice (const :tag "Auto-detect installed browser" auto)
                 (const :tag "Google Chrome" chrome)
                 (const :tag "Arc" arc)
                 (const :tag "Microsoft Edge" edge)
                 (const :tag "Brave" brave)
                 (const :tag "Chromium" chromium)
                 (const :tag "Vivaldi" vivaldi)
                 (const :tag "Google Chrome Canary" chrome-canary)
                 (const :tag "Firefox" firefox))
  :group 'egfx-browser)

(defcustom egfx-browser-cookie-import-profile "Default"
  "Default source profile name used when importing from an external browser.
For Chromium-based browsers this is typically \"Default\" or \"Profile 1\";
for Firefox, nil or \"Default\" selects the first profile containing
`cookies.sqlite'."
  :type '(choice (const :tag "Auto / Default profile" "Default")
                 (string :tag "Profile directory name"))
  :group 'egfx-browser)

(defcustom egfx-browser-cookie-sync-domains nil
  "List of root domains synced together by `egfx-browser-sync-domain-cookies'.
For example: `(\"github.com\" \"bilibili.com\" \"emacs-china.org\")'."
  :type '(repeat string)
  :group 'egfx-browser)

(defcustom egfx-browser-import-browser-directories nil
  "Optional alist overriding external desktop browser data/profile directories.
Each entry has the form `(BROWSER . DIRECTORY)' where BROWSER is a browser
symbol (`chrome', `arc', `edge', `brave', `chromium', `vivaldi',
`chrome-canary', or `firefox') and DIRECTORY is either:
- the browser's profile parent directory (e.g. Chromium \"User Data\" or
  Firefox \"Profiles\"), or
- a single portable profile directory directly containing `cookies.sqlite',
  `places.sqlite', `Cookies', `Network/Cookies', or `Bookmarks' (such as
  Scoop's \"F:/App/Scoop/persist/firefox/profile\").

Configured directories take priority over OS defaults when
`egfx-browser-cookie-import-browser' is `auto'."
  :type '(alist :key-type (choice (const :tag "Google Chrome" chrome)
                                  (const :tag "Arc" arc)
                                  (const :tag "Microsoft Edge" edge)
                                  (const :tag "Brave" brave)
                                  (const :tag "Chromium" chromium)
                                  (const :tag "Vivaldi" vivaldi)
                                  (const :tag "Google Chrome Canary" chrome-canary)
                                  (const :tag "Firefox" firefox)
                                  (symbol :tag "Other browser symbol"))
                :value-type directory)
  :group 'egfx-browser)

;; ---------------------------------------------------------------------------
;; Internal State & Constants
;; ---------------------------------------------------------------------------

(defconst egfx-browser--webkit-epoch-offset 11644473600.0
  "Seconds between Windows/Chromium epoch (1601-01-01) and Unix epoch (1970).")

(defconst egfx-browser--multipart-tlds
  '("co.uk" "org.uk" "ac.uk" "gov.uk"
    "com.cn" "net.cn" "org.cn" "gov.cn" "edu.cn"
    "com.hk" "org.hk" "edu.hk"
    "co.jp" "ne.jp" "or.jp" "ac.jp" "go.jp"
    "com.tw" "org.tw" "edu.tw"
    "com.au" "net.au" "org.au" "edu.au"
    "co.kr" "or.kr" "go.kr"
    "com.sg" "com.br" "co.in" "co.nz")
  "Common two-label public suffixes for root-domain extraction.")

(defvar egfx-browser--chromium-key-cache (make-hash-table :test #'equal)
  "Session-only in-memory cache mapping `(BROWSER . SALT-MODE)' to AES-128 key.
Never persisted to disk and never logged.")

(defvar egfx-browser--import-password-resolver nil
  "Optional test hook `(FN BROWSER SERVICE ACCOUNT)' returning master password.")

(defvar egfx-browser--pending-origin-storage (make-hash-table :test #'equal)
  "One-shot map `ORIGIN -> ALIST' for `localStorage' imported from storageState.")

;; ---------------------------------------------------------------------------
;; Domain & Origin Helpers
;; ---------------------------------------------------------------------------

(defun egfx-browser--import-url-host (url)
  "Extract lowercase hostname from URL, or nil when unavailable."
  (when (and (stringp url) (not (string-empty-p url)))
    (let* ((parsed (url-generic-parse-url url))
           (host (and parsed (url-host parsed))))
      (when (and (stringp host) (not (string-empty-p host)))
        (downcase host)))))

(defun egfx-browser--import-url-origin (url)
  "Extract `scheme://host[:port]' origin from URL, omitting default ports."
  (when (and (stringp url) (not (string-empty-p url)))
    (let* ((parsed (url-generic-parse-url url))
           (type (and parsed (url-type parsed)))
           (ltype (and (stringp type) (downcase type)))
           (host (and parsed (url-host parsed)))
           (port (and parsed (url-portspec parsed)))
           (default-port (cond ((equal ltype "https") 443)
                               ((equal ltype "http") 80)
                               (t nil))))
      (when (and (member ltype '("http" "https"))
                 (stringp host) (not (string-empty-p host)))
        (if (and port (not (eql port default-port)))
            (format "%s://%s:%d" ltype (downcase host) port)
          (format "%s://%s" ltype (downcase host)))))))

(defun egfx-browser--import-root-domain (host)
  "Return the registrable root domain for HOST (e.g., \"bilibili.com\")."
  (let* ((h (downcase (string-trim (or host ""))))
         (h (if (string-prefix-p "." h) (substring h 1) h)))
    (cond
     ((string-empty-p h) "")
     ((or (string= h "localhost")
          (string-match-p "\\`[0-9.]+\\'" h)
          (string-match-p ":" h))
      h)
     (t
      (let* ((parts (split-string h "\\." t))
             (n (length parts)))
        (cond
         ((<= n 2) h)
         ((member (concat (nth (- n 2) parts) "." (nth (1- n) parts))
                  egfx-browser--multipart-tlds)
          (mapconcat #'identity (last parts 3) "."))
         (t
          (mapconcat #'identity (last parts 2) "."))))))))

(defun egfx-browser--import-normalize-domain-filters (domains)
  "Normalize DOMAINS (string, list, or nil) into lowercase filter strings."
  (let ((raw (cond
              ((null domains) nil)
              ((stringp domains) (split-string domains "[,; \t\n]+" t))
              ((listp domains) domains)
              (t nil)))
        (out nil))
    (dolist (d raw)
      (when (stringp d)
        (let* ((s (downcase (string-trim d)))
               (s (if (string-match-p "\\`https?://" s)
                      (or (egfx-browser--import-url-host s) s)
                    s))
               (s (if (string-prefix-p "." s) (substring s 1) s)))
          (unless (string-empty-p s)
            (cl-pushnew s out :test #'equal)))))
    (nreverse out)))

(defun egfx-browser--import-domain-matches-p (cookie-domain filters)
  "Return non-nil when COOKIE-DOMAIN matches any domain in FILTERS (or nil)."
  (if (null filters)
      t
    (let* ((cd (downcase (string-trim (or cookie-domain ""))))
           (cd-bare (if (string-prefix-p "." cd) (substring cd 1) cd)))
      (and (not (string-empty-p cd-bare))
           (cl-some (lambda (flt)
                      (or (string= cd-bare flt)
                          (string-suffix-p (concat "." flt) cd-bare)
                          (string-suffix-p (concat "." cd-bare) flt)))
                    filters)))))

;; ---------------------------------------------------------------------------
;; Pure-Elisp Chromium Cryptography (Built-in GnuTLS HMAC-SHA1 + AES-128-CBC)
;; ---------------------------------------------------------------------------

(defun egfx-browser--import-pbkdf2-sha1 (password salt iterations key-len)
  "Derive KEY-LEN unibyte bytes using RFC 2898 PBKDF2-HMAC-SHA1."
  (unless (and (fboundp 'gnutls-available-p) (gnutls-available-p)
               (fboundp 'gnutls-hash-mac))
    (error "Emacs GnuTLS support is required to decrypt Chromium cookies"))
  (let* ((pwd (if (multibyte-string-p password)
                  (encode-coding-string password 'utf-8)
                (copy-sequence password)))
         (slt (if (multibyte-string-p salt)
                  (encode-coding-string salt 'utf-8)
                (copy-sequence salt)))
         (blocks (ceiling (/ (float key-len) 20.0)))
         (result ""))
    (dotimes (b blocks)
      (let* ((idx (1+ b))
             (ctr (unibyte-string (logand (ash idx -24) #xff)
                                  (logand (ash idx -16) #xff)
                                  (logand (ash idx -8) #xff)
                                  (logand idx #xff)))
             (u (gnutls-hash-mac 'SHA1 (copy-sequence pwd) (concat slt ctr)))
             (acc (copy-sequence u)))
        (dotimes (_ (1- iterations))
          (setq u (gnutls-hash-mac 'SHA1 (copy-sequence pwd) u))
          (dotimes (i 20)
            (aset acc i (logxor (aref acc i) (aref u i)))))
        (setq result (concat result acc))))
    (substring result 0 key-len)))

(defun egfx-browser--import-strip-pkcs7 (bytes)
  "Validate and remove PKCS#7 padding from unibyte string BYTES, or return nil."
  (let ((len (length bytes)))
    (when (and (> len 0) (= (% len 16) 0))
      (let ((pad (aref bytes (1- len)))
            (ok t))
        (when (and (>= pad 1) (<= pad 16) (<= pad len))
          (let ((i (- len pad)))
            (while (and ok (< i len))
              (unless (= (aref bytes i) pad)
                (setq ok nil))
              (setq i (1+ i))))
          (when ok
            (substring bytes 0 (- len pad))))))))

(defun egfx-browser--import-decrypt-chromium-value (blob host-key key &optional db-version)
  "Decrypt Chromium `encrypted_value' BLOB for HOST-KEY using 16-byte KEY.
Supports macOS/Linux v10/v11 AES-128-CBC and Chromium 130+ (DB-VERSION >= 24)
32-byte SHA-256(HOST-KEY) value prefix stripping."
  (when (and (stringp blob) (> (length blob) 3) (stringp key) (= (length key) 16))
    (let* ((raw (if (multibyte-string-p blob)
                    (string-to-unibyte blob)
                  blob))
           (prefix (substring raw 0 3)))
      (when (member prefix '("v10" "v11"))
        (let ((ct (substring raw 3)))
          (when (and (> (length ct) 0) (= (% (length ct) 16) 0)
                     (fboundp 'gnutls-symmetric-decrypt))
            (let* ((iv (make-string 16 ?\s))
                   (res (ignore-errors
                          (gnutls-symmetric-decrypt
                           'AES-128-CBC (copy-sequence key) iv ct)))
                   (plain (and (consp res) (car res)))
                   (unpadded (and (stringp plain)
                                  (egfx-browser--import-strip-pkcs7 plain))))
              (when unpadded
                (let* ((hbytes (encode-coding-string (or host-key "") 'utf-8))
                       (hhash (secure-hash 'sha256 hbytes nil nil t))
                       (payload
                        (cond
                         ((and (>= (length unpadded) 32)
                               (string-prefix-p hhash unpadded))
                          (substring unpadded 32))
                         ((and (>= (or db-version 0) 24)
                               (>= (length unpadded) 32))
                          (substring unpadded 32))
                         (t unpadded))))
                  (decode-coding-string payload 'utf-8))))))))))

;; ---------------------------------------------------------------------------
;; External Browser Discovery & Keychain Key Lookup
;; ---------------------------------------------------------------------------

(defun egfx-browser--import-browser-specs ()
  "Return alist of supported desktop browsers for the current OS."
  (pcase system-type
    ('darwin
     '((chrome
        :label "Google Chrome" :family chromium
        :root "~/Library/Application Support/Google/Chrome"
        :service "Chrome Safe Storage" :account "Chrome")
       (arc
        :label "Arc" :family chromium
        :root "~/Library/Application Support/Arc/User Data"
        :service "Arc Safe Storage" :account "Arc")
       (edge
        :label "Microsoft Edge" :family chromium
        :root "~/Library/Application Support/Microsoft Edge"
        :service "Microsoft Edge Safe Storage" :account "Microsoft Edge")
       (brave
        :label "Brave" :family chromium
        :root "~/Library/Application Support/BraveSoftware/Brave-Browser"
        :service "Brave Safe Storage" :account "Brave")
       (chromium
        :label "Chromium" :family chromium
        :root "~/Library/Application Support/Chromium"
        :service "Chromium Safe Storage" :account "Chromium")
       (vivaldi
        :label "Vivaldi" :family chromium
        :root "~/Library/Application Support/Vivaldi"
        :service "Vivaldi Safe Storage" :account "Vivaldi")
       (chrome-canary
        :label "Google Chrome Canary" :family chromium
        :root "~/Library/Application Support/Google/Chrome Canary"
        :service "Chrome Safe Storage" :account "Chrome")
       (firefox
        :label "Firefox" :family firefox
        :root "~/Library/Application Support/Firefox/Profiles")))
    ('gnu/linux
     '((chrome
        :label "Google Chrome" :family chromium
        :root "~/.config/google-chrome"
        :service "Chrome Safe Storage" :account "chrome")
       (chromium
        :label "Chromium" :family chromium
        :root "~/.config/chromium"
        :service "Chromium Safe Storage" :account "chromium")
       (brave
        :label "Brave" :family chromium
        :root "~/.config/BraveSoftware/Brave-Browser"
        :service "Brave Safe Storage" :account "brave")
       (edge
        :label "Microsoft Edge" :family chromium
        :root "~/.config/microsoft-edge"
        :service "Microsoft Edge Safe Storage" :account "microsoft-edge")
       (vivaldi
        :label "Vivaldi" :family chromium
        :root "~/.config/vivaldi"
        :service "Vivaldi Safe Storage" :account "vivaldi")
       (firefox
        :label "Firefox" :family firefox
        :root "~/.mozilla/firefox")))
    ('windows-nt
     (let ((local (or (getenv "LOCALAPPDATA") ""))
           (roaming (or (getenv "APPDATA") "")))
       `((chrome
          :label "Google Chrome" :family chromium
          :root ,(expand-file-name "Google/Chrome/User Data" local))
         (edge
          :label "Microsoft Edge" :family chromium
          :root ,(expand-file-name "Microsoft/Edge/User Data" local))
         (brave
          :label "Brave" :family chromium
          :root ,(expand-file-name "BraveSoftware/Brave-Browser/User Data" local))
         (chromium
          :label "Chromium" :family chromium
          :root ,(expand-file-name "Chromium/User Data" local))
         (vivaldi
          :label "Vivaldi" :family chromium
          :root ,(expand-file-name "Vivaldi/User Data" local))
         (chrome-canary
          :label "Google Chrome Canary" :family chromium
          :root ,(expand-file-name "Google/Chrome SxS/User Data" local))
         (firefox
          :label "Firefox" :family firefox
          :root ,(expand-file-name "Mozilla/Firefox/Profiles" roaming)))))
    (_ nil)))

(defun egfx-browser--import-apply-dir-overrides (specs)
  "Apply `egfx-browser-import-browser-directories' overrides to OS SPECS."
  (if (null egfx-browser-import-browser-directories)
      specs
    (let ((overrides nil)
          (overridden-keys nil))
      (dolist (pair egfx-browser-import-browser-directories)
        (when (and (consp pair)
                   (symbolp (car pair))
                   (stringp (cdr pair))
                   (not (string-empty-p (string-trim (cdr pair)))))
          (let* ((bsym (car pair))
                 (dir (string-trim (cdr pair)))
                 (existing (cdr (assq bsym specs)))
                 (plist
                  (if existing
                      (plist-put (copy-sequence existing) :root dir)
                    (let* ((exp (expand-file-name dir))
                           (ff-p (or (memq bsym '(firefox librewolf waterfox zen floorp))
                                     (file-readable-p (expand-file-name "cookies.sqlite" exp))
                                     (file-readable-p (expand-file-name "places.sqlite" exp)))))
                      (list :label (capitalize (symbol-name bsym))
                            :family (if ff-p 'firefox 'chromium)
                            :root dir)))))
            (push bsym overridden-keys)
            (push (cons bsym plist) overrides))))
      (append (nreverse overrides)
              (cl-remove-if (lambda (e) (memq (car e) overridden-keys)) specs)))))

(defun egfx-browser--import-browser-spec (browser)
  "Return plist spec for BROWSER symbol, resolving `auto' to first installed."
  (let ((specs (egfx-browser--import-apply-dir-overrides
                (egfx-browser--import-browser-specs))))
    (if (or (null browser) (eq browser 'auto))
        (cl-some (lambda (entry)
                   (let* ((plist (cdr entry))
                          (root (expand-file-name (plist-get plist :root))))
                     (when (file-directory-p root)
                       (cons (car entry) plist))))
                 specs)
      (assoc browser specs))))

(defun egfx-browser--import-installed-browsers ()
  "Return list of `(SYMBOL . PLIST)' for desktop browsers installed locally."
  (cl-remove-if-not
   (lambda (entry)
     (let ((root (plist-get (cdr entry) :root)))
       (and (stringp root) (file-directory-p (expand-file-name root)))))
   (egfx-browser--import-apply-dir-overrides
    (egfx-browser--import-browser-specs))))

(defun egfx-browser--import-profile-cookie-file (family profile-dir)
  "Locate the SQLite cookie database inside PROFILE-DIR for browser FAMILY."
  (if (eq family 'firefox)
      (let ((f (expand-file-name "cookies.sqlite" profile-dir)))
        (and (file-readable-p f) f))
    (cl-some (lambda (rel)
               (let ((f (expand-file-name rel profile-dir)))
                 (and (file-readable-p f) f)))
             '("Cookies" "Network/Cookies"))))

(defun egfx-browser--import-profile-bookmark-file (family profile-dir)
  "Locate the bookmarks file inside PROFILE-DIR for browser FAMILY."
  (let ((f (expand-file-name (if (eq family 'firefox) "places.sqlite" "Bookmarks")
                             profile-dir)))
    (and (file-readable-p f) f)))

(defun egfx-browser--import-list-profiles (browser &optional for-bookmarks)
  "Return list of `(DIR-NAME . LABEL)' profiles found for BROWSER.
Supports both profile parent directories (e.g. \"User Data\" or \"Profiles\")
and direct single/portable profile directories (represented by `\".\"')."
  (let* ((spec (egfx-browser--import-browser-spec browser))
         (plist (cdr spec))
         (family (plist-get plist :family))
         (root (and plist (expand-file-name (plist-get plist :root))))
         (info-cache
          (when (and (eq family 'chromium) root
                     (file-readable-p (expand-file-name "Local State" root)))
            (ignore-errors
              (with-temp-buffer
                (insert-file-contents (expand-file-name "Local State" root))
                (let ((js (json-parse-string (buffer-string) :object-type 'alist)))
                  (alist-get 'info_cache (alist-get 'profile js)))))))
         (out nil))
    (when (and root (file-directory-p root))
      ;; Direct single/portable profile directory (e.g. Scoop Firefox `profile/')
      (when (if for-bookmarks
                (egfx-browser--import-profile-bookmark-file family root)
              (egfx-browser--import-profile-cookie-file family root))
        (let ((base (file-name-nondirectory (directory-file-name root))))
          (push (cons "." (format "%s (direct)" (if (string-empty-p base) root base)))
                out)))
      (dolist (entry (directory-files root nil "\\`[^.]"))
        (let ((dir (expand-file-name entry root)))
          (when (and (file-directory-p dir)
                     (if for-bookmarks
                         (egfx-browser--import-profile-bookmark-file family dir)
                       (egfx-browser--import-profile-cookie-file family dir)))
            (let* ((meta (and info-cache (alist-get (intern entry) info-cache)))
                   (pretty (and meta (alist-get 'name meta)))
                   (label (if (and (stringp pretty) (not (string-empty-p pretty))
                                   (not (string= pretty entry)))
                              (format "%s (%s)" entry pretty)
                            entry)))
              (push (cons entry label) out))))))
    (sort out (lambda (a b)
                (cond
                 ((string= (car a) ".") t)
                 ((string= (car b) ".") nil)
                 ((string= (car a) "Default") t)
                 ((string= (car b) "Default") nil)
                 (t (string< (car a) (car b))))))))

(defun egfx-browser--import-resolve-profile-dir (browser profile &optional for-bookmarks)
  "Resolve the profile directory path for BROWSER and PROFILE name."
  (let* ((spec (or (egfx-browser--import-browser-spec browser)
                   (user-error "No supported desktop browser found (try `egfx-browser-import-cookies-file')")))
         (plist (cdr spec))
         (root (expand-file-name (plist-get plist :root)))
         (profiles (egfx-browser--import-list-profiles (car spec) for-bookmarks))
         (picked (cond
                  ((and (stringp profile) (not (string-empty-p profile))
                        (assoc profile profiles))
                   profile)
                  ((and (stringp profile) (not (string-empty-p profile))
                        (not (string= profile "."))
                        (file-directory-p (expand-file-name profile root)))
                   profile)
                  ((assoc "." profiles) ".")
                  ((assoc "Default" profiles) "Default")
                  (profiles (caar profiles))
                  (t (user-error "No %s profile found under %s"
                                 (plist-get plist :label) root))))
         (dir (if (string= picked ".") root (expand-file-name picked root)))
         (display-prof (if (string= picked ".")
                           (file-name-nondirectory (directory-file-name root))
                         picked)))
    (list :browser (car spec)
          :label (plist-get plist :label)
          :family (plist-get plist :family)
          :service (plist-get plist :service)
          :account (plist-get plist :account)
          :profile display-prof
          :dir dir)))

(defun egfx-browser--import-read-chromium-password (browser service account)
  "Fetch master encryption password for Chromium BROWSER from OS keyring."
  (cond
   ((functionp egfx-browser--import-password-resolver)
    (funcall egfx-browser--import-password-resolver browser service account))
   ((eq system-type 'darwin)
    (with-temp-buffer
      (let ((rc (call-process "/usr/bin/security" nil (list (current-buffer) nil) nil
                              "find-generic-password" "-w"
                              "-s" service "-a" account)))
        (unless (zerop rc)
          (user-error "macOS Keychain lookup failed or was denied for %s" service))
        (string-trim-right (buffer-string) "[\r\n]+"))))
   ((eq system-type 'gnu/linux)
    (let ((pw (when (executable-find "secret-tool")
                (with-temp-buffer
                  (when (zerop (call-process "secret-tool" nil (list (current-buffer) nil) nil
                                             "lookup" "application" account))
                    (let ((s (string-trim-right (buffer-string) "[\r\n]+")))
                      (unless (string-empty-p s) s)))))))
      (or pw "peanuts")))
   (t
    (user-error "Direct Chromium cookie decryption is unsupported on %s; use `egfx-browser-import-cookies-file'"
                system-type))))

(defun egfx-browser--import-chromium-key (browser service account &optional v10-linux-p)
  "Return derived 16-byte AES-128 key for Chromium BROWSER (cached in RAM)."
  (let* ((cache-key (list browser service account (and v10-linux-p t)))
         (cached (gethash cache-key egfx-browser--chromium-key-cache)))
    (or cached
        (let* ((iters (if (eq system-type 'darwin) 1003 1))
               (password (if (and (eq system-type 'gnu/linux) v10-linux-p)
                             "peanuts"
                           (egfx-browser--import-read-chromium-password browser service account)))
               (key (egfx-browser--import-pbkdf2-sha1 password "saltysalt" iters 16)))
          (puthash cache-key key egfx-browser--chromium-key-cache)
          key))))

;; ---------------------------------------------------------------------------
;; Safe SQLite Copying & Browser Cookie Readers
;; ---------------------------------------------------------------------------

(defun egfx-browser--import-copy-sqlite-to-temp (db-file)
  "Copy DB-FILE (and any WAL/SHM companions) into a private 0700 temp dir.
Return `(TMP-DIR . TMP-DB-PATH)'."
  (let* ((old-modes (default-file-modes))
         (tmp-dir nil))
    (unwind-protect
        (progn
          (set-default-file-modes #o700)
          (setq tmp-dir (make-temp-file "egfx-ck-" t)))
      (set-default-file-modes old-modes))
    (let ((dst (expand-file-name (file-name-nondirectory db-file) tmp-dir)))
      (copy-file db-file dst t)
      (dolist (suf '("-wal" "-shm"))
        (let ((src (concat db-file suf)))
          (when (file-readable-p src)
            (ignore-errors (copy-file src (concat dst suf) t)))))
      (cons tmp-dir dst))))

(defun egfx-browser--import-chromium-samesite (n)
  "Convert Chromium integer samesite N into standard SameSite string."
  (pcase n
    (2 "Strict")
    (1 "Lax")
    (0 "None")
    (_ "")))

(defun egfx-browser--import-hex-to-unibyte (hex)
  "Decode ASCII HEX string into a raw unibyte string, or nil when empty/invalid."
  (when (and (stringp hex) (> (length hex) 0) (= (% (length hex) 2) 0))
    (let* ((n (/ (length hex) 2))
           (out (make-string n 0)))
      (dotimes (i n)
        (aset out i (string-to-number (substring hex (* 2 i) (+ (* 2 i) 2)) 16)))
      out)))

(defun egfx-browser--import-read-chromium-cookies (db-file browser service account &optional domains)
  "Read and decrypt matching cookies from Chromium SQLite DB-FILE."
  (unless (and (fboundp 'sqlite-available-p) (sqlite-available-p))
    (user-error "Emacs SQLite support is required to read browser cookies"))
  (let* ((filters (egfx-browser--import-normalize-domain-filters domains))
         (now (float-time))
         (copy (egfx-browser--import-copy-sqlite-to-temp db-file))
         (tmp-dir (car copy))
         (tmp-db (cdr copy))
         (db nil)
         (out nil))
    (unwind-protect
        (progn
          (setq db (sqlite-open tmp-db))
          (let* ((ver-row (ignore-errors
                            (sqlite-select db "SELECT value FROM meta WHERE key = 'version'")))
                 (db-ver (if (and ver-row (caar ver-row))
                             (string-to-number (format "%s" (caar ver-row)))
                           0))
                 (rows (sqlite-select
                        db
                        "SELECT host_key, name, value, hex(encrypted_value), path, expires_utc, is_secure, is_httponly, samesite FROM cookies"))
                 (key-main nil)
                 (key-v10-linux nil))
            (dolist (row rows)
              (pcase-let ((`(,host ,name ,plain-val ,enc-hex ,path ,exp-utc ,sec ,ho ,ss) row))
                (when (and (stringp host) (stringp name) (not (string-empty-p name))
                           (egfx-browser--import-domain-matches-p host filters))
                  (let* ((exp-sec (if (and (numberp exp-utc) (> exp-utc 0))
                                      (- (/ (float exp-utc) 1000000.0)
                                         egfx-browser--webkit-epoch-offset)
                                    0.0)))
                    (unless (and (> exp-sec 0.0) (< exp-sec now))
                      (let* ((raw (and (stringp enc-hex) (not (string-empty-p enc-hex))
                                       (egfx-browser--import-hex-to-unibyte enc-hex)))
                             (val
                              (cond
                               ((and (stringp plain-val) (not (string-empty-p plain-val)))
                                plain-val)
                               ((and (stringp raw) (> (length raw) 3))
                                (let* ((is-v10-lx (and (eq system-type 'gnu/linux)
                                                       (string-prefix-p "v10" raw)))
                                       (k (if is-v10-lx
                                              (or key-v10-linux
                                                  (setq key-v10-linux
                                                        (egfx-browser--import-chromium-key
                                                         browser service account t)))
                                            (or key-main
                                                (setq key-main
                                                      (egfx-browser--import-chromium-key
                                                       browser service account nil))))))
                                  (egfx-browser--import-decrypt-chromium-value
                                   raw host k db-ver)))
                               (t ""))))
                        (when (stringp val)
                          (push (list :name name
                                      :value val
                                      :domain host
                                      :path (if (and (stringp path) (not (string-empty-p path)))
                                                path
                                              "/")
                                      :expires (if (> exp-sec 0.0) exp-sec 0.0)
                                      :secure (and (numberp sec) (not (zerop sec)))
                                      :http-only (and (numberp ho) (not (zerop ho)))
                                      :same-site (egfx-browser--import-chromium-samesite ss))
                                out))))))))))
      (when db (ignore-errors (sqlite-close db)))
      (when (and tmp-dir (file-directory-p tmp-dir))
        (ignore-errors (delete-directory tmp-dir t))))
    (nreverse out)))

(defun egfx-browser--import-read-firefox-cookies (db-file &optional domains)
  "Read matching cookies from Firefox `cookies.sqlite' DB-FILE."
  (unless (and (fboundp 'sqlite-available-p) (sqlite-available-p))
    (user-error "Emacs SQLite support is required to read Firefox cookies"))
  (let* ((filters (egfx-browser--import-normalize-domain-filters domains))
         (now (float-time))
         (copy (egfx-browser--import-copy-sqlite-to-temp db-file))
         (tmp-dir (car copy))
         (tmp-db (cdr copy))
         (db nil)
         (out nil))
    (unwind-protect
        (progn
          (setq db (sqlite-open tmp-db))
          (let ((rows (sqlite-select
                       db
                       "SELECT host, name, value, path, expiry, isSecure, isHttpOnly, sameSite FROM moz_cookies")))
            (dolist (row rows)
              (pcase-let ((`(,host ,name ,val ,path ,expiry ,sec ,ho ,ss) row))
                (when (and (stringp host) (stringp name) (not (string-empty-p name))
                           (egfx-browser--import-domain-matches-p host filters))
                  (let ((exp-sec (if (and (numberp expiry) (> expiry 0))
                                     (float expiry)
                                   0.0)))
                    (unless (and (> exp-sec 0.0) (< exp-sec now))
                      (push (list :name name
                                  :value (or val "")
                                  :domain host
                                  :path (if (and (stringp path) (not (string-empty-p path)))
                                            path
                                          "/")
                                  :expires exp-sec
                                  :secure (and (numberp sec) (not (zerop sec)))
                                  :http-only (and (numberp ho) (not (zerop ho)))
                                  :same-site (egfx-browser--import-chromium-samesite ss))
                            out))))))))
      (when db (ignore-errors (sqlite-close db)))
      (when (and tmp-dir (file-directory-p tmp-dir))
        (ignore-errors (delete-directory tmp-dir t))))
    (nreverse out)))

;; ---------------------------------------------------------------------------
;; Universal File Parsers (`cookies.txt', JSON Array, Playwright `storageState')
;; ---------------------------------------------------------------------------

(defun egfx-browser--import-normalize-samesite (val)
  "Normalize string/symbol/number SameSite VAL to \"Strict\", \"Lax\", \"None\", or \"\"."
  (cond
   ((numberp val) (egfx-browser--import-chromium-samesite val))
   ((or (stringp val) (symbolp val))
    (pcase (downcase (string-trim (format "%s" val)))
      ("strict" "Strict")
      ("lax" "Lax")
      ((or "none" "no_restriction") "None")
      (_ "")))
   (t "")))

(defun egfx-browser--import-json-cookie (obj)
  "Convert parsed JSON alist cookie OBJ to canonical plist, or nil."
  (when (listp obj)
    (let* ((name (alist-get 'name obj))
           (val (or (alist-get 'value obj) ""))
           (dom (or (alist-get 'domain obj) (alist-get 'host obj)))
           (path (or (alist-get 'path obj) "/"))
           (exp (or (alist-get 'expires obj)
                    (alist-get 'expirationDate obj)
                    (alist-get 'expiry obj)
                    0))
           (sec (alist-get 'secure obj))
           (ho (or (alist-get 'httpOnly obj) (alist-get 'http_only obj)))
           (ss (or (alist-get 'sameSite obj) (alist-get 'same_site obj))))
      (when (and (stringp name) (not (string-empty-p name))
                 (stringp dom) (not (string-empty-p dom)))
        (list :name name
              :value (format "%s" val)
              :domain dom
              :path (if (and (stringp path) (not (string-empty-p path))) path "/")
              :expires (if (and (numberp exp) (> exp 0)) (float exp) 0.0)
              :secure (and sec (not (eq sec :false)) t)
              :http-only (and ho (not (eq ho :false)) t)
              :same-site (egfx-browser--import-normalize-samesite ss))))))

(defun egfx-browser--import-parse-netscape-cookies (text)
  "Parse Netscape `cookies.txt' TEXT into canonical cookie plists."
  (let ((out nil))
    (dolist (raw-line (split-string text "\n"))
      (let* ((line (string-trim-right raw-line "\r"))
             (http-only nil))
        (when (string-prefix-p "#HttpOnly_" line)
          (setq http-only t
                line (substring line (length "#HttpOnly_"))))
        (unless (or (string-empty-p (string-trim line))
                    (string-prefix-p "#" line))
          (let ((cols (split-string line "\t")))
            (when (>= (length cols) 7)
              (let ((dom (nth 0 cols))
                    (path (nth 2 cols))
                    (sec (string= (upcase (nth 3 cols)) "TRUE"))
                    (exp (string-to-number (nth 4 cols)))
                    (name (nth 5 cols))
                    (val (mapconcat #'identity (nthcdr 6 cols) "\t")))
                (when (and (not (string-empty-p dom))
                           (not (string-empty-p name)))
                  (push (list :name name
                              :value val
                              :domain dom
                              :path (if (string-empty-p path) "/" path)
                              :expires (if (> exp 0) (float exp) 0.0)
                              :secure sec
                              :http-only http-only
                              :same-site "")
                        out))))))))
    (nreverse out)))

(defun egfx-browser--import-parse-file (file &optional domains)
  "Parse FILE (`cookies.txt', cookie JSON array, or Playwright `storageState').
Returns plist `(:format SYM :cookies LIST :origins ALIST)'."
  (let* ((text (with-temp-buffer
                 (insert-file-contents file)
                 (buffer-string)))
         (trimmed (string-trim-left text))
         (filters (egfx-browser--import-normalize-domain-filters domains))
         (now (float-time))
         (fmt 'netscape)
         (cookies nil)
         (origins nil))
    (if (or (string-prefix-p "[" trimmed) (string-prefix-p "{" trimmed))
        (let ((parsed (json-parse-string text
                                         :object-type 'alist
                                         :array-type 'list
                                         :false-object :false
                                         :null-object nil)))
          (cond
           ((and (listp parsed) (not (consp (car parsed))))
            (setq fmt 'json-array))
           ((and (listp parsed) (symbolp (caar parsed)))
            ;; Object: Playwright storageState {"cookies": [...], "origins": [...]}
            (setq fmt 'storage-state)
            (dolist (c (alist-get 'cookies parsed))
              (when-let* ((ck (egfx-browser--import-json-cookie c)))
                (push ck cookies)))
            (dolist (o (alist-get 'origins parsed))
              (let ((orig (alist-get 'origin o))
                    (ls (alist-get 'localStorage o))
                    (pairs nil))
                (when (and (stringp orig) (listp ls))
                  (let ((ohost (egfx-browser--import-url-host orig)))
                    (when (or (null filters)
                              (and ohost (egfx-browser--import-domain-matches-p ohost filters)))
                      (dolist (kv ls)
                        (let ((k (alist-get 'name kv))
                              (v (alist-get 'value kv)))
                          (when (stringp k)
                            (push (cons k (if (stringp v) v (format "%s" (or v "")))) pairs))))
                      (when pairs
                        (push (cons (downcase orig) (nreverse pairs)) origins))))))))
           (t
            ;; JSON array of cookie objects
            (setq fmt 'json-array)
            (dolist (c parsed)
              (when-let* ((ck (egfx-browser--import-json-cookie c)))
                (push ck cookies))))))
      (setq fmt 'netscape
            cookies (nreverse (egfx-browser--import-parse-netscape-cookies text))))
    (setq cookies
          (cl-remove-if-not
           (lambda (ck)
             (let ((exp (or (plist-get ck :expires) 0.0)))
               (and (not (and (> exp 0.0) (< exp now)))
                    (egfx-browser--import-domain-matches-p (plist-get ck :domain) filters))))
           (nreverse cookies)))
    (list :format fmt :cookies cookies :origins (nreverse origins))))

;; ---------------------------------------------------------------------------
;; Wire Encoding, Native Injection & One-Shot `localStorage' Hydration
;; ---------------------------------------------------------------------------

(defun egfx-browser--import-clean-field (s)
  "Strip control bytes (< 0x20) from cookie wire field S."
  (replace-regexp-in-string "[\x00-\x1f]" "" (or s "")))

(defun egfx-browser--import-encode-wire (cookies)
  "Encode COOKIES plists into record/unit-separated native wire format."
  (mapconcat
   (lambda (ck)
     (let ((exp (or (plist-get ck :expires) 0.0)))
       (mapconcat
        #'identity
        (list (egfx-browser--import-clean-field (plist-get ck :name))
              (egfx-browser--import-clean-field (plist-get ck :value))
              (egfx-browser--import-clean-field (plist-get ck :domain))
              (egfx-browser--import-clean-field (or (plist-get ck :path) "/"))
              (if (> exp 0.0) (format "%.0f" exp) "0")
              (if (plist-get ck :secure) "1" "0")
              (if (plist-get ck :http-only) "1" "0")
              (egfx-browser--import-clean-field (or (plist-get ck :same-site) "")))
        "\x1f")))
   cookies
   "\x1e"))

(defun egfx-browser--import-hydrate-origin-js (pairs &optional expected-origin)
  "Build JavaScript setting missing or changed web storage PAIRS safely."
  (let ((json (decode-coding-string
               (json-serialize
                (vconcat (mapcar (lambda (kv) (vector (car kv) (cdr kv))) pairs)))
               'utf-8))
        (orig-check (if (and (stringp expected-origin) (not (string-empty-p expected-origin)))
                        (format "if(!location||location.origin.toLowerCase()!==%s)return \"SKIP\";"
                                (decode-coding-string
                                 (json-serialize (downcase expected-origin))
                                 'utf-8))
                      "")))
    (format "(function(){%svar a=%s,n=0;window.__egfxPreloadingStorage=true;try{for(var i=0;i<a.length;i++){try{var k=a[i][0],v=a[i][1];if(k.indexOf(\"__egfx_ss__:\")===0){var sk=k.slice(12);if(sessionStorage.getItem(sk)!==v){sessionStorage.setItem(sk,v);n++;}}else if(localStorage.getItem(k)!==v){localStorage.setItem(k,v);n++;}}catch(e){return \"SKIP\";}}}finally{window.__egfxPreloadingStorage=false;}return String(n);})()"
            orig-check json)))

(defun egfx-browser--import-build-profile-storage-preload-js (profile-dir)
  "Build a `document-start' UserScript preloading staged web storage.
Populates `localStorage' and `__egfx_ss__:' `sessionStorage' entries for
PROFILE-DIR at millisecond 0 before SPA framework scripts execute."
  (if (or (null profile-dir)
          (<= (hash-table-count egfx-browser--pending-origin-storage) 0))
      ""
    (let ((pdir (expand-file-name profile-dir))
          (origin-map (make-hash-table :test #'equal)))
      (maphash
       (lambda (key pairs)
         (when (and (consp key)
                    (equal (car key) pdir)
                    (stringp (cdr key))
                    pairs)
           (puthash (downcase (cdr key))
                    (vconcat (mapcar (lambda (kv) (vector (car kv) (cdr kv))) pairs))
                    origin-map)))
       egfx-browser--pending-origin-storage)
      (if (<= (hash-table-count origin-map) 0)
          ""
        (format "(function(){try{if(!location||!location.origin)return;var m=%s,a=m[location.origin.toLowerCase()];if(!a)return;window.__egfxPreloadingStorage=true;try{for(var i=0;i<a.length;i++){var k=a[i][0],v=a[i][1];if(k.indexOf(\"__egfx_ss__:\")===0){var sk=k.slice(12);if(sessionStorage.getItem(sk)!==v)sessionStorage.setItem(sk,v);}else if(localStorage.getItem(k)!==v)localStorage.setItem(k,v);}}finally{window.__egfxPreloadingStorage=false;}}catch(e){window.__egfxPreloadingStorage=false;}})();"
                (decode-coding-string (json-serialize origin-map) 'utf-8))))))

(defun egfx-browser--import-storage-key (profile-dir origin)
  "Build profile-isolated key for pending `localStorage' hydration."
  (cons (expand-file-name (or profile-dir (egfx-browser--active-profile-dir)))
        (or (egfx-browser--import-url-origin origin) origin)))

(defun egfx-browser--import-maybe-hydrate-origin (buffer url)
  "Hydrate any pending `storageState' `localStorage' for URL in BUFFER once.
Returns non-nil when pending origin storage was found and dispatched."
  (when (and (> (hash-table-count egfx-browser--pending-origin-storage) 0)
             (buffer-live-p buffer))
    (with-current-buffer buffer
      (when (and (boundp 'egfx-browser--canvas) egfx-browser--canvas
                 (not (and (boundp 'egfx-browser--private) egfx-browser--private)))
        (let* ((orig (egfx-browser--import-url-origin url))
               (pdir (and (boundp 'egfx-browser--profile-dir) egfx-browser--profile-dir))
               (key (and orig (egfx-browser--import-storage-key pdir orig)))
               (pairs (and key (gethash key egfx-browser--pending-origin-storage))))
          (when pairs
            (egfx-browser-eval-js
             (egfx-browser--import-hydrate-origin-js pairs orig)
             (lambda (ok val)
               (when (and ok (stringp val) (not (equal val "SKIP")))
                 (remhash key egfx-browser--pending-origin-storage)
                 (when (and (buffer-live-p buffer)
                            (> (string-to-number val) 0))
                   (with-current-buffer buffer
                     (egfx-browser-reload t))))))
            t))))))

(defun egfx-browser--import-target-buffer ()
  "Return a live non-private `egfx-browser' buffer for the active profile.
When none exists yet, mounts an `about:blank' buffer in the active profile so
its persistent WebView cookie store can receive imported cookies immediately."
  (cond
   ((derived-mode-p 'egfx-browser-mode)
    (when egfx-browser--private
      (user-error "Refusing to import desktop cookies into an ephemeral private tab"))
    (current-buffer))
   (t
    (let* ((active-dir (egfx-browser--active-profile-dir))
           (found (cl-find-if
                   (lambda (b)
                     (and (buffer-live-p b)
                          (with-current-buffer b
                            (and egfx-browser--canvas
                                 (not egfx-browser--private)
                                 (equal egfx-browser--profile-dir active-dir)))))
                   (egfx-browser--all-buffers))))
      (or found
          (egfx-browser--open-with-options "about:blank"
                                           :profile-name (egfx-browser--active-profile-name)))))))

(defun egfx-browser--import-inject (buffer cookies &optional origins reload callback label)
  "Inject COOKIES (and optional ORIGINS localStorage) into BUFFER's WebView.
When RELOAD is non-nil, reloads BUFFER after the native cookie store confirms
persistence.  Optional CALLBACK is called as `(CALLBACK OK COUNT ERROR)'."
  (with-current-buffer buffer
    (when egfx-browser--private
      (user-error "Refusing to import desktop cookies into an ephemeral private tab"))
    (unless egfx-browser--canvas
      (user-error "Browser WebView is not mounted in %s" (buffer-name buffer)))
    (let ((pdir (or (and (boundp 'egfx-browser--profile-dir) egfx-browser--profile-dir)
                    (egfx-browser--active-profile-dir))))
      (dolist (o origins)
        (puthash (egfx-browser--import-storage-key pdir (car o))
                 (cdr o)
                 egfx-browser--pending-origin-storage))
      (let* ((wire (egfx-browser--import-encode-wire cookies))
             (n (length cookies))
             (cur-orig (and (or origins reload)
                            (egfx-browser--import-url-origin egfx-browser--url)))
             (cur-key (and cur-orig (egfx-browser--import-storage-key pdir cur-orig)))
             (cur-ls (and cur-key (gethash cur-key egfx-browser--pending-origin-storage)))
             (req-id (setq egfx-browser--next-cookie-req-id
                           (1+ (or egfx-browser--next-cookie-req-id 0))))
             (do-reload
              (lambda ()
                (when (and reload (buffer-live-p buffer))
                  (with-current-buffer buffer
                    (when (and egfx-browser--url
                               (not (string-empty-p egfx-browser--url))
                               (not (string= egfx-browser--url "about:blank")))
                      (egfx-browser-reload t))))))
             (finish
              (lambda (ok count err)
                (if (and ok cur-ls (buffer-live-p buffer))
                    (with-current-buffer buffer
                      (egfx-browser-eval-js
                       (egfx-browser--import-hydrate-origin-js cur-ls cur-orig)
                       (lambda (jok jval)
                         (when (and jok (stringp jval) (not (equal jval "SKIP")))
                           (remhash cur-key egfx-browser--pending-origin-storage))
                         (funcall do-reload))))
                  (when ok (funcall do-reload)))
                (when (functionp callback)
                  (funcall callback ok count err))
                (when label
                  (if ok
                      (egfx-browser--notify "Imported %d cookie(s)%s from %s%s"
                                            count
                                            (if origins (format " + %d localStorage origin(s)" (length origins)) "")
                                            label
                                            (if reload " - reloading page" ""))
                    (egfx-browser--notify "Cookie import failed (%s): %s" label (or err "unknown error")))))))
        (unless (hash-table-p egfx-browser--cookie-callbacks)
          (setq egfx-browser--cookie-callbacks (make-hash-table :test #'eql)))
        (puthash req-id finish egfx-browser--cookie-callbacks)
        (let ((res (egfx-browser--call egfx-browser--canvas 'set-cookies req-id wire)))
          (cond
           ;; Mock backend returns nil/t immediately without emitting native event
           ((eq egfx-default-backend 'mock)
            (remhash req-id egfx-browser--cookie-callbacks)
            (funcall finish t n "")
            (list :ok t :count n :origins (length origins)))
           (res
            (list :ok t :count n :pending t :req-id req-id :origins (length origins)))
           (t
            (remhash req-id egfx-browser--cookie-callbacks)
            (funcall finish nil 0 "Native backend does not support set-cookies")
            (list :ok nil :count 0 :origins (length origins)))))))))

;; ---------------------------------------------------------------------------
;; Chromium Plain-JSON Bookmarks Import (Zero Keychain Prompt)
;; ---------------------------------------------------------------------------

(defun egfx-browser--import-collect-chrome-bookmarks (node folder-tags acc)
  "Recursively collect bookmark entries from Chromium JSON NODE into ACC."
  (when (listp node)
    (let ((type (alist-get 'type node))
          (name (or (alist-get 'name node) "")))
      (cond
       ((equal type "url")
        (let ((url (alist-get 'url node)))
          (when (and (stringp url) (string-match-p "\\`https?://" url))
            (push (list :url url :title name :tags folder-tags) acc))))
       ((equal type "folder")
        (let ((next-tags (if (and (stringp name) (not (string-empty-p name))
                                  (not (member (downcase name) '("bookmarks bar" "other bookmarks" "mobile bookmarks" "书签栏" "其他书签"))))
                             (append folder-tags (list name))
                           folder-tags)))
          (dolist (child (alist-get 'children node))
            (setq acc (egfx-browser--import-collect-chrome-bookmarks child next-tags acc))))))))
  acc)

(defun egfx-browser--import-read-firefox-bookmarks (db-file browser-name)
  "Read HTTP(S) bookmarks from Firefox `places.sqlite' DB-FILE."
  (unless (and (fboundp 'sqlite-available-p) (sqlite-available-p))
    (user-error "Emacs SQLite support is required to read Firefox bookmarks"))
  (let* ((copy (egfx-browser--import-copy-sqlite-to-temp db-file))
         (tmp-dir (car copy))
         (tmp-db (cdr copy))
         (db nil)
         (out nil)
         (skip-folders '("menu" "toolbar" "unfiled" "mobile"
                         "bookmarks menu" "bookmarks toolbar" "other bookmarks"
                         "mobile bookmarks" "书签栏" "书签菜单" "其他书签")))
    (unwind-protect
        (progn
          (setq db (sqlite-open tmp-db))
          (let ((rows (sqlite-select
                       db
                       "SELECT p.url, COALESCE(b.title, p.title, ''), COALESCE(f.title, '') FROM moz_bookmarks b JOIN moz_places p ON b.fk = p.id LEFT JOIN moz_bookmarks f ON b.parent = f.id WHERE b.type = 1")))
            (dolist (row rows)
              (pcase-let ((`(,url ,title ,folder) row))
                (when (and (stringp url) (string-match-p "\\`https?://" url))
                  (let* ((fname (if (stringp folder) (string-trim folder) ""))
                         (tags (if (and (not (string-empty-p fname))
                                        (not (member (downcase fname) skip-folders)))
                                   (list browser-name fname)
                                 (list browser-name))))
                    (push (list :url url :title (or title "") :tags tags) out)))))))
      (when db (ignore-errors (sqlite-close db)))
      (when (and tmp-dir (file-directory-p tmp-dir))
        (ignore-errors (delete-directory tmp-dir t))))
    (nreverse out)))

(defun egfx-browser-import-browser-bookmarks (&optional browser profile)
  "Import bookmarks from a desktop Chromium or Firefox BROWSER.
Does not trigger OS Keychain prompts.  Uses `egfx-browser-cookie-import-browser'
and `egfx-browser-cookie-import-profile' by default; with prefix arg, prompts
interactively for browser and profile."
  (interactive
   (if current-prefix-arg
       (let* ((installed (egfx-browser--import-installed-browsers))
              (_ (unless installed (user-error "No supported desktop browser found")))
              (bname (completing-read
                      "Import bookmarks from browser: "
                      (mapcar (lambda (e) (symbol-name (car e))) installed)
                      nil t))
              (bsym (intern bname))
              (profs (egfx-browser--import-list-profiles bsym t))
              (p (if (> (length profs) 1)
                     (let* ((pick (completing-read "Source profile: "
                                                   (mapcar #'cdr profs) nil t)))
                       (car (cl-find pick profs :key #'cdr :test #'equal)))
                   (caar profs))))
         (list bsym p))
     (list egfx-browser-cookie-import-browser egfx-browser-cookie-import-profile)))
  (let* ((info (egfx-browser--import-resolve-profile-dir browser profile t))
         (family (plist-get info :family))
         (bname (symbol-name (plist-get info :browser)))
         (bm-file (egfx-browser--import-profile-bookmark-file family (plist-get info :dir)))
         (collected nil))
    (unless bm-file
      (user-error "No %s bookmarks file found under %s"
                  (plist-get info :label) (plist-get info :dir)))
    (if (eq family 'firefox)
        (setq collected (egfx-browser--import-read-firefox-bookmarks bm-file bname))
      (let* ((parsed (with-temp-buffer
                       (insert-file-contents bm-file)
                       (json-parse-string (buffer-string)
                                          :object-type 'alist
                                          :array-type 'list)))
             (roots (alist-get 'roots parsed)))
        (dolist (root-key '(bookmark_bar other synced))
          (when-let* ((node (alist-get root-key roots)))
            (setq collected
                  (egfx-browser--import-collect-chrome-bookmarks
                   node (list bname) collected))))
        (setq collected (nreverse collected))))
    (let* ((pdir (if (and (derived-mode-p 'egfx-browser-mode)
                          (boundp 'egfx-browser--profile-dir)
                          egfx-browser--profile-dir)
                     egfx-browser--profile-dir
                   (egfx-browser--active-profile-dir)))
           (egfx-browser--store-dir-override pdir)
           (count 0))
      (dolist (item collected)
        (let* ((tags (cl-remove-duplicates (plist-get item :tags) :test #'equal))
               (folder (if (> (length tags) 1) (car (last tags)) "")))
          (egfx-browser--store-bookmark-put
           (plist-get item :url)
           (plist-get item :title)
           folder
           (string-join tags ",")))
        (setq count (1+ count)))
      (when (fboundp 'egfx-browser--refresh-all-chrome)
        (egfx-browser--refresh-all-chrome))
      (when (fboundp 'egfx-browser--bookmarks-refresh-buffer)
        (egfx-browser--bookmarks-refresh-buffer))
      (when (called-interactively-p 'any)
        (message "Imported %d bookmark(s) from %s (%s)"
                 count (plist-get info :label) (plist-get info :profile)))
      count)))

;; ---------------------------------------------------------------------------
;; Public Cookie Import Commands
;; ---------------------------------------------------------------------------

(defun egfx-browser--import-read-browser (browser profile domains)
  "Read matching cookies from desktop BROWSER PROFILE filtered by DOMAINS.
Returns plist `(:info INFO :cookies LIST)'."
  (let* ((info (egfx-browser--import-resolve-profile-dir browser profile nil))
         (family (plist-get info :family))
         (db-file (or (egfx-browser--import-profile-cookie-file family (plist-get info :dir))
                      (user-error "Cookie database not found under %s" (plist-get info :dir))))
         (cookies (if (eq family 'firefox)
                      (egfx-browser--import-read-firefox-cookies db-file domains)
                    (egfx-browser--import-read-chromium-cookies
                     db-file
                     (plist-get info :browser)
                     (plist-get info :service)
                     (plist-get info :account)
                     domains))))
    (list :info info :cookies cookies)))

(defun egfx-browser-import-site-cookies (&optional browser profile domain)
  "Import login cookies for the current page's site from a desktop browser.
Uses `egfx-browser-cookie-import-browser' (`auto' -> Chrome first) and
`egfx-browser-cookie-import-profile' (\"Default\"), injects matching cookies
(including `HttpOnly') into the active profile's native WebView store, and
reloads the page automatically once committed.  With prefix arg, prompts for
browser, profile, and domain."
  (interactive
   (progn
     (egfx-browser--ensure-buffer)
     (when egfx-browser--private
       (user-error "Cannot import desktop cookies into an ephemeral private tab"))
     (if current-prefix-arg
         (let* ((installed (egfx-browser--import-installed-browsers))
                (_ (unless installed (user-error "No supported desktop browser found")))
                (bname (completing-read
                        "Import site cookies from browser: "
                        (mapcar (lambda (e) (symbol-name (car e))) installed)
                        nil t nil nil (symbol-name (caar installed))))
                (bsym (intern bname))
                (profs (egfx-browser--import-list-profiles bsym nil))
                (p (if (> (length profs) 1)
                       (let ((pick (completing-read "Source profile: "
                                                    (mapcar #'cdr profs) nil t nil nil (cdar profs))))
                         (car (cl-find pick profs :key #'cdr :test #'equal)))
                     (or (caar profs) "Default")))
                (def-dom (egfx-browser--import-root-domain
                          (egfx-browser--import-url-host egfx-browser--url)))
                (dom (read-string (format "Domain to sync [%s]: " def-dom) nil nil def-dom)))
           (list bsym p dom))
       (list egfx-browser-cookie-import-browser egfx-browser-cookie-import-profile nil))))
  (egfx-browser--ensure-buffer)
  (when egfx-browser--private
    (user-error "Cannot import desktop cookies into an ephemeral private tab"))
  (unless egfx-browser--canvas
    (user-error "Browser WebView is not mounted in %s" (buffer-name)))
  (let* ((host (egfx-browser--import-url-host egfx-browser--url))
         (target-domain (or (and (stringp domain) (not (string-empty-p (string-trim domain)))
                                 (string-trim domain))
                            (and host (egfx-browser--import-root-domain host))))
         (_ (unless (and target-domain (not (string-empty-p target-domain)))
              (user-error "Current page has no HTTP(S) host to sync cookies for")))
         (res (egfx-browser--import-read-browser browser profile (list target-domain)))
         (info (plist-get res :info))
         (cookies (plist-get res :cookies)))
    (if (null cookies)
        (progn
          (when (called-interactively-p 'any)
            (message "No active cookies found for %s in %s (%s)"
                     target-domain (plist-get info :label) (plist-get info :profile)))
          (list :ok t :count 0 :domain target-domain))
      (egfx-browser--import-inject
       (current-buffer) cookies nil t nil
       (format "%s (%s, %s)" (plist-get info :label) (plist-get info :profile) target-domain)))))

(defun egfx-browser-import-browser-cookies (browser profile scope &optional domains)
  "Import cookies from BROWSER PROFILE into the active `egfx-browser' profile.
SCOPE may be `current-site', `sync-domains', `domains', or `all'."
  (interactive
   (let* ((installed (egfx-browser--import-installed-browsers))
          (_ (unless installed (user-error "No supported desktop browser found")))
          (bname (completing-read
                  "Source desktop browser: "
                  (mapcar (lambda (e) (symbol-name (car e))) installed)
                  nil t nil nil
                  (symbol-name (caar installed))))
          (bsym (intern bname))
          (profs (egfx-browser--import-list-profiles bsym nil))
          (p (if (> (length profs) 1)
                 (let ((pick (completing-read "Source profile: "
                                              (mapcar #'cdr profs) nil t)))
                   (car (cl-find pick profs :key #'cdr :test #'equal)))
               (or (caar profs) "Default")))
          (cur-dom (and (derived-mode-p 'egfx-browser-mode)
                        (egfx-browser--import-root-domain
                         (egfx-browser--import-url-host egfx-browser--url))))
          (choices (delq nil
                         (list (when (and cur-dom (not (string-empty-p cur-dom)))
                                 (format "current-site (%s)" cur-dom))
                               "domains (enter comma-separated domains)"
                               (when egfx-browser-cookie-sync-domains
                                 (format "sync-domains (%d configured)"
                                         (length egfx-browser-cookie-sync-domains)))
                               "all (entire profile migration)")))
          (pick (completing-read "Cookie import scope: " choices nil t nil nil (car choices)))
          (sc (cond
               ((string-prefix-p "current-site" pick) 'current-site)
               ((string-prefix-p "sync-domains" pick) 'sync-domains)
               ((string-prefix-p "all" pick) 'all)
               (t 'domains)))
          (doms (pcase sc
                  ('current-site (list cur-dom))
                  ('sync-domains egfx-browser-cookie-sync-domains)
                  ('domains
                   (let ((norm (egfx-browser--import-normalize-domain-filters
                                (read-string "Domains (comma-separated, e.g. github.com, bilibili.com): "))))
                     (unless norm
                       (user-error "No valid target domain(s) specified"))
                     norm))
                  ('all
                   (unless (y-or-n-p "Import ALL cookies from this desktop browser profile? ")
                     (user-error "Cookie import canceled"))
                   nil)
                  (_ nil))))
     (list bsym p sc doms)))
  (let* ((filter-doms
          (pcase scope
            ('all nil)
            ('current-site
             (egfx-browser--import-normalize-domain-filters
              (or domains
                  (let ((h (and (derived-mode-p 'egfx-browser-mode)
                                (egfx-browser--import-url-host egfx-browser--url))))
                    (and h (list (egfx-browser--import-root-domain h)))))))
            ('sync-domains
             (egfx-browser--import-normalize-domain-filters
              (or domains egfx-browser-cookie-sync-domains)))
            (_
             (egfx-browser--import-normalize-domain-filters domains))))
         (_ (unless (or (eq scope 'all) filter-doms)
              (user-error "No valid target domain(s) specified for cookie import")))
         (buf (egfx-browser--import-target-buffer))
         (res (egfx-browser--import-read-browser browser profile filter-doms))
         (info (plist-get res :info))
         (cookies (plist-get res :cookies))
         (should-reload (and (eq buf (current-buffer))
                             (derived-mode-p 'egfx-browser-mode)
                             (not (eq scope 'all)))))
    (if (null cookies)
        (progn
          (when (called-interactively-p 'any)
            (message "No matching active cookies found in %s (%s)"
                     (plist-get info :label) (plist-get info :profile)))
          (list :ok t :count 0))
      (egfx-browser--import-inject
       buf cookies nil should-reload nil
       (format "%s (%s)" (plist-get info :label) (plist-get info :profile))))))

(defun egfx-browser-sync-domain-cookies (&optional browser profile)
  "Sync all domains configured in `egfx-browser-cookie-sync-domains'."
  (interactive)
  (unless egfx-browser-cookie-sync-domains
    (user-error "Configure `egfx-browser-cookie-sync-domains' first (e.g. '(\"github.com\" \"bilibili.com\"))"))
  (egfx-browser-import-browser-cookies
   (or browser egfx-browser-cookie-import-browser)
   (or profile egfx-browser-cookie-import-profile)
   'sync-domains
   egfx-browser-cookie-sync-domains))

(defun egfx-browser-import-cookies-file (file &optional domain-filter)
  "Import cookies (and optional `localStorage') from FILE into active profile.
Auto-detects Netscape `cookies.txt', EditThisCookie / CDP JSON arrays, and
Playwright `storageState.json' (hydrating matching `localStorage' origins).
Optional DOMAIN-FILTER restricts imported entries to matching domains."
  (interactive
   (list (read-file-name "Import cookies / storageState file: " nil nil t)
         (when current-prefix-arg
           (read-string "Optional domain filter (comma-separated, empty=all): "))))
  (unless (file-readable-p file)
    (user-error "File is not readable: %s" file))
  (let* ((buf (egfx-browser--import-target-buffer))
         (parsed (egfx-browser--import-parse-file file domain-filter))
         (cookies (plist-get parsed :cookies))
         (origins (plist-get parsed :origins))
         (should-reload (and (eq buf (current-buffer))
                             (derived-mode-p 'egfx-browser-mode))))
    (if (and (null cookies) (null origins))
        (progn
          (when (called-interactively-p 'any)
            (message "No matching active cookies or origins found in %s" (file-name-nondirectory file)))
          (list :ok t :count 0 :origins 0))
      (egfx-browser--import-inject
       buf cookies origins should-reload nil
       (format "%s (%s)" (file-name-nondirectory file) (plist-get parsed :format))))))

(provide 'egfx-browser-import)
;;; egfx-browser-import.el ends here
