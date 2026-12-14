;;; egfx-browser-session.el --- First-class session truth, leases, and WAL checkpoints -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Decouples `egfx-browser' browsing sessions and per-tab state from a single
;; Emacs process lifecycle:
;;   - Assigns every non-private tab a durable `tab_id' (`tab_<16hex>')
;;   - Flushes tab mutations, real scroll offsets, media timestamps, and
;;     opt-in non-sensitive form drafts continuously to SQLite WAL (150 ms
;;     coalesced debounce + synchronous flush on structural mutations)
;;   - Coordinates multi-Emacs instance leases (`client_leases') so concurrent
;;     Emacs processes (e.g. main workspace vs config-testing Emacs) never
;;     clobber `"default"' on exit, while automatically reclaiming crashed
;;     (`SIGKILL' / `SIGABRT') sessions via PID liveness probing
;;   - Supports project-scoped (`project.el'), instance-scoped, and named
;;     sessions with live `egfx-browser-session-switch' and zero-reload
;;     `egfx-browser-session-fork' branching.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'project)
(require 'subr-x)
(require 'egfx-browser-backend)
(require 'egfx-browser-store)
(require 'egfx-browser-privacy)

(declare-function egfx-browser--all-buffers "egfx-browser-app" ())
(declare-function egfx-browser--active-browser-buffer "egfx-browser-app" ())
(declare-function egfx-browser--buffer-session-entry "egfx-browser-app" (buffer active-p))
(declare-function egfx-browser--ordered-tabs "egfx-browser-tabs" ())
(declare-function egfx-browser--restore-session-entries "egfx-browser-tabs"
                  (entries &optional background-only skip-existing))
(declare-function egfx-browser--session-toast-live-p "egfx-browser-popup" ())
(declare-function egfx-browser--session-toast-active-p "egfx-browser-popup" ())
(declare-function egfx-browser--start-page-url-p "egfx-browser-start" (url))
(declare-function egfx-browser--start-page-refresh-all "egfx-browser-start" ())
(declare-function egfx-browser--refresh-all-chrome "egfx-browser-app" ())
(declare-function egfx-browser--tabs-refresh-buffer "egfx-browser-tabs" ())
(declare-function egfx-browser--target-browser-window "egfx-browser-tabs" ())
(declare-function egfx-browser-eval-js "egfx-browser-app" (script &optional callback))
(declare-function egfx-browser-open "egfx-browser-app" (&optional url-or-query other-window))
(declare-function egfx-browser-remote-connect "egfx-browser-app" (host &optional url remote-session))
(declare-function egfx-browser--preload-local-remote-vaults "egfx-browser-app" (session-id profile-dir))
(declare-function egfx-browser--remote-host-candidates "egfx-browser-app" ())
(declare-function egfx-browser--sanitize-remote-slug "egfx-browser-app" (host))
(declare-function egfx-browser--client-connected-p "egfx-browser-client" ())
(declare-function egfx-browser--client-remote-entry-for "egfx-browser-client" (&optional profile session-id))
(declare-function egfx-browser--client-read-live-remotes "egfx-browser-client" ())
(declare-function egfx-browser--client-on-session-flushed "egfx-browser-client" (session-id entries))
(declare-function egfx-browser--client-on-session-switched "egfx-browser-client" (session-id))
(declare-function egfx-browser--flush-remote-auth-sync "egfx-browser-app"
                  (&optional max-wait only-buffer))
(declare-function egfx-mesh-set-active-node "egfx-mesh" (node))
(declare-function egfx-mesh-current-node "egfx-mesh" ())

(defvar egfx-browser-auto-save-session)
(defvar egfx-browser-home-url)
(defvar egfx-browser-remote-control nil)
(defvar egfx-browser--client-reconciling nil)
(defvar egfx-browser--client-proc nil)
(defvar egfx-browser--startup-session-checked)
(defvar egfx-browser--canvas)
(defvar egfx-browser--private)
(defvar egfx-browser--url)
(defvar egfx-browser--scroll-x)
(defvar egfx-browser--scroll-y)

;; ---------------------------------------------------------------------------
;; Public Customization (zero `-mode' suffixes on non-mode variables)
;; ---------------------------------------------------------------------------

(defcustom egfx-browser-session-scope 'global
  "Default session binding policy for this Emacs instance.
- `global': Attach to the shared \"default\" session (automatically isolating
  into `scratch-<pid>' if another local GUI Emacs already holds \"default\"
  without an active broker connection).
- `project': Derive the session automatically from `project-current' when
  opening browser tabs inside a project, falling back to \"default\".
- `instance': Bind each Emacs client to its own `inst:<client-label>' session."
  :type '(choice (const :tag "Global shared default session" global)
                 (const :tag "Per-project session (project.el)" project)
                 (const :tag "Per-Emacs-instance session" instance))
  :group 'egfx-browser)

(defcustom egfx-browser-client-label nil
  "Human-readable label identifying this Emacs client (e.g. \"main\" or \"test\").
When nil, defaults to `emacs-<pid>'."
  :type '(choice (const :tag "Automatic (emacs-<pid>)" nil)
                 (string :tag "Client label"))
  :group 'egfx-browser)

(defcustom egfx-browser-restore-form-drafts t
  "When non-nil, include dirty non-sensitive form inputs in tab checkpoints.
Covers text inputs, textareas, contenteditable elements, selects, and
checkboxes/radios.  Password, hidden, credit-card, token, and one-time-code
inputs are always excluded, and private tabs never persist checkpoints."
  :type 'boolean
  :group 'egfx-browser)

;; ---------------------------------------------------------------------------
;; Buffer-Local Per-Tab Durable State
;; ---------------------------------------------------------------------------

(defvar-local egfx-browser--tab-id nil
  "Stable durable identifier (`tab_<16hex>') for this browser buffer.")

(defvar-local egfx-browser--scroll-ratio 0.0
  "Last reported normalized vertical scroll ratio (0.0..1.0).")

(defvar-local egfx-browser--drafts-json "{}"
  "Serialized JSON map of dirty non-sensitive input drafts for this tab.")

(defvar-local egfx-browser--media-time 0.0
  "Last captured HTML5 media playback offset in seconds for tab handoff.")

(defvar-local egfx-browser--anchor-json "{}"
  "Serialized JSON heading/element anchor near viewport top for scroll fallback.")

(defvar-local egfx-browser--host-mode "embedded"
  "Hosting mode for this tab: \"embedded\", \"floating\", or \"headless\".")

(defvar-local egfx-browser--owner-client ""
  "Client identifier currently hosting the live WebView, or \"worker\".")

(defvar-local egfx-browser--act-state "idle"
  "Current OSC 7501 parity activity state: idle, working, blocked, done, error.")

(defvar-local egfx-browser--act-kind ""
  "Optional activity kind (auth, captcha, permission, dialog, download, agent).")

(defvar-local egfx-browser--act-msg ""
  "Human-readable activity summary or prompt shown in chrome badges.")

(defvar-local egfx-browser--need-human nil
  "Non-nil when this tab is waiting on human intervention (`need=human').")

(defvar-local egfx-browser--pending-checkpoint nil
  "Serialized JSON checkpoint waiting to apply once navigation finishes.")

;; ---------------------------------------------------------------------------
;; Per-Emacs Client Identity, Lease Heartbeat & Dirty Checkpoint Scheduler
;; ---------------------------------------------------------------------------

(defvar egfx-browser--client-id nil
  "Unique client lease identifier for this running Emacs process.")

(defvar egfx-browser--active-session-id nil
  "Session identifier currently attached by this Emacs instance.")

(defvar egfx-browser--lease-timer nil
  "Periodic heartbeat timer refreshing this client's lease in SQLite WAL.")

(defvar egfx-browser--session-dirty-timer nil
  "Coalesced 150 ms timer flushing dirty tab checkpoints to SQLite WAL.")

(defvar egfx-browser--switching-session nil
  "Non-nil while `egfx-browser-session-switch' is swapping buffer sets.")

(defvar egfx-browser--syncing-mesh-node nil
  "Non-nil while syncing active machine between `egfx-browser' and `egfx-mesh'.")

(defvar egfx-browser--exiting-emacs nil
  "Non-nil while Emacs is shutting down (`kill-emacs-hook').")

(defvar egfx-browser--force-continuous-autosave nil
  "When bound non-nil in batch tests, enables continuous WAL checkpointing.")

(defvar egfx-browser--isolated-notice-shown nil
  "Non-nil once the automatic multi-Emacs scratch isolation notice was shown.")

(defconst egfx-browser--checkpoint-debounce-sec 0.15
  "Debounce interval in seconds for coalescing continuous WAL checkpoints.")

(defconst egfx-browser--lease-heartbeat-sec 10.0
  "Heartbeat interval in seconds for refreshing `client_leases'.")

(defconst egfx-browser--lease-ttl-sec 30.0
  "Lease expiration threshold in seconds when PID liveness cannot be probed.")

(defun egfx-browser--client-id ()
  "Return or initialize the unique client ID for this Emacs instance."
  (or egfx-browser--client-id
      (let* ((raw-host (or (system-name) "local"))
             (short-host (replace-regexp-in-string "[^A-Za-z0-9_-]" ""
                                                   (car (split-string raw-host "\\.")))))
        (setq egfx-browser--client-id
              (format "cli_%s_%d_%04x"
                      (if (string-empty-p short-host) "local" short-host)
                      (emacs-pid)
                      (random 65536))))))

(defun egfx-browser--effective-client-label ()
  "Return the human-readable label for this Emacs client."
  (if (and (stringp egfx-browser-client-label)
           (not (string-empty-p (string-trim egfx-browser-client-label))))
      (string-trim egfx-browser-client-label)
    (format "emacs-%d" (emacs-pid))))

(defun egfx-browser--client-kind ()
  "Return client kind string (`\"emacs-gui\"' or `\"emacs-tty\"')."
  (if (and (not noninteractive) (display-graphic-p))
      "emacs-gui"
    "emacs-tty"))

(defun egfx-browser--ensure-tab-id (&optional buffer)
  "Ensure BUFFER (default current) has a non-empty `egfx-browser--tab-id'."
  (with-current-buffer (or buffer (current-buffer))
    (or (and (stringp egfx-browser--tab-id)
             (not (string-empty-p egfx-browser--tab-id))
             egfx-browser--tab-id)
        (setq egfx-browser--tab-id (egfx-browser--store-gen-id "tab")))))

(defun egfx-browser--project-session-id (&optional dir)
  "Derive a deterministic project session ID for DIR, or nil outside projects."
  (when-let* ((proj (ignore-errors (project-current nil (or dir default-directory))))
              (root (ignore-errors (expand-file-name (project-root proj)))))
    (let* ((trimmed (directory-file-name root))
           (base (replace-regexp-in-string
                  "[^A-Za-z0-9_.-]" "-"
                  (file-name-nondirectory trimmed)))
           (hash (substring (md5 trimmed) 0 6)))
      (cons (format "proj:%s-%s" (if (string-empty-p base) "root" base) hash)
            root))))

(defun egfx-browser--default-leased-by-other-p ()
  "Return lease plist if another live local GUI Emacs holds \"default\"."
  (let ((me (egfx-browser--client-id))
        (leases (ignore-errors
                  (egfx-browser--store-v4-list-leases egfx-browser--lease-ttl-sec))))
    (cl-find-if (lambda (l)
                  (and (equal (plist-get l :session-id) "default")
                       (equal (plist-get l :kind) "emacs-gui")
                       (not (equal (plist-get l :client-id) me))))
                leases)))

(defun egfx-browser--resolve-initial-session ()
  "Select the initial `session_id' for this Emacs instance based on scope & leases."
  (pcase egfx-browser-session-scope
    ('project
     (if-let* ((pair (egfx-browser--project-session-id)))
         (progn
           (egfx-browser--store-v4-ensure-session
            (car pair) (car pair) "project" (cdr pair))
           (car pair))
       "default"))
    ('instance
     (let ((sid (format "inst:%s" (egfx-browser--effective-client-label))))
       (egfx-browser--store-v4-ensure-session sid sid "instance" "")
       sid))
    (_
     (let ((other (and (or (not noninteractive)
                           egfx-browser--force-continuous-autosave)
                       (not (and (fboundp 'egfx-browser--client-connected-p)
                                 (egfx-browser--client-connected-p)))
                       (egfx-browser--default-leased-by-other-p))))
       (if other
           (let ((sid (format "scratch-%d" (emacs-pid))))
             (egfx-browser--store-v4-ensure-session sid sid "instance" "")
             (unless (or noninteractive egfx-browser--isolated-notice-shown)
               (setq egfx-browser--isolated-notice-shown t)
               (egfx-browser--notify
                "Session \"default\" is active in %s (PID %s); isolated to \"%s\""
                (plist-get other :label) (plist-get other :pid) sid))
             sid)
         (egfx-browser--store-v4-ensure-session "default" "default" "global" "")
         "default")))))

(defun egfx-browser--refresh-lease ()
  "Write or refresh this Emacs instance's lease in `client_leases'."
  (when (or (not noninteractive) egfx-browser--force-continuous-autosave)
    (when egfx-browser--active-session-id
      (ignore-errors
        (egfx-browser--store-v4-upsert-lease
         (egfx-browser--client-id)
         (egfx-browser--effective-client-label)
         (egfx-browser--client-kind)
         (system-name)
         (emacs-pid)
         egfx-browser--active-session-id
         egfx-browser-remote-control)))))

(defun egfx-browser--ensure-lease-timer ()
  "Start the periodic lease heartbeat timer in interactive sessions."
  (when (and (not noninteractive)
             (not (timerp egfx-browser--lease-timer)))
    (setq egfx-browser--lease-timer
          (run-at-time egfx-browser--lease-heartbeat-sec
                       egfx-browser--lease-heartbeat-sec
                       #'egfx-browser--refresh-lease))))

(defun egfx-browser--active-session (&optional ensure)
  "Return active session ID; when ENSURE is non-nil, initialize and lease it."
  (when (and ensure (null egfx-browser--active-session-id))
    (setq egfx-browser--active-session-id (egfx-browser--resolve-initial-session))
    (egfx-browser--refresh-lease)
    (egfx-browser--ensure-lease-timer))
  (or egfx-browser--active-session-id "default"))

(defun egfx-browser--continuous-autosave-active-p ()
  "Return non-nil when continuous WAL checkpointing is currently active."
  (and (eq egfx-browser-auto-save-session t)
       (not egfx-browser--switching-session)
       (or (not noninteractive)
           egfx-browser--force-continuous-autosave)
       (not (if (fboundp 'egfx-browser--session-toast-active-p)
                (egfx-browser--session-toast-active-p)
              (and (fboundp 'egfx-browser--session-toast-live-p)
                   (egfx-browser--session-toast-live-p))))))

(defun egfx-browser--remote-session-target (session-id)
  "Resolve remote SESSION-ID (`remote:<slug>[:<rsess>]') to `(HOST . RSESS)'.
Prefers live/cached remote metadata or matching SSH config aliases so
sanitized slugs map back to the original SSH host specification."
  (when (egfx-browser--store-remote-session-p session-id)
    (let* ((rest (substring session-id 7))
           (colon (string-search ":" rest))
           (slug (if colon (substring rest 0 colon) rest))
           (rsess (if (and colon (< (1+ colon) (length rest)))
                      (substring rest (1+ colon))
                    "default"))
           (rem (and (fboundp 'egfx-browser--client-remote-entry-for)
                     (egfx-browser--client-remote-entry-for nil session-id)))
           (cand-host
            (when (and (null rem)
                       (fboundp 'egfx-browser--remote-host-candidates)
                       (fboundp 'egfx-browser--sanitize-remote-slug))
              (cl-find-if
               (lambda (h)
                 (string-equal-ignore-case
                  (egfx-browser--sanitize-remote-slug h) slug))
               (ignore-errors (egfx-browser--remote-host-candidates)))))
           (host (or (and rem (alist-get 'host rem)) cand-host slug)))
      (when (and (stringp host) (not (string-empty-p host)))
        (cons host rsess)))))

(defun egfx-browser--collect-session-entries (&optional session-id)
  "Collect serializable v4 tab plists for all open non-private browser buffers.
When SESSION-ID is local (not `remote:*'), excludes tabs carrying an isolated
`remote-*' profile so remote host tabs never leak into local sessions."
  (let* ((sid (or session-id (egfx-browser--active-session)))
         (remote-p (egfx-browser--store-remote-session-p sid))
         (cur (and (fboundp 'egfx-browser--active-browser-buffer)
                   (egfx-browser--active-browser-buffer)))
         (bufs (if (fboundp 'egfx-browser--ordered-tabs)
                   (egfx-browser--ordered-tabs)
                 (egfx-browser--all-buffers)))
         (entries nil))
    (dolist (b bufs)
      (when (buffer-live-p b)
        (let ((e (egfx-browser--buffer-session-entry b (eq b cur))))
          (when (and (not (plist-get e :private))
                     (or remote-p
                         (not (egfx-browser--store-remote-profile-p
                               (plist-get e :profile))))
                     (stringp (plist-get e :url))
                     (not (string-empty-p (plist-get e :url)))
                     (not (string= (plist-get e :url) "about:blank"))
                     (not (and (fboundp 'egfx-browser--start-page-url-p)
                               (egfx-browser--start-page-url-p (plist-get e :url)))))
            (push e entries)))))
    (nreverse entries)))

(defun egfx-browser--session-flush-now (&optional session-id allow-empty)
  "Immediately flush open non-private tabs into WAL under SESSION-ID.
When ALLOW-EMPTY is nil and zero savable tabs remain open, preserves the
last saved snapshot on disk so closing the final window or buffer never
wipes the session."
  (when (timerp egfx-browser--session-dirty-timer)
    (cancel-timer egfx-browser--session-dirty-timer)
    (setq egfx-browser--session-dirty-timer nil))
  (let* ((sid (or session-id (egfx-browser--active-session t)))
         (entries (egfx-browser--collect-session-entries sid))
         (eff-allow-empty (and (not egfx-browser--exiting-emacs)
                               (or allow-empty
                                   (and (egfx-browser--store-remote-session-p sid)
                                        (not egfx-browser--switching-session)
                                        (not egfx-browser--client-reconciling)))))
         (act-entry (or (cl-find-if (lambda (e) (plist-get e :active)) entries)
                        (car (last entries))))
         (act-tid (and act-entry (plist-get act-entry :tab-id))))
    (when (or entries eff-allow-empty)
      (let* ((proj-pair (and (eq egfx-browser-session-scope 'project)
                             (egfx-browser--project-session-id)))
             (scope (egfx-browser--store-session-scope sid)))
        (ignore-errors
          (egfx-browser--store-v4-sync-tabs
           sid entries act-tid scope (or (cdr proj-pair) "")))
        (egfx-browser--refresh-lease)
        (when (fboundp 'egfx-browser--client-on-session-flushed)
          (ignore-errors (egfx-browser--client-on-session-flushed sid entries)))
        (when (fboundp 'egaf-mesh-refresh)
          (dolist (mb '("*egaf-mesh*" "*egaf-mesh-sidebar*"))
            (when (get-buffer mb)
              (run-at-time 0.04 nil #'egaf-mesh-refresh mb))))))
    (length entries)))

(defun egfx-browser--session-mark-dirty (&optional immediate)
  "Schedule a coalesced WAL checkpoint flush (or flush now if IMMEDIATE)."
  (when (egfx-browser--continuous-autosave-active-p)
    (egfx-browser--active-session t)
    (if immediate
        (egfx-browser--session-flush-now)
      (unless (timerp egfx-browser--session-dirty-timer)
        (setq egfx-browser--session-dirty-timer
              (run-at-time egfx-browser--checkpoint-debounce-sec nil
                           (lambda ()
                             (setq egfx-browser--session-dirty-timer nil)
                             (when (egfx-browser--continuous-autosave-active-p)
                               (egfx-browser--session-flush-now)))))))))

(defun egfx-browser--capture-live-checkpoint (buffer &optional callback)
  "Capture scroll, media time, and optional form drafts from BUFFER's WebView.
Invokes CALLBACK with the parsed checkpoint plist (or cached values when the
WebView is not mounted)."
  (if (not (buffer-live-p buffer))
      (when callback (funcall callback nil))
    (with-current-buffer buffer
      (if (and egfx-browser--canvas (egfx-live-p egfx-browser--canvas))
          (egfx-browser-eval-js
           (format "window.__egfxBridge&&window.__egfxBridge.captureCheckpoint(%s);"
                   (if (and egfx-browser-restore-form-drafts
                            (not egfx-browser--private))
                       "true"
                     "false"))
           (lambda (ok raw)
             (when (buffer-live-p buffer)
               (with-current-buffer buffer
                 (let ((parsed (and ok (stringp raw) (not (string-empty-p raw))
                                    (ignore-errors
                                      (json-parse-string raw :object-type 'alist)))))
                   (when parsed
                     (when (numberp (alist-get 'sx parsed))
                       (setq egfx-browser--scroll-x (round (alist-get 'sx parsed))))
                     (when (numberp (alist-get 'sy parsed))
                       (setq egfx-browser--scroll-y (round (alist-get 'sy parsed))))
                     (when (numberp (alist-get 'ratio parsed))
                       (setq egfx-browser--scroll-ratio (float (alist-get 'ratio parsed))))
                     (when (numberp (alist-get 'mediaTime parsed))
                       (setq egfx-browser--media-time (float (alist-get 'mediaTime parsed))))
                     (when (alist-get 'anchor parsed)
                       (setq egfx-browser--anchor-json
                             (decode-coding-string
                              (json-serialize (alist-get 'anchor parsed))
                              'utf-8)))
                     (when (and egfx-browser-restore-form-drafts
                                (alist-get 'drafts parsed))
                       (setq egfx-browser--drafts-json
                             (decode-coding-string
                              (json-serialize (alist-get 'drafts parsed))
                              'utf-8))))
                   (egfx-browser--session-mark-dirty t)
                   (when callback
                     (funcall callback (egfx-browser--buffer-session-entry buffer t))))))))
        (when callback
          (funcall callback (egfx-browser--buffer-session-entry buffer t)))))))

(defun egfx-browser--build-restore-checkpoint-json (buffer)
  "Build JSON checkpoint payload string for `restoreCheckpoint' in BUFFER."
  (with-current-buffer buffer
    (let* ((anchor (or (ignore-errors
                         (json-parse-string (or egfx-browser--anchor-json "{}")
                                            :object-type 'hash-table))
                       (make-hash-table :test #'equal)))
           (drafts (if (and egfx-browser-restore-form-drafts
                            (not egfx-browser--private))
                       (or (ignore-errors
                             (json-parse-string (or egfx-browser--drafts-json "{}")
                                                :object-type 'hash-table))
                           (make-hash-table :test #'equal))
                     (make-hash-table :test #'equal)))
           (obj (make-hash-table :test #'equal)))
      (puthash "sx" (or egfx-browser--scroll-x 0) obj)
      (puthash "sy" (or egfx-browser--scroll-y 0) obj)
      (puthash "ratio" (float (or egfx-browser--scroll-ratio 0.0)) obj)
      (puthash "mediaTime" (float (or egfx-browser--media-time 0.0)) obj)
      (puthash "anchor" anchor obj)
      (puthash "drafts" drafts obj)
      (decode-coding-string (json-serialize obj) 'utf-8))))

(defun egfx-browser--drain-offline-queue (&optional session-id)
  "Open any URLs queued into `pending_queue' while no client was attached."
  (let* ((sid (or session-id (egfx-browser--active-session t)))
         (items (ignore-errors (egfx-browser--store-v4-drain-pending sid)))
         (opened 0))
    (dolist (it items)
      (when (equal (plist-get it :action) "tab.open")
        (let* ((payload (ignore-errors
                          (json-parse-string (or (plist-get it :payload-json) "{}")
                                             :object-type 'alist)))
               (url (and payload (alist-get 'url payload)))
               (pin (and payload (eq (alist-get 'pin payload) t)))
               (prof (and payload (alist-get 'profile payload))))
          (when (and (stringp url) (not (string-empty-p url)))
            (let ((entries (list (list :tab-id (or (alist-get 'tab_id payload)
                                                   (egfx-browser--store-gen-id "tab"))
                                       :url url
                                       :title (or (alist-get 'title payload) "")
                                       :pinned pin
                                       :profile (or prof "default")
                                       :active nil))))
              (egfx-browser--restore-session-entries entries t t)
              (cl-incf opened))))))
    (when (> opened 0)
      (egfx-browser--session-mark-dirty t))
    opened))

;; ---------------------------------------------------------------------------
;; Interactive First-Class Session Commands (Switch & Fork)
;; ---------------------------------------------------------------------------

(defun egfx-browser-session-switch (&optional session-id)
  "Switch this Emacs client to SESSION-ID, swapping open browser tabs cleanly.
Flushes the current session to SQLite WAL, unloads current non-private tabs,
updates this client's lease, and lazily restores SESSION-ID's tabs.
When called interactively with a federated remote workspace (`remote:<host>'),
delegates to `egfx-browser-remote-connect' so isolated cookie/storage vaults,
tunnel transport, and Mesh node focus are established automatically."
  (interactive
   (let* ((cur (egfx-browser--active-session t))
          (live-rem-sids
           (delq nil
                 (mapcar (lambda (r) (alist-get 'session_id r))
                         (and (fboundp 'egfx-browser--client-read-live-remotes)
                              (ignore-errors (egfx-browser--client-read-live-remotes))))))
          (known (delete-dups
                  (append (list cur "default")
                          live-rem-sids
                          (mapcar (lambda (s) (plist-get s :session-id))
                                  (egfx-browser--store-v4-list-sessions))
                          (egfx-browser--store-session-names nil t))))
          (pick (completing-read (format "Switch to browser session [current: %s]: " cur)
                                 known nil nil nil nil cur)))
     (list (if (string-empty-p (string-trim pick)) cur (string-trim pick)))))
  (let* ((target (if (and (stringp session-id)
                          (not (string-empty-p (string-trim session-id))))
                     (string-trim session-id)
                   "default"))
         (rem-target (egfx-browser--remote-session-target target)))
    (if (and (called-interactively-p 'any)
             rem-target
             (fboundp 'egfx-browser-remote-connect))
        (funcall-interactively #'egfx-browser-remote-connect
                               (car rem-target) nil (cdr rem-target))
      (let* ((prev (egfx-browser--active-session t))
             (bwin (and (fboundp 'egfx-browser--target-browser-window)
                        (egfx-browser--target-browser-window))))
        (unless (equal target prev)
          ;; Flush open tabs of PREV without wiping PREV's on-disk snapshot when
          ;; zero buffers are currently mounted.
          (let ((egfx-browser--switching-session t))
            (egfx-browser--session-flush-now prev)))
        (let ((egfx-browser--switching-session t))
          (dolist (b (copy-sequence (egfx-browser--all-buffers)))
            (when (and (buffer-live-p b)
                       (not (buffer-local-value 'egfx-browser--private b)))
              (kill-buffer b)))
          (setq egfx-browser--active-session-id target
                egfx-browser--startup-session-checked t)
          (egfx-browser--store-v4-ensure-session
           target target (egfx-browser--store-session-scope target))
          (when (and rem-target
                     (fboundp 'egfx-browser--preload-local-remote-vaults))
            (let* ((slug (car (split-string (substring target 7) ":")))
                   (rprof (format "remote-%s" slug))
                   (pdir (egfx-browser--profile-dir-for rprof)))
              (ignore-errors (make-directory pdir t))
              (ignore-errors (egfx-browser--preload-local-remote-vaults target pdir))))
          (egfx-browser--refresh-lease)
          (egfx-browser--ensure-lease-timer)
          (let* ((entries (egfx-browser--store-session-load target))
                 (restored (when entries
                             (egfx-browser--restore-session-entries entries nil nil))))
            (egfx-browser--drain-offline-queue target)
            (when (and (called-interactively-p 'any)
                       (not noninteractive)
                       (null restored)
                       (window-live-p bwin)
                       (fboundp 'egfx-browser-open))
              (with-selected-window bwin
                (ignore-errors (egfx-browser-open egfx-browser-home-url))))
            (when (fboundp 'egfx-browser--client-on-session-switched)
              (ignore-errors (egfx-browser--client-on-session-switched target)))
            (when (and (not egfx-browser--syncing-mesh-node)
                       (fboundp 'egfx-mesh-set-active-node))
              (let ((egfx-browser--syncing-mesh-node t))
                (if rem-target
                    (ignore-errors (egfx-mesh-set-active-node (car rem-target)))
                  (when (and (fboundp 'egfx-mesh-current-node)
                             (not (equal (egfx-mesh-current-node) "local")))
                    (ignore-errors (egfx-mesh-set-active-node "local"))))))
            (egfx-browser--refresh-all-chrome)
            (egfx-browser--tabs-refresh-buffer)
            (when (fboundp 'egfx-browser--start-page-refresh-all)
              (egfx-browser--start-page-refresh-all))
            (when (called-interactively-p 'any)
              (message "Switched to session \"%s\" (%d tab%s)"
                       target (length restored)
                       (if (= (length restored) 1) "" "s")))
            restored))))))

(defun egfx-browser-session-fork (&optional new-name)
  "Fork the current browser session into NEW-NAME without reloading live tabs.
Freezes the current tab snapshot under the existing session in SQLite WAL,
clones all tabs into NEW-NAME with fresh durable `tab_id's, and attaches this
Emacs client to NEW-NAME immediately."
  (interactive
   (let* ((cur (egfx-browser--active-session t))
          (def (format "%s-fork" cur))
          (s (read-string (format "Fork session \"%s\" into new session [%s]: " cur def)
                          nil nil def)))
     (list (if (string-empty-p (string-trim s)) def (string-trim s)))))
  (let* ((src (egfx-browser--active-session t))
         (dst (if (and (stringp new-name) (not (string-empty-p (string-trim new-name))))
                  (string-trim new-name)
                (format "%s-fork" src))))
    (when (egfx-browser--store-remote-session-p src)
      (user-error "Cannot fork isolated remote workspace \"%s\"; switch to a local session first" src))
    (when (egfx-browser--store-remote-session-p dst)
      (user-error "Session prefix \"remote:\" is reserved for remote hosts"))
    (when (equal src dst)
      (user-error "Fork target session \"%s\" must differ from current session" dst))
    (egfx-browser--session-flush-now src)
    (let ((egfx-browser--switching-session t))
      (dolist (b (egfx-browser--all-buffers))
        (when (and (buffer-live-p b)
                   (not (buffer-local-value 'egfx-browser--private b)))
          (with-current-buffer b
            (setq egfx-browser--tab-id (egfx-browser--store-gen-id "tab"))))))
    (setq egfx-browser--active-session-id dst
          egfx-browser--startup-session-checked t)
    (egfx-browser--store-v4-ensure-session dst dst "named" "" src)
    (let ((count (egfx-browser--session-flush-now dst t)))
      (when (fboundp 'egfx-browser--client-on-session-switched)
        (ignore-errors (egfx-browser--client-on-session-switched dst)))
      (egfx-browser--refresh-all-chrome)
      (egfx-browser--tabs-refresh-buffer)
      (when (called-interactively-p 'any)
        (message "Forked session \"%s\" -> \"%s\" (%d live tab%s kept)"
                 src dst count (if (= count 1) "" "s")))
      dst)))

(defun egfx-browser--session-pre-kill-query ()
  "Flush pending remote auth on normal command loop during `C-x C-c'."
  (when (fboundp 'egfx-browser--flush-remote-auth-sync)
    (ignore-errors (egfx-browser--flush-remote-auth-sync 0.20)))
  t)

(defun egfx-browser--session-on-kill-emacs ()
  "Flush active session snapshot and lease on exit (signal-handler safe).
Never calls `accept-process-output' because macOS Cocoa `SIGTERM' runs
`kill-emacs-hook' inside `_sigtramp', where re-entering `NSApplication' hangs.
Ephemeral `scratch-<pid>' isolation sessions are removed cleanly on exit
instead of persisting stale entries into SQLite."
  (setq egfx-browser--exiting-emacs t)
  (when (timerp egfx-browser--lease-timer)
    (cancel-timer egfx-browser--lease-timer)
    (setq egfx-browser--lease-timer nil))
  (let ((cur-sid egfx-browser--active-session-id))
    (cond
     ((and cur-sid (egfx-browser--store-scratch-session-p cur-sid))
      (ignore-errors (egfx-browser--store-session-delete cur-sid)))
     ((and egfx-browser-auto-save-session
           (fboundp 'egfx-browser--all-buffers)
           (egfx-browser--all-buffers))
      (let ((egfx-browser--switching-session nil))
        (ignore-errors
          (egfx-browser--session-flush-now (egfx-browser--active-session t)))))))
  (when egfx-browser--client-id
    (ignore-errors
      (egfx-browser--store-v4-remove-lease egfx-browser--client-id))))

(add-hook 'kill-emacs-query-functions #'egfx-browser--session-pre-kill-query)
(add-hook 'kill-emacs-hook #'egfx-browser--session-on-kill-emacs -50)

(provide 'egfx-browser-session)
;;; egfx-browser-session.el ends here
