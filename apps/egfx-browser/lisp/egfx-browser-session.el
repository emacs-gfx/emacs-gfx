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

(defvar egfx-browser-auto-stack)

(declare-function egfx-browser--all-buffers "egfx-browser-app" (&optional all-spaces))
(declare-function egfx-browser--active-browser-buffer "egfx-browser-app" ())
(declare-function egfx-browser--buffer-session-entry "egfx-browser-app" (buffer active-p))
(declare-function egfx-browser--ordered-tabs "egfx-browser-tabs" (&optional include-earlier))
(declare-function egfx-browser--switch-browser-window-to "egfx-browser-tabs" (buf))
(declare-function egfx-browser--shell-sync "egfx-browser-shell" (&optional immediate))
(declare-function egfx-browser--butler-hydrate-groups "egfx-browser-tabs" (session-id))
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
(defvar egfx-browser--split-secondary-buffer)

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

(defcustom egfx-browser-auto-project-space nil
  "When non-nil, automatically switch browser Space to match Emacs `project.el'.
Opening or invoking `egfx-browser' from a project buffer activates that
project's dedicated Space (creating it lazily on first visit) while preserving
isolated remote workspaces."
  :type 'boolean
  :group 'egfx-browser)

;; ---------------------------------------------------------------------------
;; Buffer-Local Per-Tab Durable State & Active Space Groups
;; ---------------------------------------------------------------------------

(defvar egfx-browser--tab-groups nil
  "Ordered list of `tab_groups' plists active in the current Space.")

(defvar egfx-browser--space-last-buffer (make-hash-table :test #'equal)
  "Map `SPACE-ID -> last active live buffer' for zero-reload Space switching.")

(defvar egfx-browser--space-groups-cache (make-hash-table :test #'equal)
  "Map `SPACE-ID -> tab-groups list' preserved across warm Space switches.")

(defvar egfx-browser--space-split-secondary (make-hash-table :test #'equal)
  "Map `SPACE-ID -> Split-View secondary buffer' preserved per Space.")

(defvar egfx-browser--space-baseline-profile nil
  "Saved global profile before entering a profile-bound Space.")

(defvar egfx-browser--space-baseline-proxy :unset
  "Saved global `egfx-browser-proxy' before entering a proxy-bound Space.")

(defvar-local egfx-browser--space-id nil
  "Space/session identifier owning this live browser buffer.")

(defvar-local egfx-browser--tab-id nil
  "Stable durable identifier (`tab_<16hex>') for this browser buffer.")

(defvar-local egfx-browser--parent-tab-id ""
  "Durable `tab_id' of the parent tab from which this tab was opened, or \"\".")

(defvar-local egfx-browser--group-id ""
  "Group identifier (`grp_<16hex>') of this tab's stack/group, or \"\".")

(defvar-local egfx-browser--pinned-home-url ""
  "Home URL anchored when this tab was added to the Pinned Dock, or \"\".")

(defvar-local egfx-browser--archived-earlier nil
  "Non-nil when idle time-decay moved this tab into the `Earlier' drawer.")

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

(defconst egfx-browser--scroll-checkpoint-debounce-sec 1.2
  "Trailing quiet-period interval in seconds before flushing scroll checkpoints.")

(defvar egfx-browser--last-lease-refresh-time 0.0
  "Timestamp (`float-time') of last `egfx-browser--refresh-lease' write.")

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
      (setq egfx-browser--last-lease-refresh-time (float-time))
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
    (let ((sid (egfx-browser--resolve-initial-session)))
      (setq egfx-browser--active-session-id sid)
      (unless (equal sid "default")
        (when (boundp 'egfx-browser--live-buffers)
          (dolist (b egfx-browser--live-buffers)
            (when (and (buffer-live-p b)
                       (boundp 'egfx-browser--space-id)
                       (equal (buffer-local-value 'egfx-browser--space-id b)
                              "default"))
              (with-current-buffer b
                (setq-local egfx-browser--space-id sid))))))
      (dolist (g (ignore-errors (egfx-browser--store-groups-list sid)))
        (unless (or (and (boundp 'egfx-browser-auto-stack)
                         (null egfx-browser-auto-stack)
                         (plist-get g :auto-created))
                    (cl-find (plist-get g :group-id) egfx-browser--tab-groups
                             :key (lambda (x) (plist-get x :group-id))
                             :test #'equal))
          (setq egfx-browser--tab-groups
                (append egfx-browser--tab-groups (list g)))))
      (ignore-errors (egfx-browser--apply-space-bindings sid)))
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
  "Collect serializable v4 tab plists for open non-private buffers in SESSION-ID.
When SESSION-ID is local (not `remote:*'), excludes tabs carrying an isolated
`remote-*' profile so remote host tabs never leak into local sessions."
  (let* ((sid (or session-id (egfx-browser--active-session)))
         (egfx-browser--active-session-id sid)
         (remote-p (egfx-browser--store-remote-session-p sid))
         (cur (or (and (equal sid (or session-id sid))
                       (gethash sid egfx-browser--space-last-buffer))
                  (and (fboundp 'egfx-browser--active-browser-buffer)
                       (egfx-browser--active-browser-buffer))))
         (bufs (if (fboundp 'egfx-browser--ordered-tabs)
                   (egfx-browser--ordered-tabs t)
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
  (let* ((cur-sid (egfx-browser--active-session t))
         (sid (or session-id cur-sid))
         (groups (if (equal sid cur-sid)
                     egfx-browser--tab-groups
                   (gethash sid egfx-browser--space-groups-cache)))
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
          (egfx-browser--store-groups-sync sid groups)
          (egfx-browser--store-v4-sync-tabs
           sid entries act-tid scope (or (cdr proj-pair) "")))
        (when (>= (- (float-time) egfx-browser--last-lease-refresh-time) 5.0)
          (egfx-browser--refresh-lease))
        (when (fboundp 'egfx-browser--client-on-session-flushed)
          (ignore-errors (egfx-browser--client-on-session-flushed sid entries)))
        (when (fboundp 'egaf-mesh-refresh)
          (dolist (mb '("*egaf-mesh*" "*egaf-mesh-sidebar*"))
            (when (get-buffer mb)
              (run-at-time 0.04 nil #'egaf-mesh-refresh mb))))))
    (length entries)))

(defun egfx-browser--session-mark-dirty (&optional immediate trailing-delay)
  "Schedule a coalesced WAL checkpoint flush (or flush now if IMMEDIATE).
When TRAILING-DELAY is a positive number, reschedules the pending timer to
fire after TRAILING-DELAY seconds of quiet so continuous scroll/SPA updates
never trigger synchronous SQLite commits mid-scroll."
  (when (egfx-browser--continuous-autosave-active-p)
    (egfx-browser--active-session t)
    (cond
     (immediate
      (egfx-browser--session-flush-now))
     ((and (numberp trailing-delay) (> trailing-delay 0))
      (when (timerp egfx-browser--session-dirty-timer)
        (cancel-timer egfx-browser--session-dirty-timer))
      (setq egfx-browser--session-dirty-timer
            (run-at-time trailing-delay nil
                         (lambda ()
                           (setq egfx-browser--session-dirty-timer nil)
                           (when (egfx-browser--continuous-autosave-active-p)
                             (egfx-browser--session-flush-now))))))
     ((not (timerp egfx-browser--session-dirty-timer))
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

(defvar egfx-browser-active-profile)
(defvar egfx-browser-proxy)

(defun egfx-browser--apply-space-bindings (session-id)
  "Apply Space 3-in-1 Profile and Proxy bindings configured for SESSION-ID."
  (unless (egfx-browser--store-remote-session-p session-id)
    (let* ((meta (egfx-browser--store-v4-ensure-session session-id))
           (sprof (string-trim (or (plist-get meta :profile) "")))
           (sprx (string-trim (or (plist-get meta :proxy) ""))))
      (cond
       ((not (string-empty-p sprof))
        (unless egfx-browser--space-baseline-profile
          (setq egfx-browser--space-baseline-profile
                (or (and (boundp 'egfx-browser-active-profile)
                         egfx-browser-active-profile)
                    "default")))
        (when (boundp 'egfx-browser-active-profile)
          (setq egfx-browser-active-profile sprof)
          (unless (string= sprof "default")
            (ignore-errors (make-directory (egfx-browser--profile-dir-for sprof) t)))))
       (egfx-browser--space-baseline-profile
        (let ((restored egfx-browser--space-baseline-profile))
          (setq egfx-browser--space-baseline-profile nil)
          (when (boundp 'egfx-browser-active-profile)
            (setq egfx-browser-active-profile restored)
            (unless (string= restored "default")
              (ignore-errors (make-directory (egfx-browser--profile-dir-for restored) t)))))))
      (cond
       ((not (string-empty-p sprx))
        (when (eq egfx-browser--space-baseline-proxy :unset)
          (setq egfx-browser--space-baseline-proxy
                (and (boundp 'egfx-browser-proxy) egfx-browser-proxy)))
        (when (boundp 'egfx-browser-proxy)
          (setq egfx-browser-proxy (if (string= sprx "direct") "direct" sprx))))
       ((not (eq egfx-browser--space-baseline-proxy :unset))
        (let ((restored-prx egfx-browser--space-baseline-proxy))
          (setq egfx-browser--space-baseline-proxy :unset)
          (when (boundp 'egfx-browser-proxy)
            (setq egfx-browser-proxy restored-prx))))))))

(defun egfx-browser-space-list ()
  "Return ordered list of user-facing 3-in-1 Space plists."
  (let* ((cur (egfx-browser--active-session t))
         (v4 (egfx-browser--store-v4-list-sessions))
         (live-remotes (and (fboundp 'egfx-browser--client-read-live-remotes)
                            (ignore-errors (egfx-browser--client-read-live-remotes))))
         (live-remote-ids (make-hash-table :test #'equal))
         (by-id (make-hash-table :test #'equal))
         (out nil))
    (dolist (s v4)
      (puthash (plist-get s :session-id) s by-id))
    (unless (gethash "default" by-id)
      (puthash "default"
               (append (egfx-browser--store-v4-ensure-session "default" "Default" "global")
                       (list :tab-count 0 :blocked-count 0))
               by-id))
    (unless (gethash cur by-id)
      (puthash cur
               (append (egfx-browser--store-v4-ensure-session cur cur)
                       (list :tab-count 0 :blocked-count 0))
               by-id))
    (dolist (r live-remotes)
      (let ((rsid (alist-get 'session_id r)))
        (when (and (stringp rsid) (not (string-empty-p rsid)))
          (puthash rsid t live-remote-ids)
          (unless (gethash rsid by-id)
            (puthash rsid
                     (list :session-id rsid
                           :label (or (alist-get 'host r) rsid)
                           :scope "remote"
                           :profile (or (alist-get 'profile r) "")
                           :proxy (or (alist-get 'socks_proxy r) "remote")
                           :color "#34d399"
                           :tab-count 0
                           :blocked-count 0)
                     by-id)))))
    (maphash
     (lambda (sid rec)
       (unless (or (egfx-browser--store-scratch-session-p sid)
                   (and (string-prefix-p "remote:" sid)
                        (not (equal sid cur))
                        (not (gethash sid live-remote-ids))))
         (let* ((raw-lbl (or (plist-get rec :label) sid))
                (lbl (cond
                      ((and (string= sid "default")
                            (member raw-lbl '("default" "" "日常")))
                       "Default")
                      ((string-prefix-p "remote:" sid)
                       (if (string-prefix-p "remote:" raw-lbl)
                           (substring raw-lbl 7)
                         raw-lbl))
                      ((string-prefix-p "proj:" sid)
                       (if (string-prefix-p "proj:" raw-lbl)
                           (replace-regexp-in-string "-[0-9a-f]\\{6\\}\\'" ""
                                                     (substring raw-lbl 5))
                         raw-lbl))
                      (t raw-lbl)))
                (col (let ((c (or (plist-get rec :color) "")))
                       (cond
                        ((not (string-empty-p c)) c)
                        ((string= sid "default") "#38bdf8")
                        ((string-prefix-p "remote:" sid) "#34d399")
                        ((string-prefix-p "proj:" sid) "#a78bfa")
                        (t "#f59e0b")))))
           (push (append (copy-sequence rec)
                         (list :display-label lbl
                               :display-color col
                               :active (equal sid cur)))
                 out))))
     by-id)
    (sort out
          (lambda (a b)
            (let ((sa (plist-get a :session-id))
                  (sb (plist-get b :session-id)))
              (cond
               ((string= sa "default") t)
               ((string= sb "default") nil)
               ((and (not (string-prefix-p "remote:" sa))
                     (string-prefix-p "remote:" sb))
                t)
               ((and (string-prefix-p "remote:" sa)
                     (not (string-prefix-p "remote:" sb)))
                nil)
               (t (string< sa sb))))))))

(cl-defun egfx-browser-space-configure (space-id &key label profile proxy color)
  "Configure 3-in-1 Space SPACE-ID (`:label', `:profile', `:proxy', `:color').
Applies immediately if SPACE-ID is the currently active Space."
  (interactive
   (let* ((cur (egfx-browser--active-session t))
          (meta (egfx-browser--store-v4-ensure-session cur))
          (lbl (read-string "Space label: " (or (plist-get meta :label) cur)))
          (prof (read-string "Bound Cookie profile (empty = default): "
                             (or (plist-get meta :profile) "")))
          (prx (read-string "Bound proxy URL or \"direct\" (empty = global): "
                            (or (plist-get meta :proxy) "")))
          (col (read-string "Accent hex color (e.g. #38bdf8): "
                            (or (plist-get meta :color) ""))))
     (list cur :label lbl :profile prof :proxy prx :color col)))
  (let ((rec (egfx-browser--store-space-configure
              space-id :label label :profile profile :proxy proxy :color color)))
    (when (equal (plist-get rec :session-id) (egfx-browser--active-session))
      (egfx-browser--apply-space-bindings (plist-get rec :session-id))
      (when (fboundp 'egfx-browser--refresh-all-chrome)
        (egfx-browser--refresh-all-chrome)))
    rec))

(defun egfx-browser-space-create (name &optional profile proxy color)
  "Create and switch to a new 3-in-1 browser Space NAME.
Optional PROFILE isolates cookies/logins and PROXY sets per-Space routing."
  (interactive
   (let* ((nm (string-trim (read-string "New Space name (e.g. work, research): ")))
          (slug (string-trim (replace-regexp-in-string "[^A-Za-z0-9_-]+" "-" (downcase nm))
                             "[-_]+" "[-_]+"))
          (def-prof (if (and (not (string-empty-p slug))
                             (string-match-p "\\`[A-Za-z0-9]" slug))
                        slug
                      (format "space-%04x" (mod (abs (sxhash-equal nm)) 65536))))
          (prof (when (not (string-empty-p nm))
                  (string-trim
                   (read-string (format "Cookie profile for \"%s\" (RET for isolated \"%s\", \"default\" to share): "
                                        nm def-prof)
                                nil nil def-prof))))
          (prx (when (not (string-empty-p nm))
                 (string-trim
                  (read-string "Optional proxy URL (empty = inherit global): ")))))
     (list nm prof prx nil)))
  (let* ((raw (string-trim (or name "")))
         (sid (downcase (replace-regexp-in-string "[ \t/]+" "-" raw))))
    (when (string-empty-p sid)
      (user-error "Space name cannot be empty"))
    (when (egfx-browser--store-remote-session-p sid)
      (user-error "Space prefix \"remote:\" is reserved for remote hosts"))
    (egfx-browser--store-v4-ensure-session sid raw "named" "")
    (egfx-browser--store-space-configure
     sid
     :label raw
     :profile (if (equal profile "default") "" (or profile ""))
     :proxy (or proxy "")
     :color (or color ""))
    (egfx-browser-space-switch sid)
    (egfx-browser--refresh-all-chrome)
    sid))

(defun egfx-browser-space-switch (&optional space-id)
  "Switch active browser Space (Tabs + Cookie Profile + Route) to SPACE-ID."
  (interactive
   (let* ((spaces (egfx-browser-space-list))
          (cur (egfx-browser--active-session t))
          (by-choice (make-hash-table :test #'equal))
          (choices nil))
     (dolist (s spaces)
       (let* ((sid (plist-get s :session-id))
              (lbl (plist-get s :display-label))
              (prof (plist-get s :profile))
              (prx (plist-get s :proxy))
              (tag (format "%s (%s%s%s)"
                           lbl sid
                           (if (and (stringp prof) (not (string-empty-p prof)))
                               (format " · profile:%s" prof) "")
                           (if (and (stringp prx) (not (string-empty-p prx)))
                               (format " · route:%s" prx) ""))))
         (puthash tag sid by-choice)
         (puthash sid sid by-choice)
         (push tag choices)))
     (let* ((pick (completing-read "Switch Space: " (nreverse choices) nil nil nil nil cur))
            (resolved (or (gethash pick by-choice) (string-trim pick))))
       (list (if (string-empty-p resolved) cur resolved)))))
  (egfx-browser-session-switch space-id))

(defun egfx-browser--maybe-follow-project-space (&optional dir)
  "Switch to DIR's project Space when `egfx-browser-auto-project-space' is set."
  (when (and egfx-browser-auto-project-space
             (not egfx-browser--switching-session)
             (not (egfx-browser--store-remote-session-p (egfx-browser--active-session))))
    (when-let* ((pair (egfx-browser--project-session-id dir))
                (psid (car pair))
                (proot (cdr pair)))
      (unless (equal psid (egfx-browser--active-session))
        (let ((lbl (file-name-nondirectory (directory-file-name proot))))
          (egfx-browser--store-v4-ensure-session psid lbl "project" proot)
          (egfx-browser-session-switch psid))))))

(defun egfx-browser-session-switch (&optional session-id)
  "Switch this Emacs client to Space / SESSION-ID with zero-reload preservation.
Keeps outgoing Space tabs and live WebViews warm in memory (automatically
idle-suspended after `egfx-browser-auto-suspend-minutes'), flushes a crash-safe
WAL snapshot, and swaps immediately to warm live tabs if SESSION-ID was already
visited in this Emacs session, or lazily restores from SQLite on first visit.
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
                        (egfx-browser--target-browser-window)))
             (prev-cur (and (fboundp 'egfx-browser--active-browser-buffer)
                            (egfx-browser--active-browser-buffer))))
        (unless (equal target prev)
          ;; Remember outgoing Space's active tab, tab groups, and Split-View pane
          ;; while keeping every live buffer & WebView warm in memory (zero reload!).
          (when (and (buffer-live-p prev-cur)
                     (not (buffer-local-value 'egfx-browser--private prev-cur)))
            (puthash prev prev-cur egfx-browser--space-last-buffer))
          (puthash prev egfx-browser--tab-groups egfx-browser--space-groups-cache)
          (when (boundp 'egfx-browser--split-secondary-buffer)
            (puthash prev egfx-browser--split-secondary-buffer
                     egfx-browser--space-split-secondary)
            (setq egfx-browser--split-secondary-buffer nil))
          ;; Flush open tabs of PREV without wiping PREV's on-disk snapshot when
          ;; zero buffers are currently mounted.
          (let ((egfx-browser--switching-session t))
            (egfx-browser--session-flush-now prev)))
        (let ((egfx-browser--switching-session t))
          (setq egfx-browser--active-session-id target
                egfx-browser--startup-session-checked t)
          (egfx-browser--store-v4-ensure-session
           target target (egfx-browser--store-session-scope target))
          (egfx-browser--apply-space-bindings target)
          (setq egfx-browser--tab-groups
                (or (gethash target egfx-browser--space-groups-cache)
                    (egfx-browser--store-groups-list target)))
          (when (boundp 'egfx-browser--split-secondary-buffer)
            (let ((saved-sec (gethash target egfx-browser--space-split-secondary)))
              (setq egfx-browser--split-secondary-buffer
                    (and (bufferp saved-sec)
                         (buffer-live-p saved-sec)
                         (equal (buffer-local-value 'egfx-browser--space-id saved-sec) target)
                         saved-sec))))
          (when (fboundp 'egfx-browser--butler-hydrate-groups)
            (egfx-browser--butler-hydrate-groups target))
          (when (and rem-target
                     (fboundp 'egfx-browser--preload-local-remote-vaults))
            (let* ((slug (car (split-string (substring target 7) ":")))
                   (rprof (format "remote-%s" slug))
                   (pdir (egfx-browser--profile-dir-for rprof)))
              (ignore-errors (make-directory pdir t))
              (ignore-errors (egfx-browser--preload-local-remote-vaults target pdir))))
          (egfx-browser--refresh-lease)
          (egfx-browser--ensure-lease-timer)
          (let* ((warm (cl-remove-if
                        (lambda (b) (buffer-local-value 'egfx-browser--private b))
                        (if (fboundp 'egfx-browser--ordered-tabs)
                            (egfx-browser--ordered-tabs t)
                          (egfx-browser--all-buffers))))
                 (restored nil)
                 (reused-p nil))
            (if warm
                ;; Instant zero-reload switch to warm live buffers in TARGET!
                (let* ((last-b (gethash target egfx-browser--space-last-buffer))
                       (pick (if (and (buffer-live-p last-b) (memq last-b warm))
                                 last-b
                               (car warm))))
                  (setq restored warm
                        reused-p t)
                  (when (buffer-live-p pick)
                    (cond
                     ((fboundp 'egfx-browser--switch-browser-window-to)
                      (egfx-browser--switch-browser-window-to pick))
                     ((window-live-p bwin)
                      (set-window-buffer bwin pick)))))
              ;; First visit to TARGET in this Emacs session: cold-restore lazily from SQLite.
              (let ((entries (egfx-browser--store-session-load target)))
                (when entries
                  (setq restored (egfx-browser--restore-session-entries entries nil nil)))))
            (egfx-browser--drain-offline-queue target)
            ;; On interactive GUI Emacs, switching to a brand-new empty Space opens
            ;; a clean Start Page inside TARGET instead of leaving PREV's page visible.
            (when (and (not noninteractive)
                       (null restored)
                       (window-live-p bwin)
                       (fboundp 'egfx-browser-open))
              (with-selected-window bwin
                (let ((fresh (ignore-errors (egfx-browser-open egfx-browser-home-url))))
                  (when (buffer-live-p fresh)
                    (setq restored (list fresh))))))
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
            (when (fboundp 'egfx-browser--shell-sync)
              (egfx-browser--shell-sync t))
            (egfx-browser--tabs-refresh-buffer)
            (when (fboundp 'egfx-browser--start-page-refresh-all)
              (egfx-browser--start-page-refresh-all))
            (when (called-interactively-p 'any)
              (egfx-browser--notify
               "Switched to Space \"%s\" (%d tab%s%s)"
               target (length restored)
               (if (= (length restored) 1) "" "s")
               (if reused-p ", instant" "")))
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
            (setq egfx-browser--tab-id (egfx-browser--store-gen-id "tab")
                  egfx-browser--space-id dst)))))
    (remhash src egfx-browser--space-last-buffer)
    (setq egfx-browser--active-session-id dst
          egfx-browser--startup-session-checked t)
    (egfx-browser--store-v4-ensure-session dst dst "named" "" src)
    (let ((count (egfx-browser--session-flush-now dst t)))
      (when (fboundp 'egfx-browser--client-on-session-switched)
        (ignore-errors (egfx-browser--client-on-session-switched dst)))
      (egfx-browser--refresh-all-chrome)
      (egfx-browser--tabs-refresh-buffer)
      (when (called-interactively-p 'any)
        (egfx-browser--notify "Forked Space \"%s\" -> \"%s\" (%d live tab%s kept)"
                              src dst count (if (= count 1) "" "s")))
      dst)))

(defun egfx-browser--session-pre-kill-query ()
  "Flush pending remote auth on normal command loop during `C-x C-c'."
  (when (fboundp 'egfx-browser--flush-remote-auth-sync)
    (ignore-errors (egfx-browser--flush-remote-auth-sync 0.20)))
  t)

(defun egfx-browser--session-on-kill-emacs ()
  "Flush all warm Spaces' snapshots and lease on exit (signal-handler safe).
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
           (egfx-browser--all-buffers t))
      (let ((egfx-browser--switching-session nil)
            (sids nil))
        (dolist (b (egfx-browser--all-buffers t))
          (when (and (buffer-live-p b)
                     (not (buffer-local-value 'egfx-browser--private b)))
            (let ((bsid (or (buffer-local-value 'egfx-browser--space-id b)
                            cur-sid "default")))
              (unless (or (member bsid sids)
                          (egfx-browser--store-scratch-session-p bsid))
                (push bsid sids)))))
        (when (and cur-sid
                   (not (member cur-sid sids))
                   (not (egfx-browser--store-scratch-session-p cur-sid)))
          (push cur-sid sids))
        (dolist (sid sids)
          (ignore-errors (egfx-browser--session-flush-now sid)))))))
  (when egfx-browser--client-id
    (ignore-errors
      (egfx-browser--store-v4-remove-lease egfx-browser--client-id))))

(add-hook 'kill-emacs-query-functions #'egfx-browser--session-pre-kill-query)
(add-hook 'kill-emacs-hook #'egfx-browser--session-on-kill-emacs -50)

(provide 'egfx-browser-session)
;;; egfx-browser-session.el ends here
