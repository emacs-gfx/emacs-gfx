;;; egfx-browser-passwords.el --- AEAD password vault, auth-source/pass bridge & web autofill -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Dual-source password manager and anti-phishing web form autofill for
;; `egfx-browser':
;;   1. Built-in AEAD-encrypted `vault_credentials' (managed by `egfx-meshd',
;;      unlocked via OS Keychain / Secret Service / Windows DPAPI / `0600' seal,
;;      and synced end-to-end encrypted across devices).
;;   2. Direct read bridge to Emacs `auth-source' (`~/.authinfo.gpg', OS
;;      keychains, and Unix `pass' `~/.password-store' via built-in
;;      `auth-source-pass').
;;   3. Strict anti-phishing & zero-silent-injection security gates:
;;      - Never populates DOM `<input type="password">' on page load without an
;;        explicit user gesture (`C-c C-p', `A f', or clicking the EGAF `KEY' pill).
;;      - Verifies authoritative host-side `egfx-browser--url' origin before
;;        revealing or injecting secrets (hard-blocking `https://' -> `http://'
;;        downgrades and cross-origin `<iframe>' requests).
;;      - Supports 2-step login capture, non-blocking post-login `SAVE KEY?'
;;        chrome prompts, CSPRNG strong password generation, RFC 6238 TOTP 2FA
;;        autofill, CSV migration import, and automatic 30s clipboard scrubbing.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'subr-x)
(require 'url-parse)
(require 'auth-source)
(require 'tabulated-list)
(require 'egfx-browser-backend)
(require 'egfx-browser-store)
(require 'egfx-browser-popup)
(require 'egfx-browser-client)

(declare-function egfx-browser-eval-js "egfx-browser-app" (script &optional callback))
(declare-function egfx-browser-focus-web "egfx-browser-app" ())
(declare-function egfx-browser-open "egfx-browser-app" (&optional url-or-query other-window))
(declare-function egfx-browser--active-browser-buffer "egfx-browser-app" ())
(declare-function egfx-browser--refresh-chrome "egfx-browser-app" ())
(declare-function egfx-browser--refresh-all-chrome "egfx-browser-app" ())
(declare-function egfx-browser--origin-of "egfx-browser-app" (url))
(declare-function egfx-browser--sync-schedule-debounced "egfx-browser-sync" (&optional delay))

(defvar egfx-browser--url)
(defvar egfx-browser--private)
(defvar egfx-browser--canvas)
(defvar egfx-browser-load-finished-functions)
(defvar egfx-browser-message-hook)

;; ---------------------------------------------------------------------------
;; Public Customization (zero `-mode' suffixes on non-mode variables)
;; ---------------------------------------------------------------------------

(defcustom egfx-browser-password-sources
  '((vault :read t :write t)
    (auth-source :read t :write nil))
  "Ordered credential sources consulted by `egfx-browser-password-fill'.
Supported source symbols:
- `vault': Built-in AEAD-encrypted `egfx-browser' credential vault (supports
  save-on-login, TOTP 2FA codes, password history, and multi-device E2EE sync).
- `auth-source': Standard Emacs `auth-source' backends (`~/.authinfo.gpg',
  OS Keychain / Secret Service, and `~/.password-store' when `auth-source-pass'
  is enabled)."
  :type '(repeat (cons (choice (const :tag "Encrypted Browser Vault" vault)
                               (const :tag "Emacs auth-source / pass" auth-source))
                       (plist :key-type symbol :value-type boolean)))
  :group 'egfx-browser)

(defcustom egfx-browser-password-offer-save t
  "When non-nil, offer a non-blocking Save/Update prompt on login submissions.
Private (`PRIV') tabs and origins marked \"never save\" never prompt."
  :type 'boolean
  :group 'egfx-browser)

(defcustom egfx-browser-password-clipboard-clear-seconds 30
  "Seconds before copied passwords or TOTP codes are scrubbed from clipboard.
Set to nil or 0 to keep copied secrets in `kill-ring' indefinitely."
  :type '(choice (const :tag "Do not auto-clear" nil)
                 (number :tag "Seconds"))
  :group 'egfx-browser)

(defcustom egfx-browser-password-default-length 20
  "Default character length used by `egfx-browser-password-generate'."
  :type 'integer
  :group 'egfx-browser)

;; ---------------------------------------------------------------------------
;; Buffer-Local & Ephemeral State
;; ---------------------------------------------------------------------------

(defvar-local egfx-browser--pw-form-info nil
  "Latest detected login form metadata plist on the active page, or nil.
Keys: `:origin', `:has-username', `:has-password', `:has-new-password',
and `:has-otp'.")

(defvar-local egfx-browser--pw-match-count 0
  "Number of saved credentials matching the current buffer's URL.")

(defvar-local egfx-browser--pw-pending-save nil
  "Pending submitted credential plist awaiting user Save/Dismiss action.
Keys: `:origin', `:url', `:username', `:password', `:expires-at', and
`:is-update'.  Survives post-login redirects for 90 seconds.")

(defvar egfx-browser--pw-clipboard-timer nil
  "Timer scheduled to scrub a copied secret from `kill-ring' and clipboard.")

(defvar egfx-browser--pw-filter-query ""
  "Current substring filter active in `*Browser Passwords*'.")

;; ---------------------------------------------------------------------------
;; Origin Helpers, Clipboard Scrubbing & `auth-source' / `pass' Read Bridge
;; ---------------------------------------------------------------------------

(defun egfx-browser--pw-parse-origin (url)
  "Return `(ORIGIN HOST SECURE-P)' for HTTP(S) URL, or nil."
  (when (and (stringp url) (not (string-empty-p url)))
    (let* ((u (url-generic-parse-url url))
           (scheme (and u (url-type u) (downcase (url-type u))))
           (host (and u (url-host u) (downcase (url-host u))))
           (port (and u (url-portspec u)))
           (def-port (cond ((equal scheme "https") 443)
                           ((equal scheme "http") 80)
                           (t nil))))
      (when (and (member scheme '("https" "http"))
                 (stringp host)
                 (not (string-empty-p host)))
        (let* ((loopback-p (member host '("localhost" "127.0.0.1" "::1" "[::1]")))
               (orig (if (and port (not (eql port def-port)))
                         (format "%s://%s:%d" scheme host port)
                       (format "%s://%s" scheme host))))
          (list orig host (or (equal scheme "https") loopback-p)))))))

(defun egfx-browser--pw-source-enabled-p (source-sym op)
  "Return non-nil when SOURCE-SYM allows OP (`:read' or `:write')."
  (let ((entry (assq source-sym egfx-browser-password-sources)))
    (and entry (plist-get (cdr entry) op) t)))

(defun egfx-browser--pw-copy-secret-temporarily (secret label)
  "Copy SECRET to `kill-ring' and auto-scrub after configured timeout."
  (when (and (stringp secret) (not (string-empty-p secret)))
    (when (timerp egfx-browser--pw-clipboard-timer)
      (cancel-timer egfx-browser--pw-clipboard-timer)
      (setq egfx-browser--pw-clipboard-timer nil))
    (kill-new secret)
    (let ((secs egfx-browser-password-clipboard-clear-seconds))
      (if (and (numberp secs) (> secs 0))
          (progn
            (setq egfx-browser--pw-clipboard-timer
                  (run-at-time
                   secs nil
                   (lambda (expected)
                     (setq egfx-browser--pw-clipboard-timer nil)
                     (setq kill-ring (cl-remove-if (lambda (s) (string= s expected)) kill-ring))
                     (setq kill-ring-yank-pointer kill-ring)
                     (when (and (display-graphic-p)
                                (fboundp 'gui-get-selection)
                                (fboundp 'gui-set-selection)
                                (equal (ignore-errors (gui-get-selection 'CLIPBOARD)) expected))
                       (ignore-errors (gui-set-selection 'CLIPBOARD ""))))
                   secret))
            (egfx-browser--notify "%s copied (auto-clears in %ds)" label (round secs)))
        (egfx-browser--notify "%s copied" label)))))

(defun egfx-browser--pw-auth-source-candidates (url)
  "Query Emacs `auth-source' (including `pass') safely for web login on URL.
Filters strictly to HTTPS/HTTP web ports so SSH (`:port 22') or DB secrets
in `~/.authinfo.gpg' are never exposed to web autofill."
  (when (egfx-browser--pw-source-enabled-p 'auth-source :read)
    (when-let* ((parsed (egfx-browser--pw-parse-origin url))
                (orig (nth 0 parsed))
                (host (nth 1 parsed))
                (secure-p (nth 2 parsed)))
      ;; Never offer `auth-source' web passwords on non-loopback plain HTTP!
      (when secure-p
        (let* ((u (url-generic-parse-url url))
               (scheme (downcase (or (url-type u) "https")))
               (port (or (url-portspec u) (if (equal scheme "https") 443 80)))
               (ports (delete-dups (list port (number-to-string port) scheme "https" "443")))
               (bare-host (if (string-prefix-p "www." host) (substring host 4) host))
               (hosts (delete-dups (list host orig bare-host)))
               (seen (make-hash-table :test #'equal))
               (out nil))
          (dolist (h hosts)
            (dolist (entry (ignore-errors
                             (auth-source-search :host h :port ports :max 25)))
              (let* ((ep (plist-get entry :port))
                     ;; Reject entries explicitly pinned to non-web ports (e.g. 22, 5432, 3306)
                     (bad-port-p
                      (and ep
                           (not (member ep ports))
                           (not (member (format "%s" ep)
                                        (mapcar (lambda (x) (format "%s" x)) ports)))))
                     (user (or (plist-get entry :user) ""))
                     (sec (plist-get entry :secret))
                     (key (format "%s\0%s" orig user)))
                (when (and (not bad-port-p)
                           sec
                           (not (gethash key seen)))
                  (puthash key t seen)
                  (push (list :source 'auth-source
                              :cred-id (format "auth:%s:%s" h user)
                              :origin orig
                              :host h
                              :username user
                              :has-totp nil
                              :exact-origin t
                              :secret-fn (if (functionp sec)
                                             sec
                                           (let ((v sec)) (lambda () v))))
                        out)))))
          (nreverse out))))))

(defun egfx-browser--pw-vault-match-candidates (url)
  "Return matching vault credential plists for URL from `egfx-meshd'."
  (when (and (egfx-browser--pw-source-enabled-p 'vault :read)
             (egfx-browser--client-ui-capability-p "vault"))
    (let* ((res (ignore-errors
                  (egfx-browser--client-rpc-sync
                   "vault.match" `(("url" . ,url) ("allow_subdomain" . t)) 3.0)))
           (creds (append (alist-get 'credentials res) nil))
           (out nil))
      (dolist (c creds)
        (push (list :source 'vault
                    :cred-id (alist-get 'cred_id c)
                    :origin (or (alist-get 'origin c) "")
                    :host (or (alist-get 'host c) "")
                    :username (or (alist-get 'username c) "")
                    :has-totp (eq (alist-get 'has_totp c) t)
                    :exact-origin (not (null (alist-get 'exact_origin c)))
                    :last-used-at (or (alist-get 'last_used_at c) 0.0)
                    :updated-at (or (alist-get 'updated_at c) 0.0))
              out))
      (nreverse out))))

(defun egfx-browser--pw-all-candidates (url)
  "Aggregate deduplicated autofill candidates for URL across sources."
  (let ((seen (make-hash-table :test #'equal))
        (out nil))
    (dolist (spec egfx-browser-password-sources)
      (when (plist-get (cdr spec) :read)
        (let ((items (pcase (car spec)
                       ('vault (egfx-browser--pw-vault-match-candidates url))
                       ('auth-source (egfx-browser--pw-auth-source-candidates url))
                       (_ nil))))
          (dolist (it items)
            (let ((dedup-key (format "%s\0%s"
                                     (or (plist-get it :origin) "")
                                     (or (plist-get it :username) ""))))
              (unless (gethash dedup-key seen)
                (puthash dedup-key t seen)
                (push it out)))))))
    (nreverse out)))

;; ---------------------------------------------------------------------------
;; JS Autofill Asset Injection & Execution
;; ---------------------------------------------------------------------------

(defun egfx-browser--pw-autofill-call (buf js-expr &optional callback)
  "Evaluate JS-EXPR on `window.__egfxAutofill' in BUF, lazy-loading asset."
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (let* ((sentinel (egfx-browser--asset-sentinel "autofill-engine"))
             (miss-js (egfx-browser--asset-missing-check-js "autofill-engine" "af"))
             (probe-js (format "(function(){var af=window.__egfxAutofill;if(%s)return '%s';return JSON.stringify(%s);})()"
                               miss-js sentinel js-expr)))
        (egfx-browser-eval-js
         probe-js
         (lambda (ok val)
           (if (and ok (equal val sentinel))
               (let ((bundle (or (egfx-browser--asset-guarded-source "autofill-engine") "")))
                 (if (string-empty-p bundle)
                     (when callback (funcall callback nil nil))
                   (with-current-buffer buf
                     (egfx-browser-eval-js
                      (concat bundle "\n" probe-js)
                      (lambda (ok2 val2)
                        (let ((parsed (and ok2 (stringp val2)
                                           (not (equal val2 sentinel))
                                           (ignore-errors
                                             (json-parse-string val2 :object-type 'plist
                                                                :false-object nil
                                                                :null-object nil)))))
                          (when callback (funcall callback (and ok2 (consp parsed)) parsed))))))))
             (let ((parsed (and ok (stringp val)
                                (ignore-errors
                                  (json-parse-string val :object-type 'plist
                                                     :false-object nil
                                                     :null-object nil)))))
               (when callback (funcall callback (and ok (consp parsed)) parsed))))))))))

(defun egfx-browser--pw-pending-live-p (&optional buf)
  "Return live `egfx-browser--pw-pending-save' plist in BUF, or nil."
  (with-current-buffer (or buf (current-buffer))
    (when egfx-browser--pw-pending-save
      (if (> (float-time) (or (plist-get egfx-browser--pw-pending-save :expires-at) 0.0))
          (progn
            (setq egfx-browser--pw-pending-save nil)
            nil)
        egfx-browser--pw-pending-save))))

(defun egfx-browser--pw-chrome-badge-state (buf)
  "Return chrome pill descriptor `(:kind SYM :label STR)' for BUF, or nil."
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (cond
       ((egfx-browser--pw-pending-live-p buf)
        (list :kind 'save
              :label (if (plist-get egfx-browser--pw-pending-save :is-update)
                         "UPDATE KEY?"
                       "SAVE KEY?")))
       ((and egfx-browser--pw-form-info
             (or (plist-get egfx-browser--pw-form-info :has-password)
                 (plist-get egfx-browser--pw-form-info :has-otp)
                 (plist-get egfx-browser--pw-form-info :has-username))
             (> (or egfx-browser--pw-match-count 0) 0))
        (list :kind 'fill
              :label (if (> egfx-browser--pw-match-count 1)
                         (format "KEY %d" egfx-browser--pw-match-count)
                       "KEY")))
       ((and egfx-browser--pw-form-info
             (plist-get egfx-browser--pw-form-info :has-new-password))
        (list :kind 'gen :label "GEN KEY"))
       (t nil)))))

(defun egfx-browser--pw-refresh-match-count-async (buf)
  "Asynchronously update `egfx-browser--pw-match-count' for BUF."
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (let ((url (or egfx-browser--url "")))
        (if (null (egfx-browser--pw-parse-origin url))
            (setq egfx-browser--pw-match-count 0)
          (let ((auth-cnt (length (egfx-browser--pw-auth-source-candidates url))))
            (if (and (egfx-browser--pw-source-enabled-p 'vault :read)
                     (egfx-browser--client-connected-p)
                     (egfx-browser--client-has-capability-p "vault"))
                (egfx-browser--client-rpc
                 "vault.match"
                 `(("url" . ,url) ("allow_subdomain" . t))
                 (lambda (res)
                   (when (buffer-live-p buf)
                     (with-current-buffer buf
                       (let ((vcnt (length (append (alist-get 'credentials res) nil))))
                         (setq egfx-browser--pw-match-count (+ auth-cnt vcnt))
                         (egfx-browser--refresh-chrome)))))
                 (lambda (_err)
                   (when (buffer-live-p buf)
                     (with-current-buffer buf
                       (setq egfx-browser--pw-match-count auth-cnt)))))
              (setq egfx-browser--pw-match-count auth-cnt))))))))

(defun egfx-browser--pw-on-page-loaded (&optional buffer)
  "Arm passive login form detection after BUFFER loads an HTTP(S) page."
  (let ((buf (or buffer (current-buffer))))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        ;; Prune expired pending save, but keep a fresh one (<90s) across post-login redirect!
        (egfx-browser--pw-pending-live-p buf)
        (setq egfx-browser--pw-form-info nil)
        (when (egfx-browser--pw-parse-origin egfx-browser--url)
          (egfx-browser--pw-refresh-match-count-async buf)
          (egfx-browser--pw-autofill-call
           buf
           "af.arm()"
           (lambda (ok info)
             (when (and ok (buffer-live-p buf) (plist-get info :ok))
               (with-current-buffer buf
                 (setq egfx-browser--pw-form-info
                       (list :origin (plist-get info :origin)
                             :has-username (plist-get info :hasUsername)
                             :has-password (plist-get info :hasPassword)
                             :has-new-password (plist-get info :hasNewPassword)
                             :has-otp (plist-get info :hasOtp)))
                 (egfx-browser--refresh-chrome))))))))))

(defun egfx-browser--pw-on-web-message (buf msg)
  "Handle `egfx:auth-form:*' and `egfx:pw-submit:*' messages from WebView BUF."
  (when (and (buffer-live-p buf) (stringp msg))
    (cond
     ((string-prefix-p "egfx:auth-form:" msg)
      (when-let* ((raw (substring msg (length "egfx:auth-form:")))
                  (info (ignore-errors
                          (json-parse-string raw :object-type 'plist
                                             :false-object nil
                                             :null-object nil))))
        (with-current-buffer buf
          (setq egfx-browser--pw-form-info
                (list :origin (plist-get info :origin)
                      :has-username (plist-get info :hasUsername)
                      :has-password (plist-get info :hasPassword)
                      :has-new-password (plist-get info :hasNewPassword)
                      :has-otp (plist-get info :hasOtp)))
          (egfx-browser--pw-refresh-match-count-async buf)
          (egfx-browser--refresh-chrome))))

     ((string-prefix-p "egfx:pw-submit:" msg)
      (with-current-buffer buf
        (when (and egfx-browser-password-offer-save
                   (not egfx-browser--private)
                   (egfx-browser--pw-source-enabled-p 'vault :write))
          (when-let* ((raw (substring msg (length "egfx:pw-submit:")))
                      (sub (ignore-errors
                             (json-parse-string raw :object-type 'plist
                                                :false-object nil
                                                :null-object nil)))
                      (sub-orig (plist-get sub :origin))
                      (pw (plist-get sub :password))
                      ((and (stringp pw) (not (string-empty-p pw))))
                      (top-parsed (egfx-browser--pw-parse-origin egfx-browser--url))
                      (top-orig (nth 0 top-parsed))
                      ;; Strict origin match between authoritative buffer URL & submitted form!
                      ((equal sub-orig top-orig)))
            (let* ((raw-user (string-trim (or (plist-get sub :username) "")))
                   (prev-pend (egfx-browser--pw-pending-live-p buf))
                   (user (if (and (string-empty-p raw-user)
                                  prev-pend
                                  (equal (plist-get prev-pend :origin) top-orig)
                                  (not (string-empty-p (or (plist-get prev-pend :username) ""))))
                             (plist-get prev-pend :username)
                           raw-user))
                   (mres (and (egfx-browser--client-ui-capability-p "vault")
                              (ignore-errors
                                (egfx-browser--client-rpc-sync
                                 "vault.match"
                                 `(("url" . ,top-orig) ("allow_subdomain" . :json-false))
                                 2.0))))
                   (never-p (eq (alist-get 'never_save mres) t))
                   (existing (cl-find-if
                              (lambda (c)
                                (and (equal (alist-get 'origin c) top-orig)
                                     (equal (or (alist-get 'username c) "") user)))
                              (append (alist-get 'credentials mres) nil))))
              (unless never-p
                (setq egfx-browser--pw-pending-save
                      (list :origin top-orig
                            :url egfx-browser--url
                            :username user
                            :password pw
                            :is-update (not (null existing))
                            :expires-at (+ (float-time) 90.0)))
                (egfx-browser--refresh-chrome)
                (egfx-browser--notify
                 "%s password for %s on %s? Click [%s] or press C-c C-p"
                 (if existing "Update" "Save")
                 (if (string-empty-p user) "(account)" user)
                 top-orig
                 (if existing "UPDATE KEY?" "SAVE KEY?")))))))))))

(defun egfx-browser--pw-dismiss-pending (&optional never-for-site buf)
  "Dismiss pending save on BUF; with NEVER-FOR-SITE, blacklist origin."
  (with-current-buffer (or buf (current-buffer))
    (let ((pend (egfx-browser--pw-pending-live-p)))
      (setq egfx-browser--pw-pending-save nil)
      (egfx-browser--refresh-chrome)
      (when (and never-for-site pend (plist-get pend :origin))
        (egfx-browser--client-require-capability "vault" "Password vault")
        (egfx-browser--client-rpc-sync
         "vault.never_save"
         `(("origin" . ,(plist-get pend :origin)) ("never" . t))
         3.0)
        (egfx-browser--pw-maybe-trigger-sync)
        (egfx-browser--notify "Will never offer to save passwords on %s"
                              (plist-get pend :origin))))))

(defun egfx-browser--pw-maybe-trigger-sync ()
  "Notify `egfx-browser-sync' to schedule a debounced background sync."
  (when (fboundp 'egfx-browser--sync-schedule-debounced)
    (egfx-browser--sync-schedule-debounced 6.0)))

;; ---------------------------------------------------------------------------
;; Public Interactive Password Commands
;; ---------------------------------------------------------------------------

(defun egfx-browser-password-save (&optional url username password totp)
  "Save or update a credential in `egfx-browser''s encrypted password vault.
When a pending login submission was captured on the current tab and called
interactively without arguments, prompts (`y' save, `n' dismiss, `!' never
for this site).  Otherwise prompts for URL/origin, USERNAME, PASSWORD, and
optional TOTP secret."
  (interactive)
  (egfx-browser--client-require-capability "vault" "Encrypted password vault")
  (let* ((buf (or (and (derived-mode-p 'egfx-browser-mode) (current-buffer))
                  (and (fboundp 'egfx-browser--active-browser-buffer)
                       (egfx-browser--active-browser-buffer))))
         (pend (and (null url) (null password) (buffer-live-p buf)
                    (egfx-browser--pw-pending-live-p buf))))
    (if (and pend (called-interactively-p 'any) (not current-prefix-arg))
        (let* ((orig (plist-get pend :origin))
               (u0 (or (plist-get pend :username) ""))
               (upd-p (plist-get pend :is-update))
               (ch (read-char-choice
                    (format "%s password for %s on %s? [y]es / [e]dit user / [n]o / [!]never: "
                            (if upd-p "Update" "Save")
                            (if (string-empty-p u0) "(no username)" u0)
                            orig)
                    '(?y ?Y ?\r ?e ?E ?n ?N ?q ?!))))
          (cond
           ((memq ch '(?!))
            (egfx-browser--pw-dismiss-pending t buf)
            nil)
           ((memq ch '(?n ?N ?q))
            (egfx-browser--pw-dismiss-pending nil buf)
            (egfx-browser--notify "Dismissed password save")
            nil)
           (t
            (let ((final-user (if (memq ch '(?e ?E))
                                  (string-trim (read-string (format "Username for %s: " orig) u0))
                                u0)))
              (with-current-buffer buf
                (setq egfx-browser--pw-pending-save nil)
                (egfx-browser--refresh-chrome))
              (let ((res (egfx-browser--client-rpc-sync
                          "vault.save"
                          `(("url" . ,orig)
                            ("username" . ,final-user)
                            ("password" . ,(plist-get pend :password)))
                          4.0)))
                (when (buffer-live-p buf)
                  (egfx-browser--pw-refresh-match-count-async buf))
                (egfx-browser--pw-refresh-manager-buffer)
                (egfx-browser--pw-maybe-trigger-sync)
                (egfx-browser--notify "%s password for %s on %s"
                                      (if upd-p "Updated" "Saved")
                                      (if (string-empty-p final-user) orig final-user)
                                      orig)
                res)))))
      (let* ((def-url (or url
                          (and pend (plist-get pend :origin))
                          (and (buffer-live-p buf)
                               (car (egfx-browser--pw-parse-origin
                                     (buffer-local-value 'egfx-browser--url buf))))
                          "https://"))
             (in-url (if url url (string-trim (read-string "Site URL or origin: " def-url))))
             (in-user (if username
                          username
                        (string-trim
                         (read-string (format "Username for %s: " in-url)
                                      (and pend (plist-get pend :username))))))
             (in-pw (if (and (stringp password) (not (string-empty-p password)))
                        password
                      (read-passwd (format "Password for %s@%s: " in-user in-url)
                                   nil (and pend (plist-get pend :password)))))
             (in-totp (if totp
                          totp
                        (when (called-interactively-p 'any)
                          (string-trim
                           (read-string "Optional TOTP secret or otpauth:// (empty for none): "))))))
        (when (and (buffer-live-p buf) pend)
          (with-current-buffer buf
            (setq egfx-browser--pw-pending-save nil)
            (egfx-browser--refresh-chrome)))
        (let ((res (egfx-browser--client-rpc-sync
                    "vault.save"
                    `(("url" . ,in-url)
                      ("username" . ,in-user)
                      ("password" . ,in-pw)
                      ,@(when (and (stringp in-totp) (not (string-empty-p in-totp)))
                          `(("totp" . ,in-totp))))
                    4.0)))
          (when (buffer-live-p buf)
            (egfx-browser--pw-refresh-match-count-async buf))
          (egfx-browser--pw-refresh-manager-buffer)
          (egfx-browser--pw-maybe-trigger-sync)
          (when (called-interactively-p 'any)
            (egfx-browser--notify "Saved credential for %s on %s" in-user in-url))
          res)))))

(defun egfx-browser-password-fill (&optional choose)
  "Autofill login credentials (and optional TOTP 2FA) into the active web page.
If a pending login submission is waiting to be saved on this tab and CHOOSE is
nil, offers to save it first.  Never injects passwords across mismatched or
downgraded (`https://' -> `http://') origins or into cross-origin iframes.
With prefix argument CHOOSE (`C-u'), always prompts to pick an account."
  (interactive "P")
  (let ((buf (or (and (derived-mode-p 'egfx-browser-mode) (current-buffer))
                 (and (fboundp 'egfx-browser--active-browser-buffer)
                      (egfx-browser--active-browser-buffer))
                 (user-error "No active egfx-browser buffer"))))
    (with-current-buffer buf
      (if (and (not choose) (egfx-browser--pw-pending-live-p buf))
          (call-interactively #'egfx-browser-password-save)
        (let* ((top-url (or egfx-browser--url ""))
               (parsed (or (egfx-browser--pw-parse-origin top-url)
                           (user-error "Autofill requires an HTTP(S) page (current: %s)" top-url)))
               (top-origin (nth 0 parsed))
               (cands (egfx-browser--pw-all-candidates top-url)))
          (when (null cands)
            (if (and egfx-browser--pw-form-info
                     (plist-get egfx-browser--pw-form-info :has-new-password))
                (user-error "No saved login for %s (use `A g' / `egfx-browser-password-generate' for new password)"
                            top-origin)
              (user-error "No saved credentials found for %s" top-origin)))
          (let* ((need-pick (or choose
                                (> (length cands) 1)
                                (not (plist-get (car cands) :exact-origin))))
                 (picked
                  (if (not need-pick)
                      (car cands)
                    (let* ((table
                            (mapcar
                             (lambda (c)
                               (let* ((u (plist-get c :username))
                                      (o (plist-get c :origin))
                                      (src (plist-get c :source))
                                      (2fa (if (plist-get c :has-totp) " · 2FA" ""))
                                      (sub (if (plist-get c :exact-origin) "" " · subdomain"))
                                      (lbl (format "%s  [%s · %s%s%s]"
                                                   (if (string-empty-p u) "(no username)" u)
                                                   o src 2fa sub)))
                                 (cons lbl c)))
                             cands))
                           (sel (completing-read
                                 (format "Autofill %s: " top-origin)
                                 (mapcar #'car table) nil t)))
                      (cdr (assoc sel table))))))
            (unless picked
              (user-error "Autofill canceled"))
            (let* ((src (plist-get picked :source))
                   (allow-sub (not (plist-get picked :exact-origin)))
                   (secret-alist
                    (pcase src
                      ('vault
                       (egfx-browser--client-rpc-sync
                        "vault.reveal"
                        `(("cred_id" . ,(plist-get picked :cred-id))
                          ("top_frame_url" . ,top-url)
                          ("allow_subdomain" . ,(if allow-sub t :json-false)))
                        4.0))
                      ('auth-source
                       (let ((fn (plist-get picked :secret-fn)))
                         `((username . ,(plist-get picked :username))
                           (password . ,(or (and (functionp fn) (funcall fn)) "")))))
                      (_ nil)))
                   (fill-user (or (alist-get 'username secret-alist) ""))
                   (fill-pw (or (alist-get 'password secret-alist) ""))
                   (fill-totp (or (alist-get 'totp_code secret-alist) ""))
                   (js-arg (json-encode
                            `(("username" . ,fill-user)
                              ("password" . ,fill-pw)
                              ("totp" . ,fill-totp)
                              ("expectedOrigin" . ,top-origin)))))
              (when (string-empty-p fill-pw)
                (user-error "Resolved password is empty"))
              (when egfx-browser--canvas
                (ignore-errors (egfx-browser-focus-web)))
              (egfx-browser--pw-autofill-call
               buf
               (format "af.fill(%s)" js-arg)
               (lambda (ok reply)
                 (cond
                  ((and ok (plist-get reply :ok))
                   (if (and (not (string-empty-p fill-totp))
                            (not (plist-get reply :filledOtp)))
                       (egfx-browser--pw-copy-secret-temporarily
                        fill-totp
                        (format "Filled %s on %s; 2FA code %s"
                                (if (string-empty-p fill-user) "login" fill-user)
                                top-origin fill-totp))
                     (egfx-browser--notify
                      "Autofilled %s on %s%s"
                      (if (string-empty-p fill-user) "credentials" fill-user)
                      top-origin
                      (if (plist-get reply :filledOtp) " (+ 2FA)" ""))))
                  (t
                   (let ((reason (or (and (consp reply) (plist-get reply :reason))
                                     "no visible login field")))
                     (egfx-browser--notify "Could not autofill page (%s)" reason)))))))))))))

(defun egfx-browser-password-generate (&optional passphrase length)
  "Generate a strong CSPRNG password, fill password fields, and copy it.
With prefix argument PASSPHRASE (`C-u'), generate a 4-word memorable passphrase.
Stages a non-blocking `SAVE KEY?' prompt on non-private HTTP(S) tabs."
  (interactive "P")
  (egfx-browser--client-require-capability "vault" "Password generator")
  (let* ((use-phrase (and passphrase t))
         (len (or length (if use-phrase 4 egfx-browser-password-default-length)))
         (res (egfx-browser--client-rpc-sync
               "vault.generate_password"
               `(("length" . ,len)
                 ("symbols" . t)
                 ("passphrase" . ,(if use-phrase t :json-false)))
               3.0))
         (pwd (or (alist-get 'password res) ""))
         (buf (or (and (derived-mode-p 'egfx-browser-mode) (current-buffer))
                  (and (fboundp 'egfx-browser--active-browser-buffer)
                       (egfx-browser--active-browser-buffer)))))
    (when (string-empty-p pwd)
      (error "Failed to generate password"))
    (egfx-browser--pw-copy-secret-temporarily pwd "Generated password")
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (when-let* ((parsed (egfx-browser--pw-parse-origin egfx-browser--url))
                    (top-origin (nth 0 parsed)))
          (unless egfx-browser--private
            (setq egfx-browser--pw-pending-save
                  (list :origin top-origin
                        :url egfx-browser--url
                        :username ""
                        :password pwd
                        :is-update nil
                        :expires-at (+ (float-time) 180.0)))
            (egfx-browser--refresh-chrome))
          (let ((js-arg (json-encode
                         `(("password" . ,pwd)
                           ("expectedOrigin" . ,top-origin)
                           ("onlyGenerated" . t)))))
            (egfx-browser--pw-autofill-call
             buf
             (format "af.fill(%s)" js-arg)
             (lambda (ok reply)
               (when (and ok (plist-get reply :ok))
                 (egfx-browser--notify
                  "Filled generated password into %d field(s) on %s (copied; click [SAVE KEY?] to store)"
                  (or (plist-get reply :filledCount) 1)
                  top-origin))))))))
    pwd))

(defun egfx-browser-import-passwords-csv (file)
  "Import saved passwords from browser CSV FILE into the AEAD vault.
Supports Chrome, Edge, Brave, Firefox, Safari, Bitwarden, and 1Password."
  (interactive "fImport passwords from CSV file: ")
  (egfx-browser--client-require-capability "vault" "CSV password import")
  (let* ((exp (expand-file-name file))
         (_ (unless (file-readable-p exp)
              (user-error "CSV file is not readable: %s" exp)))
         (res (egfx-browser--client-rpc-sync
               "vault.import_csv" `(("file" . ,exp)) 15.0))
         (imp (or (alist-get 'imported res) 0))
         (skp (or (alist-get 'skipped res) 0)))
    (egfx-browser--pw-refresh-manager-buffer)
    (egfx-browser--pw-maybe-trigger-sync)
    (when (and (called-interactively-p 'any)
               (> imp 0)
               (file-writable-p exp)
               (y-or-n-p (format "Imported %d password(s) (%d skipped). Delete plaintext CSV \"%s\" now for security? "
                                 imp skp (abbreviate-file-name exp))))
      (delete-file exp))
    (egfx-browser--notify "Imported %d password(s) into encrypted vault (%d skipped)" imp skp)
    res))

(defun egfx-browser-vault-lock ()
  "Lock the in-memory MasterKey of `egfx-browser''s encrypted password vault."
  (interactive)
  (egfx-browser--client-require-capability "vault" "Encrypted password vault")
  (let ((res (egfx-browser--client-rpc-sync "vault.lock" nil 3.0)))
    (when (called-interactively-p 'any)
      (egfx-browser--notify "egfx-browser password vault locked"))
    res))

(defun egfx-browser-vault-unlock ()
  "Unlock `egfx-browser''s encrypted password vault from OS keyring / keyfile."
  (interactive)
  (egfx-browser--client-require-capability "vault" "Encrypted password vault")
  (let ((res (egfx-browser--client-rpc-sync "vault.unlock" nil 4.0)))
    (when (called-interactively-p 'any)
      (egfx-browser--notify "egfx-browser password vault unlocked (%d saved credentials)"
                            (or (alist-get 'credential_count res) 0)))
    res))

;; ---------------------------------------------------------------------------
;; `*Browser Passwords*' Manager UI (`egfx-browser-passwords-mode')
;; ---------------------------------------------------------------------------

(defun egfx-browser--pw-format-date (ts)
  "Format floating Unix timestamp TS concisely for `*Browser Passwords*'."
  (if (and (numberp ts) (> ts 0))
      (format-time-string "%Y-%m-%d %H:%M" (seconds-to-time ts))
    "-"))

(defun egfx-browser--pw-build-rows (&optional query)
  "Build `tabulated-list-entries' for `*Browser Passwords*' matching QUERY."
  (let ((rows nil))
    (when (and (egfx-browser--pw-source-enabled-p 'vault :read)
               (egfx-browser--client-ui-capability-p "vault"))
      (let* ((res (ignore-errors
                    (egfx-browser--client-rpc-sync
                     "vault.list"
                     (if (and (stringp query) (not (string-empty-p query)))
                         `(("query" . ,query))
                       nil)
                     4.0)))
             (creds (append (alist-get 'credentials res) nil)))
        (dolist (c creds)
          (let* ((cid (alist-get 'cred_id c))
                 (orig (or (alist-get 'origin c) ""))
                 (user (or (alist-get 'username c) ""))
                 (2fa (if (eq (alist-get 'has_totp c) t) "TOTP" "-"))
                 (lu (or (alist-get 'last_used_at c) (alist-get 'updated_at c) 0)))
            (push (list (list :source 'vault :cred-id cid :origin orig :username user
                              :has-totp (eq (alist-get 'has_totp c) t))
                        (vector orig
                                (if (string-empty-p user) "(none)" user)
                                "••••••••"
                                2fa
                                "vault (E2EE)"
                                (egfx-browser--pw-format-date lu)))
                  rows)))))
    (nreverse rows)))

(defun egfx-browser--pw-current-entry ()
  "Return metadata plist for the credential at point in `*Browser Passwords*'."
  (or (tabulated-list-get-id)
      (user-error "No credential on this line")))

(defun egfx-browser--pw-refresh-manager-buffer ()
  "Refresh `*Browser Passwords*' if live."
  (when-let* ((b (get-buffer "*Browser Passwords*"))
              ((buffer-live-p b)))
    (with-current-buffer b
      (setq tabulated-list-entries
            (egfx-browser--pw-build-rows egfx-browser--pw-filter-query))
      (tabulated-list-print t))))

(defvar egfx-browser-passwords-mode-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map tabulated-list-mode-map)
    (define-key map (kbd "j") #'next-line)
    (define-key map (kbd "k") #'previous-line)
    (define-key map (kbd "RET")
                (lambda ()
                  (interactive)
                  (let ((orig (plist-get (egfx-browser--pw-current-entry) :origin)))
                    (egfx-browser-open orig))))
    (define-key map (kbd "o")
                (lambda ()
                  (interactive)
                  (let ((orig (plist-get (egfx-browser--pw-current-entry) :origin)))
                    (egfx-browser-open orig))))
    (define-key map (kbd "u")
                (lambda ()
                  (interactive)
                  (let ((u (plist-get (egfx-browser--pw-current-entry) :username)))
                    (when (string-empty-p (or u ""))
                      (user-error "This entry has no username"))
                    (kill-new u)
                    (egfx-browser--notify "Copied username: %s" u))))
    (define-key map (kbd "c")
                (lambda ()
                  (interactive)
                  (let* ((ent (egfx-browser--pw-current-entry))
                         (res (egfx-browser--client-rpc-sync
                               "vault.reveal" `(("cred_id" . ,(plist-get ent :cred-id))) 3.0))
                         (pw (or (alist-get 'password res) "")))
                    (egfx-browser--pw-copy-secret-temporarily
                     pw (format "Password for %s" (plist-get ent :origin))))))
    (define-key map (kbd "w") (lookup-key map (kbd "c")))
    (define-key map (kbd "t")
                (lambda ()
                  (interactive)
                  (let* ((ent (egfx-browser--pw-current-entry))
                         (_ (unless (plist-get ent :has-totp)
                              (user-error "No TOTP 2FA secret configured for this entry")))
                         (res (egfx-browser--client-rpc-sync
                               "vault.reveal" `(("cred_id" . ,(plist-get ent :cred-id))) 3.0))
                         (code (or (alist-get 'totp_code res) ""))
                         (rem (or (alist-get 'totp_remaining res) 0)))
                    (egfx-browser--pw-copy-secret-temporarily
                     code (format "2FA code %s (valid %ds)" code rem)))))
    (define-key map (kbd "+") #'egfx-browser-password-save)
    (define-key map (kbd "a") #'egfx-browser-password-save)
    (define-key map (kbd "e")
                (lambda ()
                  (interactive)
                  (let ((ent (egfx-browser--pw-current-entry)))
                    (egfx-browser-password-save
                     (plist-get ent :origin) (plist-get ent :username)))))
    (define-key map (kbd "d")
                (lambda ()
                  (interactive)
                  (let* ((ent (egfx-browser--pw-current-entry))
                         (orig (plist-get ent :origin))
                         (user (plist-get ent :username)))
                    (when (y-or-n-p (format "Delete saved password for %s on %s? " user orig))
                      (egfx-browser--client-rpc-sync
                       "vault.delete" `(("cred_id" . ,(plist-get ent :cred-id))) 3.0)
                      (egfx-browser--pw-refresh-manager-buffer)
                      (egfx-browser--pw-maybe-trigger-sync)
                      (egfx-browser--notify "Deleted credential for %s on %s" user orig)))))
    (define-key map (kbd "i") #'egfx-browser-import-passwords-csv)
    (define-key map (kbd "L") #'egfx-browser-vault-lock)
    (define-key map (kbd "/")
                (lambda ()
                  (interactive)
                  (setq egfx-browser--pw-filter-query
                        (string-trim (read-string "Filter passwords (site or username): "
                                                  egfx-browser--pw-filter-query)))
                  (egfx-browser--pw-refresh-manager-buffer)))
    (define-key map (kbd "g")
                (lambda ()
                  (interactive)
                  (egfx-browser--pw-refresh-manager-buffer)))
    map)
  "Keymap active in `egfx-browser-passwords-mode' buffers.")

(define-derived-mode egfx-browser-passwords-mode tabulated-list-mode "Browser-Passwords"
  "Major mode for inspecting and managing `egfx-browser' encrypted credentials.
Passwords remain AEAD-encrypted and masked at all times; press `c' to copy a
password (auto-cleared from clipboard after 30s), `t' to copy a live 6-digit
TOTP code, `u' to copy username, `+' to add, `e' to update, `d' to delete,
or `i' to import from CSV."
  (setq tabulated-list-format
        [("Site Origin" 30 t)
         ("Username" 24 t)
         ("Password" 10 nil)
         ("2FA" 6 t)
         ("Source" 14 t)
         ("Last Used" 16 t)])
  (setq tabulated-list-padding 2)
  (setq tabulated-list-sort-key '("Last Used" . t))
  (tabulated-list-init-header))

(defun egfx-browser-passwords (&optional query)
  "Open `*Browser Passwords*' manager for `egfx-browser''s encrypted vault."
  (interactive)
  (egfx-browser--client-require-capability "vault" "Encrypted password vault")
  (let ((buf (get-buffer-create "*Browser Passwords*")))
    (with-current-buffer buf
      (egfx-browser-passwords-mode)
      (setq egfx-browser--pw-filter-query (or query ""))
      (setq tabulated-list-entries
            (egfx-browser--pw-build-rows egfx-browser--pw-filter-query))
      (tabulated-list-print t))
    (egfx-browser--display-workspace-buffer buf 'manager)
    buf))

;; ---------------------------------------------------------------------------
;; Lifecycle Hook Registration
;; ---------------------------------------------------------------------------

(defun egfx-browser--pw-install-buffer-hooks ()
  "Ensure WebView autofill & credential save web-message handler is active."
  (add-hook 'egfx-browser-message-hook #'egfx-browser--pw-on-web-message))

(add-hook 'egfx-browser-message-hook #'egfx-browser--pw-on-web-message)

(provide 'egfx-browser-passwords)
;;; egfx-browser-passwords.el ends here
