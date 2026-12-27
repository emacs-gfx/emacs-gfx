;;; egfx-browser-sync.el --- Lock-free E2EE cross-device account sync for egfx-browser -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Zero-server-account 256-bit `Sync Key' end-to-end encrypted cross-device
;; synchronization for `egfx-browser':
;;   - Pairs multiple personal machines (macOS, Linux, Windows) under one
;;     cryptographic `Sync Key' across 5 user-owned storage backends:
;;       1. `folder' (Syncthing, iCloud Drive, Dropbox, OneDrive, 坚果云)
;;       2. `git'    (Private GitHub / Forgejo / GitLab repository)
;;       3. `webdav' (坚果云 WebDAV, Nextcloud, OwnCloud)
;;       4. `s3'     (Cloudflare R2, AWS S3, MinIO, Backblaze B2 via SigV4)
;;       5. `mesh'   (Zero-knowledge blind ciphertext relay on an `egfx-meshd' host)
;;   - Syncs encrypted passwords & TOTP, hierarchical bookmarks, site overrides,
;;     portable global prefs, UserScripts/Styles, idempotent browsing history
;;     with cross-device `Forget Site' tombstones, peer device open tabs
;;     (`Other Devices'), `Send Tab to Device' handoff, and opt-in domain
;;     cookie roaming (`egfx-browser-sync-cookie-domains').
;;   - Strictly excludes isolated `remote:*' host workspaces and `scratch-*'
;;     multi-Emacs test leases so remote dev sessions and personal account
;;     roaming never collide.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'subr-x)
(require 'egfx-browser-backend)
(require 'egfx-browser-store)
(require 'egfx-browser-popup)
(require 'egfx-browser-client)
(require 'egfx-browser-passwords)

(declare-function sqlite-available-p "sqlite.c" ())
(declare-function sqlite-select "sqlite.c" (db query &optional values return-type))
(declare-function egfx-browser--store-db "egfx-browser-store" ())
(declare-function egfx-browser--store-invalidate-caches "egfx-browser-store" (&optional path))
(declare-function egfx-browser-open "egfx-browser-app" (&optional url-or-query other-window))
(declare-function egfx-browser-open-background "egfx-browser-app" (url-or-query))
(declare-function egfx-browser--active-browser-buffer "egfx-browser-app" ())
(declare-function egfx-browser--all-buffers "egfx-browser-app" (&optional all-spaces))
(declare-function egfx-browser--refresh-all-chrome "egfx-browser-app" ())
(declare-function egfx-browser--exported-json-cookies-to-plists "egfx-browser-app" (cks))
(declare-function egfx-browser--import-inject "egfx-browser-import"
                  (buffer cookies reload-p origin-storage callback &optional quiet))
(declare-function egfx-browser-userscripts-reload "egfx-browser-enhance" ())
(declare-function egfx-browser--start-page-refresh-all "egfx-browser-start" ())
(declare-function egfx-browser--omni-invalidate-caches "egfx-browser-shell" ())

(defvar egfx-browser--url)
(defvar egfx-browser--title)
(defvar egfx-browser--private)
(defvar egfx-browser--canvas)
(defvar egfx-browser--profile-name)
(defvar egfx-browser-userscripts-directory)

;; ---------------------------------------------------------------------------
;; Public Customization (zero `-mode' suffixes on non-mode variables)
;; ---------------------------------------------------------------------------

(defcustom egfx-browser-sync-auto-interval 300
  "Seconds between background E2EE cross-device syncs when Sync is enabled.
Local edits to passwords, bookmarks, or site preferences also trigger an
8-second trailing-debounced sync automatically.  Set to nil for manual/edit
sync only."
  :type '(choice (const :tag "Manual & on-edit only" nil)
                 (integer :tag "Interval in seconds"))
  :group 'egfx-browser)

(defcustom egfx-browser-sync-cookie-domains nil
  "Optional root domains whose `OriginVault' cookies roam via Sync.
Passwords sync across devices by default.  Add trusted domains here
\(e.g. `(\"emacs-china.org\" \"bilibili.com\")') when you also want their
live `HttpOnly' session cookies synced across machines."
  :type '(repeat string)
  :group 'egfx-browser)

;; ---------------------------------------------------------------------------
;; Internal Timers, Cache & Fast SQLite Peer-Tab Reader
;; ---------------------------------------------------------------------------

(defvar egfx-browser--sync-debounce-timer nil
  "Trailing debounce timer pushing local personal-profile edits to Sync.")

(defvar egfx-browser--sync-periodic-timer nil
  "Periodic background sync timer for `egfx-browser-sync-auto-interval'.")

(defvar egfx-browser--sync-in-flight nil
  "Non-nil while an asynchronous `sync.now' RPC is currently running.")

(defvar egfx-browser--sync-peer-tabs-cache nil
  "Short-lived `(EXPIRES-AT . PEER-TAB-PLISTS)' memo for Omni-Switcher.")

(defun egfx-browser--sync-configured-fast-p ()
  "Return non-nil in O(1) when `sync_config_enc' is present in default store."
  (let ((val (ignore-errors (egfx-browser--store-meta-get "sync_config_enc"))))
    (and (stringp val) (not (string-empty-p val)))))

(defun egfx-browser--sync-invalidate-peer-cache ()
  "Clear memoized peer device tabs so Omni-Switcher sees fresh synced tabs."
  (setq egfx-browser--sync-peer-tabs-cache nil))

(defun egfx-browser--sync-peer-tabs-fast ()
  "Read synced `Other Devices' open tabs directly from SQLite in <0.2ms.
Returns plists with `:device-id', `:device-name', `:url', and `:title'."
  (let ((now (float-time)))
    (if (and egfx-browser--sync-peer-tabs-cache
             (< now (car egfx-browser--sync-peer-tabs-cache)))
        (cdr egfx-browser--sync-peer-tabs-cache)
      (let ((out nil))
        (when (and (fboundp 'sqlite-available-p) (sqlite-available-p))
          (let ((db (ignore-errors (egfx-browser--store-db))))
            (when db
              (dolist (row (ignore-errors
                             (sqlite-select
                              db
                              "SELECT device_id, device_name, platform, last_seen_at, open_tabs_json
                               FROM sync_peer_devices
                               ORDER BY last_seen_at DESC")))
                (pcase-let ((`(,did ,dname ,plat ,seen ,tabs-raw) row))
                  (let ((tabs (and (stringp tabs-raw)
                                   (ignore-errors
                                     (json-parse-string tabs-raw :object-type 'alist
                                                        :array-type 'list)))))
                    (dolist (t-alist tabs)
                      (let ((u (alist-get 'url t-alist))
                            (ttl (alist-get 'title t-alist)))
                        (when (and (stringp u) (not (string-empty-p u)))
                          (push (list :device-id did
                                      :device-name (if (and (stringp dname) (not (string-empty-p dname)))
                                                       dname
                                                     (substring (or did "device") 0 (min 8 (length (or did "device")))))
                                      :platform (or plat "")
                                      :last-seen (or seen 0.0)
                                      :url u
                                      :title (if (and (stringp ttl) (not (string-empty-p ttl)))
                                                 ttl
                                               u)
                                      :pinned (eq (alist-get 'pinned t-alist) t))
                                out))))))))))
        (setq out (nreverse out)
              egfx-browser--sync-peer-tabs-cache (cons (+ now 2.0) out))
        out))))

;; ---------------------------------------------------------------------------
;; Post-Sync Live Reconciliation (Caches, UserScripts, Cookies & Sent Tabs)
;; ---------------------------------------------------------------------------

(defun egfx-browser--sync-apply-result (res &optional interactive-p)
  "Apply `sync.now' / `sync.completed' payload RES live to running Emacs."
  (egfx-browser--sync-invalidate-peer-cache)
  (when (fboundp 'egfx-browser--store-invalidate-caches)
    (egfx-browser--store-invalidate-caches))
  (when (fboundp 'egfx-browser--omni-invalidate-caches)
    (egfx-browser--omni-invalidate-caches))

  (let ((peers (append (alist-get 'peers_processed res) nil))
        (arrived (append (alist-get 'arrived_inbox_tabs res) nil))
        (us-total 0)
        (ck-total 0)
        (bm-total 0)
        (pw-total 0))
    (dolist (p peers)
      (cl-incf us-total (or (alist-get 'userscripts_merged p) 0))
      (cl-incf ck-total (or (alist-get 'cookies_merged p) 0))
      (cl-incf bm-total (or (alist-get 'bookmarks_merged p) 0))
      (cl-incf pw-total (or (alist-get 'credentials_merged p) 0)))

    (when (and (> us-total 0) (fboundp 'egfx-browser-userscripts-reload))
      (ignore-errors (egfx-browser-userscripts-reload)))

    ;; Hydrate newly merged whitelisted cookies into live `"default"' WebView
    (when (and (> ck-total 0)
               (fboundp 'egfx-browser--all-buffers)
               (fboundp 'egfx-browser--import-inject))
      (when-let* ((mounted (cl-find-if
                            (lambda (b)
                              (and (buffer-live-p b)
                                   (not (buffer-local-value 'egfx-browser--private b))
                                   (equal (or (buffer-local-value 'egfx-browser--profile-name b) "default")
                                          "default")
                                   (buffer-local-value 'egfx-browser--canvas b)))
                            (egfx-browser--all-buffers)))
                  (st (ignore-errors
                        (egfx-browser--client-rpc-sync
                         "cookies.sync" '(("session_id" . "default") ("direction" . "pull")) 3.0)))
                  (raw-cks (append (alist-get 'cookies st) nil))
                  (plists (and (fboundp 'egfx-browser--exported-json-cookies-to-plists)
                               (egfx-browser--exported-json-cookies-to-plists raw-cks))))
        (ignore-errors
          (egfx-browser--import-inject mounted plists nil nil #'ignore t))))

    ;; Open any tabs pushed to this machine via `Send Tab to Device'
    (dolist (it arrived)
      (let ((u (alist-get 'url it))
            (from (or (alist-get 'from_device it) "peer device")))
        (when (and (stringp u) (not (string-empty-p u)))
          (if (fboundp 'egfx-browser-open)
              (egfx-browser-open u)
            (egfx-browser-open-background u))
          (egfx-browser--notify "Opened tab sent from %s: %s" from u))))

    (when (> pw-total 0)
      (egfx-browser--pw-refresh-manager-buffer))
    (when (fboundp 'egfx-browser--start-page-refresh-all)
      (ignore-errors (egfx-browser--start-page-refresh-all)))
    (when (fboundp 'egfx-browser--refresh-all-chrome)
      (ignore-errors (egfx-browser--refresh-all-chrome)))
    (egfx-browser--sync-refresh-status-buffer)

    (when interactive-p
      (egfx-browser--notify
       "Sync complete (%s, seq %s%s)"
       (or (alist-get 'backend res) "e2ee")
       (or (alist-get 'pushed_seq res) "?")
       (if (> (+ pw-total bm-total (length arrived)) 0)
           (format ": +%d pw, +%d bm, +%d tab" pw-total bm-total (length arrived))
         "")))))

(defun egfx-browser--sync-userscripts-dir-param ()
  "Return expanded `egfx-browser-userscripts-directory' string, or nil."
  (and (boundp 'egfx-browser-userscripts-directory)
       (stringp egfx-browser-userscripts-directory)
       (not (string-empty-p egfx-browser-userscripts-directory))
       (expand-file-name egfx-browser-userscripts-directory)))

(defun egfx-browser--sync-run-background ()
  "Execute a non-blocking background `sync.now' when Sync is configured."
  (when (and (not noninteractive)
             (not egfx-browser--sync-in-flight)
             (egfx-browser--sync-configured-fast-p)
             (egfx-browser--client-ensure-connected t)
             (egfx-browser--client-has-capability-p "sync"))
    (setq egfx-browser--sync-in-flight t)
    (let ((us-dir (egfx-browser--sync-userscripts-dir-param)))
      (egfx-browser--client-rpc
       "sync.now"
       (if us-dir `(("userscripts_dir" . ,us-dir)) nil)
       (lambda (res)
         (setq egfx-browser--sync-in-flight nil)
         (egfx-browser--sync-apply-result res nil))
       (lambda (_err)
         (setq egfx-browser--sync-in-flight nil))))))

(defun egfx-browser--sync-schedule-debounced (&optional delay)
  "Schedule a trailing-debounced sync after DELAY seconds (default 8s)."
  (when (and (not noninteractive)
             (egfx-browser--sync-configured-fast-p))
    (when (timerp egfx-browser--sync-debounce-timer)
      (cancel-timer egfx-browser--sync-debounce-timer))
    (setq egfx-browser--sync-debounce-timer
          (run-at-time
           (or delay 8.0) nil
           (lambda ()
             (setq egfx-browser--sync-debounce-timer nil)
             (egfx-browser--sync-run-background))))
    (egfx-browser--sync-ensure-periodic-timer)))

(defun egfx-browser--sync-ensure-periodic-timer ()
  "Start or stop periodic timer per `egfx-browser-sync-auto-interval'."
  (when (timerp egfx-browser--sync-periodic-timer)
    (cancel-timer egfx-browser--sync-periodic-timer)
    (setq egfx-browser--sync-periodic-timer nil))
  (when (and (not noninteractive)
             (integerp egfx-browser-sync-auto-interval)
             (> egfx-browser-sync-auto-interval 0)
             (egfx-browser--sync-configured-fast-p))
    (setq egfx-browser--sync-periodic-timer
          (run-at-time
           egfx-browser-sync-auto-interval
           egfx-browser-sync-auto-interval
           #'egfx-browser--sync-run-background))))

;; ---------------------------------------------------------------------------
;; Interactive Prompt Helpers for the 5 Storage Transports
;; ---------------------------------------------------------------------------

(defun egfx-browser--sync-prompt-transport ()
  "Interactively prompt for `(BACKEND TARGET EXTRA-ALIST)'."
  (let* ((choices
          '(("folder  — Synced local directory (Syncthing / iCloud / Dropbox / 坚果云)" . "folder")
            ("git     — Private Git repository (GitHub / Forgejo / GitLab)" . "git")
            ("webdav  — WebDAV cloud URL (坚果云 WebDAV / Nextcloud)" . "webdav")
            ("s3      — S3 / Cloudflare R2 / MinIO bucket endpoint" . "s3")
            ("mesh    — Blind zero-knowledge relay on connected egfx-meshd host" . "mesh")))
         (picked (completing-read "Sync storage backend: " (mapcar #'car choices) nil t))
         (backend (or (cdr (assoc picked choices)) "folder"))
         (dev-default (system-name))
         (dev-name (string-trim (read-string (format "This device label [%s]: " dev-default)
                                             nil nil dev-default)))
         (target "")
         (extra nil))
    (pcase backend
      ("folder"
       (setq target (expand-file-name
                     (read-directory-name "Sync folder path (e.g. ~/Sync/egfx-browser): "
                                          "~/" nil nil "egfx-browser-sync"))))
      ("git"
       (setq target (string-trim (read-string "Private Git repository URL or path: ")))
       (let ((br (string-trim (read-string "Git branch [main]: " nil nil "main"))))
         (push (cons "git_branch" br) extra)))
      ("webdav"
       (setq target (string-trim
                     (read-string "WebDAV directory URL (e.g. https://dav.jianguoyun.com/dav/egfx-sync): ")))
       (let ((u (string-trim (read-string "WebDAV username: ")))
             (p (read-passwd "WebDAV app password: ")))
         (push (cons "auth_user" u) extra)
         (push (cons "auth_secret" p) extra)))
      ("s3"
       (setq target (string-trim
                     (read-string "S3 / R2 bucket prefix URL (https://<endpoint>/<bucket>/egfx-sync): ")))
       (let ((ak (string-trim (read-string "S3 Access Key ID: ")))
             (sk (read-passwd "S3 Secret Access Key: "))
             (rg (string-trim (read-string "S3 Region [auto]: " nil nil "auto"))))
         (push (cons "auth_user" ak) extra)
         (push (cons "auth_secret" sk) extra)
         (push (cons "s3_region" rg) extra)))
      ("mesh"
       (setq target (string-trim
                     (read-string "Connected Mesh relay host [auto]: " nil nil "auto")))))
    (list backend target dev-name extra)))

;; ---------------------------------------------------------------------------
;; Public Interactive Sync Commands
;; ---------------------------------------------------------------------------

(defun egfx-browser-sync-setup (&optional backend target device-name)
  "Set up 256-bit `Sync Key' E2EE cross-device sync on this machine.
Generates (or reuses) your cryptographic `Sync Key' stored in OS Keychain /
`0600' seal, initializes BACKEND (`folder', `git', `webdav', `s3', or `mesh')
at TARGET, performs the initial encrypted push, and displays `*Browser Sync*'
with your pairing instructions."
  (interactive)
  (egfx-browser--client-require-capability "sync" "Cross-device E2EE sync")
  (pcase-let* ((`(,b ,tgt ,dname ,extra)
                (if (and backend (or target (equal backend "mesh")))
                    (list backend (or target "auto") (or device-name (system-name)) nil)
                  (egfx-browser--sync-prompt-transport)))
               (us-dir (egfx-browser--sync-userscripts-dir-param))
               (params `(("backend" . ,b)
                         ("target" . ,tgt)
                         ("device_name" . ,dname)
                         ,@(when egfx-browser-sync-cookie-domains
                             `(("cookie_domains" . ,(vconcat egfx-browser-sync-cookie-domains))))
                         ,@(when us-dir `(("userscripts_dir" . ,us-dir)))
                         ,@extra))
               (res (egfx-browser--client-rpc-sync "sync.setup" params 30.0))
               (skey (alist-get 'sync_key res))
               (sres (alist-get 'sync_result res)))
    (when sres
      (egfx-browser--sync-apply-result sres nil))
    (egfx-browser--sync-ensure-periodic-timer)
    (when (called-interactively-p 'any)
      (egfx-browser-sync-status)
      (when (and (stringp skey)
                 (not (string-empty-p skey))
                 (y-or-n-p "Sync enabled! Copy your 256-bit Sync Key temporarily (30s) to pair another machine? "))
        (egfx-browser--pw-copy-secret-temporarily skey "256-bit Sync Key")))
    res))

(defun egfx-browser-sync-join (sync-key &optional backend target device-name)
  "Pair this machine to an existing `egfx-browser' Sync account using SYNC-KEY.
Atomically re-encrypts any local passwords under SYNC-KEY so zero local data
is lost, then pulls and merges passwords, bookmarks, site preferences,
UserScripts, history, and peer device tabs from BACKEND / TARGET."
  (interactive
   (let ((k (string-trim (read-passwd "Paste your egfx-sync-v1:... Sync Key: "))))
     (when (string-empty-p k)
       (user-error "Sync Key cannot be empty"))
     (pcase-let ((`(,b ,tgt ,dname ,extra) (egfx-browser--sync-prompt-transport)))
       (list (cons k extra) b tgt dname))))
  (egfx-browser--client-require-capability "sync" "Cross-device E2EE sync")
  (let* ((raw-key (if (consp sync-key) (car sync-key) sync-key))
         (extra (if (consp sync-key) (cdr sync-key) nil))
         (us-dir (egfx-browser--sync-userscripts-dir-param))
         (params `(("sync_key" . ,raw-key)
                   ("backend" . ,(or backend "folder"))
                   ("target" . ,(or target ""))
                   ,@(when device-name `(("device_name" . ,device-name)))
                   ,@(when egfx-browser-sync-cookie-domains
                       `(("cookie_domains" . ,(vconcat egfx-browser-sync-cookie-domains))))
                   ,@(when us-dir `(("userscripts_dir" . ,us-dir)))
                   ,@extra))
         (res (egfx-browser--client-rpc-sync "sync.join" params 30.0))
         (sres (alist-get 'sync_result res)))
    (when sres
      (egfx-browser--sync-apply-result sres t))
    (egfx-browser--sync-ensure-periodic-timer)
    (when (called-interactively-p 'any)
      (egfx-browser-sync-status))
    res))

(defun egfx-browser-sync-now ()
  "Run an immediate E2EE cross-device pull, CRDT merge, and push (`A y')."
  (interactive)
  (egfx-browser--client-require-capability "sync" "Cross-device E2EE sync")
  (let* ((us-dir (egfx-browser--sync-userscripts-dir-param))
         (params (when us-dir `(("userscripts_dir" . ,us-dir)))))
    (if (not (called-interactively-p 'any))
        (let ((res (egfx-browser--client-rpc-sync "sync.now" params 30.0)))
          (egfx-browser--sync-apply-result res nil)
          res)
      (egfx-browser--notify "Syncing encrypted browser state...")
      (egfx-browser--client-rpc
       "sync.now"
       params
       (lambda (res)
         (egfx-browser--sync-apply-result res t))
       (lambda (err)
         (egfx-browser--notify "Sync failed: %s"
                               (or (alist-get 'message err) "unknown error"))))
      nil)))

(defun egfx-browser-send-tab-to-device (&optional target-device url title)
  "Send the current browser tab (or URL) to another synced device (`M T')."
  (interactive)
  (egfx-browser--client-require-capability "sync" "Send tab to device")
  (let* ((buf (or (and (derived-mode-p 'egfx-browser-mode) (current-buffer))
                  (and (fboundp 'egfx-browser--active-browser-buffer)
                       (egfx-browser--active-browser-buffer))))
         (eff-url (or url
                      (and (buffer-live-p buf) (buffer-local-value 'egfx-browser--url buf))
                      (string-trim (read-string "Send URL to device: "))))
         (eff-title (or title
                        (and (buffer-live-p buf) (buffer-local-value 'egfx-browser--title buf))
                        ""))
         (st (egfx-browser--client-rpc-sync "sync.status" nil 3.0))
         (peers (append (alist-get 'peer_devices st) nil))
         (eff-target
          (or target-device
              (if (null peers)
                  "*"
                (let* ((cands
                        (cons '("All synced devices (*)" . "*")
                              (mapcar
                               (lambda (p)
                                 (let ((dn (or (alist-get 'device_name p) "device"))
                                       (pl (or (alist-get 'platform p) ""))
                                       (id (alist-get 'device_id p)))
                                   (cons (format "%s (%s)" dn pl) id)))
                               peers)))
                       (pick (completing-read "Send tab to device: "
                                              (mapcar #'car cands) nil t)))
                  (or (cdr (assoc pick cands)) "*"))))))
    (let ((res (egfx-browser--client-rpc-sync
                "sync.send_tab"
                `(("target_device" . ,eff-target)
                  ("url" . ,eff-url)
                  ("title" . ,eff-title)
                  ("sync_now" . t))
                15.0)))
      (when (called-interactively-p 'any)
        (egfx-browser--notify "Sent %s to %s"
                              eff-url
                              (if (equal eff-target "*") "all synced devices" eff-target)))
      res)))

;; ---------------------------------------------------------------------------
;; `*Browser Sync*' Interactive Status & Peer Handoff Buffer (`A Y')
;; ---------------------------------------------------------------------------

(defvar egfx-browser--sync-status-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map special-mode-map)
    (define-key map (kbd "j") #'next-line)
    (define-key map (kbd "k") #'previous-line)
    (define-key map (kbd "s") #'egfx-browser-sync-setup)
    (define-key map (kbd "j") #'next-line)
    (define-key map (kbd "J") #'egfx-browser-sync-join)
    (define-key map (kbd "y") #'egfx-browser-sync-now)
    (define-key map (kbd "g") #'egfx-browser-sync-status)
    (define-key map (kbd "w") #'egfx-browser-passwords)
    (define-key map (kbd "d") #'egfx-browser-send-tab-to-device)
    (define-key map (kbd "K")
                (lambda ()
                  (interactive)
                  (let* ((res (egfx-browser--client-rpc-sync "vault.export_key" nil 3.0))
                         (k (alist-get 'sync_key res)))
                    (egfx-browser--pw-copy-secret-temporarily k "256-bit Sync Key"))))
    (define-key map (kbd "p")
                (lambda ()
                  (interactive)
                  (let* ((st (egfx-browser--client-rpc-sync "sync.status" nil 3.0))
                         (en (eq (alist-get 'enabled st) t)))
                    (egfx-browser--client-rpc-sync
                     "sync.configure" `(("enabled" . ,(if en :json-false t))) 3.0)
                    (egfx-browser-sync-status)
                    (egfx-browser--notify "Sync %s" (if en "paused" "resumed")))))
    (define-key map (kbd "RET")
                (lambda ()
                  (interactive)
                  (if-let* ((u (get-text-property (point) 'egfx-sync-tab-url)))
                      (egfx-browser-open u)
                    (user-error "Move point to a peer device tab line to open it"))))
    map)
  "Keymap used inside `*Browser Sync*' status buffer.")

(defun egfx-browser--sync-render-status-buffer (buf st)
  "Render `sync.status' alist ST into `*Browser Sync*' BUFFER."
  (with-current-buffer buf
    (let* ((inhibit-read-only t)
           (cfg (alist-get 'config st))
           (vault (alist-get 'vault st))
           (configured (eq (alist-get 'configured st) t))
           (enabled (eq (alist-get 'enabled st) t))
           (last-at (or (alist-get 'last_sync_at st) 0))
           (last-err (or (alist-get 'last_error st) ""))
           (peers (append (alist-get 'peer_devices st) nil)))
      (erase-buffer)
      (insert "egfx-browser End-to-End Encrypted Account Sync & Vault\n")
      (insert "======================================================\n\n")
      (insert (format "Sync state:      %s\n"
                      (cond ((not configured) "NOT CONFIGURED (press `s' to set up or `J' to join)")
                            (enabled "ACTIVE (256-bit AEAD end-to-end encrypted)")
                            (t "PAUSED (press `p' to resume)"))))
      (insert (format "Account ID:      %s\n"
                      (let ((aid (or (alist-get 'account_id st) "")))
                        (if (string-empty-p aid) "(generated on first save/setup)" aid))))
      (insert (format "This device:     %s (%s, id %s)\n"
                      (or (and cfg (alist-get 'device_name cfg)) (system-name))
                      (or (alist-get 'platform st) system-type)
                      (substring (or (alist-get 'device_id st) "")
                                 0 (min 12 (length (or (alist-get 'device_id st) ""))))))
      (when configured
        (insert (format "Backend:         %s -> %s\n"
                        (or (alist-get 'backend cfg) "folder")
                        (or (alist-get 'target cfg) "")))
        (insert (format "Bundle seq:      #%s | Last sync: %s\n"
                        (or (alist-get 'local_seq st) 0)
                        (if (and (numberp last-at) (> last-at 0))
                            (format-time-string "%Y-%m-%d %H:%M:%S" (seconds-to-time last-at))
                          "never")))
        (unless (string-empty-p last-err)
          (insert (format "Last error:      %s\n" last-err))))
      (insert (format "Password Vault:  %d saved login(s), keyring: %s (%s)\n"
                      (or (alist-get 'credential_count vault) 0)
                      (or (alist-get 'keyring_backend vault) "auto")
                      (if (eq (alist-get 'locked vault) t) "LOCKED" "unlocked")))
      (insert (format "Cookie roaming:  %s\n\n"
                      (let ((doms (append (and cfg (alist-get 'cookie_domains cfg)) nil)))
                        (if doms (mapconcat #'identity doms ", ") "off (passwords + bookmarks + prefs + tabs active)"))))
      (insert "Actions: [s] Setup new sync  [J] Join with Sync Key  [y] Sync now  [K] Copy Sync Key\n")
      (insert "         [w] Open Passwords  [d] Send tab to device  [p] Pause/Resume  [g] Refresh\n\n")
      (insert (format "Synced Peer Devices (%d)\n" (length peers)))
      (insert "------------------------\n")
      (if (null peers)
          (insert "  (No other devices synced yet. Run `M-x egfx-browser-sync-join' on your second machine.)\n")
        (dolist (p peers)
          (let* ((dn (or (alist-get 'device_name p) "Device"))
                 (pl (or (alist-get 'platform p) ""))
                 (seq (or (alist-get 'last_seq p) 0))
                 (seen (or (alist-get 'last_seen_at p) 0))
                 (tabs (append (alist-get 'open_tabs p) nil)))
            (insert (format "\n* %s [%s, seq #%s, seen %s] (%d open tab%s)\n"
                            dn pl seq
                            (if (and (numberp seen) (> seen 0))
                                (format-time-string "%Y-%m-%d %H:%M" (seconds-to-time seen))
                              "-")
                            (length tabs)
                            (if (= (length tabs) 1) "" "s")))
            (dolist (tb tabs)
              (let ((u (or (alist-get 'url tb) ""))
                    (ttl (or (alist-get 'title tb) ""))
                    (pin (eq (alist-get 'pinned tb) t)))
                (let ((start (point)))
                  (insert (format "    %s%s  (%s)\n"
                                  (if pin "[Pinned] " "")
                                  (if (string-empty-p ttl) u ttl)
                                  u))
                  (add-text-properties start (point)
                                       (list 'egfx-sync-tab-url u
                                             'help-echo "RET: open this peer tab locally"))))))))
      (special-mode)
      (use-local-map egfx-browser--sync-status-map)
      (goto-char (point-min)))))

(defun egfx-browser--sync-refresh-status-buffer ()
  "Refresh `*Browser Sync*' in place if currently open."
  (when-let* ((b (get-buffer "*Browser Sync*"))
              ((buffer-live-p b))
              ((egfx-browser--client-connected-p))
              ((egfx-browser--client-has-capability-p "sync"))
              (st (ignore-errors (egfx-browser--client-rpc-sync "sync.status" nil 2.0))))
    (egfx-browser--sync-render-status-buffer b st)))

(defun egfx-browser-sync-status ()
  "Display E2EE Sync account status, peer devices, and open peer tabs (`A Y')."
  (interactive)
  (egfx-browser--client-require-capability "sync" "Cross-device E2EE sync")
  (let* ((st (egfx-browser--client-rpc-sync "sync.status" nil 4.0))
         (buf (get-buffer-create "*Browser Sync*")))
    (egfx-browser--sync-render-status-buffer buf st)
    (when (called-interactively-p 'any)
      (egfx-browser--display-workspace-buffer buf 'report))
    st))

(provide 'egfx-browser-sync)
;;; egfx-browser-sync.el ends here
