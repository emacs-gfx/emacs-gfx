;;; egfx-browser-client.el --- L2-A async NDJSON-RPC broker client for Emacs -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Connects an Emacs instance asynchronously to `egfx-browserd' over a local
;; Unix domain socket (macOS/Linux) or authenticated loopback TCP socket
;; (Windows).
;;
;; Responsibilities:
;;   - Auto-discovers or on-demand spawns `server/egfx_browserd.py'
;;   - Performs `client.hello' authentication and `events.subscribe' catch-up
;;   - Enforces the `egfx-browser-remote-control' opt-in security gate on
;;     live-DOM `perform' actions requested by CLI or AI agents
;;   - Synchronizes multi-client session tabs, ownership claims, detached
;;     worker proxies, and OSC 7501 parity `need=human' activity badges.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'subr-x)
(require 'egfx-browser-backend)
(require 'egfx-browser-store)
(require 'egfx-browser-session)

(declare-function egfx-browser--all-buffers "egfx-browser-app" ())
(declare-function egfx-browser--active-browser-buffer "egfx-browser-app" ())
(declare-function egfx-browser--active-profile-dir "egfx-browser-privacy" ())
(declare-function egfx-browser--format-memory-last-ingest "egfx-browser-app" (&optional info))
(declare-function egfx-browser--refresh-chrome "egfx-browser-app" ())
(declare-function egfx-browser--refresh-all-chrome "egfx-browser-app" ())
(declare-function egfx-browser--tabs-refresh-buffer "egfx-browser-tabs" ())
(declare-function egfx-browser--tabs-schedule-refresh "egfx-browser-tabs" ())
(declare-function egfx-browser--restore-session-entries "egfx-browser-tabs"
                  (entries &optional background-only skip-existing))
(declare-function egfx-browser--display-workspace-buffer "egfx-browser-popup"
                  (buffer &optional slot))
(declare-function egfx-browser--suspend-buffer "egfx-browser-app" (buffer))
(declare-function egfx-browser--apply-remote-cookies-event "egfx-browser-app" (data))
(declare-function egfx-browser--apply-remote-storage-event "egfx-browser-app" (data))
(declare-function egfx-browser--clear-remote-loopback-cache "egfx-browser-app" (&optional profile))
(declare-function egfx-browser--session-toast-active-p "egfx-browser-popup" ())
(declare-function egfx-browser--on-remote-ports-changed "egfx-browser-app" (rem added))
(declare-function egfx-browser--downloads-record-remote "egfx-browser-downloads" (data))
(declare-function egfx-browser--sync-apply-result "egfx-browser-sync" (res &optional interactive-p))
(declare-function egfx-browser--pw-refresh-manager-buffer "egfx-browser-passwords" ())
(declare-function egfx-browser--pw-refresh-match-count-async "egfx-browser-passwords" (buf))
(declare-function egfx-native-find-module "egfx" (package &optional explicit-file root-dir))
(declare-function egfx-install-native "egfx" (package &optional force expected-sha256))
(declare-function egfx-native-cache-dir "egfx" ())

(defvar egfx-browser--title)
(defvar egfx-browser--url)
(defvar egfx-browser--private)
(defvar egfx-browser--memory-last-ingest)

;; ---------------------------------------------------------------------------
;; Public Customization & Hooks (zero `-mode' suffixes)
;; ---------------------------------------------------------------------------

(defcustom egfx-browser-server-policy 'on-demand
  "Lifecycle policy for connecting Emacs to the `egfx-browserd' session broker.
- `on-demand': Auto-attach whenever a running broker is detected, and spawn
  `egfx-browserd' automatically when enabling `Remote Control', detaching
  live tabs, or calling `egfx-browser-server-connect'.
- `always': Spawn and connect to `egfx-browserd' automatically when the first
  browser tab opens.
- `disabled': Never connect to or spawn `egfx-browserd' (pure L0 SQLite WAL)."
  :type '(choice (const :tag "Attach or spawn on demand" on-demand)
                 (const :tag "Always keep broker connected" always)
                 (const :tag "Disabled (local SQLite WAL only)" disabled))
  :group 'egfx-browser)

(defvar egfx-browser--client-proc nil
  "Live `make-network-process' socket connected to `egfx-browserd', or nil.")

(defvar egfx-browser--client-authed nil
  "Non-nil once `client.hello' succeeded on `egfx-browser--client-proc'.")

(defvar egfx-browser--client-engine nil
  "Active broker engine string (`\"rust-kernel\"' or `\"python-fallback\"'), or nil.")

(defvar egfx-browser--client-capabilities nil
  "List of capability strings advertised by the connected broker, or nil.")

(defvar egfx-browser--client-kernel-auto-install-attempted nil
  "Non-nil once on-demand `egfx-install-native' for `egfx-mesh' ran this session.")

(defvar egfx-browser--client-host-auto-install-attempted nil
  "Non-nil once on-demand `egfx-install-native' for `egfx-browser-host' ran.")

(defconst egfx-browser--client-rust-base-capabilities
  '("sessions" "tabs" "remote" "proc" "memory" "watch" "syscall"
    "eye" "show" "pty" "vfs" "inbox" "route" "vault" "sync")
  "Base capabilities provided by the native Rust `egfx-meshd' kernel.")

(defconst egfx-browser--client-fallback-base-capabilities
  '("sessions" "tabs" "remote")
  "Base capabilities provided by the zero-binary Python fallback broker.")

(defun egfx-browser--client-update-capabilities (info)
  "Update cached engine and capability list from broker INFO alist."
  (when (listp info)
    (let* ((eng (alist-get 'engine info))
           (raw-caps (alist-get 'capabilities info))
           (worker-avail (eq (alist-get 'worker_available info) t))
           (eff-eng (cond
                     ((and (stringp eng) (not (string-empty-p eng))) eng)
                     ((and (integerp (alist-get 'protocol_rev info))
                           (>= (alist-get 'protocol_rev info) 14))
                      "rust-kernel")
                     (t "python-fallback")))
           (caps (cond
                  ((or (vectorp raw-caps) (listp raw-caps))
                   (let ((lst (cl-remove-if-not #'stringp (append raw-caps nil))))
                     (or lst
                         (if (equal eff-eng "rust-kernel")
                             (append egfx-browser--client-rust-base-capabilities
                                     (when worker-avail '("headless-host")))
                           (append egfx-browser--client-fallback-base-capabilities
                                   (when worker-avail '("headless-host")))))))
                  ((equal eff-eng "rust-kernel")
                   (append egfx-browser--client-rust-base-capabilities
                           (when worker-avail '("headless-host"))))
                  (t
                   (append egfx-browser--client-fallback-base-capabilities
                           (when worker-avail '("headless-host")))))))
      (setq egfx-browser--client-engine eff-eng
            egfx-browser--client-capabilities caps)))
  egfx-browser--client-capabilities)

(defun egfx-browser--client-has-capability-p (capability)
  "Return non-nil when the active broker supports CAPABILITY string."
  (when (and (stringp capability) (not (string-empty-p capability)))
    (let ((caps (or egfx-browser--client-capabilities
                    (when-let* ((info (egfx-browser--client-read-broker-info)))
                      (egfx-browser--client-update-capabilities info)))))
      (and (member capability caps) t))))

(defun egfx-browser--client-kernel-ready-p ()
  "Return non-nil when the Rust runtime kernel is running or available on disk."
  (and (not (equal (getenv "EGFX_BROWSER_FORCE_PYTHON_CTL") "1"))
       (or (equal egfx-browser--client-engine "rust-kernel")
           (let ((info (egfx-browser--client-read-broker-info)))
             (and info (equal (alist-get 'engine info) "rust-kernel")))
           (not (null (egfx-browser--client-rust-daemon-bin nil nil))))
       t))

(defun egfx-browser--client-ui-capability-p (capability)
  "Return non-nil when interactive UI menus should expose CAPABILITY.
Negotiates against the live broker's advertised `capabilities' list (hiding
unsupported features when running on `python-fallback' without an upgradable
local `egfx-meshd', when `EGFX_BROWSER_FORCE_PYTHON_CTL=1', when disconnected
with `egfx-browser-server-policy' set to `disabled', or when connected to an
older daemon that does not advertise CAPABILITY), while keeping kernel
features discoverable in `on-demand' mode when `egfx-meshd' is installed or
auto-installable."
  (and (stringp capability)
       (not (string-empty-p capability))
       (cond
        ;; 1. Live authenticated socket: honor negotiated `capabilities', or
        ;;    allow transparent live-upgrade from `python-fallback' when a
        ;;    local `egfx-meshd' binary is ready on disk.
        ((egfx-browser--client-connected-p)
         (or (egfx-browser--client-has-capability-p capability)
             (and (equal egfx-browser--client-engine "python-fallback")
                  (not (eq egfx-browser-server-policy 'disabled))
                  (not (equal (getenv "EGFX_BROWSER_FORCE_PYTHON_CTL") "1"))
                  (not (null (egfx-browser--client-rust-daemon-bin nil nil)))
                  (not (null (member capability egfx-browser--client-rust-base-capabilities))))))
        ;; 2. Cached capability snapshot from an earlier `server.status' probe
        ;;    or live `broker.json' on disk before Emacs opens a persistent socket.
        ((or egfx-browser--client-capabilities
             (and (not (eq egfx-browser-server-policy 'disabled))
                  (egfx-browser--client-read-broker-info)))
         (let* ((info (unless egfx-browser--client-capabilities
                        (egfx-browser--client-read-broker-info)))
                (_ (when info (egfx-browser--client-update-capabilities info))))
           (or (and (member capability egfx-browser--client-capabilities) t)
               (and (equal egfx-browser--client-engine "python-fallback")
                    (not (eq egfx-browser-server-policy 'disabled))
                    (not (equal (getenv "EGFX_BROWSER_FORCE_PYTHON_CTL") "1"))
                    (not (null (egfx-browser--client-rust-daemon-bin nil nil)))
                    (not (null (member capability egfx-browser--client-rust-base-capabilities)))))))
        ;; 3. Disconnected with `egfx-browser-server-policy' = `disabled':
        ;;    do not advertise daemon-backed capabilities until explicitly connected.
        ((eq egfx-browser-server-policy 'disabled)
         nil)
        ;; 4. Cold `on-demand' / `always' startup with no broker running yet:
        ;;    expose core capabilities always, and kernel capabilities when
        ;;    `egfx-meshd' is present on disk or eligible for first-use auto-install.
        ((member capability egfx-browser--client-fallback-base-capabilities)
         t)
        ((equal (getenv "EGFX_BROWSER_FORCE_PYTHON_CTL") "1")
         nil)
        ((or (not (null (egfx-browser--client-rust-daemon-bin nil nil)))
             (and (bound-and-true-p egfx-install-auto-native)
                  (not egfx-browser--client-kernel-auto-install-attempted)))
         (not (null (member capability egfx-browser--client-rust-base-capabilities))))
        (t nil))))

(defun egfx-browser--client-missing-capability-message (capability feature)
  "Build an actionable error message for missing CAPABILITY on FEATURE."
  (let* ((eng (or egfx-browser--client-engine "python-fallback"))
         (label (or feature "This feature"))
         (verb (if (and (stringp label) (string-suffix-p "s" label))
                   "require"
                 "requires")))
    (if (equal capability "headless-host")
        (format "%s %s `egfx-browser-host' (or a connected remote host), which is not installed locally. Run `M-x egfx-install-native RET egfx-browser-host' (or `make -C apps/egfx-browser/native host') and try again"
                label verb)
      (format "%s %s the native Rust runtime kernel (`egfx-meshd'), but `egfx-browser' is running `%s'. Run `M-x egfx-install-native RET egfx-mesh' (or `M-x egfx-install-update') and try again"
              label verb eng))))

(defun egfx-browser--client-require-capability (capability feature)
  "Ensure the broker supports CAPABILITY for FEATURE, or signal `user-error'.
Attempts one-time on-demand installation of `egfx-meshd' (with live upgrade
from Python fallback) or `egfx-browser-host' when auto-install is enabled."
  (let ((try-upgrade
         (lambda ()
           (if (equal capability "headless-host")
               (when (egfx-browser--client-headless-host-bin nil t)
                 (when-let* ((st (ignore-errors
                                   (egfx-browser--client-rpc-sync
                                    "server.status" nil 3.0))))
                   (egfx-browser--client-update-capabilities st)))
             (when (egfx-browser--client-rust-daemon-bin nil t)
               (egfx-browser-server-disconnect)
               (egfx-browser--client-ensure-connected t))))))
    (cond
     ((and (egfx-browser--client-connected-p)
           (egfx-browser--client-has-capability-p capability))
      t)
     ((egfx-browser--client-connected-p)
      (funcall try-upgrade)
      (unless (egfx-browser--client-has-capability-p capability)
        (signal 'user-error
                (list (egfx-browser--client-missing-capability-message
                       capability feature))))
      t)
     (t
      (let ((st (egfx-browser--client-rpc-sync "server.status" nil 4.0)))
        (when (consp st)
          (egfx-browser--client-update-capabilities st)
          (unless (egfx-browser--client-has-capability-p capability)
            (funcall try-upgrade))
          (unless (egfx-browser--client-has-capability-p capability)
            (signal 'user-error
                    (list (egfx-browser--client-missing-capability-message
                           capability feature)))))
        t)))))

(defun egfx-browser--client-push-heartbeat ()
  "Push updated `remote_control' and active session to `egfx-browserd'."
  (egfx-browser--refresh-lease)
  (when (and egfx-browser--client-proc
             (process-live-p egfx-browser--client-proc)
             egfx-browser--client-authed)
    (egfx-browser--client-rpc
     "client.heartbeat"
     (list :remote_control (if egfx-browser-remote-control t :json-false)
           :session_id (egfx-browser--active-session)))))

(defcustom egfx-browser-remote-control nil
  "When non-nil, allow authenticated local CLI and AI agents to control live tabs.
Server-plane session/tab listing and URL queueing remain available when nil,
while live-DOM actions (`extract', `eval', `cookies', `shot') are rejected
with `error=blocked' and `need=human'."
  :type 'boolean
  :set (lambda (sym val)
         (set-default sym (and val t))
         (when (fboundp 'egfx-browser--client-push-heartbeat)
           (ignore-errors (egfx-browser--client-push-heartbeat))))
  :group 'egfx-browser)

(defcustom egfx-browser-status-hook nil
  "Hook run when a browser tab's activity status changes (`OSC 7501' parity).
Each function receives a single plist argument:
  `(:tab-id STR :session STR :state STR :kind STR :message STR
    :need-human BOOL :url STR :title STR)'."
  :type 'hook
  :group 'egfx-browser)

;; ---------------------------------------------------------------------------
;; Broker Runtime Discovery & Auto-Spawn
;; ---------------------------------------------------------------------------

(defvar egfx-browser--client-rx-buf ""
  "Partial UTF-8 line accumulator for NDJSON frames from `egfx-browserd'.")

(defvar egfx-browser--client-req-seq 0
  "Monotonic JSON-RPC request counter for outbound broker calls.")

(defvar egfx-browser--client-pending (make-hash-table :test #'eql)
  "Map outbound request integer ID to `(ON-OK . ON-ERR)' callbacks.")

(defvar egfx-browser--client-last-seq 0
  "Highest event sequence number received from `egfx-browserd'.")

(defvar egfx-browser--client-broker-epoch nil
  "Cons `(PID . STARTED-AT)' identifying the broker instance of `last-seq'.")

(defvar egfx-browser--client-remote-health (make-hash-table :test #'equal)
  "Live remote gateway metadata keyed by `profile' and `session_id'.")

(defvar egfx-browser--client-fingerprint-cache nil
  "Cached `(STAMPS . HEX16)' for `egfx-browser--client-code-fingerprint'.")

(defvar egfx-browser--client-binary-fingerprint-cache nil
  "Cached `(STAMP . HEX16)' for `egfx-browser--client-binary-fingerprint'.")

(defvar egfx-browser--client-watch-timer nil
  "Lightweight timer watching for `broker.json' appearance in `on-demand' mode.")

(defvar egfx-browser--client-action-handlers (make-hash-table :test #'equal)
  "Registry mapping action name string to `(lambda (tab-id args ok-fn err-fn))'.")

(defvar egfx-browser--client-reconciling nil
  "Non-nil while applying remote broker events to local buffers.")

(defvar egfx-browser--client-active-prompts (make-hash-table :test #'equal)
  "Map active cross-client `prompt_id' strings to t until answered/dismissed.")

(defun egfx-browser--client-register-action (action fn)
  "Register handler FN for reverse RPC `client.perform' ACTION."
  (puthash action fn egfx-browser--client-action-handlers))

(defun egfx-browser--client-default-store-dir-p (store-dir)
  "Return non-nil when STORE-DIR points to the standard default profile store."
  (let ((std (expand-file-name ".emacs.d/egfx-browser/profile" "~"))
        (cur (and (stringp store-dir) (expand-file-name store-dir))))
    (and cur
         (equal (directory-file-name (if (file-exists-p cur) (file-truename cur) cur))
                (directory-file-name (if (file-exists-p std) (file-truename std) std))))))

(defun egfx-browser--client-runtime-dir ()
  "Return the per-user broker runtime directory matching `server/protocol.py'.
Isolates custom non-default `egfx-browser-profile-directory' stores into a
profile-scoped runtime subdirectory when `EGFX_BROWSER_RUNTIME_DIR' is unset."
  (let* ((env (getenv "EGFX_BROWSER_RUNTIME_DIR"))
         (sdir (ignore-errors (egfx-browser--store-session-dir)))
         (suffix (if (or (and env (not (string-empty-p env)))
                         (null sdir)
                         (egfx-browser--client-default-store-dir-p sdir))
                     ""
                   (concat "-" (substring (md5 (directory-file-name (expand-file-name sdir))) 0 6))))
         (dir (cond
               ((and env (not (string-empty-p env)))
                (expand-file-name env))
               ((eq system-type 'windows-nt)
                (expand-file-name (concat "egfx-browser" suffix)
                                  (or (getenv "LOCALAPPDATA")
                                      temporary-file-directory)))
               (t
                (let* ((xdg (getenv "XDG_RUNTIME_DIR"))
                       (cand (if (and xdg (file-directory-p xdg))
                                 (expand-file-name (concat "egfx-browser" suffix) xdg)
                               (expand-file-name (concat ".cache/egfx-browser" suffix) "~")))
                       (sock (expand-file-name "broker.sock" cand)))
                  (if (>= (string-bytes sock) 96)
                      (expand-file-name (format "egfx-browser-%d%s" (user-uid) suffix)
                                        temporary-file-directory)
                    cand))))))
    (ignore-errors
      (make-directory dir t)
      (unless (eq system-type 'windows-nt)
        (set-file-modes dir #o700)))
    dir))

(defun egfx-browser--client-read-broker-info ()
  "Parse `broker.json' if present and backed by a live local PID."
  (let ((f (expand-file-name "broker.json" (egfx-browser--client-runtime-dir))))
    (when (file-readable-p f)
      (condition-case nil
          (let* ((raw (with-temp-buffer
                        (insert-file-contents f)
                        (buffer-string)))
                 (obj (json-parse-string raw :object-type 'alist))
                 (pid (alist-get 'pid obj)))
            (when (and (integerp pid)
                       (egfx-browser--store-pid-alive-p (system-name) pid))
              obj))
        (error nil)))))

(defun egfx-browser--client-cache-remote-entry (item)
  "Index live remote gateway alist ITEM by `profile' and `session_id'."
  (when (listp item)
    (when-let* ((prof (alist-get 'profile item))
                ((stringp prof)))
      (puthash prof item egfx-browser--client-remote-health))
    (when-let* ((sid (alist-get 'session_id item))
                ((stringp sid)))
      (puthash sid item egfx-browser--client-remote-health))))

(defun egfx-browser--client-read-live-remotes ()
  "Read `<runtime-dir>/remotes.json' and return live remote gateway alists."
  (let ((f (expand-file-name "remotes.json" (egfx-browser--client-runtime-dir))))
    (when (file-readable-p f)
      (condition-case nil
          (let* ((raw (with-temp-buffer
                        (insert-file-contents f)
                        (buffer-string)))
                 (obj (json-parse-string raw :object-type 'alist))
                 (rems (alist-get 'remotes obj))
                 (live nil))
            (dolist (kv rems)
              (let* ((item (cdr kv))
                     (pid (and (listp item)
                               (or (alist-get 'gateway_pid item)
                                   (alist-get 'ssh_pid item)))))
                (when (and (integerp pid)
                           (> pid 0)
                           (egfx-browser--store-pid-alive-p (system-name) pid))
                  (egfx-browser--client-cache-remote-entry item)
                  (push item live))))
            (nreverse live))
        (error nil)))))

(defun egfx-browser--client-remote-entry-for (&optional profile session-id)
  "Return cached or on-disk live remote entry for PROFILE or SESSION-ID."
  (or (and (stringp profile)
           (gethash profile egfx-browser--client-remote-health))
      (and (stringp session-id)
           (gethash session-id egfx-browser--client-remote-health))
      (cl-find-if
       (lambda (item)
         (or (and profile (equal (alist-get 'profile item) profile))
             (and session-id (equal (alist-get 'session_id item) session-id))))
       (egfx-browser--client-read-live-remotes))))

(defun egfx-browser--client-remote-proxy-for (&optional profile session-id)
  "Return active `socks5h://127.0.0.1:<port>' proxy for PROFILE or SESSION-ID."
  (when (or (and (stringp profile) (not (string-empty-p profile)))
            (and (stringp session-id) (not (string-empty-p session-id))))
    (cl-some
     (lambda (item)
       (let ((ip (alist-get 'profile item))
             (is (alist-get 'session_id item))
             (px (alist-get 'proxy item)))
         (when (and (stringp px) (not (string-empty-p px))
                    (or (and profile (equal ip profile))
                        (and session-id (equal is session-id))))
           px)))
     (egfx-browser--client-read-live-remotes))))

(defun egfx-browser--client-active-remote-dev-ports ()
  "Return normalized plists of listening dev ports across connected remotes."
  (let ((remotes (egfx-browser--client-read-live-remotes))
        (seen-slugs (make-hash-table :test #'equal))
        (out nil))
    (maphash
     (lambda (_k val)
       (when-let* ((slug (alist-get 'slug val))
                   ((stringp slug))
                   ((not (gethash slug seen-slugs))))
         (puthash slug t seen-slugs)
         (push val remotes)))
     egfx-browser--client-remote-health)
    (let ((dedup (make-hash-table :test #'equal)))
      (dolist (rem remotes)
        (let ((lstate (or (alist-get 'link_state rem) "connected"))
              (host (or (alist-get 'host rem) ""))
              (slug (or (alist-get 'slug rem) ""))
              (sid (or (alist-get 'session_id rem) ""))
              (prof (or (alist-get 'profile rem) ""))
              (ports (append (alist-get 'dev_ports rem) nil)))
          (when (and (not (string-empty-p host))
                     (not (equal lstate "offline")))
            (dolist (p ports)
              (let* ((pnum (alist-get 'port p))
                     (proc (or (alist-get 'process p) ""))
                     (bind (or (alist-get 'bind p) "0.0.0.0"))
                     (key (format "%s:%s" slug pnum)))
                (when (and (integerp pnum) (> pnum 0)
                           (not (gethash key dedup)))
                  (puthash key t dedup)
                  (push (list :host host
                              :slug slug
                              :session-id sid
                              :profile prof
                              :port pnum
                              :process proc
                              :bind bind
                              :url (format "http://localhost:%d" pnum))
                        out))))))))
    (nreverse out)))

(defun egfx-browser--client-connected-p ()
  "Return non-nil when connected and authenticated to `egfx-browserd'."
  (and egfx-browser--client-proc
       (process-live-p egfx-browser--client-proc)
       egfx-browser--client-authed
       t))

(defun egfx-browser--client-find-buffer-by-tab-id (tab-id)
  "Return live `egfx-browser-mode' buffer matching TAB-ID (or suffix), or nil."
  (when (and (stringp tab-id) (not (string-empty-p tab-id))
             (fboundp 'egfx-browser--all-buffers))
    (let ((exact nil)
          (suffix nil))
      (dolist (b (egfx-browser--all-buffers))
        (when (buffer-live-p b)
          (let ((btid (buffer-local-value 'egfx-browser--tab-id b)))
            (when (stringp btid)
              (cond
               ((string= btid tab-id) (setq exact b))
               ((string-suffix-p tab-id btid) (push b suffix)))))))
      (or exact (and (= (length suffix) 1) (car suffix))))))

;; ---------------------------------------------------------------------------
;; Wire Framing & JSON-RPC Transport
;; ---------------------------------------------------------------------------

(defun egfx-browser--client-send-raw (alist-or-ht)
  "Serialize ALIST-OR-HT as single-line UTF-8 JSON and write to broker socket."
  (when (and egfx-browser--client-proc
             (process-live-p egfx-browser--client-proc))
    (let ((line (concat (json-encode alist-or-ht) "\n")))
      (process-send-string egfx-browser--client-proc line)
      t)))

(defun egfx-browser--client-rpc (method params &optional on-ok on-err)
  "Send async JSON-RPC 2.0 request METHOD with PARAMS to `egfx-browserd'."
  (when (and egfx-browser--client-proc
             (process-live-p egfx-browser--client-proc))
    (cl-incf egfx-browser--client-req-seq)
    (let ((id egfx-browser--client-req-seq))
      (when (or on-ok on-err)
        (puthash id (cons on-ok on-err) egfx-browser--client-pending))
      (egfx-browser--client-send-raw
       `(("jsonrpc" . "2.0")
         ("id" . ,id)
         ("method" . ,method)
         ("params" . ,(or params (make-hash-table :test #'equal)))))
      id)))

(defun egfx-browser--client-rpc-sync (method params &optional timeout-sec)
  "Call broker METHOD synchronously with bounded wait up to TIMEOUT-SEC (5s).
Signals `egfx-browser-error' on failure or timeout."
  (unless (egfx-browser--client-ensure-connected t)
    (signal 'egfx-browser-error '("Could not connect to egfx-browserd broker")))
  (let ((done nil)
        (res nil)
        (err nil)
        (deadline (+ (float-time) (or timeout-sec 5.0))))
    (egfx-browser--client-rpc
     method params
     (lambda (r) (setq res r done t))
     (lambda (e) (setq err e done t)))
    (while (and (not done)
                (< (float-time) deadline)
                egfx-browser--client-proc
                (process-live-p egfx-browser--client-proc))
      (accept-process-output nil 0.03))
    (cond
     (err
      (signal 'egfx-browser-error
              (list (or (alist-get 'message err) "Broker RPC error"))))
     ((not done)
      (signal 'egfx-browser-error
              (list (format "Broker RPC `%s' timed out" method))))
     (t res))))

;; ---------------------------------------------------------------------------
;; Reverse RPC (`perform') & Push Event Handling
;; ---------------------------------------------------------------------------

(defun egfx-browser--client-handle-perform (call-id params)
  "Execute reverse RPC `perform' CALL-ID with PARAMS from `egfx-browserd'."
  (let* ((tab-id (or (alist-get 'tab_id params) ""))
         (action (or (alist-get 'action params) ""))
         (args (or (alist-get 'args params) '()))
         (internal-p (member action '("tab.yield" "tab.receive_attach")))
         (handler (gethash action egfx-browser--client-action-handlers)))
    (cond
     ((and (not internal-p) (not egfx-browser-remote-control))
      (egfx-browser--client-send-raw
       `(("jsonrpc" . "2.0")
         ("id" . ,call-id)
         ("error" . (("code" . -32001)
                     ("message" . "Remote Control is disabled in Emacs")
                     ("data" . (("error" . "blocked")
                                ("need" . "human")
                                ("hint" . "Run M-x egfx-browser-remote-control-toggle"))))))))
     ((not (functionp handler))
      (egfx-browser--client-send-raw
       `(("jsonrpc" . "2.0")
         ("id" . ,call-id)
         ("error" . (("code" . -32601)
                     ("message" . ,(format "Unsupported client action: %s" action))
                     ("data" . (("error" . "usage"))))))))
     (t
      (condition-case exc
          (funcall
           handler tab-id args
           (lambda (result)
             (egfx-browser--client-send-raw
              `(("jsonrpc" . "2.0")
                ("id" . ,call-id)
                ("result" . ,(or result '(("ok" . t)))))))
           (lambda (err-msg &optional err-tag)
             (egfx-browser--client-send-raw
              `(("jsonrpc" . "2.0")
                ("id" . ,call-id)
                ("error" . (("code" . -32603)
                            ("message" . ,(or err-msg "Action failed"))
                            ("data" . (("error" . ,(or err-tag "external"))))))))))
        (error
         (egfx-browser--client-send-raw
          `(("jsonrpc" . "2.0")
            ("id" . ,call-id)
            ("error" . (("code" . -32603)
                        ("message" . ,(error-message-string exc))
                        ("data" . (("error" . "internal")))))))))))))

(defun egfx-browser--client-tab-alist-to-entry (tab)
  "Convert JSON alist TAB from broker into an Elisp session entry plist."
  (list :tab-id (alist-get 'tab_id tab)
        :url (or (alist-get 'url tab) "")
        :title (or (alist-get 'title tab) "")
        :profile (or (alist-get 'profile tab) "default")
        :pinned (and (eq (alist-get 'pinned tab) t) t)
        :zoom (float (or (alist-get 'zoom tab) 1.0))
        :scroll-x (or (alist-get 'scroll_x tab) 0)
        :scroll-y (or (alist-get 'scroll_y tab) 0)
        :scroll-ratio (float (or (alist-get 'scroll_ratio tab) 0.0))
        :muted (and (eq (alist-get 'muted tab) t) t)
        :host-mode (or (alist-get 'host_mode tab) "embedded")
        :owner-client (or (alist-get 'owner_client tab) "")
        :act-state (or (alist-get 'act_state tab) "idle")
        :act-kind (or (alist-get 'act_kind tab) "")
        :act-msg (or (alist-get 'act_msg tab) "")
        :need-human (and (eq (alist-get 'need_human tab) t) t)
        :history-json (or (alist-get 'history_json tab) "[]")
        :drafts-json (or (alist-get 'drafts_json tab) "{}")
        :media-time (float (or (alist-get 'media_time tab) 0.0))
        :anchor-json (or (alist-get 'anchor_json tab) "{}")
        :active (and (eq (alist-get 'active tab) t) t)))

(defun egfx-browser--client-apply-tab-meta (buf tab &optional run-status-hook)
  "Update BUFFER's metadata from broker TAB alist without reloading WebView."
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (when-let* ((url (alist-get 'url tab))
                  ((stringp url))
                  ((not (string-empty-p url)))
                  ((not (string= url "about:blank"))))
        (setq egfx-browser--url url))
      (when-let* ((ttl (alist-get 'title tab))
                  ((stringp ttl))
                  ((not (string-empty-p ttl))))
        (setq egfx-browser--title ttl))
      (when-let* ((hm (alist-get 'host_mode tab))
                  ((stringp hm))
                  ((not (string-empty-p hm))))
        (setq egfx-browser--host-mode hm))
      (setq egfx-browser--act-state (or (alist-get 'act_state tab) "idle")
            egfx-browser--act-kind (or (alist-get 'act_kind tab) "")
            egfx-browser--act-msg (or (alist-get 'act_msg tab) "")
            egfx-browser--need-human (and (eq (alist-get 'need_human tab) t) t))
      (egfx-browser--refresh-chrome)
      (when run-status-hook
        (run-hook-with-args
         'egfx-browser-status-hook
         (list :tab-id egfx-browser--tab-id
               :session (egfx-browser--active-session)
               :state egfx-browser--act-state
               :kind egfx-browser--act-kind
               :message egfx-browser--act-msg
               :need-human egfx-browser--need-human
               :url egfx-browser--url
               :title egfx-browser--title))))))

(defun egfx-browser--client-handle-event (ev)
  "Apply broker push event EV (`seq', `topic', `data') to local state."
  (let* ((seq (or (alist-get 'seq ev) 0))
         (topic (or (alist-get 'topic ev) ""))
         (data (alist-get 'data ev))
         (my-sid (egfx-browser--active-session))
         (egfx-browser--client-reconciling t)
         (egfx-browser--switching-session t))
    (when (> seq egfx-browser--client-last-seq)
      (setq egfx-browser--client-last-seq seq))
    (pcase topic
      ("tab.opened"
       (let* ((tab (alist-get 'tab data))
              (sid (alist-get 'session_id tab))
              (tid (alist-get 'tab_id tab))
              (bg (eq (alist-get 'background data) t)))
         (when (and (not (equal sid my-sid))
                    (not bg)
                    (stringp sid)
                    (string-prefix-p "remote:" sid))
           (ignore-errors (egfx-browser-session-switch sid))
           (setq my-sid (egfx-browser--active-session)))
         (when (and (equal sid my-sid)
                    (stringp tid)
                    (null (egfx-browser--client-find-buffer-by-tab-id tid)))
           (egfx-browser--restore-session-entries
            (list (egfx-browser--client-tab-alist-to-entry tab)) bg nil))))
      ("tab.closed"
       (let* ((tid (alist-get 'tab_id data))
              (buf (egfx-browser--client-find-buffer-by-tab-id tid)))
         (when (buffer-live-p buf)
           (kill-buffer buf))))
      ("tab.updated"
       (let* ((tab (alist-get 'tab data))
              (tid (alist-get 'tab_id tab))
              (buf (egfx-browser--client-find-buffer-by-tab-id tid)))
         (when (buffer-live-p buf)
           (egfx-browser--client-apply-tab-meta buf tab nil)
           (egfx-browser--tabs-schedule-refresh))))
      ("tab.claimed"
       (let* ((tab (alist-get 'tab data))
              (tid (alist-get 'tab_id tab))
              (new-owner (alist-get 'new_owner data))
              (buf (egfx-browser--client-find-buffer-by-tab-id tid)))
         (when (buffer-live-p buf)
           (when (and (not (equal new-owner (egfx-browser--client-id)))
                      (fboundp 'egfx-browser--suspend-buffer))
             (egfx-browser--suspend-buffer buf))
           (egfx-browser--client-apply-tab-meta buf tab nil)
           (egfx-browser--tabs-schedule-refresh))))
      ("session.synced"
       (when (and (equal (alist-get 'session_id data) my-sid)
                  (not (equal (alist-get 'source_client data)
                              (egfx-browser--client-id)))
                  (not (and (fboundp 'egfx-browser--session-toast-active-p)
                            (egfx-browser--session-toast-active-p))))
         (let ((tabs (append (alist-get 'tabs data) nil))
               (seen (make-hash-table :test #'equal)))
           (dolist (tab tabs)
             (let* ((tid (alist-get 'tab_id tab))
                    (buf (egfx-browser--client-find-buffer-by-tab-id tid)))
               (puthash tid t seen)
               (if (buffer-live-p buf)
                   (egfx-browser--client-apply-tab-meta buf tab nil)
                 (egfx-browser--restore-session-entries
                  (list (egfx-browser--client-tab-alist-to-entry tab)) t nil))))
           (dolist (b (copy-sequence (egfx-browser--all-buffers)))
             (when (and (buffer-live-p b)
                        (not (buffer-local-value 'egfx-browser--private b)))
               (let ((btid (buffer-local-value 'egfx-browser--tab-id b)))
                 (when (and (stringp btid) (not (gethash btid seen)))
                   (kill-buffer b)))))
           (egfx-browser--tabs-schedule-refresh))))
      ("activity.changed"
       (let* ((tab (alist-get 'tab data))
              (tid (alist-get 'tab_id tab))
              (buf (egfx-browser--client-find-buffer-by-tab-id tid)))
         (when (buffer-live-p buf)
           (egfx-browser--client-apply-tab-meta buf tab t)
           (egfx-browser--tabs-schedule-refresh))))
      ("activity.resolved"
       (let* ((tid (alist-get 'tab_id data))
              (buf (egfx-browser--client-find-buffer-by-tab-id tid)))
         (when (buffer-live-p buf)
           (with-current-buffer buf
             (setq egfx-browser--act-state "idle"
                   egfx-browser--act-kind ""
                   egfx-browser--act-msg ""
                   egfx-browser--need-human nil)
             (egfx-browser--refresh-chrome)
             (run-hook-with-args
              'egfx-browser-status-hook
              (list :tab-id tid
                    :session (egfx-browser--active-session)
                    :state "idle"
                    :kind ""
                    :message ""
                    :need-human nil
                    :url egfx-browser--url
                    :title egfx-browser--title)))
           (egfx-browser--tabs-schedule-refresh))))
      ("prompt.requested"
       (when (and egfx-browser-remote-control (not noninteractive))
         (let ((pid (alist-get 'prompt_id data))
               (title (or (alist-get 'title data) "Browser Prompt"))
               (choices (append (alist-get 'choices data) nil)))
           (puthash pid t egfx-browser--client-active-prompts)
           (run-at-time
            0 nil
            (lambda ()
              (when (gethash pid egfx-browser--client-active-prompts)
                (remhash pid egfx-browser--client-active-prompts)
                (condition-case nil
                    (let ((ans (if choices
                                   (completing-read (concat title ": ") choices)
                                 (read-string (concat title ": ")))))
                      (egfx-browser--client-rpc
                       "prompt.reply"
                       `(("prompt_id" . ,pid) ("value" . ,ans))))
                  (quit nil))))))))
      ("prompt.dismissed"
       (remhash (alist-get 'prompt_id data)
                egfx-browser--client-active-prompts))
      ((or "remote.connected" "remote.health")
       (when-let* ((rem (alist-get 'remote data)))
         (egfx-browser--client-cache-remote-entry rem)
         (when (fboundp 'egfx-browser--refresh-all-chrome)
           (egfx-browser--refresh-all-chrome))))
      ("remote.ports_changed"
       (when-let* ((rem (alist-get 'remote data)))
         (egfx-browser--client-cache-remote-entry rem)
         (when (fboundp 'egfx-browser--on-remote-ports-changed)
           (egfx-browser--on-remote-ports-changed
            rem (append (alist-get 'added_ports data) nil)))
         (when (fboundp 'egfx-browser--refresh-all-chrome)
           (egfx-browser--refresh-all-chrome))))
      ("remote.download"
       (when (fboundp 'egfx-browser--downloads-record-remote)
         (egfx-browser--downloads-record-remote data)))
      ("remote.disconnected"
       (let ((leave-remote nil))
         (dolist (st (append (alist-get 'stopped data) nil))
           (when-let* ((prof (alist-get 'profile st)))
             (remhash prof egfx-browser--client-remote-health)
             (when (fboundp 'egfx-browser--clear-remote-loopback-cache)
               (egfx-browser--clear-remote-loopback-cache prof)))
           (when-let* ((sid (alist-get 'session_id st)))
             (remhash sid egfx-browser--client-remote-health)
             (when (equal sid my-sid)
               (setq leave-remote t))))
         (when (and leave-remote (fboundp 'egfx-browser-session-switch))
           (ignore-errors (egfx-browser-session-switch "default"))))
       (when (fboundp 'egfx-browser--refresh-all-chrome)
         (egfx-browser--refresh-all-chrome)))
      ("remote.cookies"
       (when (fboundp 'egfx-browser--apply-remote-cookies-event)
         (egfx-browser--apply-remote-cookies-event data)))
      ("remote.storage"
       (when (fboundp 'egfx-browser--apply-remote-storage-event)
         (egfx-browser--apply-remote-storage-event data)))
      ("sync.completed"
       (when (fboundp 'egfx-browser--sync-apply-result)
         (egfx-browser--sync-apply-result data nil)))
      ("vault.changed"
       (when (fboundp 'egfx-browser--pw-refresh-manager-buffer)
         (egfx-browser--pw-refresh-manager-buffer))
       (when (and (fboundp 'egfx-browser--all-buffers)
                  (fboundp 'egfx-browser--pw-refresh-match-count-async))
         (dolist (b (egfx-browser--all-buffers))
           (when (buffer-live-p b)
             (egfx-browser--pw-refresh-match-count-async b)))))
      ("watch.fired"
       (let ((wid (or (alist-get 'watch_id data) ""))
             (url (or (alist-get 'url data) ""))
             (summary (or (alist-get 'diff_summary data) "content changed")))
         (message "egfx-browser watcher [%s] fired on %s: %s"
                  wid url summary))))))

(defun egfx-browser--client-dispatch-frame (line)
  "Parse and dispatch one NDJSON LINE received from `egfx-browserd'."
  (when (and (stringp line) (not (string-empty-p (string-trim line))))
    (when-let* ((msg (ignore-errors
                       (json-parse-string line :object-type 'alist
                                          :false-object nil
                                          :null-object nil))))
      (let ((method (alist-get 'method msg))
            (id (alist-get 'id msg)))
        (cond
         ((equal method "event")
          (egfx-browser--client-handle-event (alist-get 'params msg)))
         ((equal method "perform")
          (egfx-browser--client-handle-perform id (alist-get 'params msg)))
         ((integerp id)
          (when-let* ((cbs (gethash id egfx-browser--client-pending)))
            (remhash id egfx-browser--client-pending)
            (if-let* ((err (alist-get 'error msg)))
                (when (cdr cbs) (funcall (cdr cbs) err))
              (when (car cbs) (funcall (car cbs) (alist-get 'result msg)))))))))))

(defun egfx-browser--client-filter (_proc chunk)
  "Accumulate CHUNK and dispatch complete newline-delimited frames."
  (setq egfx-browser--client-rx-buf (concat egfx-browser--client-rx-buf chunk))
  (let ((nl nil))
    (while (setq nl (string-search "\n" egfx-browser--client-rx-buf))
      (let ((line (substring egfx-browser--client-rx-buf 0 nl)))
        (setq egfx-browser--client-rx-buf
              (substring egfx-browser--client-rx-buf (1+ nl)))
        (egfx-browser--client-dispatch-frame line)))))

(defun egfx-browser--client-sentinel (proc _event)
  "Clean up pending callbacks if broker socket PROC disconnects."
  (when (eq proc egfx-browser--client-proc)
    (setq egfx-browser--client-proc nil
          egfx-browser--client-authed nil
          egfx-browser--client-engine nil
          egfx-browser--client-capabilities nil
          egfx-browser--client-rx-buf "")
    (maphash (lambda (_id cbs)
               (when (cdr cbs)
                 (ignore-errors
                   (funcall (cdr cbs) '(("message" . "Broker disconnected"))))))
             egfx-browser--client-pending)
    (clrhash egfx-browser--client-pending)))

;; ---------------------------------------------------------------------------
;; Connection Setup, Auto-Spawn & Session Hooks
;; ---------------------------------------------------------------------------

(defun egfx-browser--client-find-python ()
  "Locate a real Python 3 interpreter, skipping Windows Store `WindowsApps' stubs."
  (cl-find-if
   (lambda (cand)
     (and cand
          (file-executable-p cand)
          (not (string-match-p "[/\\]WindowsApps[/\\]" cand))
          (ignore-errors (eql 0 (call-process cand nil nil nil "-c" "import sys")))))
   (list (executable-find "python3")
         (executable-find "python")
         "/opt/homebrew/bin/python3"
         "/usr/local/bin/python3"
         "/usr/bin/python3")))

(defun egfx-browser--client-rust-daemon-bin (&optional root allow-install)
  "Return executable path of Rust `egfx-meshd' / `egfx-browserd', or nil.
When ALLOW-INSTALL is non-nil in GUI Emacs with `egfx-install-auto-native',
performs a one-time on-demand download of `egfx-meshd'."
  (unless (equal (getenv "EGFX_BROWSER_FORCE_PYTHON_CTL") "1")
    (let* ((pkg-root (or root (egfx-browser--package-root)))
           (sfx (if (eq system-type 'windows-nt) ".exe" ""))
           (env-bin (getenv "EGFX_BROWSER_KERNEL_BIN"))
           (cached (and (fboundp 'egfx-native-find-module)
                        (ignore-errors (egfx-native-find-module 'egfx-mesh))))
           (cands
            (delq nil
                  (list (and (stringp env-bin)
                             (not (string-empty-p (string-trim env-bin)))
                             (expand-file-name (string-trim env-bin)))
                        (and pkg-root
                             (expand-file-name
                              (concat "../../packages/egfx-mesh/native/egfx-meshd" sfx)
                              pkg-root))
                        (and pkg-root
                             (expand-file-name
                              (concat "native/egfx-browserd" sfx)
                              pkg-root))
                        cached))))
      (or (cl-find-if #'file-executable-p cands)
          (when (and allow-install
                     (not noninteractive)
                     (display-graphic-p)
                     (not egfx-browser--client-kernel-auto-install-attempted)
                     (bound-and-true-p egfx-install-auto-native)
                     (not (eq (bound-and-true-p egfx-default-backend) 'mock))
                     (or (fboundp 'egfx-install-native)
                         (and (require 'egfx nil t)
                              (fboundp 'egfx-install-native))))
            (setq egfx-browser--client-kernel-auto-install-attempted t)
            (let ((dl (condition-case err
                          (progn
                            (message "[egfx-browser] First-run setup: downloading prebuilt Rust runtime kernel (`egfx-meshd')...")
                            (egfx-install-native 'egfx-mesh))
                        (error
                         (message "[egfx-browser] Auto-download of `egfx-meshd' failed (%s); falling back to Python broker"
                                  (error-message-string err))
                         nil))))
              (and (stringp dl) (file-executable-p dl) dl)))))))

(defun egfx-browser--client-headless-host-bin (&optional root allow-install)
  "Return executable path of standalone `egfx-browser-host', or nil.
When ALLOW-INSTALL is non-nil in GUI Emacs with `egfx-install-auto-native',
performs a one-time on-demand download of `egfx-browser-host'."
  (let* ((pkg-root (or root (egfx-browser--package-root)))
         (sfx (if (eq system-type 'windows-nt) ".exe" ""))
         (env-bin (getenv "EGFX_BROWSER_HOST_BIN"))
         (cached (and (fboundp 'egfx-native-find-module)
                      (ignore-errors
                        (egfx-native-find-module 'egfx-browser-host nil pkg-root))))
         (cache-dir (and (fboundp 'egfx-native-cache-dir)
                         (ignore-errors (egfx-native-cache-dir))))
         (cands
          (delq nil
                (list (and (stringp env-bin)
                           (not (string-empty-p (string-trim env-bin)))
                           (expand-file-name (string-trim env-bin)))
                      (and pkg-root
                           (expand-file-name (concat "native/egfx-browser-host" sfx) pkg-root))
                      (and pkg-root
                           (expand-file-name (concat "native/build/egfx-browser-host" sfx) pkg-root))
                      cached
                      (and cache-dir
                           (expand-file-name
                            (concat "egfx-browser-host/2/egfx-browser-host" sfx)
                            cache-dir))
                      (and cache-dir
                           (expand-file-name
                            (concat "egfx-browser/2/egfx-browser-host" sfx)
                            cache-dir))))))
    (or (cl-find-if #'file-executable-p cands)
        (when (and allow-install
                   (not noninteractive)
                   (display-graphic-p)
                   (not egfx-browser--client-host-auto-install-attempted)
                   (bound-and-true-p egfx-install-auto-native)
                   (not (eq (bound-and-true-p egfx-default-backend) 'mock))
                   (or (fboundp 'egfx-install-native)
                       (and (require 'egfx nil t)
                            (fboundp 'egfx-install-native))))
          (setq egfx-browser--client-host-auto-install-attempted t)
          (let ((dl (condition-case err
                        (progn
                          (message "[egfx-browser] First-run setup: downloading prebuilt headless host (`egfx-browser-host')...")
                          (egfx-install-native 'egfx-browser-host))
                      (error
                       (message "[egfx-browser] Auto-download of `egfx-browser-host' failed (%s)"
                                (error-message-string err))
                       nil))))
            (and (stringp dl) (file-executable-p dl) dl))))))

(defun egfx-browser--client-spawn-daemon (&optional allow-install)
  "Spawn detached `egfx-browserd' (preferring Rust kernel) and return info.
Passes `EGFX_BROWSER_APP_ROOT' and `default-directory' so a cached
`egfx-meshd' resolves `assets/egfx-io-bus.js' and matches `code_fingerprint'."
  (let* ((root (egfx-browser--package-root))
         (rust-bin (egfx-browser--client-rust-daemon-bin root allow-install))
         (ctl (and root (expand-file-name "bin/egfx-browser-ctl" root)))
         (rdir (egfx-browser--client-runtime-dir))
         (sdir (egfx-browser--store-session-dir))
         (process-environment
          (if (and (stringp root) (file-directory-p root))
              (cons (concat "EGFX_BROWSER_APP_ROOT=" (directory-file-name (expand-file-name root)))
                    process-environment)
            process-environment))
         (default-directory
          (if (and (stringp root) (file-directory-p root))
              (file-name-as-directory (expand-file-name root))
            default-directory)))
    (cond
     (rust-bin
      (ignore-errors
        (call-process rust-bin nil nil nil
                      "ctl"
                      "--runtime-dir" rdir
                      "--store-dir" sdir
                      "--json"
                      "check"))
      (egfx-browser--client-read-broker-info))
     ((and ctl (file-readable-p ctl))
      (when-let* ((py (egfx-browser--client-find-python)))
        (ignore-errors
          (call-process py nil nil nil
                        ctl
                        "--runtime-dir" rdir
                        "--store-dir" sdir
                        "--json"
                        "check"))
        (egfx-browser--client-read-broker-info))))))

(defconst egfx-browser--client-min-protocol-rev 13
  "Minimum `protocol_rev' required from a running `egfx-browserd' broker.")

(defun egfx-browser--client-code-fingerprint (&optional root)
  "Compute the 16-hex SHA-256 `code_fingerprint' from `assets/manifest.json'."
  (let ((pkg-root (or root (egfx-browser--package-root))))
    (when (and (stringp pkg-root) (file-directory-p pkg-root))
      (let* ((rel-files (egfx-browser--asset-fingerprint-files pkg-root))
             (stamps
              (cons pkg-root
                    (mapcar
                     (lambda (rel)
                       (let* ((f (expand-file-name rel pkg-root))
                              (a (and (file-exists-p f) (file-attributes f))))
                         (list rel
                               (and a (file-attribute-size a))
                               (and a (file-attribute-modification-time a)))))
                     rel-files))))
        (if (and egfx-browser--client-fingerprint-cache
                 (equal (car egfx-browser--client-fingerprint-cache) stamps))
            (cdr egfx-browser--client-fingerprint-cache)
          (let ((fp
                 (with-temp-buffer
                   (set-buffer-multibyte nil)
                   (dolist (rel rel-files)
                     (let ((f (expand-file-name rel pkg-root)))
                       (insert (encode-coding-string rel 'utf-8) 0)
                       (if (file-readable-p f)
                           (let ((coding-system-for-read 'binary))
                             (goto-char (point-max))
                             (insert-file-contents-literally f)
                             (goto-char (point-max)))
                         (insert "<missing>"))
                       (insert 0)))
                   (substring (secure-hash 'sha256 (current-buffer)) 0 16))))
            (setq egfx-browser--client-fingerprint-cache (cons stamps fp))
            fp))))))

(defun egfx-browser--client-binary-fingerprint (bin-path)
  "Compute cached 16-hex SHA-256 fingerprint of executable BIN-PATH, or nil."
  (when (and (stringp bin-path) (file-readable-p bin-path))
    (let* ((attrs (file-attributes bin-path))
           (stamp (and attrs
                       (list bin-path
                             (file-attribute-size attrs)
                             (file-attribute-modification-time attrs)))))
      (when stamp
        (if (and egfx-browser--client-binary-fingerprint-cache
                 (equal (car egfx-browser--client-binary-fingerprint-cache) stamp))
            (cdr egfx-browser--client-binary-fingerprint-cache)
          (let ((fp (with-temp-buffer
                      (set-buffer-multibyte nil)
                      (let ((coding-system-for-read 'binary))
                        (insert-file-contents-literally bin-path))
                      (substring (secure-hash 'sha256 (current-buffer)) 0 16))))
            (setq egfx-browser--client-binary-fingerprint-cache (cons stamp fp))
            fp))))))

(defun egfx-browser--client-broker-stale-p (info)
  "Return non-nil when running broker INFO predates current kernel or assets."
  (when info
    (let* ((rev (or (alist-get 'protocol_rev info) 0))
           (eng (alist-get 'engine info))
           (ver (alist-get 'version info))
           (fp (alist-get 'code_fingerprint info))
           (bfp (alist-get 'binary_fingerprint info))
           (started (or (alist-get 'started_at info) 0))
           (addr (alist-get 'address info))
           (live-addr-p (or (equal (alist-get 'transport info) "tcp")
                            (and (stringp addr) (file-exists-p addr))))
           (root (egfx-browser--package-root))
           (rust-bin (egfx-browser--client-rust-daemon-bin root nil))
           (bins (delq nil
                       (append
                        (list rust-bin)
                        (mapcar (lambda (rel) (and root (expand-file-name rel root)))
                                (if (eq system-type 'windows-nt)
                                    '("native/egfx-browserd.exe" "native/egfx-browser-host.exe")
                                  '("native/egfx-browserd" "native/egfx-browser-host")))))))
      (or (not (integerp rev))
          (< rev egfx-browser--client-min-protocol-rev)
          (and rust-bin
               (or (equal eng "python-fallback")
                   (and (eql ver 1) (null eng))))
          (and live-addr-p
               rust-bin
               (stringp bfp)
               (not (string-empty-p bfp))
               (when-let* ((local-bfp (egfx-browser--client-binary-fingerprint rust-bin)))
                 (not (equal bfp local-bfp))))
          (if (and (stringp fp) (not (string-empty-p fp)))
              (or (when-let* ((local-fp (egfx-browser--client-code-fingerprint root)))
                    (not (equal fp local-fp)))
                  (and live-addr-p
                       (numberp started)
                       (> started 0)
                       (cl-some
                        (lambda (f)
                          (let ((attrs (and (stringp f) (file-exists-p f) (file-attributes f))))
                            (and attrs
                                 (> (float-time (file-attribute-modification-time attrs))
                                    (+ started 0.5)))))
                        bins)))
            (and root
                 (numberp started)
                 (> started 0)
                 (cl-some
                  (lambda (rel)
                    (let* ((f (expand-file-name rel root))
                           (attrs (and (file-exists-p f) (file-attributes f))))
                      (and attrs
                           (> (float-time (file-attribute-modification-time attrs))
                              (+ started 0.5)))))
                  (egfx-browser--asset-fingerprint-files root))))))))

(defun egfx-browser--client-ensure-connected (&optional spawn-if-missing)
  "Connect and authenticate to `egfx-browserd'.
When SPAWN-IF-MISSING is non-nil, start `egfx-meshd' (auto-downloading the
prebuilt Rust binary if needed, or falling back to `server/egfx_browserd.py').
Upgrades a running broker whose protocol, engine, or assets are stale."
  (cond
   ((eq egfx-browser-server-policy 'disabled) nil)
   ((egfx-browser--client-connected-p) t)
   (t
    (let* ((raw-info (egfx-browser--client-read-broker-info))
           (info (cond
                  ((and raw-info (egfx-browser--client-broker-stale-p raw-info))
                   (or (egfx-browser--client-spawn-daemon spawn-if-missing) raw-info))
                  (raw-info raw-info)
                  (spawn-if-missing (egfx-browser--client-spawn-daemon t))
                  (t nil))))
      (when info
        (condition-case nil
            (let* ((transport (alist-get 'transport info))
                   (addr (alist-get 'address info))
                   (tok (alist-get 'token info))
                   (epoch (cons (alist-get 'pid info)
                                (alist-get 'started_at info)))
                   (proc (if (equal transport "tcp")
                             (let* ((parts (split-string addr ":"))
                                    (host (car parts))
                                    (port (string-to-number (cadr parts))))
                               (make-network-process
                                :name "egfx-browser-broker"
                                :host host
                                :service port
                                :coding 'utf-8-unix
                                :noquery t
                                :filter #'egfx-browser--client-filter
                                :sentinel #'egfx-browser--client-sentinel))
                           (make-network-process
                            :name "egfx-browser-broker"
                            :family 'local
                            :service addr
                            :coding 'utf-8-unix
                            :noquery t
                            :filter #'egfx-browser--client-filter
                            :sentinel #'egfx-browser--client-sentinel))))
              (setq egfx-browser--client-proc proc
                    egfx-browser--client-rx-buf ""
                    egfx-browser--client-authed nil)
              (let ((done nil))
                (egfx-browser--client-rpc
                 "client.hello"
                 `(("token" . ,tok)
                   ("client_id" . ,(egfx-browser--client-id))
                   ("label" . ,(egfx-browser--effective-client-label))
                   ("kind" . ,(egfx-browser--client-kind))
                   ("pid" . ,(emacs-pid))
                   ("session_id" . ,(egfx-browser--active-session t))
                   ("remote_control" . ,(if egfx-browser-remote-control t :json-false))
                   ("store_dir" . ,(egfx-browser--store-session-dir)))
                 (lambda (res)
                   (let* ((srv-seq (or (alist-get 'latest_seq res) 0))
                          (same-broker-p
                           (and egfx-browser--client-broker-epoch
                                (equal epoch egfx-browser--client-broker-epoch)
                                (> egfx-browser--client-last-seq 0)
                                (<= egfx-browser--client-last-seq srv-seq))))
                     (setq egfx-browser--client-broker-epoch epoch
                           egfx-browser--client-authed t)
                     (egfx-browser--client-update-capabilities (or res info))
                     ;; On initial attach (or after a broker restart), anchor
                     ;; `last-seq` to the broker's current `latest_seq` so stale
                     ;; historical events from dead Emacs sessions are NEVER
                     ;; replayed onto newly opened tabs.
                     (unless same-broker-p
                       (setq egfx-browser--client-last-seq srv-seq))
                     (egfx-browser--client-rpc
                      "events.subscribe"
                      `(("since_seq" . ,egfx-browser--client-last-seq))
                      (lambda (sub)
                        (when-let* ((lseq (alist-get 'latest_seq sub))
                                    ((integerp lseq))
                                    ((> lseq egfx-browser--client-last-seq)))
                          (unless (alist-get 'replayed sub)
                            (setq egfx-browser--client-last-seq lseq)))
                        (dolist (ev (append (alist-get 'replayed sub) nil))
                          (egfx-browser--client-handle-event ev))
                        (when (and same-broker-p
                                   (eq (alist-get 'resync_required sub) t)
                                   (not (and (fboundp 'egfx-browser--session-toast-active-p)
                                             (egfx-browser--session-toast-active-p))))
                          (when-let* ((lseq (alist-get 'latest_seq sub))
                                      ((integerp lseq)))
                            (setq egfx-browser--client-last-seq lseq))
                          (when-let* ((saved (ignore-errors
                                               (egfx-browser--store-session-load
                                                (egfx-browser--active-session)))))
                            (let ((egfx-browser--client-reconciling t)
                                  (egfx-browser--switching-session t))
                              (egfx-browser--restore-session-entries saved t t))))
                        (setq done t)
                        (run-at-time 0 nil #'egfx-browser--drain-offline-queue))
                      (lambda (_err) (setq done t)))))
                 (lambda (_err) (setq done t)))
                (let ((deadline (+ (float-time) 1.5)))
                  (while (and (not done)
                              (< (float-time) deadline)
                              (process-live-p proc))
                    (accept-process-output proc 0.03)))
                (egfx-browser--client-connected-p)))
          (error
           (when (and egfx-browser--client-proc
                      (process-live-p egfx-browser--client-proc))
             (delete-process egfx-browser--client-proc))
           (setq egfx-browser--client-proc nil
                 egfx-browser--client-authed nil)
           nil)))))))

(defun egfx-browser--client-maybe-auto-connect ()
  "Auto-connect to `egfx-browserd' according to `egfx-browser-server-policy'."
  (when (and (not noninteractive)
             (not (eq egfx-browser-server-policy 'disabled))
             (not (egfx-browser--client-connected-p)))
    (egfx-browser--client-ensure-connected
     (eq egfx-browser-server-policy 'always))))

(defun egfx-browser--client-ensure-watch-timer ()
  "Start a lightweight 4s watcher so Emacs joins a CLI-spawned broker."
  (when (and (not noninteractive)
             (not (eq egfx-browser-server-policy 'disabled))
             (not (timerp egfx-browser--client-watch-timer)))
    (setq egfx-browser--client-watch-timer
          (run-at-time
           2.0 4.0
           (lambda ()
             (if (and (fboundp 'egfx-browser--all-buffers)
                      (egfx-browser--all-buffers))
                 (unless (egfx-browser--client-connected-p)
                   (when (egfx-browser--client-read-broker-info)
                     (ignore-errors (egfx-browser--client-ensure-connected nil))))
               (when (and (not (egfx-browser--client-connected-p))
                          (timerp egfx-browser--client-watch-timer))
                 (cancel-timer egfx-browser--client-watch-timer)
                 (setq egfx-browser--client-watch-timer nil))))))))

(defun egfx-browser--client-on-session-flushed (session-id _entries)
  "Notify `egfx-browserd' after local WAL session flush so peers sync."
  (egfx-browser--client-ensure-watch-timer)
  (egfx-browser--client-maybe-auto-connect)
  (when (and (not egfx-browser--client-reconciling)
             (egfx-browser--client-connected-p))
    (egfx-browser--client-rpc
     "session.notify_flushed"
     `(("session_id" . ,session-id)))))

(defun egfx-browser--client-on-session-switched (session-id)
  "Update broker lease when this Emacs client switches to SESSION-ID."
  (when (egfx-browser--client-connected-p)
    (egfx-browser--client-rpc
     "client.heartbeat"
     `(("session_id" . ,session-id)
       ("remote_control" . ,(if egfx-browser-remote-control t :json-false))))))

;; ---------------------------------------------------------------------------
;; Public Interactive Broker & Remote Control Commands
;; ---------------------------------------------------------------------------

(defun egfx-browser-server-connect ()
  "Connect this Emacs client to `egfx-browserd' (spawning it if needed)."
  (interactive)
  (let ((egfx-browser-server-policy
         (if (eq egfx-browser-server-policy 'disabled)
             'on-demand
           egfx-browser-server-policy)))
    (if (egfx-browser--client-ensure-connected t)
        (progn
          (when (called-interactively-p 'any)
            (message "Connected to egfx-browserd as \"%s\" (session \"%s\")"
                     (egfx-browser--effective-client-label)
                     (egfx-browser--active-session)))
          t)
      (when (called-interactively-p 'any)
        (user-error "Failed to connect to egfx-browserd"))
      nil)))

(defun egfx-browser-server-disconnect ()
  "Disconnect this Emacs client from `egfx-browserd'."
  (interactive)
  (when (timerp egfx-browser--client-watch-timer)
    (cancel-timer egfx-browser--client-watch-timer)
    (setq egfx-browser--client-watch-timer nil))
  (when (and egfx-browser--client-proc
             (process-live-p egfx-browser--client-proc))
    (when (and (boundp 'egfx-browser--session-dirty-timer)
               (timerp egfx-browser--session-dirty-timer)
               (fboundp 'egfx-browser--session-flush-now))
      (ignore-errors (egfx-browser--session-flush-now)))
    (delete-process egfx-browser--client-proc))
  (setq egfx-browser--client-proc nil
        egfx-browser--client-authed nil
        egfx-browser--client-engine nil
        egfx-browser--client-capabilities nil
        egfx-browser--client-rx-buf "")
  (when (called-interactively-p 'any)
    (message "Disconnected from egfx-browserd"))
  t)

(defun egfx-browser-remote-control-toggle (&optional arg)
  "Toggle `egfx-browser-remote-control' for external CLI and AI agents.
With prefix ARG, enable if positive and disable otherwise.  Automatically
connects to (or starts) `egfx-browserd' when enabled."
  (interactive "P")
  (let ((next (if arg
                  (> (prefix-numeric-value arg) 0)
                (not egfx-browser-remote-control))))
    (setq egfx-browser-remote-control next)
    (when (and next (not noninteractive))
      (ignore-errors (egfx-browser-server-connect)))
    (egfx-browser--client-push-heartbeat)
    (when (fboundp 'egfx-browser--refresh-all-chrome)
      (egfx-browser--refresh-all-chrome))
    (when (called-interactively-p 'any)
      (message "egfx-browser Remote Control %s (client \"%s\", session \"%s\")"
               (if next "ENABLED" "DISABLED")
               (egfx-browser--effective-client-label)
               (egfx-browser--active-session)))
    next))

(defun egfx-browser-server-status ()
  "Return and optionally display `egfx-browserd' broker & client lease status."
  (interactive)
  (let* ((connected (egfx-browser--client-connected-p))
         (info (egfx-browser--client-read-broker-info))
         (st (when connected
               (ignore-errors (egfx-browser--client-rpc-sync "server.status" nil 2.0))))
         (leases (ignore-errors (egfx-browser--store-v4-list-leases)))
         (remotes (or (and st (append (alist-get 'remotes st) nil))
                      (egfx-browser--client-read-live-remotes)))
         (engine (or (and st (alist-get 'engine st))
                     (and info (alist-get 'engine info))
                     egfx-browser--client-engine
                     "python-fallback"))
         (caps (if (or st info)
                   (egfx-browser--client-update-capabilities (or st info))
                 egfx-browser--client-capabilities))
         (kernel-bin (egfx-browser--client-rust-daemon-bin nil nil))
         (host-bin (egfx-browser--client-headless-host-bin nil))
         (server-live (or (and st (alist-get 'server_live_tabs st))
                          (length (and st (append (alist-get 'worker_tabs st) nil)))))
         (runtime-dir (or (and st (alist-get 'runtime_dir st))
                          (and info (alist-get 'runtime_dir info))))
         (store-dir (or (and st (alist-get 'store_dir st))
                        (and info (alist-get 'store_dir info))))
         (prof-dir (and (fboundp 'egfx-browser--active-profile-dir)
                        (ignore-errors (egfx-browser--active-profile-dir))))
         (store-match (and (stringp store-dir) (stringp prof-dir)
                           (equal (file-name-as-directory (file-truename (expand-file-name store-dir)))
                                  (file-name-as-directory (file-truename (expand-file-name prof-dir))))))
         (mem-docs (or (and st (alist-get 'memory_docs st)) 0))
         (mem-urls (or (and st (alist-get 'memory_urls st)) 0))
         (abuf (and (fboundp 'egfx-browser--active-browser-buffer)
                    (egfx-browser--active-browser-buffer)))
         (last-ing (and (buffer-live-p abuf)
                        (boundp 'egfx-browser--memory-last-ingest)
                        (buffer-local-value 'egfx-browser--memory-last-ingest abuf)))
         (res (list :connected connected
                    :engine engine
                    :capabilities caps
                    :kernel-bin kernel-bin
                    :host-bin host-bin
                    :protocol-rev (or (and info (alist-get 'protocol_rev info)) 0)
                    :runtime-dir runtime-dir
                    :store-dir store-dir
                    :store-matches-profile store-match
                    :memory-docs mem-docs
                    :memory-urls mem-urls
                    :last-memory-ingest last-ing
                    :client-id (egfx-browser--client-id)
                    :client-label (egfx-browser--effective-client-label)
                    :session (egfx-browser--active-session)
                    :remote-control (and egfx-browser-remote-control t)
                    :policy egfx-browser-server-policy
                    :broker-pid (and info (alist-get 'pid info))
                    :broker-address (and info (alist-get 'address info))
                    :worker-running (and st (eq (alist-get 'worker_running st) t))
                    :server-live-tabs server-live
                    :worker-tabs (and st (append (alist-get 'worker_tabs st) nil))
                    :remotes remotes
                    :leases leases)))
    (when (called-interactively-p 'any)
      (let ((lines
             (list
              "egfx-browser Web Runtime Kernel Status"
              "======================================"
              (format "Kernel engine:   %s (protocol rev %s)"
                      engine (plist-get res :protocol-rev))
              (format "Kernel binary:   %s"
                      (or kernel-bin "(not installed; run M-x egfx-install-native RET egfx-mesh)"))
              (format "Capabilities:    %s"
                      (if caps (mapconcat #'identity caps ", ") "(offline)"))
              (format "Client:          %s (%s)"
                      (egfx-browser--effective-client-label)
                      (egfx-browser--client-id))
              (format "Active session:  %s (scope: %s)"
                      (egfx-browser--active-session)
                      egfx-browser-session-scope)
              (format "Remote Control:  %s"
                      (if egfx-browser-remote-control "ON (CLI/Agent allowed)" "OFF (blocked)"))
              (format "Broker policy:   %s" egfx-browser-server-policy)
              (format "Broker status:   %s"
                      (cond (connected (format "connected (PID %s, %s)"
                                               (alist-get 'pid info)
                                               (alist-get 'address info)))
                            (info (format "running (PID %s, detached)"
                                          (alist-get 'pid info)))
                            (t "offline (local SQLite WAL active)")))
              (format "Runtime / Store: %s | store: %s%s"
                      (or runtime-dir "(offline)")
                      (or store-dir "(offline)")
                      (cond ((not store-dir) "")
                            (store-match " (matches active profile)")
                            (prof-dir (format " (MISMATCH vs profile %s)" prof-dir))
                            (t "")))
              (format "Page Memory:     %s%s"
                      (cond ((not connected) "daemon offline")
                            ((not (member "memory" caps)) "unavailable (requires egfx-meshd)")
                            (t (format "%d indexed snapshot%s (%d URL%s)"
                                       mem-docs (if (= mem-docs 1) "" "s")
                                       mem-urls (if (= mem-urls 1) "" "s"))))
                      (if (and last-ing (fboundp 'egfx-browser--format-memory-last-ingest))
                          (format " | active tab: %s"
                                  (egfx-browser--format-memory-last-ingest last-ing))
                        ""))
              (format "Headless host:   %s (%d server-live tab%s%s)"
                      (if (plist-get res :worker-running)
                          "running"
                        (if host-bin "ready/idle" "not installed"))
                      server-live
                      (if (= server-live 1) "" "s")
                      (if host-bin
                          (format ", %s" host-bin)
                        "; run M-x egfx-install-native RET egfx-browser-host"))
              (format "Remote links:    %d%s"
                      (length remotes)
                      (if remotes
                          (format " (%s)"
                                  (mapconcat
                                   (lambda (r)
                                     (format "%s [%s, %sms, %s]"
                                             (alist-get 'host r)
                                             (or (alist-get 'transport r) "ssh")
                                             (or (alist-get 'rtt_ms r) "-")
                                             (or (alist-get 'egress_mode r) "split")))
                                   remotes ", "))
                        ""))
              (format "Live leases:     %d" (length leases)))))
        (with-current-buffer (get-buffer-create "*egfx-browser-server*")
          (let ((inhibit-read-only t))
            (erase-buffer)
            (insert (mapconcat #'identity lines "\n") "\n"))
          (special-mode)
          (goto-char (point-min))
          (if (fboundp 'egfx-browser--display-workspace-buffer)
              (egfx-browser--display-workspace-buffer (current-buffer) 'report)
            (display-buffer (current-buffer))))))
    res))

(defvar egfx-browser--client-memory-fast-cache nil
  "Short-lived `(KEY EXPIRES-AT . HITS)' memo cache for Omnibar/History recall.")

(defvar egfx-browser--client-memory-status-cache nil
  "Short-lived `(EXPIRES-AT . STATUS-PLIST)' memo cache for Hub Memory UI.")

(defun egfx-browser--client-invalidate-memory-caches ()
  "Invalidate short-lived Page Memory search and status caches."
  (setq egfx-browser--client-memory-fast-cache nil
        egfx-browser--client-memory-status-cache nil))

(defun egfx-browser--client-memory-status-fast ()
  "Return non-blocking Page Memory status plist for Browser Hub empty states.
Keys: `:state' (`disabled', `offline', `unsupported', or `ready'),
`:doc-count', `:url-count', `:store-dir', and `:store-matches-profile'."
  (let ((now (float-time)))
    (if (and egfx-browser--client-memory-status-cache
             (< now (car egfx-browser--client-memory-status-cache)))
        (cdr egfx-browser--client-memory-status-cache)
      (let* ((res
              (cond
               ((eq egfx-browser-server-policy 'disabled)
                (list :state 'disabled :doc-count 0 :url-count 0))
               ((not (or (egfx-browser--client-connected-p)
                         (and (not noninteractive)
                              (egfx-browser--client-read-broker-info)
                              (ignore-errors (egfx-browser--client-ensure-connected nil)))))
                (list :state 'offline :doc-count 0 :url-count 0))
               ((not (egfx-browser--client-has-capability-p "memory"))
                (list :state 'unsupported :doc-count 0 :url-count 0))
               (t
                (let* ((st (or (egfx-browser--client-rpc-fast "memory.stats" nil 0.15)
                               (egfx-browser--client-rpc-fast "server.status" nil 0.15)))
                       (docs (or (alist-get 'memory_docs st) 0))
                       (urls (or (alist-get 'memory_urls st) 0))
                       (sdir (alist-get 'store_dir st))
                       (pdir (and (fboundp 'egfx-browser--active-profile-dir)
                                  (ignore-errors (egfx-browser--active-profile-dir))))
                       (match (and (stringp sdir) (stringp pdir)
                                   (equal (file-name-as-directory (file-truename (expand-file-name sdir)))
                                          (file-name-as-directory (file-truename (expand-file-name pdir)))))))
                  (list :state 'ready
                        :doc-count docs
                        :url-count urls
                        :store-dir sdir
                        :store-matches-profile match))))))
        (setq egfx-browser--client-memory-status-cache
              (cons (+ now 1.5) res))
        res))))

(defun egfx-browser--client-rpc-fast (method params timeout-sec)
  "Send METHOD with PARAMS on an already-live socket waiting up to TIMEOUT-SEC.
Never spawns a daemon; returns nil immediately on error or timeout."
  (when (and egfx-browser--client-proc
             (process-live-p egfx-browser--client-proc)
             egfx-browser--client-authed)
    (let ((done nil)
          (res nil)
          (proc egfx-browser--client-proc)
          (deadline (+ (float-time) (or timeout-sec 0.2))))
      (condition-case nil
          (progn
            (egfx-browser--client-rpc
             method params
             (lambda (r) (setq res r done t))
             (lambda (_e) (setq done t)))
            (while (and (not done)
                        (< (float-time) deadline)
                        (process-live-p proc))
              (accept-process-output proc 0.01))
            res)
        (error nil)))))

(defun egfx-browser--client-memory-search-fast (query &optional limit)
  "Return non-blocking Page Memory hits for QUERY (`>= 3' UTF-8 bytes), or nil.
Attaches only to an already-running `egfx-browserd', queries local NVMe FTS5
first (`< 2 ms'), falls back to low-RTT remote server (`<= 25 ms') when
local has zero hits, and memoizes results for 1.5s across completion passes."
  (let ((q (string-trim (or query "")))
        (cap (or limit 12)))
    (when (and (>= (string-bytes q) 3)
               (or (egfx-browser--client-connected-p)
                   (and (not noninteractive)
                        (not (eq egfx-browser-server-policy 'disabled))
                        (egfx-browser--client-read-broker-info)
                        (ignore-errors (egfx-browser--client-ensure-connected nil))))
               (egfx-browser--client-has-capability-p "memory"))
      (let* ((sid (egfx-browser--active-session))
             (ckey (list sid q cap))
             (now (float-time)))
        (if (and egfx-browser--client-memory-fast-cache
                 (equal (car egfx-browser--client-memory-fast-cache) ckey)
                 (< now (cadr egfx-browser--client-memory-fast-cache)))
            (cddr egfx-browser--client-memory-fast-cache)
          (let* ((local-res
                  (egfx-browser--client-rpc-fast
                   "memory.search"
                   `(("session_id" . ,sid)
                     ("query" . ,q)
                     ("limit" . ,cap)
                     ("local_only" . t))
                   0.18))
                 (hits (append (alist-get 'hits local-res) nil)))
            (when (null hits)
              (when-let* ((rem (egfx-browser--client-remote-entry-for nil sid))
                          (rtt (alist-get 'rtt_ms rem))
                          ((and (numberp rtt) (<= rtt 25))))
                (let ((rem-res
                       (egfx-browser--client-rpc-fast
                        "memory.search"
                        `(("session_id" . ,sid)
                          ("query" . ,q)
                          ("limit" . ,cap))
                        0.25)))
                  (setq hits (append (alist-get 'hits rem-res) nil)))))
            (setq egfx-browser--client-memory-fast-cache
                  (cons ckey (cons (+ now 1.5) hits)))
            hits))))))

;; Run AFTER `egfx-browser--session-on-kill-emacs' (-50) so final tab/cookie
;; flushes reach `egfx-browserd' before the socket closes.
(add-hook 'kill-emacs-hook #'egfx-browser-server-disconnect 90)

(provide 'egfx-browser-client)
;;; egfx-browser-client.el ends here
