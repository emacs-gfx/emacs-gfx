;;; egaf-runtime.el --- L3 Reactive host, in-canvas text editor, scoped keymaps & events -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Reactive application runtime hosting EGAF trees on `egfx-canvas':
;; - Keyed component reconciliation, `$var` / `:class` cascade, and 60 FPS
;;   declarative `:transition' playback.
;; - Capture -> Target -> Bubble pointer routing with `egaf-stop-propagation',
;;   instant `pointer-down' / `pointer-up' press feedback, right-click context
;;   menus, pointer-capture drag, and 2D wheel scrolling (`dx' + `dy').
;; - Native In-Canvas Text Editor (`egaf-editable') with GPU caret, mouse drag
;;   selection, Emacs editing chords (`C-a', `C-e', `C-k', `C-y', `M-b', `M-f'),
;;   `kill-ring' integration, and direct OS IME multibyte character input.
;; - Focus-scoped hierarchical Emacs `:keymap' routing via
;;   `emulation-mode-map-alists' + Modal/Portal `:focus-trap'.
;; - Multi-surface mounting (window, side-window, inline at point, detached)
;;   and `F12' Live Layout/Scene Inspector (`egaf-toggle-inspector').

;;; Code:

(require 'cl-lib)
(require 'face-remap)
(require 'subr-x)
(require 'egfx)
(require 'egaf-signal)
(require 'egaf-store)
(require 'egaf-async)
(require 'egaf-animation)
(require 'egaf-css)
(require 'egaf-style)
(require 'egaf-node)
(require 'egaf-component)
(require 'egaf-layout)
(require 'egaf-motion)
(require 'egaf-scene)

(defvar bookmark-make-record-function)
(defvar egaf--layout-isolated-p)
(defvar egaf--layout-memo-table)
(defvar egaf--reconcile-static-cache)
(defvar egaf--sync-peer-input-p nil
  "Non-nil while processing a frame-paced external peer input batch.")
(declare-function egaf--expand-for-viewport "egaf-component" (raw-tree root-context app inst-table &optional peer-comp-cache))
(declare-function egaf--dom-notify-flush "egaf-dom" (app))
(declare-function egaf--dom-notify-view-switch "egaf-dom" (app))
(declare-function egaf--dom-reset-visuals "egaf-dom" (app))
(declare-function egaf--dom-cleanup "egaf-dom" (app))
(declare-function egaf--dom-xy-to-pos "egaf-dom" (app screen-x screen-y &optional max-dist pane-bounds pure-text-only))
(declare-function egaf--dom-place-point-at-xy "egaf-dom" (app screen-x screen-y reveal-caret))
(declare-function egaf--dom-drag-select-to-xy "egaf-dom" (app anchor-pos screen-x screen-y))
(declare-function egaf--dom-dismiss-visuals "egaf-dom" (app))
(declare-function egaf--dom-text-state-p "egaf-dom" (app))
(declare-function egaf--dom-exit-text-state "egaf-dom" (app))
(declare-function egaf-dom-toggle-caret "egaf-dom" (&optional app-or-name))
(declare-function egaf-dom-activate-at-point "egaf-dom" ())
(defvar egaf--dom-text-keymap)
(defvar egaf-edit-mode-map)
(declare-function egaf-dom-copy "egaf-dom" (&optional beg end))
(declare-function egaf-dom-yank "egaf-dom" (&optional collection))
(declare-function egaf-dom-toggle-edit "egaf-dom" ())
(declare-function egaf-dom-toggle-view "egaf-dom" (&optional app-or-name))
(declare-function egaf-dom-view-mode "egaf-dom" (&optional arg))
(declare-function egaf-dom-goto-collection "egaf-dom" (collection &optional app-or-name))
(declare-function egaf-dom-object-at "egaf-dom" (&optional pos buffer))
(declare-function egaf-dom-collection-at "egaf-dom" (&optional pos buffer))
(declare-function egaf-popup-dismiss-outside "egaf-popup" (&optional target-app event))
(declare-function egaf--popup-blocks-wheel-p "egaf-popup" (&optional target-app))
(defvar egaf-dom-view-mode)

(defvar egaf-state-sync-function nil
  "Optional hook `(ACTION APP KEY &optional VALUE)' syncing `:sync-keys'.")

(defvar egaf--suppress-state-sync nil
  "Non-nil while applying an incoming cross-device `:sync-keys' update.")

(defvar egaf-send-context-function nil
  "Optional bridge `(CONTEXT-PLIST)' sending EGAF context to AI (`C-c @').")

(defvar egaf-app-mount-hook nil
  "Normal hook run with `(APP)' when an EGAF app mounts or attaches a canvas.")

(defvar egaf-app-unmount-hook nil
  "Normal hook run with `(APP)' right before an EGAF app unmounts.")

(defvar egaf-before-action-hook nil
  "Abnormal hook run with `(APP ACTION ARGS)' before `egaf-app-call'.")

(defvar egaf-after-action-hook nil
  "Abnormal hook run with `(APP ACTION ARGS RESULT)' after `egaf-app-call'.")

(defvar egaf-outside-click-functions nil
  "Abnormal hook run with `(TARGET-APP EVENT)' on `pointer-down'.
Any function returning non-nil consumes the pointer press as an outside-dismiss.")

(defvar egaf--app-specs (make-hash-table :test #'eq)
  "Global registry mapping `egaf-defapp' symbol -> app spec plist.")

(defvar egaf--live-apps (make-hash-table :test #'eq)
  "Global table mapping app symbol -> currently live `egaf-app' instance.")

(defvar egaf--session-open-context nil
  "Dynamic plist `(:session SESS :buffer BUF)' isolating remote tab mounts.")

(defvar egaf--session-apps (make-hash-table :test #'equal)
  "Table mapping `(SESS . APP-SYMBOL)' -> isolated session `egaf-app'.")

(defvar egaf--app-remote-sessions (make-hash-table :test #'eq :weakness 'key)
  "Weak table mapping isolated session `egaf-app' -> owning remote session ID.")

(defvar egaf--custom-actions (make-hash-table :test #'eq)
  "User-registered actions per app symbol (`egaf-register-action').")

(defvar egaf--custom-queries (make-hash-table :test #'eq)
  "User-registered queries per app symbol (`egaf-register-query').")

(defvar egaf--app-transients (make-hash-table :test #'eq)
  "Registered `egaf-ui-define-transient' specs per app symbol.")

(cl-defstruct (egaf-app (:constructor egaf--app-make) (:copier nil))
  "Live mounted or headless EGAF application instance."
  name
  (headless nil)
  buffer window canvas render-fn
  keymap shortcuts
  action-table action-order
  query-table query-order
  bookmark-make bookmark-jump
  palette-spec palette-source aesthetic-spec
  typography-spec typography-source
  style-overrides style
  face-cookie     ; buffer-local `default' background face-remap cookie
  styles          ; optional `egaf-css-stylesheet' or rule list
  store           ; optional `egaf-store'
  state           ; hash-table: key -> `egaf-ref'
  instances       ; hash-table: path-key -> `egaf-instance'
  (overlay-instances (make-hash-table :test #'equal)) ; overlay-only instances
  scroll-offsets  ; hash-table: scroll-id -> (SX . SY)
  (scroll-end-marks (make-hash-table :test #'equal)) ; scroll-id -> max-sy
  (scroll-ensure-marks (make-hash-table :test #'equal)) ; scroll-id -> last target-id
  editable-map    ; hash-table: id-or-key -> (:text :caret :mark :focused :node :lbox :undo)
  scene           ; `egaf--scene'
  motion          ; `egaf--motion'
  lbox            ; latest laid-out `egaf-lbox' root
  base-lbox       ; latest laid-out `egaf-lbox' without runtime overlays
  raw-tree        ; latest raw `egaf-node' tree from `render-fn'
  base-styled-tree ; latest CSS-cascaded `egaf-node' tree without runtime overlays
  base-concrete   ; latest reconciled concrete `egaf-node' tree without overlays
  ov-concrete     ; latest reconciled concrete `egaf-node' tree for overlays
  concrete-tree   ; latest reconciled concrete `egaf-node' tree
  root-effect     ; `:phase 1' `egaf-effect' tracking `render-fn' reads
  (root-dirty t)
  (base-dirty t)
  (last-overlay-only nil)
  scope           ; `egaf-effect-scope' owned by app lifetime
  overlays        ; alist `((SLOT :node NODE :on-dismiss FN :timer TM) ...)'
  tooltip-timer
  tooltip-target-key
  recommit-timer
  flush-timer
  (last-flush-time 0.0)
  (dirty-scroll-coords nil)
  poll-timer
  poll-tick
  (node nil)
  (sync-keys nil)
  on-unmount
  on-escape
  file-cache      ; hash-table: path -> bool
  (hovered-key nil)
  (hovered-keys nil)
  (hovered-id nil)
  (hovered-lbox nil)
  (active-key nil)
  (press-target-key nil)
  (press-click-targets nil)
  (last-pointer-x nil)
  (last-pointer-y nil)
  (wheel-latch nil)
  (focused-id nil)
  (focus-visible nil)
  (focus-order nil)
  (focus-trap-active nil)
  (pre-trap-focus nil)
  (last-cursor 'default)
  (drag-lbox nil)
  (drag-start-x 0.0)
  (drag-start-y 0.0)
  (press-down-x 0.0)
  (press-down-y 0.0)
  (drag-text-anchor nil)
  (drag-editable nil)
  (inspector-enabled nil)
  (dirty nil)
  (render-count 0)
  (width 1000.0)
  (height 680.0)
  (scale-spec 'inherit)
  (cached-scale 1.0)
  (bottom-inset 0.0)
  persist-keys
  persist-file
  persist-timer
  on-image-ready-fn
  cached-root-ctx
  dom
  on-gamepad
  on-key
  (inline nil)
  (peers nil)
  (window-hosted nil)
  (host-options nil))

(cl-defstruct (egaf--peer-view (:constructor egaf--peer-view-make) (:copier nil))
  "Secondary live Emacs window or external remote viewport hosting an `egaf-app'."
  window
  (external nil)
  canvas
  scene
  motion
  lbox
  concrete-tree
  scroll-offsets
  (dirty-scroll-coords nil)
  (width 1000.0)
  (height 680.0)
  (cached-scale 1.0)
  (hovered-key nil)
  (hovered-keys nil)
  (hovered-id nil)
  (hovered-lbox nil)
  (last-cursor 'default)
  (last-pointer-x nil)
  (last-pointer-y nil)
  (wheel-latch nil)
  (recommit-timer nil))

(defsubst egaf--app-has-views-p (app)
  "Return non-nil when APP owns a live canvas or any live peer view."
  (and (egaf-app-p app)
       (or (and (egaf-app-canvas app)
                (egfx-live-p (egaf-app-canvas app)))
           (cl-some (lambda (p)
                      (let ((pcv (egaf--peer-view-canvas p)))
                        (and pcv (egfx-live-p pcv))))
                    (egaf-app-peers app)))))

(defvar egaf--active-peer nil
  "Bound to the active `egaf--peer-view' while dispatching on a secondary window.")

(defsubst egaf--app-active-peer (app)
  "Return `egaf--active-peer' when it belongs to APP, else nil."
  (and egaf--active-peer
       (egaf-app-p app)
       (car (memq egaf--active-peer (egaf-app-peers app)))))

(defvar egaf--window-hosted-apps nil
  "Live window-hosted `egaf-app' instances tracked for split-window sync.")

(defvar egaf--window-hooks-installed nil
  "Non-nil while global Emacs window-sync hooks for `egaf' are active.")

(defvar egaf--in-sync-windows nil
  "Reentrancy guard for `egaf--sync-app-windows'.")

(eval-and-compile
  ;; Clear retired `cl-defstruct' slot inliners from `egaf <= 0.1.17' so
  ;; compiling or loading `egaf-runtime.el' in a live Emacs never expands
  ;; `egaf-app-effective-scale' into slot 78 (`egaf-app-width') or
  ;; `egaf-app-ui-scale' into slot 77 (`egaf-app-render-count').
  (dolist (sym '(egaf-app-effective-scale egaf-app-ui-scale))
    (put sym 'compiler-macro nil)
    (put sym 'byte-optimizer nil)
    (put sym 'side-effect-free nil)
    (put sym 'document-generalized-variable nil)))

(defvar-local egaf--buffer-app nil
  "Active `egaf-app' mounted in the current buffer.")

(defvar-local egaf--buffer-app-name nil
  "Registered `egaf-defapp' symbol owning the current `egaf-mode' buffer.")

(defvar-local egaf--stealth-overlay nil
  "Buffer-wide overlay masking Spatial DOM text behind GPU canvases.")

(defvar-local egaf--stealth-mask-bg nil
  "Active `#RRGGBB' stealth mask color in current buffer, or nil when unmasked.")

(defvar-local egaf--buffer-bg-cookie nil
  "Buffer-local `default' face-remap cookie synchronizing window body background.")

(defvar egaf--retired-canvases nil
  "Native GPU canvases held at their frozen rect until Emacs redisplays.")

(defvar egaf--retired-buffers nil
  "Unmounted `egaf-mode' buffers checked on next tick for stranded windows.")

(defvar egaf--retire-timer nil
  "Zero-delay fallback timer draining `egaf--retired-canvases'.")

(defvar egaf--remounting-buffer nil
  "Target buffer currently replacing its `egaf-app' in place.")

(defvar egaf--opening-buffer nil
  "Target buffer currently being opened inside `egaf-app-open'.")

(defvar egaf--in-unmount nil
  "Non-nil while `egaf-unmount' is tearing down an app instance.")

(defvar-local egaf--inline-apps nil
  "Inline `:in \\='point' / overlay `egaf-app' widgets mounted in the buffer.")

(defvar-local egaf--emulation-maps nil
  "Buffer-local `emulation-mode-map-alists' table for editable & scoped keymaps.")

(defvar egaf-key-event-hook nil
  "Abnormal hook run with `(APP EVENT)' on native `key-down' and `key-up' events.")

(defvar egaf--pending-apps nil
  "List of live `egaf-app' instances awaiting a reactive commit flush.")

(defvar egaf-frame-gc-threshold (* 512 1024 1024)
  "Minimum `gc-cons-threshold' (bytes) maintained during EGAF UI interaction.
Prevents aggressive idle GC packages (such as `gcmh-mode', which lowers
`gc-cons-threshold' to 800 KB outside `pre-command-hook') from triggering
60-200 ms mark-and-sweep pauses mid-click or mid-scroll on async GPU events.")

(defvar egaf--saved-gc-threshold nil
  "Saved `gc-cons-threshold' restored on idle after EGAF UI interaction.")

(defvar egaf--gc-restore-timer nil
  "Debounced timer restoring `egaf--saved-gc-threshold' after EGAF UI interaction.")

(defun egaf--restore-gc-threshold ()
  "Restore `gc-cons-threshold' once EGAF UI interaction has settled."
  (setq egaf--gc-restore-timer nil)
  (when (integerp egaf--saved-gc-threshold)
    (let ((restore egaf--saved-gc-threshold))
      (setq egaf--saved-gc-threshold nil)
      (when (= gc-cons-threshold egaf-frame-gc-threshold)
        (setq gc-cons-threshold restore)))))

(defun egaf--boost-gc-for-interaction ()
  "Raise `gc-cons-threshold' across active GUI EGAF bursts and debounce restore.
Uses a wall-clock debounced timer (`timer-set-time') rather than an Emacs idle
timer because native `egfx' pipe input events bypass `read_char' and do not
reset Emacs's internal `current-idle-time' clock."
  (unless noninteractive
    (when (< gc-cons-threshold egaf-frame-gc-threshold)
      (unless (integerp egaf--saved-gc-threshold)
        (setq egaf--saved-gc-threshold gc-cons-threshold))
      (setq gc-cons-threshold egaf-frame-gc-threshold))
    (when (integerp egaf--saved-gc-threshold)
      (if (timerp egaf--gc-restore-timer)
          (timer-set-time egaf--gc-restore-timer (time-add (current-time) 1.5))
        (setq egaf--gc-restore-timer
              (run-at-time 1.5 nil #'egaf--restore-gc-threshold))))))

(defmacro egaf--with-frame-gc (&rest body)
  "Execute BODY with `gc-cons-threshold' boosted across the active UI burst."
  (declare (indent 0) (debug t))
  `(progn
     (egaf--boost-gc-for-interaction)
     (let ((gc-cons-threshold (max gc-cons-threshold egaf-frame-gc-threshold)))
       ,@body)))

(defvar egaf--primary-commit-timers (make-hash-table :test #'eq :weakness 'key)
  "Weak map `APP -> TIMER' coalescing deferred background primary layouts.")

(defun egaf--cancel-primary-commit-timer (app)
  "Cancel any pending deferred primary layout commit timer on APP."
  (when-let* ((tm (and (egaf-app-p app)
                       (gethash app egaf--primary-commit-timers))))
    (remhash app egaf--primary-commit-timers)
    (when (timerp tm)
      (ignore-errors (cancel-timer tm)))))

(defun egaf--cancel-flush-timer (app)
  "Cancel any pending 60 Hz frame-coalesced flush timer on APP."
  (egaf--cancel-primary-commit-timer app)
  (when (and (egaf-app-p app) (timerp (egaf-app-flush-timer app)))
    (ignore-errors (cancel-timer (egaf-app-flush-timer app)))
    (setf (egaf-app-flush-timer app) nil)))

(defun egaf--schedule-app-flush (app)
  "Flush APP immediately if budget allows, else coalesce to next 120 Hz frame."
  (when (and (egaf-live-p app) (egaf--app-has-views-p app))
    (cond
     ((egaf--app-active-peer app)
      (setf (egaf-app-dirty app) t))
     ((or noninteractive (not (display-graphic-p)) egaf--sync-peer-input-p)
      (egaf--flush-app app))
     (t
      (let* ((now (float-time))
             (elapsed (- now (float (or (egaf-app-last-flush-time app) 0.0)))))
        (if (and (not executing-kbd-macro) (>= elapsed 0.0075))
            (egaf--flush-app app)
          (unless (timerp (egaf-app-flush-timer app))
            (setf (egaf-app-flush-timer app)
                  (run-at-time
                   (if executing-kbd-macro 0.016 (max 0.003 (- 0.008 elapsed))) nil
                   (lambda ()
                     (when (egaf-app-p app)
                       (setf (egaf-app-flush-timer app) nil))
                     (when (and (egaf-live-p app)
                                (egaf--app-has-views-p app)
                                (egaf-app-dirty app))
                       (egaf--flush-app app))))))))))))

(defun egaf--drain-commit-apps ()
  "Flush all dirty `egaf-app' instances queued during reactive phase 1."
  (when egaf--pending-apps
    (let ((batch (nreverse egaf--pending-apps))
          (did-work nil))
      (setq egaf--pending-apps nil)
      (dolist (app batch)
        (when (and (egaf-live-p app) (egaf-app-dirty app))
          (setq did-work t)
          (egaf--schedule-app-flush app)))
      did-work)))

(setq egaf--drain-commit-function #'egaf--drain-commit-apps)

(defun egaf--enqueue-app-commit (app &optional root-dirty-p overlay-only-p)
  "Schedule APP for commit (immediately if outside reactive drain, else queued)."
  (when (and app (egaf-live-p app))
    (when root-dirty-p
      (setf (egaf-app-root-dirty app) t))
    (unless overlay-only-p
      (setf (egaf-app-base-dirty app) t))
    (setf (egaf-app-dirty app) t)
    (if (or egaf--draining (> egaf--batch-depth 0))
        (unless (memq app egaf--pending-apps)
          (push app egaf--pending-apps))
      (egaf--schedule-app-flush app))))

;;;; App-Level Fine-Grained Reactive State

(defun egaf--state-cell (app key)
  "Return or lazily allocate the `egaf-ref' cell for state KEY on APP."
  (let* ((tbl (egaf-app-state app))
         (cell (gethash key tbl)))
    (or cell
        (let ((fresh (egaf--ref-create :value 'egaf--missing :test #'equal)))
          (puthash key fresh tbl)
          fresh))))

(defun egaf-get (app key &optional default)
  "Return reactive state value for KEY in APP, or DEFAULT if unset.
Automatically subscribes only the reading component (or root) to KEY."
  (let ((val (egaf-value (egaf--state-cell app key))))
    (if (eq val 'egaf--missing) default val)))

(defun egaf-set (app key value)
  "Set reactive state KEY to VALUE in APP, notifying only readers of KEY."
  (let* ((cell (egaf--state-cell app key))
         (old (egaf-sig-peek cell)))
    (unless (and (not (eq old 'egaf--missing)) (equal old value))
      (egaf-sig-set cell value)
      (when (and (not egaf--suppress-state-sync)
                 (functionp egaf-state-sync-function)
                 (egaf-app-p app)
                 (memq key (egaf-app-sync-keys app)))
        (ignore-errors
          (funcall egaf-state-sync-function 'publish app key value)))))
  value)

(defun egaf-update (app key fn)
  "Transform state KEY in APP by applying FN to its current value."
  (egaf-set app key (funcall fn (egaf-untracked (egaf-get app key)))))

(defun egaf-bind (app key)
  "Return the reactive `egaf-ref' cell backing state KEY on APP."
  (egaf--state-cell app key))

(defun egaf--mark-dirty (app)
  "Schedule a component-level reconcile flush on APP."
  (egaf--enqueue-app-commit app nil))

;;;; Style, Theme, Diagnostics & Layout Queries

(defun egaf-headless-p (app)
  "Return non-nil when APP is a live headless `egaf-app' without a GPU canvas."
  (and (egaf-app-p app) (not (null (egaf-app-headless app)))))

(defun egaf-has-view-p (app)
  "Return non-nil when APP owns at least one live local or remote viewport."
  (and (egaf-live-p app) (not (null (egaf--app-has-views-p app)))))

(defun egaf-live-p (app)
  "Return non-nil when APP is a live mounted or headless `egaf-app'."
  (and (egaf-app-p app)
       (or (and (egaf-app-headless app)
                (buffer-live-p (egaf-app-buffer app)))
           (and (egaf-app-canvas app)
                (egfx-live-p (egaf-app-canvas app))))))

(defun egaf-style (app)
  "Return the resolved style plist active on APP."
  (egaf-app-style app))

(defun egaf--stealth-face-spec (bg)
  "Return full-override face plist masking buffer body glyphs to solid BG."
  (list :foreground bg
        :background bg
        :distant-foreground bg
        :underline nil
        :overline nil
        :strike-through nil
        :box nil
        :inverse-video nil
        :extend t))

(defun egaf--set-buffer-default-remap (&rest specs)
  "Replace current buffer's `default' face-remap cookie with SPECS."
  (when egaf--buffer-bg-cookie
    (ignore-errors (face-remap-remove-relative egaf--buffer-bg-cookie))
    (setq-local egaf--buffer-bg-cookie nil))
  (when specs
    (setq-local egaf--buffer-bg-cookie
                (apply #'face-remap-add-relative 'default specs))))

(defun egaf--clear-stealth-overlay ()
  "Delete `egaf--stealth-overlay' in current buffer and clear stealth state."
  (setq-local egaf--stealth-mask-bg nil)
  (when (overlayp egaf--stealth-overlay)
    (ignore-errors (delete-overlay egaf--stealth-overlay)))
  (setq-local egaf--stealth-overlay nil)
  (kill-local-variable 'nobreak-char-display))

(defun egaf--apply-stealth-mask-in-buffer (bg)
  "Mask buffer body text to solid BG via a buffer-scoped overlay.
Uses a full-buffer high-priority overlay (`front-advance' nil, `rear-advance' t)
plus a `:background'-only `default' remap so window chrome (`mode-line',
`header-line', `tab-line', third-party modelines, and inherited faces such as
`bold', `shadow', or `warning') never suffers `face-remapping-alist' pollution."
  (when (stringp bg)
    (egaf--set-buffer-default-remap :background bg)
    (save-restriction
      (widen)
      (let ((ov (if (and (overlayp egaf--stealth-overlay)
                         (eq (overlay-buffer egaf--stealth-overlay)
                             (current-buffer)))
                    (move-overlay egaf--stealth-overlay
                                  (point-min) (point-max) (current-buffer))
                  (make-overlay (point-min) (point-max)
                                (current-buffer) nil t))))
        (overlay-put ov 'egaf-stealth t)
        (overlay-put ov 'evaporate nil)
        (overlay-put ov 'priority '(1000000 . 1000000))
        (overlay-put ov 'face (egaf--stealth-face-spec bg))
        (setq-local egaf--stealth-overlay ov)))
    (setq-local egaf--stealth-mask-bg bg
                cursor-type nil
                cursor-in-non-selected-windows nil
                nobreak-char-display nil)))

(defun egaf--ensure-stealth-overlay ()
  "Keep active `egaf--stealth-overlay' anchored across `[1, (1+ (buffer-size))]'."
  (when (stringp egaf--stealth-mask-bg)
    (save-restriction
      (widen)
      (if (and (overlayp egaf--stealth-overlay)
               (eq (overlay-buffer egaf--stealth-overlay) (current-buffer)))
          (unless (and (= (overlay-start egaf--stealth-overlay) (point-min))
                       (= (overlay-end egaf--stealth-overlay) (point-max)))
            (move-overlay egaf--stealth-overlay
                          (point-min) (point-max) (current-buffer)))
        (egaf--apply-stealth-mask-in-buffer egaf--stealth-mask-bg)))))

(defun egaf--sync-buffer-bg (app bg)
  "Synchronize APP buffer background and stealth DOM text mask to BG.
Unless `egaf-dom-view-mode' is explicitly active or APP degraded to a non-GPU
text backend, masks buffer body text and search/selection overlays to BG via
`egaf--stealth-overlay' while leaving `face-remapping-alist' completely free of
non-`default' faces so `mode-line' and window chrome render natively.
Skipped for inline widgets (`egaf-mount-inline') sharing a host prose buffer."
  (let ((buf (egaf-app-buffer app)))
    (when (and (not (egaf-app-inline app)) (stringp bg) buf (buffer-live-p buf))
      (with-current-buffer buf
        (when-let* ((old (egaf-app-face-cookie app)))
          (ignore-errors (face-remap-remove-relative old))
          (setf (egaf-app-face-cookie app) nil))
        (let* ((cv (egaf-app-canvas app))
               (req-be (plist-get (egaf-app-host-options app) :backend))
               (dom-view-p (bound-and-true-p egaf-dom-view-mode))
               (gpu-overlay-p
                (cond
                 ((and cv (egfx-live-p cv))
                  (memq (plist-get (egfx-canvas-info cv) :backend)
                        '(native-gpu native-container)))
                 ((or (eq req-be 'mock) (eq egfx-default-backend 'mock))
                  nil)
                 (t
                  (egfx-available-p 'native-gpu))))
               (mask-fg (and (display-graphic-p)
                             (not dom-view-p)
                             gpu-overlay-p)))
          (cond
           (mask-fg
            (egaf--apply-stealth-mask-in-buffer bg))
           (dom-view-p
            (egaf--clear-stealth-overlay)
            (let ((fg (or (plist-get (egaf-app-style app) :text)
                          (face-attribute 'default :foreground nil t))))
              (setq-local cursor-type (or (default-value 'cursor-type) '(bar . 2))
                          cursor-in-non-selected-windows t)
              (if (and (stringp fg)
                       (not (member fg '("unspecified" "unspecified-fg"))))
                  (egaf--set-buffer-default-remap :background bg :foreground fg)
                (egaf--set-buffer-default-remap :background bg))))
           (t
            (egaf--clear-stealth-overlay)
            (egaf--set-buffer-default-remap :background bg))))))))

(defun egaf--apply-style (app)
  "Recompute resolved style from APP's palette/aesthetic/typography/overrides."
  (let* ((resolved (egaf-style-resolve (egaf-app-palette-spec app)
                                       (egaf-app-aesthetic-spec app)
                                       (egaf-app-style-overrides app)
                                       (egaf-app-typography-spec app)))
         (bg (plist-get resolved :bg)))
    (setf (egaf-app-style app) resolved)
    (egaf-layout-clear-memo)
    (egaf--sync-buffer-bg app bg)
    (dolist (peer (egaf-app-peers app))
      (when-let* ((pcv (egaf--peer-view-canvas peer)))
        (when (egfx-live-p pcv)
          (egfx-configure pcv :background bg))))
    (when-let* ((cv (egaf-app-canvas app)))
      (when (egfx-live-p cv)
        (egfx-configure cv :background bg)))
    (when (egaf--app-has-views-p app)
      (if (or egaf--draining (> egaf--batch-depth 0))
          (egaf--enqueue-app-commit app t)
        (egaf-refresh app)))
    resolved))

(defun egaf-set-palette (app palette)
  "Switch APP's color PALETTE (`dark', `light', `emacs', or plist) and refresh."
  (setf (egaf-app-palette-spec app) palette)
  (egaf--apply-style app))

(defun egaf-cycle-palette (&optional app palettes)
  "Cycle APP's active palette across PALETTES (default `(emacs dark light)')."
  (interactive)
  (when-let* ((a (or app (egaf-buffer-app))))
    (let* ((ring (or palettes '(emacs dark light)))
           (cur (plist-get (egaf-app-style a) :palette))
           (tail (cdr (memq cur ring)))
           (next (or (car tail) (car ring)))
           (src (egaf-app-palette-source a)))
      (cond
       ((and (keywordp src) (not (memq src '(:dark :light :emacs))))
        (egaf-set a src next))
       ((egaf-ref-p src)
        (egaf-set-value src next))
       (t
        (egaf-set-palette a next)))
      next)))

(defun egaf-set-aesthetic (app aesthetic)
  "Switch APP's AESTHETIC (`modern', `editorial', `brutalist', `terminal')."
  (setf (egaf-app-aesthetic-spec app) aesthetic)
  (egaf--apply-style app))

(defun egaf-set-typography (app typography)
  "Switch APP's TYPOGRAPHY preset (symbol, stack string, or plist) and refresh."
  (setf (egaf-app-typography-spec app) typography)
  (egaf--apply-style app))

(defun egaf-cycle-typography (&optional app presets)
  "Cycle APP's active typography preset across PRESETS."
  (interactive)
  (when-let* ((a (or app (egaf-buffer-app))))
    (let* ((ring (or presets (mapcar #'car egaf-typography-presets)))
           (raw-cur (or (plist-get (egaf-app-style a) :typography)
                        (egaf-app-typography-spec a)
                        'system))
           (cur (egaf-normalize-typography-id raw-cur))
           (tail (cdr (memq cur ring)))
           (next (or (car tail) (car ring)))
           (src (egaf-app-typography-source a)))
      (cond
       ((keywordp src)
        (egaf-set a src next))
       ((egaf-ref-p src)
        (egaf-set-value src next))
       (t
        (egaf-set-typography a next)))
      next)))

(cl-defun egaf-set-style (app &rest args &key palette aesthetic typography overrides)
  "Update APP's PALETTE, AESTHETIC, TYPOGRAPHY, and/or OVERRIDES in one refresh.
Passing `:overrides nil' explicitly clears prior style overrides cleanly."
  (when (plist-member args :palette)
    (setf (egaf-app-palette-spec app) palette))
  (when (plist-member args :aesthetic)
    (setf (egaf-app-aesthetic-spec app) aesthetic))
  (when (plist-member args :typography)
    (setf (egaf-app-typography-spec app) typography))
  (when (plist-member args :overrides)
    (setf (egaf-app-style-overrides app) overrides))
  (egaf--apply-style app))

(defun egaf-set-bottom-inset (app inset)
  "Raise APP's bottom overlay safe-area INSET (in `1x dp') to at least INSET."
  (when (egaf-app-p app)
    (setf (egaf-app-bottom-inset app)
          (max (float (or (egaf-app-bottom-inset app) 0.0))
               (float (or inset 0.0))))))

(defun egaf-canvas-of (app)
  "Return the underlying `egfx-canvas' owned by APP."
  (egaf-app-canvas app))

(defun egaf--sync-scroll-coords (app)
  "Lazily resolve child screen coords for fast-scrolled containers on APP."
  (when (and (egaf-app-p app) (egaf-app-dirty-scroll-coords app))
    (let ((dirty (egaf-app-dirty-scroll-coords app))
          (vw (egaf-app-width app))
          (vh (egaf-app-height app)))
      (setf (egaf-app-dirty-scroll-coords app) nil)
      (dolist (slb dirty)
        (when (egaf-lbox-p slb)
          (egaf--resolve-screen-coords
           slb
           (- (egaf-lbox-abs-x slb) (egaf-lbox-x slb))
           (- (egaf-lbox-abs-y slb) (egaf-lbox-y slb))
           (or (egaf-lbox-clip-rect slb) (list 0.0 0.0 vw vh)))))
      (clrhash egaf--lbox-index-cache))))

(defun egaf-scene-patch-item (app node-id &rest prop-overrides)
  "Patch retained GPU item properties for NODE-ID on APP in O(1).
PROP-OVERRIDES is a plist such as `:rotation 45.0 :opacity 0.8 :h 12.0 :y 4.0'.
Bypasses reconcile, layout, and full scene diffing for 60 FPS compositor motion."
  (when (and node-id prop-overrides)
    (egaf-scene-patch-batch app (list (cons node-id prop-overrides)))))

(defun egaf-scene-patch-batch (app patches)
  "Apply a batch of O(1) compositor PATCHES on APP in one GPU commit.
Each element of PATCHES is `(NODE-ID :PROP VAL ...)'."
  (when (and (egaf-live-p app)
             (egaf--app-has-views-p app)
             patches)
    (if (egaf--app-active-peer app)
        (when (and (egaf-app-canvas app)
                   (egfx-live-p (egaf-app-canvas app)))
          (egaf--scene-patch-batch
           (egaf-app-scene app) (egaf-app-canvas app) patches))
      (let ((res nil))
        (dolist (peer (egaf-app-peers app))
          (when (egfx-live-p (egaf--peer-view-canvas peer))
            (let ((n (egaf--scene-patch-batch
                      (egaf--peer-view-scene peer)
                      (egaf--peer-view-canvas peer)
                      patches)))
              (when n (setq res n)))))
        (when (and (egaf-app-canvas app)
                   (egfx-live-p (egaf-app-canvas app)))
          (setq res (egaf--scene-patch-batch
                     (egaf-app-scene app) (egaf-app-canvas app) patches)))
        res))))

(defun egaf-layout-rect (app id)
  "Return resolved screen rect `(X Y W H)' for node ID in APP, or nil."
  (when (and (egaf-app-p app)
             (null (egaf--app-active-peer app))
             (gethash app egaf--primary-commit-timers))
    (egaf--cancel-primary-commit-timer app)
    (egaf--commit-primary-concrete app))
  (when (and (egaf-app-p app)
             (or (null (egaf-app-lbox app))
                 (and (egaf-app-headless app) (egaf-app-dirty app))))
    (egaf--ensure-layout-tree app))
  (egaf--sync-scroll-coords app)
  (when-let* ((lb (or (egaf-lbox-find (egaf-app-lbox app) id)
                      (egaf--find-lbox-by-key (egaf-app-lbox app) id))))
    (list (egaf-lbox-abs-x lb) (egaf-lbox-abs-y lb)
          (egaf-lbox-w lb) (egaf-lbox-h lb))))

(defun egaf-layout-cols (app grid-id)
  "Return resolved column count of `egaf-grid' GRID-ID in APP, or 1."
  (or (when-let* ((lb (egaf-lbox-find (egaf-app-lbox app) grid-id)))
        (egaf-lbox-cols lb))
      1))

(defun egaf--lbox-count (lbox)
  "Return total laid-out node count under LBOX."
  (if (null lbox)
      0
    (let ((n 1))
      (dolist (ch (egaf-lbox-children lbox))
        (setq n (+ n (egaf--lbox-count ch))))
      n)))

(defun egaf--lbox-portal-count (lbox)
  "Return count of hoisted portal overlay layers attached to root LBOX."
  (let ((n 0))
    (when lbox
      (dolist (ch (egaf-lbox-children lbox))
        (when (and (stringp (egaf-lbox-key ch))
                   (string-suffix-p ":layer" (egaf-lbox-key ch)))
          (cl-incf n))))
    n))

(defun egaf-app-stats (app)
  "Return diagnostic counters plist for APP."
  (let* ((sc (egaf-app-scene app))
         (cv (egaf-app-canvas app))
         (insts (egaf-app-instances app))
         (lb (egaf-app-lbox app)))
    (list :name (egaf-app-name app)
          :live (egaf-live-p app)
          :headless (egaf-headless-p app)
          :renders (egaf-app-render-count app)
          :instances (if (hash-table-p insts) (hash-table-count insts) 0)
          :node-count (egaf--lbox-count lb)
          :portal-count (egaf--lbox-portal-count lb)
          :overlays (mapcar #'car (egaf-app-overlays app))
          :flushes (and sc (egaf--scene-flush-count sc))
          :last-ops (and sc (egaf--scene-last-op-count sc))
          :last-scroll-only (and sc (egaf--scene-last-scroll-only sc))
          :texts (and sc (egaf--scene-last-texts sc))
          :hovered (egaf-app-hovered-id app)
          :focused (egaf-app-focused-id app)
          :focus-visible (egaf-app-focus-visible app)
          :focus-trap (egaf-app-focus-trap-active app)
          :inspector (egaf-app-inspector-enabled app)
          :palette (plist-get (egaf-app-style app) :palette)
          :aesthetic (plist-get (egaf-app-style app) :aesthetic)
          :scene (and cv (egfx-live-p cv) (egfx-scene-stats cv)))))

(defun egaf-toggle-inspector (&optional app)
  "Toggle the built-in Live Layout & Scene Inspector overlay on APP."
  (interactive)
  (when-let* ((target (or app (egaf-buffer-app))))
    (setf (egaf-app-inspector-enabled target)
          (not (egaf-app-inspector-enabled target)))
    (egaf--recommit-scene target)
    (egaf-app-inspector-enabled target)))

;;;; Focus Tree, Ancestor Chain, Scoped Emacs Keymaps & Focus Trap

(defun egaf--find-top-focus-trap (lbox)
  "Return the topmost (last in paint order) `:focus-trap' subtree in LBOX."
  (let ((found nil))
    (cl-labels
        ((walk (lb)
           (when lb
             (when (plist-get (egaf-node-props (egaf-lbox-node lb)) :focus-trap)
               (setq found lb))
             (dolist (ch (egaf-lbox-children lb))
               (walk ch)))))
      (walk lbox))
    found))

(defun egaf--collect-focusable (lbox acc)
  "Collect semantic IDs of `:focusable' and `editable' nodes in LBOX into ACC."
  (when lbox
    (let* ((node (egaf-lbox-node lbox))
           (props (egaf-node-props node)))
      (unless (eq (plist-get props :pointer-events) 'none)
        (when (and (not (plist-get props :disabled))
                   (or (plist-get props :focusable)
                       (eq (egaf-node-type node) 'editable)))
          (push (or (egaf-lbox-id lbox) (egaf-lbox-key lbox)) (car acc)))
        (dolist (ch (egaf-lbox-children lbox))
          (egaf--collect-focusable ch acc))))))

(defun egaf--find-lbox-by-key (lbox key)
  "Find `egaf-lbox' with exact path KEY in LBOX tree."
  (egaf--lbox-find-by-key lbox key))

(defun egaf--lbox-ancestor-chain-slow (root target-id-or-key)
  "Recursive fallback returning `(TARGET PARENT ... ROOT)' inside ROOT."
  (when (and root target-id-or-key)
    (if (or (equal (egaf-lbox-id root) target-id-or-key)
            (equal (egaf-lbox-key root) target-id-or-key))
        (list root)
      (cl-loop for ch in (egaf-lbox-children root)
               for sub = (egaf--lbox-ancestor-chain-slow ch target-id-or-key)
               when sub return (nconc sub (list root))))))

(defun egaf--lbox-ancestor-chain (root target-id-or-key)
  "Return `(TARGET PARENT ... ROOT)' chain matching TARGET-ID-OR-KEY in ROOT."
  (when (and root target-id-or-key)
    (if-let* ((target (or (egaf-lbox-find root target-id-or-key)
                          (egaf--lbox-find-by-key root target-id-or-key))))
        (if (eq target root)
            (list root)
          (let ((rev (list target))
                (cur target)
                (hit-root nil))
            (while (and (not hit-root)
                        (setq cur (gethash cur egaf--lbox-parent-cache)))
              (push cur rev)
              (when (eq cur root)
                (setq hit-root t)))
            (if hit-root
                (nreverse rev)
              (egaf--lbox-ancestor-chain-slow root target-id-or-key))))
      nil)))

;;;; Native In-Canvas Text Editor (`egaf-editable') Engine

(defun egaf--editable-ident (lbox)
  "Return canonical identifier (`id' or `key') for editable LBOX."
  (or (egaf-lbox-id lbox) (egaf-lbox-key lbox)))

(defun egaf--editable-external-value (props)
  "Read external string value from `:model'/`:bind' ref or `:value' on PROPS."
  (let* ((m (or (plist-get props :model) (plist-get props :bind)))
         (raw (cond
               ((and m (egaf-signal-p m)) (egaf-sig-peek m))
               ((plist-member props :value) (plist-get props :value))
               (t ""))))
    (if (stringp raw) raw (format "%s" (or raw "")))))

(defun egaf--sync-editables (app lbox)
  "Synchronize `editable-map' entries with laid-out `editable' nodes in LBOX."
  (let ((emap (egaf-app-editable-map app))
        (fid (egaf-app-focused-id app))
        (seen (make-hash-table :test #'equal)))
    (cl-labels
        ((walk (lb)
           (when lb
             (let* ((node (egaf-lbox-node lb))
                    (nprops (egaf-node-props node)))
               (unless (eq (plist-get nprops :pointer-events) 'none)
                 (when (eq (egaf-node-type node) 'editable)
                   (let* ((ident (egaf--editable-ident lb))
                          (props nprops)
                          (ext (egaf--editable-external-value props))
                          (cur (gethash ident emap))
                          (is-foc (and fid (or (equal ident fid)
                                               (equal (egaf-lbox-key lb) fid))))
                          (txt (if (and cur is-foc (equal (plist-get cur :last-ext) ext))
                                   (plist-get cur :text)
                                 ext))
                          (len (length txt))
                          (caret (min len (max 0 (or (and cur (plist-get cur :caret)) len))))
                          (mark (and cur is-foc (plist-get cur :mark)
                                     (min len (max 0 (plist-get cur :mark))))))
                     (puthash ident t seen)
                     (puthash ident
                              (list :id ident
                                    :key (egaf-lbox-key lb)
                                    :text txt
                                    :last-ext ext
                                    :caret caret
                                    :mark mark
                                    :preedit (and cur is-foc (plist-get cur :preedit))
                                    :preedit-caret (and cur is-foc (plist-get cur :preedit-caret))
                                    :undo (and cur (plist-get cur :undo))
                                    :focused is-foc
                                    :node node
                                    :lbox lb)
                              emap)
                     ;; Also alias by lbox key so scene lookup by key succeeds.
                     (unless (equal ident (egaf-lbox-key lb))
                       (puthash (egaf-lbox-key lb) (gethash ident emap) emap)
                       (puthash (egaf-lbox-key lb) t seen))))
                 (dolist (ch (egaf-lbox-children lb))
                   (walk ch)))))))
      (walk lbox))
    (let ((stale nil))
      (maphash (lambda (k _v) (unless (gethash k seen) (push k stale))) emap)
      (dolist (k stale) (remhash k emap)))))

(defun egaf--focused-editable-entry (app)
  "Return active `editable-map' entry if APP currently focuses an `editable'."
  (when-let* ((fid (and app (egaf-app-focused-id app)))
              (entry (gethash fid (egaf-app-editable-map app))))
    (and (plist-get entry :focused) entry)))

(defun egaf--editable-store-entry (app entry)
  "Write updated editable ENTRY back to APP's `editable-map'."
  (let ((emap (egaf-app-editable-map app))
        (id (plist-get entry :id))
        (k (plist-get entry :key)))
    (puthash id entry emap)
    (when (and k (not (equal id k)))
      (puthash k entry emap))))

(defun egaf--editable-commit-text (app entry new-text new-caret &optional new-mark skip-undo)
  "Commit NEW-TEXT, NEW-CARET, and NEW-MARK on editable ENTRY, notifying model."
  (let* ((node (plist-get entry :node))
         (props (egaf-node-props node)))
    (unless (or (plist-get props :read-only) (plist-get props :disabled))
      (let* ((old-text (or (plist-get entry :text) ""))
             (old-caret (or (plist-get entry :caret) (length old-text)))
             (old-undo (plist-get entry :undo))
             (next-undo (if (or skip-undo (equal old-text new-text))
                            old-undo
                          (let ((pushed (cons (cons old-text old-caret) old-undo)))
                            (if (> (length pushed) 64)
                                (cl-subseq pushed 0 64)
                              pushed))))
             (len (length new-text))
             (c (min len (max 0 new-caret)))
             (m (and (integerp new-mark) (min len (max 0 new-mark))))
             (m-sig (or (plist-get props :model) (plist-get props :bind)))
             (on-ch (plist-get props :on-change))
             (updated (append (list :text new-text :last-ext new-text
                                    :caret c :mark m :undo next-undo
                                    :preedit nil :preedit-caret nil)
                              entry)))
        (egaf--editable-store-entry app updated)
        (let ((prev-rc (egaf-app-render-count app)))
          (egaf-batch
            (when (and m-sig (egaf-signal-p m-sig))
              (egaf-sig-set m-sig new-text))
            (when (functionp on-ch)
              (funcall on-ch new-text)))
          (when (= prev-rc (egaf-app-render-count app))
            (egaf--recommit-scene app)))
        new-text))))

(defun egaf--editable-xy-to-index (entry screen-x screen-y style)
  "Map pointer `(SCREEN-X, SCREEN-Y)' to char index inside editable ENTRY."
  (let* ((lb (plist-get entry :lbox))
         (props (egaf-node-props (plist-get entry :node)))
         (multiline (plist-get props :multiline))
         (pad (egaf--norm-padding (or (plist-get props :padding)
                                      (if multiline '(8 10) '(0 10)))))
         (pt (nth 0 pad)) (pr (nth 1 pad)) (pb (nth 2 pad)) (pl (nth 3 pad))
         (ix (+ (egaf-lbox-abs-x lb) pl))
         (iy (+ (egaf-lbox-abs-y lb) pt))
         (iw (max 4.0 (- (egaf-lbox-w lb) pl pr)))
         (ih (max 4.0 (- (egaf-lbox-h lb) pt pb)))
         (sz (float (or (plist-get props :size) 13.0)))
         (font (or (plist-get props :font) (plist-get style :font-sans)))
         (wt (plist-get props :weight))
         (txt (or (plist-get entry :text) ""))
         (disp (if (plist-get props :password) (make-string (length txt) ?•) txt)))
    (if (not multiline)
        (let* ((caret (min (length disp) (max 0 (or (plist-get entry :caret) 0))))
               (caret-px (egaf--measure-text-width (substring disp 0 caret) sz font wt nil))
               (scroll-x (if (> (+ caret-px 8.0) iw) (- (+ caret-px 8.0) iw) 0.0))
               (rel-x (+ (- screen-x ix) scroll-x))
               (len (length disp)))
          (if (or (<= rel-x 0.0) (= len 0))
              0
            (let ((best len) (best-dist 1e9))
              (dotimes (i (1+ len))
                (let* ((w (egaf--measure-text-width (substring disp 0 i) sz font wt nil))
                       (d (abs (- w rel-x))))
                  (when (< d best-dist) (setq best-dist d best i))))
              best)))
      (let* ((lh (max (+ sz 4.0) (* sz 1.48)))
             (recs (egaf--editable-line-records disp))
             (nlines (max 1 (length recs)))
             (caret (min (length disp) (max 0 (or (plist-get entry :caret) 0))))
             (caret-rec (or (cl-find-if (lambda (r)
                                          (and (>= caret (nth 1 r)) (<= caret (nth 2 r))))
                                        recs)
                            (car (last recs))))
             (caret-li (or (cl-position caret-rec recs :test #'eq) 0))
             (caret-y0 (* (float caret-li) lh))
             (scroll-y (if (> (+ caret-y0 lh) ih) (- (+ caret-y0 lh) ih) 0.0))
             (rel-y (+ (- (or screen-y iy) iy) scroll-y))
             (target-li (min (1- nlines) (max 0 (floor (/ rel-y lh)))))
             (rec (nth target-li recs))
             (lstr (nth 0 rec))
             (lstart (nth 1 rec))
             (llen (length lstr))
             (rel-x (- screen-x ix)))
        (if (or (<= rel-x 0.0) (= llen 0))
            lstart
          (let ((best llen) (best-dist 1e9))
            (dotimes (i (1+ llen))
              (let* ((w (egaf--measure-text-width (substring lstr 0 i) sz font wt nil))
                     (d (abs (- w rel-x))))
                (when (< d best-dist) (setq best-dist d best i))))
            (+ lstart best)))))))

(defun egaf--editable-x-to-index (entry screen-x style)
  "Map click SCREEN-X to character index inside single-line editable ENTRY."
  (egaf--editable-xy-to-index entry screen-x nil style))

(defun egaf--editable-caret-rect (entry style)
  "Compute 1x `dp' viewport caret rect `(X Y W H)' for focused editable ENTRY."
  (when-let* ((lb (and entry (plist-get entry :lbox)))
              (node (plist-get entry :node))
              (props (egaf-node-props node)))
    (unless (or (plist-get props :read-only) (plist-get props :disabled))
      (let* ((multiline (plist-get props :multiline))
             (pad (egaf--norm-padding (or (plist-get props :padding)
                                          (if multiline '(8 10) '(0 10)))))
             (pt (nth 0 pad)) (pr (nth 1 pad)) (pb (nth 2 pad)) (pl (nth 3 pad))
             (lx (egaf-lbox-abs-x lb))
             (ly (egaf-lbox-abs-y lb))
             (w (egaf-lbox-w lb))
             (h (egaf-lbox-h lb))
             (ix (+ lx pl))
             (iy (+ ly pt))
             (iw (max 4.0 (- w pl pr)))
             (ih (max 4.0 (- h pt pb)))
             (sz (float (or (plist-get props :size) 13.0)))
             (font (or (plist-get props :font) (plist-get style :font-sans)))
             (wt (plist-get props :weight))
             (txt (or (plist-get entry :text) ""))
             (disp (if (plist-get props :password)
                       (make-string (length txt) ?•)
                     txt))
             (caret (min (length disp) (max 0 (or (plist-get entry :caret) (length disp)))))
             (pre (or (plist-get entry :preedit) ""))
             (has-pre (and (stringp pre) (not (string-empty-p pre))))
             (pre-c (if has-pre
                        (min (length pre)
                             (max 0 (or (plist-get entry :preedit-caret) (length pre))))
                      0))
             (ch (max 12.0 (* sz 1.35))))
        (if multiline
            (let* ((lh (max (+ sz 4.0) (* sz 1.48)))
                   (eff-disp (if has-pre
                                 (concat (substring disp 0 caret) pre (substring disp caret))
                               disp))
                   (recs (egaf--editable-line-records eff-disp))
                   (caret-rec (or (cl-find-if (lambda (r)
                                                (and (>= caret (nth 1 r))
                                                     (<= caret (nth 2 r))))
                                              recs)
                                  (car (last recs))))
                   (caret-li (or (cl-position caret-rec recs :test #'eq) 0))
                   (lstr (nth 0 caret-rec))
                   (start-col (min (length lstr) (max 0 (- caret (nth 1 caret-rec)))))
                   (vis-col (min (length lstr) (+ start-col pre-c)))
                   (start-px (egaf--measure-text-width
                              (substring lstr 0 start-col) sz font wt nil))
                   (vis-px (if has-pre
                               (egaf--measure-text-width
                                (substring lstr 0 vis-col) sz font wt nil)
                             start-px))
                   (caret-y0 (* (float caret-li) lh))
                   (scroll-y (if (> (+ caret-y0 lh) ih) (- (+ caret-y0 lh) ih) 0.0))
                   (scroll-x (if (> (+ vis-px 8.0) iw) (- (+ vis-px 8.0) iw) 0.0))
                   (cx (min (+ ix iw) (max ix (- (+ ix start-px) scroll-x))))
                   (cy (- (+ iy (* (+ (float caret-li) 0.5) lh)) scroll-y)))
              (list cx (max iy (- cy (* ch 0.5))) 2.0 ch))
          (let* ((before (substring disp 0 caret))
                 (start-px (egaf--measure-text-width before sz font wt nil))
                 (vis-px (if has-pre
                             (egaf--measure-text-width
                              (concat before (substring pre 0 pre-c)) sz font wt nil)
                           start-px))
                 (scroll-x (if (> (+ vis-px 8.0) iw) (- (+ vis-px 8.0) iw) 0.0))
                 (cx (min (+ ix iw) (max ix (- (+ ix start-px) scroll-x))))
                 (cy (+ iy (* ih 0.5))))
            (list cx (- cy (* ch 0.5)) 2.0 ch)))))))

(defun egaf--sync-ime-cursor-spot (app)
  "Synchronize OS IME candidate cursor spot on APP's canvas for focused editable."
  (when (and (egaf-app-p app)
             (egaf-app-canvas app)
             (egfx-live-p (egaf-app-canvas app)))
    (let* ((cv (egaf-app-canvas app))
           (entry (egaf--focused-editable-entry app))
           (rect (and entry
                      (progn
                        (egaf--sync-scroll-coords app)
                        (egaf--editable-caret-rect entry (egaf-app-style app))))))
      (if rect
          (let ((sc (max 0.1 (float (or (egaf-app-cached-scale app)
                                        (egaf-app-effective-scale app)
                                        1.0)))))
            (egfx-set-ime-cursor-rect
             cv
             (* (nth 0 rect) sc)
             (* (nth 1 rect) sc)
             (max 2.0 (* (nth 2 rect) sc))
             (max 12.0 (* (nth 3 rect) sc))))
        (egfx-set-ime-cursor-rect cv nil)))))

(defun egaf--handle-ime-preedit (app ev)
  "Update inline OS IME preedit state on APP's focused `egaf-editable'."
  (when (egaf-live-p app)
    (when-let* ((entry (egaf--focused-editable-entry app)))
      (let* ((props (egaf-node-props (plist-get entry :node)))
             (code (or (plist-get ev :code) 0))
             (chunk (or (plist-get ev :text) ""))
             (raw-cur (plist-get ev :clicks))
             (old-pre (plist-get entry :preedit))
             (old-cur (plist-get entry :preedit-caret)))
        (unless (or (plist-get props :read-only) (plist-get props :disabled))
          (let* ((next-pre
                  (cond
                   ((= code 0) nil)
                   ((= code 2)
                    (let ((s (concat (or old-pre "") chunk)))
                      (and (not (string-empty-p s)) s)))
                   (t
                    (and (stringp chunk) (not (string-empty-p chunk)) chunk))))
                 (next-cur
                  (when next-pre
                    (min (length next-pre)
                         (max 0 (if (integerp raw-cur) raw-cur (length next-pre)))))))
            (unless (and (equal old-pre next-pre) (equal old-cur next-cur))
              (egaf--editable-store-entry
               app (append (list :preedit next-pre :preedit-caret next-cur) entry))
              (egaf--recommit-scene app))))))))

(defun egaf--editable-delete-selection (txt caret mark)
  "Delete active selection `(MARK .. CARET)' from TXT; return `(NEW-TXT . POS)'."
  (if (and (integerp mark) (/= mark caret))
      (let ((s0 (min mark caret))
            (s1 (max mark caret)))
        (cons (concat (substring txt 0 s0) (substring txt s1)) s0))
    (cons txt caret)))

(defun egaf--editable-word-boundary (txt pos backward)
  "Find previous (if BACKWARD) or next word boundary from POS in TXT."
  (let ((len (length txt))
        (i (min (length txt) (max 0 pos))))
    (if backward
        (progn
          (while (and (> i 0) (eq (aref txt (1- i)) ?\s)) (setq i (1- i)))
          (while (and (> i 0) (not (eq (aref txt (1- i)) ?\s))) (setq i (1- i)))
          i)
      (while (and (< i len) (eq (aref txt i) ?\s)) (setq i (1+ i)))
      (while (and (< i len) (not (eq (aref txt i) ?\s))) (setq i (1+ i)))
      i)))

(defun egaf-editable-type (app id-or-nil str)
  "Insert STR at caret (replacing selection) in focused or ID-OR-NIL editable."
  (when-let* ((entry (if id-or-nil
                         (gethash id-or-nil (egaf-app-editable-map app))
                       (egaf--focused-editable-entry app))))
    (let* ((txt (or (plist-get entry :text) ""))
           (caret (or (plist-get entry :caret) (length txt)))
           (mark (plist-get entry :mark))
           ( cut (egaf--editable-delete-selection txt caret mark))
           (base (car cut))
           (pos (cdr cut))
           (next (concat (substring base 0 pos) str (substring base pos))))
      (egaf--editable-commit-text app entry next (+ pos (length str)) nil))))

(defvar-local egaf--buffer-edit-app nil
  "Target `egaf-app' owning the `egaf-editable' being edited.")

(defvar-local egaf--buffer-edit-ident nil
  "Editable node `:id' targeted by the current `*egaf-edit*' buffer.")

(defvar-local egaf--buffer-edit-multiline nil
  "Non-nil when the edited `egaf-editable' allows multi-line text.")

(defvar-local egaf--buffer-edit-source-window nil
  "Window selected when `*egaf-edit*' was opened.")

(defvar-local egaf--buffer-edit-hidden-frame nil
  "Floating child-frame temporarily hidden while `*egaf-edit*' is open.")

(defun egaf--buffer-edit-restore ()
  "Restore any hidden floating child-frame and source window after `*egaf-edit*'."
  (let ((cf egaf--buffer-edit-hidden-frame)
        (sw egaf--buffer-edit-source-window))
    (setq egaf--buffer-edit-hidden-frame nil)
    (when (and (framep cf) (frame-live-p cf) (not (frame-visible-p cf)))
      (make-frame-visible cf))
    (when (window-live-p sw)
      (select-window sw))))

(defun egaf--buffer-edit-close (edit-buf)
  "Close EDIT-BUF window cleanly and restore source context."
  (when (buffer-live-p edit-buf)
    (with-current-buffer edit-buf
      (let ((cf egaf--buffer-edit-hidden-frame)
            (sw egaf--buffer-edit-source-window)
            (ew (get-buffer-window edit-buf)))
        (setq egaf--buffer-edit-hidden-frame nil)
        (when (and (window-live-p ew) (not (eq ew sw)) (not (one-window-p t)))
          (ignore-errors (delete-window ew)))
        (when (buffer-live-p edit-buf)
          (kill-buffer edit-buf))
        (when (and (framep cf) (frame-live-p cf) (not (frame-visible-p cf)))
          (make-frame-visible cf))
        (when (window-live-p sw)
          (select-window sw))
        (when (fboundp 'egfx-refresh)
          (egfx-refresh))))))

(defun egaf--buffer-edit-commit ()
  "Commit `*egaf-edit*' text back to the owning `egaf-editable' (`C-c C-c')."
  (let* ((edit-buf (current-buffer))
         (app egaf--buffer-edit-app)
         (ident egaf--buffer-edit-ident)
         (multiline egaf--buffer-edit-multiline)
         (raw (buffer-substring-no-properties (point-min) (point-max)))
         (final (if multiline
                    raw
                  (replace-regexp-in-string
                   "[\r\n]+" " "
                   (replace-regexp-in-string "[\r\n]+\\'" "" raw)))))
    (egaf--buffer-edit-close edit-buf)
    (when (egaf-live-p app)
      (ignore-errors (egaf-focus app ident))
      (when-let* ((cur (gethash ident (egaf-app-editable-map app))))
        (egaf--editable-commit-text app cur final (length final) nil)))))

(defun egaf--buffer-edit-abort ()
  "Abort `*egaf-edit*' without modifying the owning `egaf-editable' (`C-c C-k')."
  (let ((edit-buf (current-buffer))
        (app egaf--buffer-edit-app)
        (ident egaf--buffer-edit-ident))
    (egaf--buffer-edit-close edit-buf)
    (when (egaf-live-p app)
      (ignore-errors (egaf-focus app ident)))))

(defvar egaf--buffer-edit-mode-map
  (let ((km (make-sparse-keymap)))
    (define-key km (kbd "C-c C-c")
                (lambda () (interactive) (egaf--buffer-edit-commit)))
    (define-key km (kbd "C-c C-k")
                (lambda () (interactive) (egaf--buffer-edit-abort)))
    km)
  "Keymap active in `*egaf-edit*' buffers.")

(define-minor-mode egaf--buffer-edit-mode
  "Internal minor mode active in `*egaf-edit*' buffers."
  :interactive nil
  :lighter " EGAF-BufEdit"
  :keymap egaf--buffer-edit-mode-map)

(defun egaf-buffer-editor-p (&optional buffer)
  "Return non-nil when BUFFER (default current) is an active `*egaf-edit*' buffer."
  (let ((buf (or buffer (current-buffer))))
    (and (buffer-live-p buf)
         (buffer-local-value 'egaf--buffer-edit-mode buf))))

(defun egaf--editable-open-buffer-editor (app entry)
  "Edit ENTRY's text in a synced Emacs buffer (`C-c C-c' commit, `C-c C-k' abort)."
  (let* ((ident (plist-get entry :id))
         (init-txt (or (plist-get entry :text) ""))
         (props (egaf-node-props (plist-get entry :node)))
         (multiline (and (plist-get props :multiline) t))
         (src-win (selected-window))
         (app-win (and (buffer-live-p (egaf-app-buffer app))
                       (get-buffer-window (egaf-app-buffer app) t)))
         (app-frame (and (window-live-p app-win) (window-frame app-win)))
         (hide-cf (and (framep app-frame)
                       (frame-live-p app-frame)
                       (frame-parent app-frame)
                       (eq (frame-visible-p app-frame) t)
                       app-frame))
         (filtered-emulation
          (cl-remove-if
           (lambda (entry-sym)
             (let ((al (if (symbolp entry-sym)
                           (and (boundp entry-sym) (symbol-value entry-sym))
                         (list entry-sym))))
               (cl-some (lambda (pair)
                          (and (consp pair)
                               (keymapp (cdr pair))
                               (or (lookup-key (cdr pair) [remap self-insert-command])
                                   (lookup-key (cdr pair) [t]))))
                        (and (listp al) al))))
           emulation-mode-map-alists))
         (edit-buf (get-buffer-create (format "*egaf-edit: %s*" ident))))
    (when hide-cf
      (make-frame-invisible hide-cf)
      (when (fboundp 'egfx-refresh)
        (egfx-refresh)))
    (with-current-buffer edit-buf
      (let ((inhibit-read-only t))
        (erase-buffer)
        (text-mode)
        (insert init-txt)
        (goto-char (point-max)))
      (setq-local header-line-format
                  " EGAF Buffer Editor — C-c C-c commit · C-c C-k cancel"
                  egaf--buffer-edit-app app
                  egaf--buffer-edit-ident ident
                  egaf--buffer-edit-multiline multiline
                  egaf--buffer-edit-source-window src-win
                  egaf--buffer-edit-hidden-frame hide-cf
                  emulation-mode-map-alists filtered-emulation)
      (egaf--buffer-edit-mode 1)
      (setq-local minor-mode-overriding-map-alist
                  (cons (cons 'egaf--buffer-edit-mode egaf--buffer-edit-mode-map)
                        (assq-delete-all 'egaf--buffer-edit-mode
                                         minor-mode-overriding-map-alist)))
      (add-hook 'kill-buffer-hook #'egaf--buffer-edit-restore nil t))
    (pop-to-buffer edit-buf
                   '((display-buffer-reuse-window display-buffer-below-selected)
                     (window-height . 10)))))

(defun egaf--editable-handle-action (app action &optional arg)
  "Execute editing ACTION on APP's focused `egaf-editable'."
  (when-let* ((entry (egaf--focused-editable-entry app)))
    (let* ((txt (or (plist-get entry :text) ""))
           (len (length txt))
           (caret (min len (max 0 (or (plist-get entry :caret) len))))
           (mark (plist-get entry :mark))
           (has-sel (and (integerp mark) (/= mark caret)))
           (props (egaf-node-props (plist-get entry :node)))
           (multiline (plist-get props :multiline)))
      (pcase action
        ('insert
         (when (and (stringp arg) (> (length arg) 0))
           (egaf-editable-type app nil arg)))
        ('newline-or-submit
         (if multiline
             (egaf-editable-type app nil "\n")
           (when-let* ((cb (plist-get props :on-submit)))
             (funcall cb txt))))
        ('backspace
         (if has-sel
             (let ((cut (egaf--editable-delete-selection txt caret mark)))
               (egaf--editable-commit-text app entry (car cut) (cdr cut) nil))
           (when (> caret 0)
             (egaf--editable-commit-text
              app entry
              (concat (substring txt 0 (1- caret)) (substring txt caret))
              (1- caret) nil))))
        ('delete-forward
         (if has-sel
             (let ((cut (egaf--editable-delete-selection txt caret mark)))
               (egaf--editable-commit-text app entry (car cut) (cdr cut) nil))
           (when (< caret len)
             (egaf--editable-commit-text
              app entry
              (concat (substring txt 0 caret) (substring txt (1+ caret)))
              caret nil))))
        ('backward-word-kill
         (let* ((w0 (egaf--editable-word-boundary txt caret t))
                (killed (substring txt w0 caret)))
           (when (> (length killed) 0) (kill-new killed))
           (egaf--editable-commit-text
            app entry (concat (substring txt 0 w0) (substring txt caret)) w0 nil)))
        ('left
         (let ((nc (if (and has-sel (not arg))
                       (min mark caret)
                     (max 0 (1- caret))))
               (nm (if arg (or mark caret) nil)))
           (egaf--editable-store-entry
            app (append (list :caret nc :mark nm) entry))
           (egaf--recommit-scene app)))
        ('right
         (let ((nc (if (and has-sel (not arg))
                       (max mark caret)
                     (min len (1+ caret))))
               (nm (if arg (or mark caret) nil)))
           (egaf--editable-store-entry
            app (append (list :caret nc :mark nm) entry))
           (egaf--recommit-scene app)))
        ((or 'up 'down)
         (if (not multiline)
             (let ((nc (if (eq action 'up) 0 len)))
               (egaf--editable-store-entry
                app (append (list :caret nc :mark (if arg (or mark caret) nil)) entry))
               (egaf--recommit-scene app))
           (let* ((recs (egaf--editable-line-records txt))
                  (cur-r (or (cl-find-if (lambda (r)
                                           (and (>= caret (nth 1 r)) (<= caret (nth 2 r))))
                                         recs)
                             (car (last recs))))
                  (li (or (cl-position cur-r recs :test #'eq) 0))
                  (col (- caret (nth 1 cur-r)))
                  (next-li (if (eq action 'up)
                               (max 0 (1- li))
                             (min (1- (length recs)) (1+ li))))
                  (next-r (nth next-li recs))
                  (nc (+ (nth 1 next-r) (min col (length (nth 0 next-r))))))
             (egaf--editable-store-entry
              app (append (list :caret nc :mark (if arg (or mark caret) nil)) entry))
             (egaf--recommit-scene app))))
        ('word-left
         (let ((nc (egaf--editable-word-boundary txt caret t))
               (nm (if arg (or mark caret) nil)))
           (egaf--editable-store-entry
            app (append (list :caret nc :mark nm) entry))
           (egaf--recommit-scene app)))
        ('word-right
         (let ((nc (egaf--editable-word-boundary txt caret nil))
               (nm (if arg (or mark caret) nil)))
           (egaf--editable-store-entry
            app (append (list :caret nc :mark nm) entry))
           (egaf--recommit-scene app)))
        ('home
         (let ((nc (if multiline
                       (let ((nl (cl-position ?\n txt :from-end t :end caret)))
                         (if nl (1+ nl) 0))
                     0)))
           (egaf--editable-store-entry
            app (append (list :caret nc :mark (if arg (or mark caret) nil)) entry))
           (egaf--recommit-scene app)))
        ('end
         (let ((nc (if multiline
                       (or (cl-position ?\n txt :start caret) len)
                     len)))
           (egaf--editable-store-entry
            app (append (list :caret nc :mark (if arg (or mark caret) nil)) entry))
           (egaf--recommit-scene app)))
        ('select-all
         (egaf--editable-store-entry
          app (append (list :mark 0 :caret len) entry))
         (egaf--recommit-scene app))
        ('kill-line
         (when (< caret len)
           (let* ((nl (and multiline (cl-position ?\n txt :start caret)))
                  (kend (cond ((and nl (= nl caret)) (1+ caret))
                              (nl nl)
                              (t len))))
             (kill-new (substring txt caret kend))
             (egaf--editable-commit-text
              app entry (concat (substring txt 0 caret) (substring txt kend)) caret nil))))
        ('clear-line
         (egaf--editable-commit-text app entry "" 0 nil))
        ('undo
         (when-let* ((ustack (plist-get entry :undo))
                     (top (car ustack)))
           (let ((popped (plist-put (copy-sequence entry) :undo (cdr ustack))))
             (egaf--editable-commit-text app popped (car top) (cdr top) nil t))))
        ('edit-buffer
         (egaf--editable-open-buffer-editor app entry))
        ('copy
         (when has-sel
           (kill-new (substring txt (min mark caret) (max mark caret)))))
        ('cut
         (when has-sel
           (kill-new (substring txt (min mark caret) (max mark caret)))
           (let ((cut (egaf--editable-delete-selection txt caret mark)))
             (egaf--editable-commit-text app entry (car cut) (cdr cut) nil))))
        ('yank
         (let ((y (ignore-errors (current-kill 0 t))))
           (when (and (stringp y) (> (length y) 0))
             (egaf-editable-type
              app nil
              (if multiline
                  (replace-regexp-in-string "\r\n?" "\n" y)
                (replace-regexp-in-string "[\r\n]+" " " y))))))
        ('submit
         (when-let* ((cb (plist-get props :on-submit)))
           (funcall cb txt)))
        ('blur
         (egaf-focus app nil))))))

(defun egaf--active-editable-app (&optional buffer)
  "Return the live `egaf-app' owning a focused `egaf-editable' in BUFFER."
  (with-current-buffer (or buffer (current-buffer))
    (or (and (egaf-app-p egaf--buffer-app)
             (egaf-live-p egaf--buffer-app)
             (egaf--focused-editable-entry egaf--buffer-app)
             egaf--buffer-app)
        (cl-find-if (lambda (a)
                      (and (egaf-app-p a)
                           (egaf-live-p a)
                           (egaf--focused-editable-entry a)))
                    egaf--inline-apps)
        egaf--buffer-app)))

(defvar egaf--editable-keymap
  (let* ((km (make-keymap))
         (ins-cmd (lambda ()
                    (interactive)
                    (when-let* ((app (egaf--active-editable-app)))
                      (when (and (characterp last-command-event)
                                 (>= last-command-event 32)
                                 (/= last-command-event 127))
                        (egaf--editable-handle-action
                         app 'insert (char-to-string last-command-event)))))))
    ;; Directly bind all printable ASCII (32..126) and multibyte Unicode / CJK
    ;; characters (160..max-char) in O(1) char-table ranges so app `:shortcuts',
    ;; `special-mode-map' (`[remap self-insert-command] -> undefined'), and
    ;; minor modes (`electric-pair', `auto-modal', `general', etc.) can never
    ;; hijack English typing or OS IME Chinese/punctuation commits.
    (define-key km (vector (cons 32 126)) ins-cmd)
    (define-key km (vector (cons 160 (max-char))) ins-cmd)
    ;; Bind numpad printable keys explicitly (Windows/GUI Emacs often emits
    ;; symbol events like `kp-0' whose `characterp' is nil inside emulation maps).
    (dolist (kp '((<kp-0> . "0") (<kp-1> . "1") (<kp-2> . "2") (<kp-3> . "3")
                  (<kp-4> . "4") (<kp-5> . "5") (<kp-6> . "6") (<kp-7> . "7")
                  (<kp-8> . "8") (<kp-9> . "9")
                  (<kp-decimal> . ".") (<kp-add> . "+") (<kp-subtract> . "-")
                  (<kp-multiply> . "*") (<kp-divide> . "/")
                  (<kp-space> . " ") (<kp-equal> . "=")))
      (let ((txt (cdr kp)))
        (define-key km (kbd (symbol-name (car kp)))
                    (lambda ()
                      (interactive)
                      (when-let* ((app (egaf--active-editable-app)))
                        (egaf--editable-handle-action app 'insert txt))))))
    ;; Also remap `self-insert-command' for any translated key events.
    (define-key km [remap self-insert-command] ins-cmd)
    (define-key km (kbd "TAB")
                (lambda () (interactive)
                  (when-let* ((app (egaf--active-editable-app)))
                    (egaf-focus-next app nil))))
    (define-key km (kbd "<backtab>")
                (lambda () (interactive)
                  (when-let* ((app (egaf--active-editable-app)))
                    (egaf-focus-next app t))))
    (dolist (pair '(("DEL"           backspace)
                    ("<backspace>"   backspace)
                    ("C-d"           delete-forward)
                    ("<deletechar>"  delete-forward)
                    ("<kp-delete>"   delete-forward)
                    ("M-DEL"         backward-word-kill)
                    ("C-<backspace>" backward-word-kill)
                    ("<left>"        left)
                    ("<kp-left>"     left)
                    ("C-b"           left)
                    ("S-<left>"      (left . t))
                    ("<right>"       right)
                    ("<kp-right>"    right)
                    ("C-f"           right)
                    ("S-<right>"     (right . t))
                    ("<up>"          up)
                    ("<kp-up>"       up)
                    ("C-p"           up)
                    ("S-<up>"        (up . t))
                    ("<down>"        down)
                    ("<kp-down>"     down)
                    ("C-n"           down)
                    ("S-<down>"      (down . t))
                    ("M-b"           word-left)
                    ("M-<left>"      word-left)
                    ("M-f"           word-right)
                    ("M-<right>"     word-right)
                    ("C-a"           home)
                    ("<home>"        home)
                    ("<kp-home>"     home)
                    ("S-<home>"      (home . t))
                    ("C-e"           end)
                    ("<end>"         end)
                    ("<kp-end>"      end)
                    ("S-<end>"       (end . t))
                    ("C-x h"         select-all)
                    ("s-a"           select-all)
                    ("C-k"           kill-line)
                    ("C-u"           clear-line)
                    ("C-/"           undo)
                    ("C-_"           undo)
                    ("s-z"           undo)
                    ("C-c '"         edit-buffer)
                    ("C-c C-c"       submit)
                    ("M-w"           copy)
                    ("s-c"           copy)
                    ("C-S-c"         copy)
                    ("C-w"           cut)
                    ("s-x"           cut)
                    ("C-y"           yank)
                    ("s-v"           yank)
                    ("C-S-v"         yank)
                    ("RET"           newline-or-submit)
                    ("<return>"      newline-or-submit)
                    ("<kp-enter>"    newline-or-submit)
                    ("<escape>"      blur)
                    ("C-g"           blur)))
      (let ((act (cadr pair)))
        (define-key km (kbd (car pair))
                    (if (consp act)
                        (lambda () (interactive)
                          (when-let* ((app (egaf--active-editable-app)))
                            (egaf--editable-handle-action app (car act) (cdr act))))
                      (lambda () (interactive)
                        (when-let* ((app (egaf--active-editable-app)))
                          (egaf--editable-handle-action app act)))))))
    km)
  "Emulation keymap active exclusively while an `egaf-editable' holds focus.")

(defun egaf--order-emulation-list (lst)
  "Return LST with `egaf--emulation-maps' positioned ahead of modal overrides.
Preserves `egaf--popup-emulation-alist' at index 0 whenever active."
  (let* ((has-pop (and (bound-and-true-p egaf--popup-active-p)
                       (memq 'egaf--popup-emulation-alist lst)))
         (clean (delq 'egaf--emulation-maps
                      (delq 'egaf--popup-emulation-alist (copy-sequence lst)))))
    (if has-pop
        (cons 'egaf--popup-emulation-alist
              (cons 'egaf--emulation-maps clean))
      (cons 'egaf--emulation-maps clean))))

(defun egaf--emulation-list-ordered-p (lst)
  "Return non-nil when `egaf--emulation-maps' already leads LST."
  (or (eq (car-safe lst) 'egaf--emulation-maps)
      (and (eq (car-safe lst) 'egaf--popup-emulation-alist)
           (eq (cadr lst) 'egaf--emulation-maps))))

(defun egaf--ensure-emulation-registered ()
  "Ensure `egaf--emulation-maps' stays registered in `emulation-mode-map-alists'.
Because `emulation-mode-map-alists' is global by default in GNU Emacs while
`egaf--emulation-maps' is `defvar-local' (nil in all buffers without active
EGAF emulation maps), keeping the symbol `egaf--emulation-maps' registered
globally has zero effect on other buffers and prevents background flushes or
popup closes in sibling buffers from ever unlinking a focused `egaf-editable'."
  (let ((gval (default-value 'emulation-mode-map-alists)))
    (unless (egaf--emulation-list-ordered-p gval)
      (setq-default emulation-mode-map-alists (egaf--order-emulation-list gval))))
  (when (and (local-variable-p 'emulation-mode-map-alists)
             (not (egaf-buffer-editor-p)))
    (unless (egaf--emulation-list-ordered-p emulation-mode-map-alists)
      (setq-local emulation-mode-map-alists
                  (egaf--order-emulation-list emulation-mode-map-alists)))))

(defun egaf--pre-command-ensure-keymap ()
  "Self-heal `emulation-mode-map-alists' priority in live EGAF buffers."
  (when egaf--emulation-maps
    (egaf--ensure-emulation-registered)))

(defun egaf--ime-preedit-target-app ()
  "Return `egaf-app' whose focused `egaf-editable' receives IME preedit."
  (cond
   ((and (fboundp 'egaf-popup-active)
         (let ((pop (egaf-popup-active)))
           (and pop
                (fboundp 'egaf-popup-app)
                (fboundp 'egaf--popup-resolve-active-input)
                (let ((papp (egaf-popup-app pop))
                      (tid (egaf--popup-resolve-active-input pop)))
                  (when (and (egaf-live-p papp) tid)
                    (unless (equal (egaf-app-focused-id papp) tid)
                      (egaf-focus papp tid))
                    papp))))))
   (t
    (let ((app (egaf--active-editable-app)))
      (and (egaf-live-p app)
           (egaf--focused-editable-entry app)
           app)))))

(defun egaf--ns-put-working-text-advice (orig-fn &rest args)
  "Route macOS Cocoa IME preedit directly into focused `egaf-editable' widgets."
  (if (and (not (and (fboundp 'ns-in-echo-area) (ns-in-echo-area)))
           (not (minibufferp)))
      (if-let* ((app (egaf--ime-preedit-target-app)))
          (let ((wtxt (or (bound-and-true-p ns-working-text) "")))
            (egaf--handle-ime-preedit
             app (list :type 'ime-preedit
                       :code (if (string-empty-p wtxt) 0 1)
                       :clicks (length wtxt)
                       :text wtxt))
            (egaf--sync-ime-cursor-spot app))
        (apply orig-fn args))
    (apply orig-fn args)))

(defun egaf--ns-unput-working-text-advice (orig-fn &rest args)
  "Clear macOS Cocoa IME preedit on focused `egaf-editable' widgets."
  (if (and (not (and (fboundp 'ns-in-echo-area) (ns-in-echo-area)))
           (not (minibufferp)))
      (if-let* ((app (egaf--ime-preedit-target-app)))
          (progn
            (egaf--handle-ime-preedit
             app '(:type ime-preedit :code 0 :text ""))
            (egaf--sync-ime-cursor-spot app))
        (apply orig-fn args))
    (apply orig-fn args)))

(when (fboundp 'ns-put-working-text)
  (advice-add 'ns-put-working-text :around #'egaf--ns-put-working-text-advice))
(when (fboundp 'ns-unput-working-text)
  (advice-add 'ns-unput-working-text :around #'egaf--ns-unput-working-text-advice))

(defun egaf--find-first-keymap (lbox)
  "Return the first `:keymap' found in LBOX depth-first, or nil."
  (when lbox
    (let ((km (plist-get (egaf-node-props (egaf-lbox-node lbox)) :keymap)))
      (if (keymapp km)
          km
        (cl-loop for ch in (egaf-lbox-children lbox)
                 for found = (egaf--find-first-keymap ch)
                 when found return found)))))

(defun egaf--collect-portal-override-keymaps (lbox)
  "Return top-most `:override-keymap' list from active portal overlays under LBOX."
  (let ((out nil))
    (when lbox
      (dolist (ch (egaf-lbox-children lbox))
        (when (and (stringp (egaf-lbox-key ch))
                   (string-suffix-p ":layer" (egaf-lbox-key ch)))
          (cl-labels
              ((scan (lb depth)
                 (when (and lb (<= depth 3))
                   (when-let* ((okm (plist-get (egaf-node-props (egaf-lbox-node lb))
                                               :override-keymap)))
                     (when (keymapp okm)
                       (push okm out)))
                   (dolist (k (egaf-lbox-children lb))
                     (scan k (1+ depth))))))
            (scan ch 0)))))
    out))

(defun egaf--sync-emulation-keymaps (app)
  "Sync buffer-local `emulation-mode-map-alists' across interaction states."
  (when (and app (buffer-live-p (egaf-app-buffer app)))
    (with-current-buffer (egaf-app-buffer app)
      (if (and (bound-and-true-p egaf-edit-mode)
               (boundp 'egaf-edit-mode-map)
               (keymapp egaf-edit-mode-map))
          (progn
            (setq egaf--emulation-maps (list (cons t egaf-edit-mode-map)))
            (egaf--ensure-emulation-registered))
        (let* ((ed-entry (egaf--focused-editable-entry app))
               (fid (egaf-app-focused-id app))
               (chain (and fid (egaf--lbox-ancestor-chain (egaf-app-lbox app) fid)))
               (scoped-maps nil)
               (entries nil))
          ;; Update `:focused' flag across editable-map
          (maphash (lambda (k v)
                     (when (consp v)
                       (let ((should-foc (and fid (or (equal (plist-get v :id) fid)
                                                      (equal (plist-get v :key) fid)))))
                         (unless (eq (plist-get v :focused) should-foc)
                           (let ((cp (plist-put (copy-sequence v) :focused should-foc)))
                             (unless should-foc
                               (setq cp (plist-put cp :preedit nil))
                               (setq cp (plist-put cp :preedit-caret nil)))
                             (puthash k cp (egaf-app-editable-map app)))))))
                   (egaf-app-editable-map app))
          (setq ed-entry (egaf--focused-editable-entry app))
          (let ((override-maps nil)
                (text-state-p (and (null ed-entry)
                                   (fboundp 'egaf--dom-text-state-p)
                                   (egaf--dom-text-state-p app)
                                   (boundp 'egaf--dom-text-keymap)
                                   (keymapp egaf--dom-text-keymap))))
            (dolist (lb chain)
              (when-let* ((okm (plist-get (egaf-node-props (egaf-lbox-node lb))
                                          :override-keymap)))
                (when (keymapp okm)
                  (push okm override-maps))))
            (setq override-maps
                  (append (egaf--collect-portal-override-keymaps (egaf-app-lbox app))
                          (nreverse override-maps)))
            (when (and (not text-state-p)
                       (or (not (bound-and-true-p egaf-dom-enabled))
                           (egaf-app-focus-trap-active app)
                           (and fid (egaf-app-focus-visible app))))
              (dolist (lb chain)
                (when-let* ((km (plist-get (egaf-node-props (egaf-lbox-node lb)) :keymap)))
                  (when (keymapp km)
                    (push km scoped-maps))))
              (setq scoped-maps (nreverse scoped-maps)))
            (when (and (not text-state-p)
                       (not (bound-and-true-p egaf-dom-enabled))
                       (null ed-entry)
                       (null scoped-maps)
                       (not (egaf-app-focus-visible app))
                       (not (egaf-app-focus-trap-active app)))
              (when-let* ((fallback-km (egaf--find-first-keymap (egaf-app-lbox app))))
                (setq scoped-maps (list fallback-km))))
            (when scoped-maps
              (push (cons t (if (= (length scoped-maps) 1)
                                (car scoped-maps)
                              (make-composed-keymap scoped-maps)))
                    entries))
            (when text-state-p
              (push (cons t egaf--dom-text-keymap) entries))
            (when ed-entry
              (push (cons t egaf--editable-keymap) entries))
            (when override-maps
              (push (cons t (if (= (length override-maps) 1)
                                (car override-maps)
                              (make-composed-keymap override-maps)))
                    entries)))
          (setq egaf--emulation-maps entries)
          (when entries
            (egaf--ensure-emulation-registered)))))))

(defun egaf-dispatch-key (app key-str)
  "Dispatch KEY-STR (e.g. `\"j\"', `\"C-a\"', `\"BACKSPACE\"') to APP's active focus."
  (when (and app (egaf-live-p app))
    (with-current-buffer (egaf-app-buffer app)
      (egaf--sync-emulation-keymaps app)
      (let* ((vec (kbd key-str))
             (emu-cmd (cl-loop for pair in egaf--emulation-maps
                               for b = (lookup-key (cdr pair) vec)
                               when (and b (not (numberp b))) return b))
             (ed-focused (egaf--focused-editable-entry app))
             (cmd (or emu-cmd
                      (unless (and ed-focused (= (length key-str) 1))
                        (let* ((emulation-mode-map-alists
                                (if egaf--emulation-maps
                                    (list 'egaf--emulation-maps)
                                  nil))
                               (b (key-binding vec t)))
                          (and (commandp b) (not (eq b 'undefined)) b))))))
        (cond
         ((commandp cmd)
          (let* ((buf (egaf-app-buffer app))
                 (eff-pt (and (fboundp 'egaf--dom-effective-point)
                              (egaf--dom-effective-point buf)))
                 (last-command-event (aref vec (1- (length vec))))
                 (this-command cmd))
            (when (integerp eff-pt)
              (goto-char (max (point-min) (min (point-max) eff-pt))))
            (let ((pt-before (point)))
              (run-hooks 'pre-command-hook)
              (call-interactively cmd)
              (when (and (/= (point) pt-before)
                         (fboundp 'egaf--dom-set-point))
                (egaf--dom-set-point buf (point))))
            (when (and (bound-and-true-p egaf-dom-enabled)
                       (fboundp 'egaf-dom--post-command))
              (egaf-dom--post-command)))
          t)
         ((and ed-focused (= (length key-str) 1))
          (egaf-editable-type app nil key-str)
          t)
         (t nil))))))

;;;; Focus & Copy Commands

(defsubst egaf--call-event-cb (cb ev)
  "Invoke event callback CB with EV, tolerating 0-arg `(lambda () ...)'."
  (if (eql (cdr (func-arity cb)) 0)
      (funcall cb)
    (funcall cb ev)))

(defun egaf--notify-focus-change (app old-id new-id)
  "Invoke `:on-blur' on OLD-ID and `:on-focus' on NEW-ID when focus changes."
  (when (and app (not (equal old-id new-id)) (egaf-app-lbox app))
    (let ((egaf--current-app app))
      (egaf-batch
        (when old-id
          (when-let* ((olb (or (egaf-lbox-find (egaf-app-lbox app) old-id)
                               (egaf--find-lbox-by-key (egaf-app-lbox app) old-id)))
                      (bcb (plist-get (egaf-node-props (egaf-lbox-node olb)) :on-blur)))
            (when (functionp bcb)
              (egaf--call-event-cb bcb (list :app app :type 'blur :id old-id)))))
        (when new-id
          (when-let* ((nlb (or (egaf-lbox-find (egaf-app-lbox app) new-id)
                               (egaf--find-lbox-by-key (egaf-app-lbox app) new-id)))
                      (fcb (plist-get (egaf-node-props (egaf-lbox-node nlb)) :on-focus)))
            (when (functionp fcb)
              (egaf--call-event-cb fcb (list :app app :type 'focus :id new-id)))))))))

(defun egaf-focus (app id)
  "Set keyboard focus in APP to node ID (or nil to blur)."
  (when (and id (fboundp 'egaf--dom-exit-text-state))
    (egaf--dom-exit-text-state app))
  (let ((old-id (egaf-app-focused-id app))
        (old-vis (egaf-app-focus-visible app))
        (vis (and id t)))
    (if (and (equal old-id id) (eq old-vis vis))
        (egaf--sync-emulation-keymaps app)
      (let ((prev-rc (egaf-app-render-count app)))
        (setf (egaf-app-focused-id app) id
              (egaf-app-focus-visible app) vis)
        (egaf--sync-emulation-keymaps app)
        (egaf--notify-focus-change app old-id id)
        (when (= prev-rc (egaf-app-render-count app))
          (egaf--recommit-scene app)))))
  id)

(defun egaf-focus-next (app &optional backward)
  "Cycle keyboard focus in APP (respecting any active Focus Trap scope)."
  (let* ((order (egaf-app-focus-order app))
         (n (length order)))
    (when (> n 0)
      (let* ((cur (egaf-app-focused-id app))
             (idx (cl-position cur order :test #'equal))
             (next-idx (cond
                        ((null idx) (if backward (1- n) 0))
                        (backward (mod (1- idx) n))
                        (t (mod (1+ idx) n))))
             (target (nth next-idx order)))
        (egaf-focus app target)))))

(defun egaf-activate-focused (app)
  "Invoke `:on-click' (or `:on-submit' on `editable') for focused node in APP."
  (let ((egaf--current-app app))
    (if (egaf--focused-editable-entry app)
        (egaf--editable-handle-action app 'submit)
      (when-let* ((fid (egaf-app-focused-id app))
                  (lb (or (egaf-lbox-find (egaf-app-lbox app) fid)
                          (egaf--find-lbox-by-key (egaf-app-lbox app) fid)))
                  (cb (plist-get (egaf-node-props (egaf-lbox-node lb)) :on-click)))
        (funcall cb (list :app app :type 'activate :id (egaf-lbox-id lb)
                          :key (egaf-lbox-key lb)
                          :data (plist-get (egaf-node-props (egaf-lbox-node lb)) :data)
                          :rect (list (egaf-lbox-abs-x lb) (egaf-lbox-abs-y lb)
                                      (egaf-lbox-w lb) (egaf-lbox-h lb))))
        t))))

(defun egaf--collect-lbox-text (lbox)
  "Extract concatenated human-readable text inside LBOX subtree."
  (when lbox
    (let* ((node (egaf-lbox-node lbox))
           (type (egaf-node-type node))
           (props (egaf-node-props node)))
      (cond
       ((eq type 'text) (plist-get props :text))
       ((eq type 'editable) (egaf--editable-external-value props))
       (t
        (let ((parts (delq nil (mapcar #'egaf--collect-lbox-text
                                       (egaf-lbox-children lbox)))))
          (when parts (string-join parts " "))))))))

(defun egaf-copy-focused-or-hovered (&optional app)
  "Copy text from hovered or focused EGAF element to Emacs `kill-ring'."
  (interactive)
  (when-let* ((a (or app (egaf-buffer-app)))
              (target (or (egaf-app-hovered-lbox a)
                          (and (egaf-app-focused-id a)
                               (or (egaf-lbox-find (egaf-app-lbox a) (egaf-app-focused-id a))
                                   (egaf--find-lbox-by-key (egaf-app-lbox a) (egaf-app-focused-id a))))))
              (txt (string-trim (or (egaf--collect-lbox-text target) ""))))
    (unless (string-empty-p txt)
      (kill-new txt)
      (message "Copied: %s" (truncate-string-to-width txt 60 nil nil "…"))
      txt)))

;;;; 2D Scroll & 60 FPS Motion API

(defun egaf--find-scroll-lbox (lbox scroll-id)
  "Find `scroll' `egaf-lbox' matching SCROLL-ID in LBOX tree."
  (when lbox
    (let* ((node (egaf-lbox-node lbox))
           (props (egaf-node-props node)))
      (if (and (eq (egaf-node-type node) 'scroll)
               (equal (or (plist-get props :scroll-id)
                          (egaf-node-key node)
                          (egaf-lbox-id lbox)
                          (egaf-lbox-key lbox))
                      scroll-id))
          lbox
        (cl-loop for ch in (egaf-lbox-children lbox)
                 for found = (egaf--find-scroll-lbox ch scroll-id)
                 when found return found)))))

(defun egaf--lbox-has-sticky-p (lbox)
  "Return non-nil if LBOX subtree contains any `:position sticky' child."
  (and lbox
       (or (numberp (egaf-lbox-sticky-offset lbox))
           (gethash lbox egaf--lbox-sticky-cache))))

(defun egaf--resolve-scroll-lbox-fast (app scroll-id)
  "Resolve laid-out `scroll' lbox for SCROLL-ID in APP in O(1) when mounted."
  (when (and (egaf-app-p app) scroll-id)
    (or (when-let* ((sc (egaf-app-scene app))
                    (info (gethash scroll-id (egaf--scene-scroll-groups sc))))
          (plist-get info :lbox))
        (egaf--find-scroll-lbox (egaf-app-lbox app) scroll-id))))

(defun egaf-scroll-metrics (app scroll-id)
  "Return scroll geometry plist for SCROLL-ID in APP, or nil if unmounted."
  (when-let* ((slb (egaf--resolve-scroll-lbox-fast app scroll-id)))
    (list :scroll-x (float (or (egaf-lbox-scroll-x slb) 0.0))
          :scroll-y (float (or (egaf-lbox-scroll-y slb) 0.0))
          :max-scroll-x (float (or (egaf-lbox-max-scroll-x slb) 0.0))
          :max-scroll-y (float (or (egaf-lbox-max-scroll-y slb) 0.0))
          :viewport-w (float (or (egaf-lbox-w slb) 0.0))
          :viewport-h (float (or (egaf-lbox-h slb) 0.0))
          :content-w (float (or (egaf-lbox-content-w slb) 0.0))
          :content-h (float (or (egaf-lbox-content-h slb) 0.0)))))

(defun egaf-scroll-children-geometry (app scroll-id)
  "Return `((ID Y H) ...)' for direct flow children inside SCROLL-ID in APP."
  (when-let* ((slb (egaf--resolve-scroll-lbox-fast app scroll-id))
              (content-lb (car (egaf-lbox-children slb))))
    (let ((chs (egaf-lbox-children content-lb))
          (off-y (float (or (egaf-lbox-y content-lb) 0.0)))
          (out nil))
      (while (and (= (length chs) 1)
                  (null (egaf-lbox-id (car chs)))
                  (egaf-lbox-children (car chs)))
        (setq off-y (+ off-y (float (or (egaf-lbox-y (car chs)) 0.0)))
              chs (egaf-lbox-children (car chs))))
      (dolist (lb chs)
        (push (list (egaf-lbox-id lb)
                    (+ off-y (float (or (egaf-lbox-y lb) 0.0)))
                    (float (or (egaf-lbox-h lb) 0.0)))
              out))
      (nreverse out))))

(defun egaf-preserve-scroll-anchor (app scroll-id)
  "Preserve bottom-relative scroll position of SCROLL-ID across the next prepend.
Records `(- content-h scroll-y)' on APP so that prepending items above the
viewport updates `scroll-y' atomically inside `egaf-layout' before GPU paint."
  (when (and (egaf-app-p app) scroll-id (hash-table-p (egaf-app-scroll-offsets app)))
    (when-let* ((slb (egaf--resolve-scroll-lbox-fast app scroll-id))
                (ch (egaf-lbox-content-h slb)))
      (let* ((offs (egaf-app-scroll-offsets app))
             (sy (float (or (egaf-lbox-scroll-y slb) 0.0)))
             (dist (- (float ch) sy))
             (existing (assq-delete-all scroll-id
                                        (copy-sequence
                                         (gethash offs egaf--scroll-anchor-table)))))
        (puthash offs (cons (cons scroll-id dist) existing)
                 egaf--scroll-anchor-table)
        dist))))

(defun egaf-scroll-offset (app scroll-id)
  "Return `(SX . SY)' scroll offset for SCROLL-ID in APP."
  (if (and (egaf-app-p app) (hash-table-p (egaf-app-scroll-offsets app)))
      (let ((raw (gethash scroll-id (egaf-app-scroll-offsets app))))
        (cond ((consp raw) (cons (float (or (car raw) 0.0))
                                 (float (or (cdr raw) 0.0))))
              ((numberp raw) (cons 0.0 (float raw)))
              (t '(0.0 . 0.0))))
    '(0.0 . 0.0)))

(defun egaf--virtual-scroll-in-window-p (slb ty)
  "Return non-nil if visible rows at TY stay safely inside SLB's mounted slice."
  (when-let* ((vr (and (egaf-lbox-p slb) (egaf-lbox-virtual-range slb)))
              (total (plist-get vr :total)))
    (if (= total 0)
        t
      (let* ((vfirst (plist-get vr :first))
             (vlast (plist-get vr :last))
             (item-h (plist-get vr :item-h))
             (pt (plist-get vr :pad-top))
             (ring-p (plist-get vr :ring))
             (overscan (plist-get vr :overscan))
             (margin (if (>= overscan 4) (min 3 (max 1 (/ overscan 3))) 0))
             (vis-first (max 0 (floor (/ (max 0.0 (- ty pt)) item-h))))
             (raw-end (ceiling (/ (max 0.0 (+ (- ty pt) (egaf-lbox-h slb)))
                                  item-h)))
             (vis-last (if ring-p raw-end (min total raw-end))))
        (and (or (= vfirst 0) (>= vis-first (+ vfirst margin)))
             (or (and (not ring-p) (>= vlast total))
                 (<= vis-last (- vlast margin))))))))

(defun egaf--reslice-virtual-scroll-in-place (app slb ty)
  "Incrementally re-slice virtual scroll SLB in APP to TY, reusing rows."
  (when (and (egaf-live-p app) (egaf-lbox-p slb))
    (let* ((vw (egaf-app-width app))
           (vh (egaf-app-height app))
           (style (egaf-app-style app))
           (egaf--current-app app)
           (egaf--current-context
            (list :app app :vw vw :vh vh :style style
                  :styles (egaf-app-styles app)
                  :palette (plist-get style :palette)
                  :aesthetic (plist-get style :aesthetic)))
           (egaf--virtual-row-prepare-sig (cons style vw))
           (egaf--virtual-row-prepare-fn
            (lambda (n) (egaf--prepare-virtual-node n style vw))))
      (egaf--reslice-virtual-scroll
       slb ty vw vh (egaf-app-scroll-offsets app)))))

(defun egaf--scrollbar-wake (app scroll-id)
  "Reveal auto-hide overlay scrollbar for SCROLL-ID and schedule fade-out."
  (when (and (egaf-live-p app) (eq egaf-scrollbar-visibility 'auto))
    (let* ((scene (egaf-app-scene app))
           (cv (egaf-app-canvas app))
           (motion (egaf-app-motion app))
           (timers (egaf--scene-scrollbar-timers scene))
           (old-tm (gethash scroll-id timers)))
      (when (timerp old-tm)
        (ignore-errors (cancel-timer old-tm)))
      (when motion
        (remhash (cons 'sb-alpha scroll-id) (egaf--motion-tracks motion)))
      (puthash scroll-id 1.0 (egaf--scene-scrollbar-alpha scene))
      (puthash scroll-id
               (run-at-time
                0.85 nil
                (lambda ()
                  (when (and (egaf-live-p app) (egfx-live-p cv))
                    (remhash scroll-id (egaf--scene-scrollbar-timers scene))
                    (if (and egaf-motion-enabled motion)
                        (egaf--motion-tween
                         motion (cons 'sb-alpha scroll-id)
                         1.0 0.0 :duration 0.28 :ease 'ease-out
                         :on-update
                         (lambda (a)
                           (when (and (egaf-live-p app) (egfx-live-p cv))
                             (egaf--scene-update-scrollbar-alpha
                              scene cv scroll-id a (egaf-app-style app)))))
                      (egaf--scene-update-scrollbar-alpha
                       scene cv scroll-id 0.0 (egaf-app-style app))))))
               timers))))

(defun egaf--apply-scroll-step (app slb scroll-id tx ty)
  "Commit scroll `(TX, TY)' on SLB via O(1) GPU shift or local re-slice."
  (puthash scroll-id (cons tx ty) (egaf-app-scroll-offsets app))
  (egaf--scrollbar-wake app scroll-id)
  (let* ((sc (egaf-app-scene app))
         (sg-info (and sc (gethash scroll-id (egaf--scene-scroll-groups sc))))
         (sprops (and slb (egaf-node-props (egaf-lbox-node slb))))
         (on-sc (plist-get sprops :on-scroll))
         (virtual-p (and sprops (plist-member sprops :virtual-items)))
         (has-sticky (if sg-info
                         (plist-get sg-info :has-sticky)
                       (and slb (egaf--lbox-has-sticky-p slb))))
         (did-fast nil))
    (when (and slb (not virtual-p))
      (setf (egaf-lbox-scroll-x slb) (float tx)
            (egaf-lbox-scroll-y slb) (float ty)))
    (cond
     (virtual-p
      (cond
       ((and slb (not has-sticky)
             (egaf--virtual-scroll-in-window-p slb ty)
             (egaf--scene-scroll-fast
              sc (egaf-app-canvas app)
              scroll-id tx ty (egaf-app-style app) t))
        (setq did-fast t))
       ((and slb (egaf--reslice-virtual-scroll-in-place app slb ty))
        (unless (egaf--scene-flush-virtual-scroll
                 sc (egaf-app-canvas app) scroll-id slb
                 (egaf--scene-state-for app))
          (egaf--recommit-scene app)))
       (t
        (egaf--relayout-only app)))
      (when (functionp on-sc) (funcall on-sc tx ty)))
     (t
      (cond
       (has-sticky
        (egaf--sync-scroll-coords app)
        (egaf--recommit-scene app))
       ((egaf--scene-scroll-fast
         sc (egaf-app-canvas app)
         scroll-id tx ty (egaf-app-style app) t)
        (setq did-fast t))
       (t
        (egaf-refresh app)))
      (when (functionp on-sc)
        (funcall on-sc tx ty))))
    (when (and did-fast slb)
      (cl-pushnew slb (egaf-app-dirty-scroll-coords app) :test #'eq)
      (when (egaf--focused-editable-entry app)
        (egaf--sync-ime-cursor-spot app)))
    ;; Infinite-scroll pagination hook (`:on-reach-end' + `:reach-end-threshold').
    (when-let* ((on-end (and slb (plist-get sprops :on-reach-end)))
                ((functionp on-end))
                (max-sy (float (or (egaf-lbox-max-scroll-y slb) 0.0)))
                ((> max-sy 1.0)))
      (let* ((thresh (max 16.0 (float (or (plist-get sprops :reach-end-threshold) 120.0))))
             (marks (egaf-app-scroll-end-marks app))
             (prev-mark (gethash scroll-id marks)))
        (cond
         ((>= ty (- max-sy thresh))
          (when (or (null prev-mark) (> (abs (- max-sy prev-mark)) 1.0))
            (puthash scroll-id max-sy marks)
            (let ((egaf--current-app app))
              (funcall on-end (list :app app :type 'reach-end
                                    :scroll-id scroll-id :y ty :max-y max-sy)))))
         ((< ty (- max-sy (* thresh 1.5)))
          (remhash scroll-id marks)))))))

(defun egaf-scroll-to-2d (app scroll-id x y &optional animate slb-hint)
  "Scroll container SCROLL-ID in APP to 2D offset `(X, Y)'."
  (egaf--with-frame-gc
    (when (egaf-live-p app)
    (let* ((sc (egaf-app-scene app))
           (sg-info (and sc (gethash scroll-id (egaf--scene-scroll-groups sc))))
           (slb (or slb-hint
                    (and sg-info (plist-get sg-info :lbox))
                    (egaf--find-scroll-lbox (egaf-app-lbox app) scroll-id)))
           (max-sx (if slb (or (egaf-lbox-max-scroll-x slb) 0.0) 1e9))
           (max-sy (if slb (or (egaf-lbox-max-scroll-y slb) 0.0) 1e9))
           (ring-p (and slb (egaf--scroll-ring-period slb)))
           (cur (egaf-scroll-offset app scroll-id))
           (cur-sx (if slb (or (egaf-lbox-scroll-x slb) 0.0) (car cur)))
           (cur-sy (if slb (or (egaf-lbox-scroll-y slb) 0.0) (cdr cur)))
           (tx (max 0.0 (min max-sx (float (or x cur-sx)))))
           (raw-y (float (or y cur-sy)))
           (ty (if ring-p
                   (egaf--ring-mod raw-y ring-p)
                 (max 0.0 (min max-sy raw-y))))
           (anim-target
            (if ring-p
                (+ cur-sy (- (egaf--ring-mod (+ (- ty cur-sy) (* 0.5 ring-p)) ring-p)
                             (* 0.5 ring-p)))
              ty)))
      (cond
       ((and slb (< (abs (- tx cur-sx)) 0.5) (< (abs (- anim-target cur-sy)) 0.5))
        (puthash scroll-id (cons tx ty) (egaf-app-scroll-offsets app)))
       ((and (not animate) (> egaf--batch-depth 0))
        (egaf--clear-tooltip app nil t)
        (puthash scroll-id (cons tx ty) (egaf-app-scroll-offsets app))
        (egaf--enqueue-app-commit app nil))
       ((and animate egaf-motion-enabled (> (abs (- anim-target cur-sy)) 1.0))
        (egaf--clear-tooltip app t t)
        (egaf--motion-spring
         (egaf-app-motion app)
         (cons 'scroll-y scroll-id)
         cur-sy anim-target
         :stiffness 320.0 :damping 32.0
         :on-update (lambda (val)
                      (egaf--apply-scroll-step
                       app (egaf--find-scroll-lbox (egaf-app-lbox app) scroll-id)
                       scroll-id tx
                       (if ring-p (egaf--ring-mod val ring-p) val)))))
       (t
        (egaf--clear-tooltip app t t)
        (egaf--apply-scroll-step app slb scroll-id tx ty)))
      (cons tx ty)))))

(defun egaf-scroll-to (app scroll-id y &optional animate)
  "Scroll container SCROLL-ID in APP vertically to Y."
  (cdr (egaf-scroll-to-2d app scroll-id nil y animate)))

(defun egaf-scroll-into-view (app scroll-id target-id &optional margin animate)
  "Ensure TARGET-ID (node ID or integer virtual row index) is visible in SCROLL-ID.
When TARGET-ID is a number, MARGIN may specify row height (defaults to the
scroll container's `:item-height' or 28.0) so off-screen virtual rows scroll
into view seamlessly."
  (when-let* ((slb (egaf--find-scroll-lbox (egaf-app-lbox app) scroll-id)))
    (if (numberp target-id)
        (let* ((sprops (egaf-node-props (egaf-lbox-node slb)))
               (pad (egaf--norm-padding (plist-get sprops :padding)))
               (pad-top (nth 0 pad))
               (pad-bot (nth 2 pad))
               (rh (float (or (and (numberp margin) margin)
                              (plist-get sprops :item-height)
                              28.0)))
               (vh (egaf-lbox-h slb))
               (cur-sy (or (egaf-lbox-scroll-y slb) 0.0))
               (ring-p (egaf--scroll-ring-period slb))
               (rel-top (+ pad-top (* (float target-id) rh)))
               (rel-bot (+ rel-top rh)))
          (if ring-p
              (let* ((k (floor (/ (- cur-sy rel-top) ring-p)))
                     (c0-top (+ rel-top (* (float k) ring-p)))
                     (c1-top (+ c0-top ring-p))
                     (c0-vis (and (>= c0-top (- cur-sy 0.5))
                                  (<= (+ c0-top rh) (+ cur-sy vh 0.5))))
                     (c1-vis (and (>= c1-top (- cur-sy 0.5))
                                  (<= (+ c1-top rh) (+ cur-sy vh 0.5)))))
                (unless (or c0-vis c1-vis)
                  (let ((up-dist (max 0.0 (- cur-sy c0-top)))
                        (dn-dist (max 0.0 (- (+ c1-top rh) (+ cur-sy vh)))))
                    (if (<= dn-dist up-dist)
                        (egaf-scroll-to app scroll-id (+ cur-sy dn-dist) animate)
                      (egaf-scroll-to app scroll-id (- cur-sy up-dist) animate)))))
            (cond
             ((< (- rel-top pad-top) cur-sy)
              (egaf-scroll-to app scroll-id (max 0.0 (- rel-top pad-top)) animate))
             ((> (+ rel-bot pad-bot) (+ cur-sy vh))
              (egaf-scroll-to app scroll-id (- (+ rel-bot pad-bot) vh) animate)))))
      (when-let* ((tlb (egaf-lbox-find slb target-id)))
        (let* ((pad (float (or margin 16.0)))
               (vy (egaf-lbox-abs-y slb))
               (vh (egaf-lbox-h slb))
               (cur-sy (egaf-lbox-scroll-y slb))
               (ty (egaf-lbox-abs-y tlb))
               (th (egaf-lbox-h tlb))
               (rel-top (+ (- ty vy) cur-sy))
               (rel-bot (+ rel-top th)))
          (cond
           ((< (- rel-top cur-sy) pad)
            (egaf-scroll-to app scroll-id (- rel-top pad) animate))
           ((> (- rel-bot cur-sy) (- vh pad))
            (egaf-scroll-to app scroll-id (- rel-bot (- vh pad)) animate))))))))

(defvar egaf--signal-anim-ids (make-hash-table :test #'eq :weakness 'key)
  "Weak identity map assigning immutable animation track keys to `egaf-ref's.")

(defvar egaf--signal-anim-seq 0
  "Monotonic counter for immutable `egaf-animate-signal' track keys.")

(defun egaf--signal-anim-key (sig)
  "Return immutable track key for mutable signal struct SIG."
  (or (gethash sig egaf--signal-anim-ids)
      (puthash sig (cons 'sig (cl-incf egaf--signal-anim-seq))
               egaf--signal-anim-ids)))

(cl-defun egaf-animate-signal (app sig target &key (kind 'spring)
                                   (duration 0.20) (ease 'ease-out)
                                   (stiffness 260.0) (damping 28.0)
                                   on-done)
  "Smoothly animate numeric reactive signal SIG on APP toward TARGET at 60 FPS."
  (let* ((cur (float (or (egaf-sig-peek sig) 0.0)))
         (motion (egaf-app-motion app))
         (tkey (egaf--signal-anim-key sig))
         (updater (lambda (val) (egaf-sig-set sig val))))
    (if (eq kind 'tween)
        (egaf--motion-tween motion tkey cur target
                            :duration duration :ease ease
                            :on-update updater :on-done on-done)
      (egaf--motion-spring motion tkey cur target
                           :stiffness stiffness :damping damping
                           :on-update updater :on-done on-done))))

(cl-defun egaf-animate-state (app key target &key (kind 'spring)
                                  (duration 0.20) (ease 'ease-out)
                                  (stiffness 260.0) (damping 28.0)
                                  on-done)
  "Smoothly animate numeric app state KEY in APP toward TARGET at 60 FPS."
  (let* ((cur (float (or (egaf-untracked (egaf-get app key)) 0.0)))
         (motion (egaf-app-motion app))
         (updater (lambda (val) (egaf-set app key val))))
    (if (eq kind 'tween)
        (egaf--motion-tween motion (cons 'state key) cur target
                            :duration duration :ease ease
                            :on-update updater :on-done on-done)
      (egaf--motion-spring motion (cons 'state key) cur target
                           :stiffness stiffness :damping damping
                           :on-update updater :on-done on-done))))

(defun egaf--sync-ensure-visible (app lbox)
  "Auto-scroll any `scroll' container in LBOX whose `:ensure-visible' changed.
Runs synchronously after `egaf-layout' and before `egaf--scene-flush' so
keyboard list navigation scrolls into view in the same frame without fighting
manual mouse-wheel or trackpad scrolling."
  (when (and (egaf-app-p app) (egaf-lbox-p lbox))
    (let ((marks (egaf-app-scroll-ensure-marks app))
          (offsets (egaf-app-scroll-offsets app)))
      (cl-labels
          ((walk (lb)
             (when lb
               (let* ((node (egaf-lbox-node lb))
                      (props (egaf-node-props node)))
                 (when (eq (egaf-node-type node) 'scroll)
                   (let* ((sid (or (plist-get props :scroll-id)
                                   (egaf-node-key node)
                                   (egaf-lbox-id lb)
                                   (egaf-lbox-key lb)))
                          (target (plist-get props :ensure-visible))
                          (prev (gethash sid marks 'egaf--none)))
                     (cond
                      ((null target)
                       (remhash sid marks))
                      ((not (equal target prev))
                       (puthash sid target marks)
                       (let* ((pad-m (float (or (plist-get props :ensure-margin) 8.0)))
                              (vh (egaf-lbox-h lb))
                              (max-sy (max 0.0 (float (or (egaf-lbox-max-scroll-y lb) 0.0))))
                              (cur-sx (float (or (egaf-lbox-scroll-x lb) 0.0)))
                              (cur-sy (float (or (egaf-lbox-scroll-y lb) 0.0)))
                              (next-sy cur-sy))
                         (cond
                          ((numberp target)
                           (let* ((spad (egaf--norm-padding (plist-get props :padding)))
                                  (pt (nth 0 spad))
                                  (pb (nth 2 spad))
                                  (rh (float (or (plist-get props :item-height) 28.0)))
                                  (rel-top (+ pt (* (float target) rh)))
                                  (rel-bot (+ rel-top rh)))
                             (cond
                              ((< (- rel-top pt) cur-sy)
                               (setq next-sy (max 0.0 (- rel-top pt))))
                              ((> (+ rel-bot pb) (+ cur-sy vh))
                               (setq next-sy (min max-sy (max 0.0 (- (+ rel-bot pb) vh))))))))
                          (t
                           (when-let* ((tlb (or (egaf-lbox-find lb target)
                                                (egaf--find-lbox-by-key lb target))))
                             (let* ((vy (egaf-lbox-abs-y lb))
                                    (ty (egaf-lbox-abs-y tlb))
                                    (th (egaf-lbox-h tlb))
                                    (rel-top (+ (- ty vy) cur-sy))
                                    (rel-bot (+ rel-top th)))
                               (cond
                                ((< (- rel-top cur-sy) pad-m)
                                 (setq next-sy (max 0.0 (- rel-top pad-m))))
                                ((> (- rel-bot cur-sy) (- vh pad-m))
                                 (setq next-sy (min max-sy (max 0.0 (- rel-bot (- vh pad-m)))))))))))
                         (when (> (abs (- next-sy cur-sy)) 0.5)
                           (puthash sid (cons cur-sx next-sy) offsets)
                           (setf (egaf-lbox-scroll-y lb) next-sy)
                           (if (and (plist-member props :virtual-items)
                                    (not (egaf--virtual-scroll-in-window-p lb next-sy)))
                               (egaf--reslice-virtual-scroll-in-place app lb next-sy)
                             (egaf--resolve-screen-coords
                              lb
                              (- (egaf-lbox-abs-x lb) (egaf-lbox-x lb))
                              (- (egaf-lbox-abs-y lb) (egaf-lbox-y lb))
                              (egaf-lbox-clip-rect lb)))
                           (egaf--scrollbar-wake app sid)))))))
                 (dolist (ch (egaf-lbox-children lb))
                   (walk ch))))))
        (walk lbox)))))

;;;; Hit-Testing, Capture/Bubble Dispatch & Pointer Routing

(defun egaf--point-in-rect-p (x y rx ry rw rh)
  "Return non-nil when point (X, Y) lies inside rect (RX RY RW RH)."
  (and (>= x rx) (<= x (+ rx rw))
       (>= y ry) (<= y (+ ry rh))))

(defun egaf--hit-chain (lbox x y)
  "Return `egaf-lbox' nodes containing screen point (X, Y), deepest first.
Honors `:pointer-events': `'none' skips this node and its subtree completely,
while `'box-none' skips matching this node itself so hits fall through empty
areas of transparent overlay wrappers to underlying widgets."
  (when lbox
    (let* ((node (egaf-lbox-node lbox))
           (nprops (egaf-node-props node))
           (pe (plist-get nprops :pointer-events)))
      (unless (eq pe 'none)
        (let ((clip (egaf-lbox-clip-rect lbox)))
          (when (or (null clip)
                    (egaf--point-in-rect-p x y (nth 0 clip) (nth 1 clip)
                                           (nth 2 clip) (nth 3 clip)))
            (let* ((ax (egaf-lbox-abs-x lbox))
                   (ay (egaf-lbox-abs-y lbox))
                   (w (egaf-lbox-w lbox))
                   (h (egaf-lbox-h lbox))
                   (in-self (egaf--point-in-rect-p x y ax ay w h))
                   (clips (or (eq (egaf-node-type node) 'scroll)
                              (plist-get nprops :clip)
                              (eq (plist-get nprops :overflow) 'hidden))))
              (when (or in-self (not clips))
                (let* ((children (egaf-lbox-children lbox))
                       (sorted (if (cl-some (lambda (c)
                                              (plist-get (egaf-node-props (egaf-lbox-node c)) :z))
                                            children)
                                   (cl-stable-sort
                                    (copy-sequence children)
                                    #'<
                                    :key (lambda (c)
                                           (or (plist-get (egaf-node-props (egaf-lbox-node c)) :z)
                                               0)))
                                 children))
                       (hit-child nil))
                  (dolist (ch (nreverse (copy-sequence sorted)))
                    (unless hit-child
                      (setq hit-child (egaf--hit-chain ch x y))))
                  (cond
                   (hit-child (nconc hit-child (list lbox)))
                   ((and in-self (not (eq pe 'box-none))) (list lbox))
                   (t nil)))))))))))

(defun egaf--interactive-p (lbox)
  "Return non-nil when LBOX declares any interactive handler or pseudo-style."
  (let* ((node (egaf-lbox-node lbox))
         (props (egaf-node-props node)))
    (and (not (plist-get props :disabled))
         (or (eq (egaf-node-type node) 'editable)
             (plist-get props :on-click)
             (plist-get props :on-double-click)
             (plist-get props :on-context-menu)
             (plist-get props :on-pointer-down)
             (plist-get props :on-pointer-move)
             (plist-get props :on-hover)
             (plist-get props :on-drag)
             (plist-get props :hover)
             (plist-get props :hover-style)
             (plist-get props :active)
             (plist-get props :active-style)
             (plist-get props :focusable)
             (plist-get props :tooltip)
             (plist-get props :cursor)))))

(defun egaf--cursor-for-lbox (lbox)
  "Resolve native OS cursor symbol for single LBOX."
  (if (null lbox)
      'default
    (let* ((node (egaf-lbox-node lbox))
           (props (egaf-node-props node)))
      (cond
       ((plist-get props :disabled) 'default)
       ((plist-get props :cursor))
       ((eq (egaf-node-type node) 'editable) 'text)
       ((or (plist-get props :on-click)
            (plist-get props :on-double-click)
            (plist-get props :on-drag)
            (plist-get props :focusable))
        'hand)
       (t 'default)))))

(defun egaf--cursor-for-chain (chain)
  "Resolve native OS cursor symbol inheriting up hit CHAIN (deepest first)."
  (let ((explicit nil)
        (semantic nil)
        (disabled nil))
    (dolist (lb chain)
      (unless (or explicit disabled)
        (let* ((node (egaf-lbox-node lb))
               (props (egaf-node-props node)))
          (cond
           ((plist-get props :disabled)
            (setq disabled t))
           ((plist-get props :cursor)
            (setq explicit (plist-get props :cursor)))
           ((null semantic)
            (cond
             ((eq (egaf-node-type node) 'editable)
              (setq semantic 'text))
             ((or (plist-get props :on-click)
                  (plist-get props :on-double-click)
                  (plist-get props :on-drag)
                  (plist-get props :focusable))
              (setq semantic 'hand))))))))
    (cond
     (disabled 'default)
     (explicit explicit)
     (semantic semantic)
     (t 'default))))

(defun egaf-stop-propagation (event)
  "Stop further Capture or Bubble propagation of pointer EVENT."
  (when-let* ((cell (plist-get event :stop-cell)))
    (setcar cell t))
  event)

(defun egaf--make-pointer-event (app type lb raw-ev stop-cell)
  "Construct rich pointer event plist for LB from RAW-EV with STOP-CELL."
  (let* ((x (float (or (plist-get raw-ev :x) 0.0)))
         (y (float (or (plist-get raw-ev :y) 0.0)))
         (ax (egaf-lbox-abs-x lb))
         (ay (egaf-lbox-abs-y lb))
         (w (max 1.0 (egaf-lbox-w lb)))
         (h (max 1.0 (egaf-lbox-h lb)))
         (lx (- x ax))
         (ly (- y ay))
         (props (egaf-node-props (egaf-lbox-node lb))))
    (list :app app
          :type type
          :id (egaf-lbox-id lb)
          :key (egaf-lbox-key lb)
          :data (plist-get props :data)
          :x x :y y
          :local-x lx :local-y ly
          :fraction-x (max 0.0 (min 1.0 (/ lx w)))
          :fraction-y (max 0.0 (min 1.0 (/ ly h)))
          :rect (list ax ay w h)
          :button (plist-get raw-ev :button)
          :clicks (plist-get raw-ev :clicks)
          :modifiers (plist-get raw-ev :modifiers)
          :stop-cell stop-cell)))

(defun egaf--dispatch-chain (app chain type capture-prop bubble-prop raw-ev stop-on-first)
  "Dispatch TYPE across CHAIN: root->target CAPTURE-PROP, target->root BUBBLE-PROP.
Wraps callbacks in an automatic `egaf-batch' transaction so multi-signal updates
inside a single event handler coalesce into one render/layout/GPU commit."
  (let ((egaf--current-app app)
        (stop-cell (list nil))
        (handled nil))
    (egaf-batch
      (when capture-prop
        (dolist (lb (reverse chain))
          (unless (car stop-cell)
            (let ((cb (plist-get (egaf-node-props (egaf-lbox-node lb)) capture-prop)))
              (when (functionp cb)
                (setq handled t)
                (egaf--call-event-cb
                 cb (egaf--make-pointer-event app type lb raw-ev stop-cell)))))))
      (when bubble-prop
        (dolist (lb chain)
          (unless (car stop-cell)
            (let ((cb (plist-get (egaf-node-props (egaf-lbox-node lb)) bubble-prop)))
              (when (functionp cb)
                (setq handled t)
                (egaf--call-event-cb
                 cb (egaf--make-pointer-event app type lb raw-ev stop-cell))
                (when stop-on-first
                  (setcar stop-cell t))))))))
    handled))

(defun egaf--pointer-control-p (lbox)
  "Return non-nil when LBOX handles pointer press, click, drag, or focus."
  (let* ((node (egaf-lbox-node lbox))
         (props (egaf-node-props node)))
    (and (not (plist-get props :disabled))
         (or (eq (egaf-node-type node) 'editable)
             (functionp (plist-get props :on-click))
             (functionp (plist-get props :on-click-capture))
             (functionp (plist-get props :on-double-click))
             (functionp (plist-get props :on-drag))
             (functionp (plist-get props :on-pointer-down))
             (plist-get props :focusable)))))

(defun egaf--clickable-p (lbox)
  "Return non-nil when LBOX declares an active click handler."
  (let* ((node (egaf-lbox-node lbox))
         (props (egaf-node-props node)))
    (and (not (plist-get props :disabled))
         (or (functionp (plist-get props :on-click))
             (functionp (plist-get props :on-click-capture))))))

(defun egaf--lbox-ident-pair (lbox)
  "Return `(ID . KEY)' identity token for LBOX."
  (cons (egaf-lbox-id lbox) (egaf-lbox-key lbox)))

(defun egaf--find-lca-click-chain (chain press-targets)
  "Return tail of CHAIN starting at deepest clickable LCA in PRESS-TARGETS."
  (let ((found nil)
        (tail chain))
    (while (and tail (null found))
      (let* ((lb (car tail))
             (id (egaf-lbox-id lb))
             (key (egaf-lbox-key lb)))
        (when (and (egaf--clickable-p lb)
                   (cl-some (lambda (pt)
                              (or (and id (car pt) (equal id (car pt)))
                                  (and key (cdr pt) (equal key (cdr pt)))))
                            press-targets))
          (setq found tail)))
      (setq tail (cdr tail)))
    found))

(defun egaf--lbox-has-pseudo-p (lbox kind)
  "Return non-nil when LBOX declares visual pseudo-styles for KIND.
KIND is `hover' or `active'."
  (when lbox
    (let ((props (egaf-node-props (egaf-lbox-node lbox))))
      (if (eq kind 'active)
          (or (plist-get props :active) (plist-get props :active-style))
        (or (plist-get props :hover) (plist-get props :hover-style))))))

(defun egaf--handle-pointer-down (app ev)
  "Handle `pointer-down' EV for `:active', editable caret, and right-click."
  (when (egaf-live-p app)
    (if (or (and (fboundp 'egaf-popup-dismiss-outside)
                 (egaf-popup-dismiss-outside app ev))
            (run-hook-with-args-until-success 'egaf-outside-click-functions app ev))
        (setf (egaf-app-active-key app) nil
              (egaf-app-drag-editable app) nil
              (egaf-app-press-target-key app) 'egaf--popup-dismissed
              (egaf-app-press-click-targets app) nil)
      (let ((buf (egaf-app-buffer app)))
        (when (buffer-live-p buf)
          (when-let* ((win (let ((aw (egaf-app-window app)))
                             (if (and (window-live-p aw) (eq (window-buffer aw) buf))
                                 aw
                               (get-buffer-window buf (selected-frame))))))
            (unless (eq win (selected-window))
              (select-window win)))
          (with-current-buffer buf
            (when (and (bound-and-true-p isearch-mode)
                       (fboundp 'isearch-done))
              (ignore-errors (isearch-done))
              (when (and (not noninteractive)
                         (current-message)
                         (not (active-minibuffer-window)))
                (let ((message-log-max nil))
                  (message nil))))
            (egaf--sync-scroll-coords app)
            (egaf--clear-tooltip app t)
            (let* ((x (float (or (plist-get ev :x) -1.0)))
                   (y (float (or (plist-get ev :y) -1.0)))
                   (btn (or (plist-get ev :button) 'left))
                   (chain (egaf--hit-chain (egaf-app-lbox app) x y)))
              (setf (egaf-app-last-pointer-x app) x
                    (egaf-app-last-pointer-y app) y)
              (if (eq btn 'right)
                  (egaf--dispatch-chain app chain 'context-menu nil :on-context-menu ev t)
                (let* ((ed-lb (cl-find-if
                               (lambda (lb)
                                 (and (eq (egaf-node-type (egaf-lbox-node lb)) 'editable)
                                      (not (plist-get (egaf-node-props (egaf-lbox-node lb)) :disabled))))
                               chain))
                       (target (cl-find-if #'egaf--interactive-p chain))
                       (click-targets (mapcar #'egaf--lbox-ident-pair
                                              (cl-remove-if-not #'egaf--clickable-p chain))))
                  (let ((old-vis (egaf-app-focus-visible app))
                        (old-fid (egaf-app-focused-id app))
                        (old-act (egaf-app-active-key app))
                        (new-act (and target (egaf-lbox-key target))))
                    (setf (egaf-app-focus-visible app) nil
                          (egaf-app-press-down-x app) x
                          (egaf-app-press-down-y app) y
                          (egaf-app-drag-text-anchor app) nil
                          (egaf-app-press-target-key app) new-act
                          (egaf-app-press-click-targets app) click-targets)
                    (if ed-lb
                        (let* ((ident (egaf--editable-ident ed-lb))
                               (entry (gethash ident (egaf-app-editable-map app))))
                          (when (fboundp 'egaf--dom-exit-text-state)
                            (egaf--dom-exit-text-state app))
                          (setf (egaf-app-focused-id app) ident
                                (egaf-app-drag-editable app) ident)
                          (when entry
                            (let ((idx (egaf--editable-xy-to-index entry x y (egaf-app-style app))))
                              (egaf--editable-store-entry
                               app (append (list :caret idx :mark idx :focused t) entry))))
                          (egaf--sync-emulation-keymaps app)
                          (egaf--notify-focus-change app old-fid ident))
                      (setf (egaf-app-drag-editable app) nil)
                      (when (egaf--focused-editable-entry app)
                        (setf (egaf-app-focused-id app) nil)
                        (egaf--sync-emulation-keymaps app)
                        (egaf--notify-focus-change app old-fid nil))
                      (when (fboundp 'egaf--dom-place-point-at-xy)
                        (egaf--dom-place-point-at-xy
                         app x y (or (bound-and-true-p egaf-edit-mode)
                                     (and (null click-targets)
                                          (not (cl-some #'egaf--pointer-control-p chain)))))))
                    (setf (egaf-app-active-key app) new-act)
                    (cond
                     ((or old-vis ed-lb
                          (not (equal old-fid (egaf-app-focused-id app))))
                      (egaf--recommit-scene app))
                     ((and (not (equal old-act new-act))
                           (or (egaf--lbox-has-pseudo-p target 'active)
                               (and old-act
                                    (egaf--lbox-has-pseudo-p
                                     (egaf--find-lbox-by-key (egaf-app-lbox app) old-act)
                                     'active))))
                      (egaf--schedule-recommit app))))
                  (egaf--dispatch-chain app chain 'pointer-down nil :on-pointer-down ev nil))))))))))

(defun egaf--handle-pointer-up (app ev)
  "Release `:active' press visual on `pointer-up' EV."
  (when (egaf-live-p app)
    (unless (eq (egaf-app-press-target-key app) 'egaf--popup-dismissed)
      (let ((buf (egaf-app-buffer app)))
        (when (buffer-live-p buf)
          (with-current-buffer buf
            (egaf--sync-scroll-coords app)
            (when-let* ((old-act (egaf-app-active-key app)))
              (setf (egaf-app-active-key app) nil)
              (when (egaf--lbox-has-pseudo-p
                     (egaf--find-lbox-by-key (egaf-app-lbox app) old-act)
                     'active)
                (egaf--schedule-recommit app)))
            (let* ((x (float (or (plist-get ev :x) -1.0)))
                   (y (float (or (plist-get ev :y) -1.0)))
                   (chain (egaf--hit-chain (egaf-app-lbox app) x y)))
              (egaf--dispatch-chain app chain 'pointer-up nil :on-pointer-up ev nil))))))))

(defun egaf--handle-click (app ev)
  "Route native click EV through Capture -> Target -> Bubble hit chain."
  (when (egaf-live-p app)
    (if (eq (egaf-app-press-target-key app) 'egaf--popup-dismissed)
        (setf (egaf-app-drag-editable app) nil
              (egaf-app-press-target-key app) nil
              (egaf-app-press-click-targets app) nil)
      (let ((buf (egaf-app-buffer app)))
      (when (buffer-live-p buf)
        (unless (and egaf--active-peer (egaf--peer-view-external egaf--active-peer))
          (when-let* ((win (let ((aw (egaf-app-window app)))
                             (if (and (window-live-p aw) (eq (window-buffer aw) buf))
                                 aw
                               (get-buffer-window buf (selected-frame))))))
            (unless (eq win (selected-window))
              (select-window win))))
        (with-current-buffer buf
          (egaf--sync-scroll-coords app)
          (let* ((x (float (or (plist-get ev :x) -1.0)))
                 (y (float (or (plist-get ev :y) -1.0)))
                 (btn (or (plist-get ev :button) 'left))
                 (pkey (egaf-app-press-target-key app))
                 (pclicks (egaf-app-press-click-targets app))
                 (chain (egaf--hit-chain (egaf-app-lbox app) x y)))
            (setf (egaf-app-drag-editable app) nil
                  (egaf-app-press-target-key app) nil
                  (egaf-app-press-click-targets app) nil
                  (egaf-app-last-pointer-x app) x
                  (egaf-app-last-pointer-y app) y)
            (let ((was-vis (egaf-app-focus-visible app))
                  (foc (cl-find-if
                        (lambda (lb)
                          (let ((n (egaf-lbox-node lb)))
                            (and (not (plist-get (egaf-node-props n) :disabled))
                                 (or (plist-get (egaf-node-props n) :focusable)
                                     (eq (egaf-node-type n) 'editable)))))
                        chain)))
              (setf (egaf-app-focus-visible app) nil
                    (egaf-app-active-key app) nil)
              (when foc
                (setf (egaf-app-focused-id app)
                      (or (egaf-lbox-id foc) (egaf-lbox-key foc))))
              (egaf--sync-emulation-keymaps app)
              (when was-vis
                (egaf--recommit-scene app)))
            ;; W3C LCA click semantics: when `pointer-down' landed on a clickable
            ;; control, dispatch only at the deepest clickable ancestor shared
            ;; with release (prevents modal-backdrop misfires while tolerating
            ;; micro-drifts across child icons/padding inside the same button).
            (unless (eq btn 'right)
              (let ((eff-chain
                     (cond
                      (pclicks
                       (when-let* ((lca (egaf--find-lca-click-chain chain pclicks)))
                         (let* ((deep-down (car pclicks))
                                (deep-match
                                 (cl-some
                                  (lambda (lb)
                                    (or (and (car deep-down) (equal (egaf-lbox-id lb) (car deep-down)))
                                        (and (cdr deep-down) (equal (egaf-lbox-key lb) (cdr deep-down)))))
                                  chain)))
                           (if deep-match chain lca))))
                      ((or (null pkey)
                           (cl-some (lambda (lb) (equal (egaf-lbox-key lb) pkey)) chain))
                       chain)
                      (t nil))))
                (when eff-chain
                  (egaf--dispatch-chain app eff-chain 'click :on-click-capture :on-click ev nil)))))))))))

(defun egaf--handle-double-click (app ev)
  "Route native double-click EV (and select-all inside `egaf-editable')."
  (when (egaf-live-p app)
    (let ((buf (egaf-app-buffer app)))
      (when (buffer-live-p buf)
        (with-current-buffer buf
          (egaf--sync-scroll-coords app)
          (let* ((x (float (or (plist-get ev :x) -1.0)))
                 (y (float (or (plist-get ev :y) -1.0)))
                 (chain (egaf--hit-chain (egaf-app-lbox app) x y)))
            (when (cl-some (lambda (lb) (eq (egaf-node-type (egaf-lbox-node lb)) 'editable))
                           chain)
              (egaf--editable-handle-action app 'select-all))
            (egaf--dispatch-chain app chain 'double-click nil :on-double-click ev t)))))))

(defun egaf--handle-hover (app ev)
  "Route native hover/leave EV, maintaining full CSS-like hover ancestor chain."
  (when (egaf-live-p app)
    (let ((buf (egaf-app-buffer app)))
      (when (buffer-live-p buf)
        (with-current-buffer buf
          (egaf--sync-scroll-coords app)
          (let* ((ty (plist-get ev :type))
                 (leave-p (eq ty 'hover-leave))
                 (x (unless leave-p (float (or (plist-get ev :x) -1.0))))
                 (y (unless leave-p (float (or (plist-get ev :y) -1.0))))
                 (chain (unless leave-p
                          (egaf--hit-chain (egaf-app-lbox app) x y)))
                 (deepest (car chain))
                 (inter-chain (cl-remove-if-not #'egaf--interactive-p chain))
                 (target (car inter-chain))
                 (new-keys (mapcar #'egaf-lbox-key inter-chain))
                 (old-keys (egaf-app-hovered-keys app))
                 (new-key (car new-keys))
                 (new-id (and target (egaf-lbox-id target)))
                 (cur (if leave-p
                          'default
                        (if-let* ((dlb (egaf-app-drag-lbox app)))
                            (egaf--cursor-for-lbox dlb)
                          (egaf--cursor-for-chain chain))))
                 (insp-changed (and (egaf-app-inspector-enabled app)
                                    (not (eq deepest (egaf-app-hovered-lbox app))))))
            (setf (egaf-app-last-pointer-x app) x
                  (egaf-app-last-pointer-y app) y
                  (egaf-app-hovered-lbox app) deepest)
            (when leave-p
              (setf (egaf-app-active-key app) nil
                    (egaf-app-press-target-key app) nil
                    (egaf-app-press-click-targets app) nil))
            (unless (eq cur (egaf-app-last-cursor app))
              (setf (egaf-app-last-cursor app) cur)
              (egfx-set-cursor (egaf-app-canvas app) cur))
            (if (not (equal new-keys old-keys))
                (let ((sc (list nil))
                      (need-recommit insp-changed)
                      (changed-hover-lbs nil)
                      (flush-before (egaf--scene-flush-count (egaf-app-scene app))))
                  (setf (egaf-app-hovered-keys app) new-keys
                        (egaf-app-hovered-key app) new-key
                        (egaf-app-hovered-id app) new-id)
                  ;; Fire `hover-leave' only for ancestors truly exited.
                  (dolist (ok old-keys)
                    (unless (member ok new-keys)
                      (when-let* ((olb (egaf--find-lbox-by-key (egaf-app-lbox app) ok)))
                        (when (egaf--lbox-has-pseudo-p olb 'hover)
                          (setq need-recommit t)
                          (cl-pushnew olb changed-hover-lbs :test #'eq))
                        (when-let* ((cb (plist-get (egaf-node-props (egaf-lbox-node olb)) :on-hover)))
                          (funcall cb (egaf--make-pointer-event app 'hover-leave olb ev sc))))))
                  ;; Fire `hover-enter' only for newly entered ancestors.
                  (dolist (nlb inter-chain)
                    (unless (member (egaf-lbox-key nlb) old-keys)
                      (when (egaf--lbox-has-pseudo-p nlb 'hover)
                        (setq need-recommit t)
                        (cl-pushnew nlb changed-hover-lbs :test #'eq))
                      (when-let* ((cb (plist-get (egaf-node-props (egaf-lbox-node nlb)) :on-hover)))
                        (funcall cb (egaf--make-pointer-event app 'hover-enter nlb ev sc)))))
                  (egaf--schedule-tooltip app chain)
                  (when (and need-recommit
                             (= flush-before (egaf--scene-flush-count (egaf-app-scene app))))
                    (unless (and (not insp-changed)
                                 (not (egaf-app-inspector-enabled app))
                                 changed-hover-lbs
                                 (egaf--scene-patch-hover
                                  (egaf-app-scene app)
                                  (egaf-app-canvas app)
                                  (nreverse changed-hover-lbs)
                                  (egaf--scene-state-for app)))
                      (egaf--schedule-recommit app))))
              (when leave-p
                (egaf--clear-tooltip app t))
              (when insp-changed
                (egaf--schedule-recommit app)))
            (when-let* ((move-lb (and (not leave-p)
                                      (cl-find-if
                                       (lambda (lb)
                                         (functionp (plist-get (egaf-node-props (egaf-lbox-node lb))
                                                               :on-pointer-move)))
                                       chain)))
                        (mcb (plist-get (egaf-node-props (egaf-lbox-node move-lb))
                                        :on-pointer-move)))
              (funcall mcb (egaf--make-pointer-event app 'pointer-move move-lb ev (list nil))))))))))

(defun egaf--handle-drag (app ev)
  "Route native pointer drag EV (Pointer Capture + `egaf-editable' selection).
When a small pointer drag occurs on a non-draggable button (`:on-drag' absent),
releasing over the pressed target still dispatches a clean `click' instead of
silently dropping the user's click."
  (when (egaf-live-p app)
    (if (eq (egaf-app-press-target-key app) 'egaf--popup-dismissed)
        (when (eq (plist-get ev :type) 'drag-end)
          (setf (egaf-app-press-target-key app) nil
                (egaf-app-press-click-targets app) nil))
      (let ((buf (egaf-app-buffer app)))
      (when (buffer-live-p buf)
        (with-current-buffer buf
          (egaf--sync-scroll-coords app)
          (let* ((ty (plist-get ev :type))
                 (x (float (or (plist-get ev :x) 0.0)))
                 (y (float (or (plist-get ev :y) 0.0)))
                 (sc (list nil)))
            ;; Handle mouse drag selection inside active `egaf-editable'
            (if-let* ((ed-id (egaf-app-drag-editable app))
                      (entry (gethash ed-id (egaf-app-editable-map app))))
                (progn
                  (let ((idx (egaf--editable-xy-to-index entry x y (egaf-app-style app))))
                    (egaf--editable-store-entry
                     app (append (list :caret idx) entry))
                    (egaf--recommit-scene app))
                  (when (eq ty 'drag-end)
                    (setf (egaf-app-drag-editable app) nil
                          (egaf-app-press-target-key app) nil)))
              (pcase ty
                ('drag-start
                 (egaf--clear-tooltip app t t)
                 (let* ((chain (egaf--hit-chain (egaf-app-lbox app) x y))
                        (target (cl-find-if
                                 (lambda (lb)
                                   (functionp (plist-get (egaf-node-props (egaf-lbox-node lb)) :on-drag)))
                                 chain)))
                   (setf (egaf-app-drag-lbox app) target
                         (egaf-app-drag-start-x app) x
                         (egaf-app-drag-start-y app) y)
                   (when target
                     (setf (egaf-app-active-key app) (egaf-lbox-key target))
                     (let ((dcur (egaf--cursor-for-lbox target)))
                       (unless (eq dcur (egaf-app-last-cursor app))
                         (setf (egaf-app-last-cursor app) dcur)
                         (egfx-set-cursor (egaf-app-canvas app) dcur)))
                     (let ((cb (plist-get (egaf-node-props (egaf-lbox-node target)) :on-drag)))
                       (funcall cb (append (egaf--make-pointer-event app 'drag-start target ev sc)
                                           (list :phase 'start :dx 0.0 :dy 0.0)))))))
                ((or 'drag-move 'drag-end)
                 (let ((target (egaf-app-drag-lbox app))
                       (ptk (egaf-app-press-target-key app))
                       (pclicks (egaf-app-press-click-targets app))
                       (t-anchor (egaf-app-drag-text-anchor app)))
                   (when (and (null target)
                              (null t-anchor)
                              (fboundp 'egaf--dom-xy-to-pos))
                     (let ((dx (- x (egaf-app-press-down-x app)))
                           (dy (- y (egaf-app-press-down-y app)))
                           (thresh-sq (if (or pclicks ptk) 256.0 36.0)))
                       (when (>= (+ (* dx dx) (* dy dy)) thresh-sq)
                         (when-let* ((apos (egaf--dom-xy-to-pos
                                            app
                                            (egaf-app-press-down-x app)
                                            (egaf-app-press-down-y app)
                                            24.0)))
                           (setq t-anchor apos
                                 ptk nil
                                 pclicks nil)
                           (setf (egaf-app-drag-text-anchor app) apos
                                 (egaf-app-active-key app) nil
                                 (egaf-app-press-target-key app) nil
                                 (egaf-app-press-click-targets app) nil)
                           (egaf--recommit-scene app)))))
                   (when (eq ty 'drag-end)
                     (setf (egaf-app-drag-lbox app) nil
                           (egaf-app-drag-text-anchor app) nil
                           (egaf-app-active-key app) nil
                           (egaf-app-press-target-key app) nil
                           (egaf-app-press-click-targets app) nil)
                     (let ((cur (egaf--cursor-for-chain
                                 (egaf--hit-chain (egaf-app-lbox app) x y))))
                       (unless (eq cur (egaf-app-last-cursor app))
                         (setf (egaf-app-last-cursor app) cur)
                         (egfx-set-cursor (egaf-app-canvas app) cur))))
                   (cond
                    (target
                     (let ((cb (plist-get (egaf-node-props (egaf-lbox-node target)) :on-drag)))
                       (when (functionp cb)
                         (funcall cb (append (egaf--make-pointer-event app ty target ev sc)
                                             (list :phase (if (eq ty 'drag-end) 'end 'move)
                                                   :dx (- x (egaf-app-drag-start-x app))
                                                   :dy (- y (egaf-app-drag-start-y app))))))))
                    ((and (integerp t-anchor) (fboundp 'egaf--dom-drag-select-to-xy))
                     (egaf--dom-drag-select-to-xy app t-anchor x y))
                    ;; Non-draggable control: convert accidental micro-drag release
                    ;; over the same clickable target back into a reliable click.
                    ((and (eq ty 'drag-end) (or pclicks ptk))
                     (let* ((chain (egaf--hit-chain (egaf-app-lbox app) x y))
                            (match (if pclicks
                                       (egaf--find-lca-click-chain chain pclicks)
                                     (cl-some (lambda (lb) (equal (egaf-lbox-key lb) ptk)) chain))))
                       (when match
                         (let ((clks (or (plist-get ev :clicks) 1)))
                           (setf (egaf-app-press-click-targets app) pclicks
                                 (egaf-app-press-target-key app) ptk)
                           (egaf--handle-click
                            app (append (list :type 'click :clicks clks) ev))
                           (when (>= clks 2)
                             (egaf--handle-double-click
                              app (append (list :type 'double-click :clicks clks) ev)))))))))))))))))))

(defconst egaf--wheel-latch-timeout 0.5
  "Maximum idle gap in seconds before a phased wheel gesture latch expires.")

(defun egaf--scroll-id-of (sc-lb)
  "Return canonical scroll identifier for `scroll' layout box SC-LB."
  (let* ((node (egaf-lbox-node sc-lb))
         (props (egaf-node-props node)))
    (or (plist-get props :scroll-id)
        (egaf-node-key node)
        (egaf-lbox-id sc-lb)
        (egaf-lbox-key sc-lb))))

(defun egaf--bounded-wheel-chain (chain)
  "Return prefix of hit CHAIN up to the first `:overscroll' containment boundary.
Stops propagation past any node (including hoisted `egaf-portal' overlay
layers) whose `:overscroll' is `contain' or `none'."
  (let ((out nil)
        (stop nil))
    (while (and chain (not stop))
      (let* ((lb (car chain))
             (props (egaf-node-props (egaf-lbox-node lb)))
             (ov (plist-get props :overscroll)))
        (push lb out)
        (when (memq ov '(contain none))
          (setq stop t)))
      (setq chain (cdr chain)))
    (nreverse out)))

(defun egaf--resolve-wheel-target (lbox x y step-x step-y)
  "Resolve spatial wheel target at `(X, Y)' on LBOX for `(STEP-X, STEP-Y)'.
Walks strictly along the bounded ancestor hit chain directly under `(X, Y)';
never falls back to sibling or off-pointer scroll containers."
  (let ((bounded (egaf--bounded-wheel-chain (egaf--hit-chain lbox x y)))
        (custom-lb nil)
        (hx-lb nil)
        (hy-lb nil))
    (dolist (lb bounded)
      (unless custom-lb
        (let* ((node (egaf-lbox-node lb))
               (props (egaf-node-props node)))
          (cond
           ((and (null hx-lb) (null hy-lb)
                 (not (plist-get props :disabled))
                 (functionp (plist-get props :on-wheel)))
            (setq custom-lb lb))
           ((eq (egaf-node-type node) 'scroll)
            (let ((can-x (> (float (or (egaf-lbox-max-scroll-x lb) 0.0)) 0.5))
                  (can-y (> (float (or (egaf-lbox-max-scroll-y lb) 0.0)) 0.5)))
              (when (and (null hx-lb) (/= step-x 0.0) can-x)
                (setq hx-lb lb))
              (when (and (null hy-lb) (/= step-y 0.0) can-y)
                (setq hy-lb lb))))))))
    (cond
     (custom-lb
      (list :kind 'custom
            :id (egaf-lbox-id custom-lb)
            :key (egaf-lbox-key custom-lb)
            :lbox custom-lb))
     ((or hx-lb hy-lb)
      (when (and hx-lb hy-lb (not (eq hx-lb hy-lb)))
        (if (>= (abs step-x) (abs step-y))
            (setq hy-lb nil)
          (setq hx-lb nil)))
      (let* ((sc-lb (or hx-lb hy-lb))
             (can-x (> (float (or (egaf-lbox-max-scroll-x sc-lb) 0.0)) 0.5))
             (can-y (> (float (or (egaf-lbox-max-scroll-y sc-lb) 0.0)) 0.5))
             (axes (cond ((and can-x can-y) 'both)
                         (can-x 'x)
                         (t 'y))))
        (list :kind 'scroll
              :sid (egaf--scroll-id-of sc-lb)
              :axes axes
              :lbox sc-lb)))
     (t
      '(:kind none)))))

(defvar egaf--scroll-edge-clamp-table (make-hash-table :test #'equal)
  "Timestamp table gating mid-swipe trackpad clamp in `:scroll-wrap' `'edge' mode.")

(defun egaf--dispatch-wheel-target (app target lbox-root ev dx dy step-x step-y precise)
  "Apply wheel deltas `(DX, DY, STEP-X, STEP-Y)' to resolved TARGET on APP."
  (let ((root (egaf-app-lbox app)))
    (pcase (plist-get target :kind)
      ('custom
       (let* ((cached-lb (and (eq lbox-root root) (plist-get target :lbox)))
              (tid (plist-get target :id))
              (tkey (plist-get target :key))
              (target-lb (or (and (egaf-lbox-p cached-lb) cached-lb)
                             (and tid (egaf-lbox-find root tid))
                             (and tkey (egaf--find-lbox-by-key root tkey))))
              (cb (and target-lb
                       (plist-get (egaf-node-props (egaf-lbox-node target-lb))
                                  :on-wheel))))
         (when (functionp cb)
           (funcall cb (append (egaf--make-pointer-event app 'wheel target-lb ev (list nil))
                               (list :dx dx :dy dy
                                     :code (plist-get ev :code)
                                     :precise precise
                                     :phase (plist-get ev :phase)
                                     :momentum (and (plist-get ev :momentum) t)))))))
      ('scroll
       (let* ((sid (plist-get target :sid))
              (cached-lb (and (eq lbox-root root) (plist-get target :lbox)))
              (sc (egaf-app-scene app))
              (sg-info (and sc (gethash sid (egaf--scene-scroll-groups sc))))
              (sc-lb (or (and (egaf-lbox-p cached-lb) cached-lb)
                         (and sg-info (plist-get sg-info :lbox))
                         (egaf--find-scroll-lbox root sid))))
         (when (egaf-lbox-p sc-lb)
           (let* ((axes (plist-get target :axes))
                  (sprops (egaf-node-props (egaf-lbox-node sc-lb)))
                  (wrap-mode (plist-get sprops :scroll-wrap))
                  (max-sy (float (or (egaf-lbox-max-scroll-y sc-lb) 0.0)))
                  (phase (plist-get ev :phase))
                  (momentum (and (plist-get ev :momentum) t))
                  (clamp-key (cons (egaf-app-name app) sid))
                  (cur-sx (float (or (egaf-lbox-scroll-x sc-lb) 0.0)))
                  (cur-sy (float (or (egaf-lbox-scroll-y sc-lb) 0.0)))
                  (eff-sx (if (memq axes '(both x)) (+ cur-sx step-x) cur-sx))
                  (eff-sy
                   (if (not (memq axes '(both y)))
                       cur-sy
                     (when (and (not momentum) (memq phase '(begin began end ended)))
                       (remhash clamp-key egaf--scroll-edge-clamp-table))
                     (if (and (eq wrap-mode 'edge) (> max-sy 0.5) (/= step-y 0.0))
                         (let* ((now (float-time))
                                (clamp-ts (gethash clamp-key egaf--scroll-edge-clamp-table))
                                (swipe-locked
                                 (or momentum
                                     (and precise
                                          (eq phase 'changed)
                                          clamp-ts
                                          (< (- now clamp-ts) 0.25)))))
                           (cond
                            ((and (< step-y 0.0) (<= cur-sy 0.5))
                             (if swipe-locked
                                 0.0
                               (puthash clamp-key now egaf--scroll-edge-clamp-table)
                               max-sy))
                            ((and (> step-y 0.0) (>= cur-sy (- max-sy 0.5)))
                             (if swipe-locked
                                 max-sy
                               (puthash clamp-key now egaf--scroll-edge-clamp-table)
                               0.0))
                            (t
                             (let ((ny (+ cur-sy step-y)))
                               (when (or (<= ny 0.0) (>= ny max-sy))
                                 (puthash clamp-key now egaf--scroll-edge-clamp-table))
                               (max 0.0 (min max-sy ny))))))
                       (+ cur-sy step-y)))))
             (egaf-scroll-to-2d app sid eff-sx eff-sy nil sc-lb))))))))

(defun egaf--handle-wheel (app ev)
  "Route 2D wheel EV strictly along pointer hit chain with gesture latching."
  (when (egaf-live-p app)
    (if (and (fboundp 'egaf--popup-blocks-wheel-p)
             (egaf--popup-blocks-wheel-p app))
        (setf (egaf-app-wheel-latch app) nil)
      (let ((buf (egaf-app-buffer app)))
        (when (buffer-live-p buf)
          (with-current-buffer buf
            (egaf--sync-scroll-coords app)
            (egaf--clear-tooltip app t t)
            (let* ((ev-x (plist-get ev :x))
                   (ev-y (plist-get ev :y))
                   (lx (egaf-app-last-pointer-x app))
                   (ly (egaf-app-last-pointer-y app))
                   (x (float (or ev-x
                                 (and (numberp lx) (>= lx 0.0) lx)
                                 (* 0.5 (egaf-app-width app)))))
                   (y (float (or ev-y
                                 (and (numberp ly) (>= ly 0.0) ly)
                                 (* 0.5 (egaf-app-height app)))))
                   (raw-dx (float (or (plist-get ev :dx) 0.0)))
                   (raw-dy (float (or (plist-get ev :dy) 0.0)))
                   (mods (plist-get ev :modifiers))
                   (precise (eq (plist-get ev :code) 1))
                   (phase (plist-get ev :phase))
                   (momentum (and (plist-get ev :momentum) t))
                   (dx (if (and (memq 'shift mods) (zerop raw-dx)) raw-dy raw-dx))
                   (dy (if (and (memq 'shift mods) (zerop raw-dx)) 0.0 raw-dy))
                   (step-x (if precise (- dx)
                             (* (- dx) (if (> (abs dx) 12.0) 1.0 36.0))))
                   (step-y (if precise (- dy)
                             (* (- dy) (if (> (abs dy) 12.0) 1.0 36.0))))
                   (has-delta (or (/= step-x 0.0) (/= step-y 0.0)))
                   (root (egaf-app-lbox app))
                   (pcount (egaf--lbox-portal-count root))
                   (now (float-time))
                   (latch (egaf-app-wheel-latch app)))
              (when (and (numberp ev-x) (numberp ev-y))
                (setf (egaf-app-last-pointer-x app) x
                      (egaf-app-last-pointer-y app) y))
              (when (and latch
                         (or (> (- now (float (or (plist-get latch :time) 0.0)))
                                egaf--wheel-latch-timeout)
                             (> pcount (or (plist-get latch :portal-count) 0))))
                (setq latch nil)
                (setf (egaf-app-wheel-latch app) nil))
              (cond
               ;; 1. Discrete mouse wheel (`:phase nil'): always hit-test live `(x, y)'.
               ((and (null phase) (not momentum))
                (setf (egaf-app-wheel-latch app) nil)
                (when has-delta
                  (let ((target (egaf--resolve-wheel-target root x y step-x step-y)))
                    (egaf--dispatch-wheel-target
                     app target root ev dx dy step-x step-y precise))))
               ;; 2. Inertial trackpad momentum: honor prior finger latch; drop foreign coasting.
               (momentum
                (when latch
                  (setq latch (plist-put latch :time now))
                  (when (and (null (plist-get latch :target)) has-delta)
                    (setq latch (plist-put
                                 (plist-put latch :lbox-root root)
                                 :target
                                 (egaf--resolve-wheel-target
                                  root
                                  (plist-get latch :origin-x)
                                  (plist-get latch :origin-y)
                                  step-x step-y))))
                  (when-let* ((target (and has-delta (plist-get latch :target))))
                    (egaf--dispatch-wheel-target
                     app target (plist-get latch :lbox-root)
                     ev dx dy step-x step-y precise))
                  (setf (egaf-app-wheel-latch app)
                        (if (eq phase 'end) nil latch))))
               ;; 3. Active physical trackpad gesture (`begin' / `changed' / `end').
               (t
                (when (or (eq phase 'begin)
                          (and (null latch) (not (eq phase 'end))))
                  (setq latch (list :origin-x x :origin-y y
                                    :time now
                                    :portal-count pcount
                                    :lbox-root root
                                    :target nil)))
                (when latch
                  (setq latch (plist-put latch :time now))
                  (when (and (null (plist-get latch :target)) has-delta)
                    (setq latch (plist-put
                                 (plist-put latch :lbox-root root)
                                 :target
                                 (egaf--resolve-wheel-target
                                  root
                                  (plist-get latch :origin-x)
                                  (plist-get latch :origin-y)
                                  step-x step-y))))
                  (setf (egaf-app-wheel-latch app) latch)
                  (when-let* ((target (and has-delta (plist-get latch :target))))
                    (egaf--dispatch-wheel-target
                     app target (plist-get latch :lbox-root)
                     ev dx dy step-x step-y precise))))))))))))

;;;; Minimal Skin-Agnostic Overlay Slot Host (Styled Overlays Live in `egaf-ui')

(defvar egaf-tooltip-render-function nil
  "Optional `(lambda (text rect style vw vh) -> egaf-node)' tooltip renderer.")

(cl-defun egaf-overlay-set (app slot node &key on-dismiss duration)
  "Mount declarative overlay NODE (or builder `(lambda (style vw vh))') in SLOT."
  (when (and app (egaf-app-p app))
    (let* ((cur (assq slot (egaf-app-overlays app)))
           (old-tm (and cur (plist-get (cdr cur) :timer))))
      (when (timerp old-tm)
        (ignore-errors (cancel-timer old-tm)))
      (let ((alist (assq-delete-all slot (copy-sequence (egaf-app-overlays app)))))
        (when node
          (let ((tm (when (and (numberp duration) (> duration 0))
                      (run-at-time duration nil
                                   (lambda ()
                                     (when (egaf-live-p app)
                                       (egaf-overlay-clear app slot)))))))
            (setq alist (append alist
                                (list (list slot :node node
                                            :on-dismiss on-dismiss
                                            :timer tm))))))
        (setf (egaf-app-overlays app) alist))
      (when (egaf-live-p app)
        (egaf--enqueue-app-commit app nil t))))
  node)

(defun egaf-overlay-clear (app &optional slot)
  "Clear active overlay SLOT (or all interactive overlay slots if nil) on APP."
  (when (and app (egaf-app-p app))
    (if slot
        (egaf-overlay-set app slot nil)
      (egaf--clear-tooltip app nil)
      (let ((changed nil))
        (dolist (entry (copy-sequence (egaf-app-overlays app)))
          (unless (eq (car entry) :toast)
            (setq changed t)
            (when-let* ((tm (plist-get (cdr entry) :timer)))
              (when (timerp tm) (ignore-errors (cancel-timer tm))))
            (setf (egaf-app-overlays app)
                  (assq-delete-all (car entry) (egaf-app-overlays app)))))
        (when (and changed (egaf-live-p app))
          (egaf--enqueue-app-commit app nil t))))))

(defun egaf-close-overlays (app)
  "Close any active popup, modal, or tooltip overlays on APP."
  (egaf-overlay-clear app nil))

(defvar egaf--app-hover-hints (make-hash-table :test #'eq :weakness 'key)
  "Weak per-app `(HAS-STATUSBAR . HINT-SIGNAL)' pair for non-occluding hints.")

(defvar egaf--echo-area-hint-active nil
  "Non-nil while EGAF currently owns the Emacs echo area for a hover hint.")

(defun egaf--app-hover-hint-cell (app)
  "Return `(HAS-STATUSBAR . HINT-SIGNAL)' cons cell for APP."
  (or (gethash app egaf--app-hover-hints)
      (puthash app (cons nil (egaf-signal nil)) egaf--app-hover-hints)))

(defun egaf--set-hover-hint (app txt)
  "Route hover hint TXT to APP's `egaf-ui-statusbar' or Emacs echo area."
  (when (egaf-app-p app)
    (let* ((cell (egaf--app-hover-hint-cell app))
           (has-sb (car cell))
           (sig (cdr cell))
           (clean (and egaf-tooltip-style
                       (stringp txt)
                       (let ((s (string-trim txt)))
                         (and (not (string-empty-p s)) s)))))
      (unless (equal (egaf-sig-peek sig) clean)
        (egaf-sig-set sig clean))
      (when (and (not has-sb)
                 (not noninteractive)
                 (null (active-minibuffer-window))
                 (not (minibufferp)))
        (cond
         (clean
          (setq egaf--echo-area-hint-active t)
          (let ((message-log-max nil))
            (message "%s" clean)))
         (egaf--echo-area-hint-active
          (setq egaf--echo-area-hint-active nil)
          (let ((message-log-max nil))
            (message nil))))))))

(defun egaf--lbox-icon-only-p (lb)
  "Return non-nil when LB has no readable text label (`<= 2' display columns)."
  (let ((acc nil))
    (cl-labels
        ((walk (cur)
           (when (egaf-lbox-p cur)
             (when-let* ((nd (egaf-lbox-node cur))
                         (props (egaf-node-props nd)))
               (when-let* ((tx (plist-get props :text)))
                 (when (stringp tx)
                   (let ((s (string-trim tx)))
                     (unless (string-empty-p s)
                       (push s acc))))))
             (dolist (ch (egaf-lbox-children cur))
               (walk ch)))))
      (walk lb))
    (<= (string-width (string-join (nreverse acc) "")) 2)))

(defun egaf--compact-micro-tooltip (txt)
  "Extract a crisp `<= 8'-character micro-label from tooltip TXT."
  (let* ((s0 (replace-regexp-in-string "[ \t\r\n]+" " " (string-trim (or txt ""))))
         (s1 (replace-regexp-in-string " ?[（(][^）)]*[）)]" "" s0))
         (seg (car (split-string s1 "\\(?:[·｜|：:—;；]\\| / \\)" t "[ \t]+")))
         (s2 (replace-regexp-in-string "\\`[+×✓▶■⚡✦✎📌←→↑↓⤢⬓◧ ]+" "" (or seg s1)))
         (clean (string-trim (if (string-empty-p s2) (or seg s0) s2))))
    (if (> (string-width clean) 16)
        (concat (truncate-string-to-width clean 14) "…")
      clean)))

(defun egaf--clear-tooltip (app &optional flush keep-hint)
  "Cancel pending tooltip timer and clear visible `:tooltip' slot on APP.
Unless KEEP-HINT is non-nil, also clears the active statusbar / echo hint."
  (unless keep-hint
    (egaf--set-hover-hint app nil))
  (when (timerp (egaf-app-tooltip-timer app))
    (cancel-timer (egaf-app-tooltip-timer app))
    (setf (egaf-app-tooltip-timer app) nil))
  (setf (egaf-app-tooltip-target-key app) nil)
  (when (assq :tooltip (egaf-app-overlays app))
    (setf (egaf-app-overlays app)
          (assq-delete-all :tooltip (copy-sequence (egaf-app-overlays app))))
    (when (and flush (egaf-live-p app))
      (egaf--enqueue-app-commit app nil t))))

(defun egaf--schedule-tooltip (app chain)
  "Route `:tooltip' from CHAIN to statusbar/echo and optional micro-pill."
  (let* ((tip-lb (and egaf-tooltip-style
                      (cl-find-if
                       (lambda (lb)
                         (let ((tp (plist-get (egaf-node-props (egaf-lbox-node lb)) :tooltip)))
                           (and (stringp tp) (not (string-empty-p tp)))))
                       chain)))
         (tkey (and tip-lb (egaf-lbox-key tip-lb)))
         (full-txt (and tip-lb (plist-get (egaf-node-props (egaf-lbox-node tip-lb)) :tooltip))))
    (cond
     ((null tip-lb)
      (egaf--clear-tooltip app t))
     ((not (equal tkey (egaf-app-tooltip-target-key app)))
      (egaf--clear-tooltip app t t)
      (egaf--set-hover-hint app full-txt)
      (setf (egaf-app-tooltip-target-key app) tkey)
      (let* ((float-all (eq egaf-tooltip-style 'floating))
             (icon-micro (and (eq egaf-tooltip-style 'echo)
                              (egaf--lbox-icon-only-p tip-lb)))
             (pill-txt (cond (float-all full-txt)
                             (icon-micro (egaf--compact-micro-tooltip full-txt))
                             (t nil))))
        (when (and pill-txt (not (string-empty-p pill-txt)))
          (setf (egaf-app-tooltip-timer app)
                (run-at-time
                 (if icon-micro 0.58 0.48) nil
                 (lambda ()
                   (setf (egaf-app-tooltip-timer app) nil)
                   (when (and (egaf-live-p app)
                              (equal tkey (egaf-app-tooltip-target-key app))
                              (null (assq :popup (egaf-app-overlays app))))
                     (when-let* ((cur-lb (egaf--find-lbox-by-key (egaf-app-lbox app) tkey)))
                       (let ((rect (list (egaf-lbox-abs-x cur-lb)
                                         (egaf-lbox-abs-y cur-lb)
                                         (egaf-lbox-w cur-lb)
                                         (egaf-lbox-h cur-lb))))
                         (egaf-overlay-set
                          app :tooltip
                          (lambda (style vw vh)
                            (if (functionp egaf-tooltip-render-function)
                                (funcall egaf-tooltip-render-function pill-txt rect style vw vh)
                              (egaf-portal :key "egaf-rt-tooltip"
                                           :x (nth 0 rect) :y (+ (nth 1 rect) (nth 3 rect) 6.0)
                                           :z 260 :pointer-events 'none
                                (egaf-text pill-txt :size 11.0))))
                          :duration 2.2)))))))))))))

(defun egaf--build-runtime-overlay-nodes (app style vw vh)
  "Evaluate active overlay slot entries on APP into concrete `egaf-node's.
Memoizes functional overlay nodes by `(STYLE VW VH)' so active toasts and
dialogs reuse their exact `eq' vnode across frames."
  (let ((nodes nil)
        (sig (list style vw vh)))
    (dolist (entry (egaf-app-overlays app))
      (let* ((spec (cdr entry))
             (n-or-fn (plist-get spec :node))
             (built (cond
                     ((not (functionp n-or-fn)) n-or-fn)
                     ((and (equal (plist-get spec :cached-sig) sig)
                           (egaf-node-p (plist-get spec :cached-node)))
                      (plist-get spec :cached-node))
                     (t
                      (let ((res (funcall n-or-fn style vw vh)))
                        (when (egaf-node-p res)
                          (setcdr entry
                                  (plist-put
                                   (plist-put spec :cached-sig sig)
                                   :cached-node res)))
                        res)))))
        (when (egaf-node-p built)
          (push built nodes))))
    (nreverse nodes)))

(defun egaf-dismiss-or-escape (&optional app)
  "Dismiss topmost active overlay, portal, or focused input on APP (`ESC')."
  (interactive)
  (when-let* ((a (or app (egaf-buffer-app))))
    (let* ((ovs (egaf-app-overlays a))
           (popup (assq :popup ovs))
           (modal (or (assq :confirm ovs) (assq :modal ovs)))
           (portal-dismiss
            (and (egaf-app-lbox a)
                 (let ((fn nil))
                   (dolist (ch (egaf-lbox-children (egaf-app-lbox a)))
                     (when (and (stringp (egaf-lbox-key ch))
                                (string-suffix-p ":layer" (egaf-lbox-key ch)))
                       (when-let* ((bd (car (egaf-lbox-children ch)))
                                   ((and (stringp (egaf-lbox-key bd))
                                         (string-suffix-p ":bd" (egaf-lbox-key bd))))
                                   (cb (plist-get (egaf-node-props (egaf-lbox-node bd))
                                                  :on-click)))
                         (setq fn cb))))
                   fn))))
      (cond
       (popup
        (let ((cb (plist-get (cdr popup) :on-dismiss)))
          (egaf-overlay-clear a :popup)
          (when (functionp cb) (funcall cb)))
        t)
       (modal
        (let ((cb (plist-get (cdr modal) :on-dismiss)))
          (egaf-overlay-clear a (car modal))
          (when (functionp cb) (funcall cb)))
        t)
       ((egaf--focused-editable-entry a)
        (egaf-focus a nil)
        t)
       ((and (fboundp 'egaf--dom-dismiss-visuals)
             (egaf--dom-dismiss-visuals a))
        t)
       ((functionp portal-dismiss)
        (egaf--call-event-cb portal-dismiss nil)
        t)
       ((assq :tooltip ovs)
        (egaf--clear-tooltip a t)
        t)
       ((functionp (egaf-app-on-escape a))
        (not (null (funcall (egaf-app-on-escape a) a))))
       (t nil)))))

(defun egaf--sync-focus-trap (app lbox)
  "Update focus order, modal focus-trap lifecycle, and prune dead focus on APP."
  (let* ((trap (egaf--find-top-focus-trap lbox))
         (was-trap (egaf-app-focus-trap-active app))
         (foc-acc (list nil)))
    (egaf--collect-focusable (or trap lbox) foc-acc)
    (let ((order (nreverse (car foc-acc))))
      (setf (egaf-app-focus-order app) order
            (egaf-app-focus-trap-active app) (and trap t))
      (cond
       ((and trap (not was-trap))
        (let ((cur (egaf-app-focused-id app)))
          (setf (egaf-app-pre-trap-focus app)
                (and cur (not (member cur order)) cur))
          (when (and order (not (member cur order)))
            (let ((first-ed (cl-find-if
                             (lambda (fid)
                               (gethash fid (egaf-app-editable-map app)))
                             order)))
              (setf (egaf-app-focused-id app) (or first-ed (car order))
                    (egaf-app-focus-visible app) nil)))))
       ((and (not trap) was-trap)
        (let ((prev (egaf-app-pre-trap-focus app)))
          (setf (egaf-app-focused-id app) (and prev (member prev order) prev)
                (egaf-app-pre-trap-focus app) nil
                (egaf-app-focus-visible app) nil)))
       ((and (egaf-app-focused-id app)
             (not (member (egaf-app-focused-id app) order)))
        (setf (egaf-app-focused-id app) nil
              (egaf-app-focus-visible app) nil))))))

(defun egaf--overlay-tree-has-interactive-dom-p (node)
  "Return non-nil when overlay NODE contains text, editable, or focus-trap."
  (and (egaf-node-p node)
       (let ((ty (egaf-node-type node))
             (pr (egaf-node-props node)))
         (or (memq ty '(text rich-text editable))
             (plist-get pr :focus-trap)
             (cl-some #'egaf--overlay-tree-has-interactive-dom-p
                      (egaf-node-children node))))))

(defun egaf--compose-concrete-with-overlays (base-conc ov-conc)
  "Combine reconciled BASE-CONC and OV-CONC into APP's unified `concrete-tree'."
  (cond
   ((null ov-conc) base-conc)
   ((null base-conc) ov-conc)
   ((memq (egaf-node-type base-conc) '(box grid))
    (egaf--node-make
     :type (egaf-node-type base-conc)
     :key (egaf-node-key base-conc)
     :id (egaf-node-id base-conc)
     :props (egaf-node-props base-conc)
     :children (append (egaf-node-children base-conc)
                       (egaf-node-children ov-conc))))
   (t
    (egaf-zstack :key 'egaf-overlay-host :width 'fill :height 'fill
                 base-conc (egaf-node-children ov-conc)))))

(defun egaf--commit-primary-concrete (app)
  "Lay out and commit APP's `concrete-tree' onto its primary host canvas."
  (when (and (egaf-live-p app)
             (not (egaf-app-headless app))
             (egaf-app-canvas app)
             (egfx-live-p (egaf-app-canvas app))
             (egaf-app-concrete-tree app))
    (let* ((cv (egaf-app-canvas app))
           (vw (egaf-app-width app))
           (vh (egaf-app-height app))
           (sc (egaf-app-cached-scale app))
           (style (egaf-app-style app))
           (base-conc (egaf-app-base-concrete app))
           (ov-conc (egaf-app-ov-concrete app))
           (ov-only (and (egaf-app-last-overlay-only app)
                         (egaf-lbox-p (egaf-app-base-lbox app))
                         (not (eq (egaf-node-type
                                   (egaf-lbox-node (egaf-app-base-lbox app)))
                                  'scroll))))
           (egaf--current-app app)
           (egaf--current-context (egaf--app-root-context app vw vh sc style))
           (egaf--virtual-row-prepare-sig (cons style vw))
           (egaf--virtual-row-prepare-fn
            (lambda (n) (egaf--prepare-virtual-node n style vw)))
           (base-lb (if ov-only
                        (egaf-app-base-lbox app)
                      (and base-conc
                           (egaf-layout base-conc vw vh
                                        :scroll-offsets (egaf-app-scroll-offsets app)))))
           (lbox (cond
                  ((and base-lb (not (eq (egaf-node-type (egaf-lbox-node base-lb))
                                         'scroll)))
                   (setf (egaf-app-base-lbox app) base-lb)
                   (if ov-conc
                       (egaf-layout-overlay-tree
                        base-lb ov-conc vw vh
                        :scroll-offsets (egaf-app-scroll-offsets app))
                     base-lb))
                  (t
                   (setf (egaf-app-base-lbox app) nil)
                   (egaf-layout (egaf-app-concrete-tree app) vw vh
                                :scroll-offsets (egaf-app-scroll-offsets app)))))
           (scrim-fast-p (and ov-only
                              (not (egaf--overlay-tree-has-interactive-dom-p ov-conc))
                              (not (egaf-app-focus-trap-active app)))))
      (setf (egaf-app-last-overlay-only app) nil)
      (when lbox
        (setf (egaf-app-lbox app) lbox)
        (unless scrim-fast-p
          (egaf--sync-ensure-visible app lbox)
          (egaf--sync-editables app lbox))
        (when (or (egaf-app-hovered-keys app)
                  (and (numberp (egaf-app-last-pointer-x app))
                       (numberp (egaf-app-last-pointer-y app))))
          (let* ((px (egaf-app-last-pointer-x app))
                 (py (egaf-app-last-pointer-y app))
                 (fresh-chain (when (and (numberp px) (numberp py))
                                (egaf--hit-chain lbox px py)))
                 (fresh-keys
                  (if (and (numberp px) (numberp py))
                      (mapcar #'egaf-lbox-key
                              (cl-remove-if-not #'egaf--interactive-p fresh-chain))
                    (cl-remove-if-not (lambda (k) (egaf--find-lbox-by-key lbox k))
                                      (egaf-app-hovered-keys app))))
                 (top-lb (and (car fresh-keys) (egaf--find-lbox-by-key lbox (car fresh-keys)))))
            (setf (egaf-app-hovered-keys app) fresh-keys
                  (egaf-app-hovered-key app) (car fresh-keys)
                  (egaf-app-hovered-id app) (and top-lb (egaf-lbox-id top-lb)))
            (when (and (numberp px) (numberp py) (null (egaf-app-drag-lbox app)))
              (let ((cur (egaf--cursor-for-chain fresh-chain)))
                (unless (eq cur (egaf-app-last-cursor app))
                  (setf (egaf-app-last-cursor app) cur)
                  (egfx-set-cursor cv cur))))))
        (when (or (egaf-app-tooltip-target-key app)
                  (assq :tooltip (egaf-app-overlays app)))
          (let* ((tkey (egaf-app-tooltip-target-key app))
                 (px (egaf-app-last-pointer-x app))
                 (py (egaf-app-last-pointer-y app))
                 (has-pt (and (numberp px) (numberp py) (>= px 0.0) (>= py 0.0)))
                 (tchain (and has-pt (egaf--hit-chain lbox px py)))
                 (still-valid
                  (and tkey
                       (if has-pt
                           (cl-some (lambda (lb) (equal (egaf-lbox-key lb) tkey)) tchain)
                         (not (null (egaf--find-lbox-by-key lbox tkey)))))))
            (unless still-valid
              (egaf--clear-tooltip app t))))
        (unless scrim-fast-p
          (egaf--sync-focus-trap app lbox)
          (egaf--sync-emulation-keymaps app))
        (egaf--scene-flush
         (egaf-app-scene app) cv lbox (plist-get style :bg)
         (list :hovered-key (egaf-app-hovered-key app)
               :hovered-keys (egaf-app-hovered-keys app)
               :active-key (egaf-app-active-key app)
               :focused-id (egaf-app-focused-id app)
               :focus-visible (egaf-app-focus-visible app)
               :motion (egaf-app-motion app)
               :editable-map (egaf-app-editable-map app)
               :style style
               :ui-scale sc
               :inspector (egaf--inspector-state app)
               :file-cache (egaf-app-file-cache app)
               :on-image-ready (egaf--on-image-ready-for app)))
        (unless scrim-fast-p
          (egaf--sync-ime-cursor-spot app)
          (when (fboundp 'egaf--dom-notify-flush)
            (egaf--dom-notify-flush app)))))))

(defun egaf--schedule-primary-commit (app)
  "Coalesce background primary host layout/scene sync on APP at 60 Hz."
  (unless (timerp (gethash app egaf--primary-commit-timers))
    (puthash app
             (run-at-time
              0.016 nil
              (lambda ()
                (remhash app egaf--primary-commit-timers)
                (egaf--with-frame-gc
                  (egaf--commit-primary-concrete app))))
             egaf--primary-commit-timers)))

(defun egaf--inspector-state (app)
  "Construct Inspector HUD descriptor plist when enabled on APP."
  (when (egaf-app-inspector-enabled app)
    (let* ((st (egaf-app-stats app))
           (hud (format "EGAF Inspector [F12] · %s/%s · inst:%d · nodes:%d · ops:%d"
                        (or (plist-get st :palette) 'emacs)
                        (or (plist-get st :aesthetic) 'modern)
                        (or (plist-get st :instances) 0)
                        (or (plist-get st :node-count) 0)
                        (or (plist-get st :last-ops) 0))))
      (list :lbox (egaf-app-hovered-lbox app)
            :vw (egaf-app-width app)
            :vh (egaf-app-height app)
            :hud hud))))

(defvar egaf--image-recommit-apps nil
  "Apps awaiting coalesced scene recommit after async remote image arrivals.")

(defvar egaf--image-recommit-timer nil
  "Coalescing timer flushing scene recommits after remote images arrive.")

(defun egaf--on-image-ready-for (app)
  "Return coalesced callback re-committing APP's scene when a remote image arrives."
  (or (egaf-app-on-image-ready-fn app)
      (setf (egaf-app-on-image-ready-fn app)
            (lambda (local-path)
              (when (and local-path (egaf-live-p app))
                (when (hash-table-p (egaf-app-file-cache app))
                  (puthash local-path t (egaf-app-file-cache app)))
                (cl-pushnew app egaf--image-recommit-apps :test #'eq)
                (unless (timerp egaf--image-recommit-timer)
                  (setq egaf--image-recommit-timer
                        (run-at-time
                         0.025 nil
                         (lambda ()
                           (setq egaf--image-recommit-timer nil)
                           (let ((apps (nreverse egaf--image-recommit-apps)))
                             (setq egaf--image-recommit-apps nil)
                             (dolist (a apps)
                               (when (egaf-live-p a)
                                 (egaf--recommit-scene a)))))))))))))

(defun egaf--app-root-context (app vw vh sc style)
  "Return canonical `eq'-stable root Context plist for APP."
  (let ((prev (egaf-app-cached-root-ctx app))
        (styles (egaf-app-styles app)))
    (if (and prev
             (equal (plist-get prev :vw) vw)
             (equal (plist-get prev :vh) vh)
             (equal (plist-get prev :ui-scale) sc)
             (eq (plist-get prev :style) style)
             (eq (plist-get prev :styles) styles))
        prev
      (setf (egaf-app-cached-root-ctx app)
            (list :app app
                  :vw vw :vh vh
                  :ui-scale sc
                  :style style
                  :styles styles
                  :palette (plist-get style :palette)
                  :aesthetic (plist-get style :aesthetic))))))

(defun egaf--cancel-recommit-timer (app)
  "Cancel any pending frame-coalesced hover recommit timer on APP."
  (when (and (egaf-app-p app) (timerp (egaf-app-recommit-timer app)))
    (ignore-errors (cancel-timer (egaf-app-recommit-timer app)))
    (setf (egaf-app-recommit-timer app) nil)))

(defun egaf--schedule-recommit (app)
  "Schedule a frame-coalesced scene recommit on APP (synchronous in batch/ERT)."
  (when (egaf-live-p app)
    (let ((own-peer (egaf--app-active-peer app)))
      (if (or noninteractive
              (not (display-graphic-p))
              egaf--sync-peer-input-p
              (and own-peer (egaf--peer-view-external own-peer)))
          (egaf--recommit-scene app)
        (let ((target-peer own-peer))
          (unless (timerp (egaf-app-recommit-timer app))
            (setf (egaf-app-recommit-timer app)
                  (run-at-time
                   0.010 nil
                   (lambda ()
                     (cond
                      (target-peer
                       (setf (egaf--peer-view-recommit-timer target-peer) nil)
                       (when (and (egaf-live-p app)
                                  (memq target-peer (egaf-app-peers app))
                                  (egfx-live-p (egaf--peer-view-canvas target-peer)))
                         (egaf--call-with-peer-view
                          app target-peer
                          (lambda () (egaf--recommit-scene app)))))
                      (t
                       (when (egaf-app-p app)
                         (setf (egaf-app-recommit-timer app) nil))
                       (when (egaf-live-p app)
                         (egaf--recommit-scene app)))))))))))))

(defun egaf--app-frame (app)
  "Return host parent Emacs frame for EGAF APP."
  (let* ((buf (and (egaf-app-p app) (egaf-app-buffer app)))
         (win (or (and (egaf-app-p app) (window-live-p (egaf-app-window app))
                       (egaf-app-window app))
                  (and (buffer-live-p buf) (get-buffer-window buf t))))
         (f (if (window-live-p win) (window-frame win) (selected-frame))))
    (when (and (framep f) (frame-live-p f))
      (or (frame-parent f) f))))

(defun egaf--resolve-external-scale (app)
  "Resolve logical UI scale multiplier (`0.5..3.0') for external views of APP."
  (let ((spec (and (egaf-app-p app) (egaf-app-scale-spec app))))
    (cond
     ((and (consp spec) (memq (car spec) '(:fixed fixed))
           (numberp (cdr spec)) (> (cdr spec) 0))
      (min 3.0 (max 0.5 (float (cdr spec)))))
     ((and (numberp spec) (> spec 0))
      (min 3.0 (max 0.5 (float spec))))
     ((and (memq spec '(inherit nil)) (numberp egaf-scale) (> egaf-scale 0))
      (min 3.0 (max 0.5 (float egaf-scale))))
     (t 1.0))))

(defun egaf-app-effective-scale (app)
  "Return resolved UI scale factor currently active for EGAF APP."
  (cond
   ((and (egaf-app-p app)
         (or (egaf-app-headless app) (null (egaf-app-canvas app)))
         (cl-some #'egaf--peer-view-external (egaf-app-peers app)))
    (egaf--resolve-external-scale app))
   ((egaf-app-p app)
    (egaf-scale (egaf--app-frame app) (egaf-app-scale-spec app)))
   (t (egaf-scale))))

(defun egaf--scale-pointer-event (app ev &optional wheel-p)
  "Convert raw canvas pointer coordinates in EV into logical `dp' for APP."
  (let ((sc (if (egaf-app-p app) (float (or (egaf-app-cached-scale app) 1.0)) 1.0)))
    (if (or (not (listp ev)) (<= (abs (- sc 1.0)) 0.001))
        ev
      (let ((copy (copy-sequence ev)))
        (when (numberp (plist-get copy :x))
          (setq copy (plist-put copy :x (/ (float (plist-get copy :x)) sc))))
        (when (numberp (plist-get copy :y))
          (setq copy (plist-put copy :y (/ (float (plist-get copy :y)) sc))))
        (when (numberp (plist-get copy :start-x))
          (setq copy (plist-put copy :start-x (/ (float (plist-get copy :start-x)) sc))))
        (when (numberp (plist-get copy :start-y))
          (setq copy (plist-put copy :start-y (/ (float (plist-get copy :start-y)) sc))))
        (unless wheel-p
          (when (numberp (plist-get copy :dx))
            (setq copy (plist-put copy :dx (/ (float (plist-get copy :dx)) sc))))
          (when (numberp (plist-get copy :dy))
            (setq copy (plist-put copy :dy (/ (float (plist-get copy :dy)) sc)))))
        copy))))

(defun egaf-set-scale (app scale)
  "Set per-app UI scale override SCALE on APP and refresh immediately.
SCALE may be `inherit' (follow global `egaf-scale'), `auto', a positive
relative multiplier (e.g. 1.2), or `(:fixed . N)'."
  (when (egaf-app-p app)
    (unless (equal (egaf-app-scale-spec app) scale)
      (setf (egaf-app-scale-spec app) scale)
      (when (egaf-live-p app)
        (egaf-refresh app))
      (run-hooks 'egaf-scale-change-hook))
    (egaf-app-effective-scale app)))

(defun egaf--refresh-all-scales ()
  "Recompute UI scale and refresh all live mounted EGAF applications."
  (let ((seen (make-hash-table :test #'eq)))
    (maphash (lambda (_k app)
               (when (and (egaf-live-p app) (not (gethash app seen)))
                 (puthash app t seen)
                 (egaf-refresh app)))
             egaf--live-apps)
    (dolist (buf (buffer-list))
      (when (buffer-live-p buf)
        (let ((bapp (buffer-local-value 'egaf--buffer-app buf)))
          (when (and (egaf-live-p bapp) (not (gethash bapp seen)))
            (puthash bapp t seen)
            (egaf-refresh bapp)))
        (dolist (iapp (buffer-local-value 'egaf--inline-apps buf))
          (when (and (egaf-live-p iapp) (not (gethash iapp seen)))
            (puthash iapp t seen)
            (egaf-refresh iapp)))))))

(defun egaf-zoom-in (&optional app)
  "Increase UI scale by +10% for current EGAF APP (or global `egaf-scale')."
  (interactive)
  (let* ((target (or app (egaf-buffer-app)))
         (cur-spec (if (egaf-app-p target) (egaf-app-scale-spec target) egaf-scale))
         (cur-mult (if (and (numberp cur-spec) (> cur-spec 0)) (float cur-spec) 1.0))
         (next (min 2.5 (/ (float (round (* (+ cur-mult 0.1) 10.0))) 10.0))))
    (if (egaf-app-p target)
        (progn
          (egaf-set-scale target next)
          (message "EGAF scale: %d%%"
                   (round (* (egaf-app-effective-scale target) 100.0))))
      (setopt egaf-scale next)
      (message "Global EGAF scale: %d%%" (round (* next 100.0))))))

(defun egaf-zoom-out (&optional app)
  "Decrease UI scale by -10% for current EGAF APP (or global `egaf-scale')."
  (interactive)
  (let* ((target (or app (egaf-buffer-app)))
         (cur-spec (if (egaf-app-p target) (egaf-app-scale-spec target) egaf-scale))
         (cur-mult (if (and (numberp cur-spec) (> cur-spec 0)) (float cur-spec) 1.0))
         (next (max 0.6 (/ (float (round (* (- cur-mult 0.1) 10.0))) 10.0))))
    (if (egaf-app-p target)
        (progn
          (egaf-set-scale target next)
          (message "EGAF scale: %d%%"
                   (round (* (egaf-app-effective-scale target) 100.0))))
      (setopt egaf-scale next)
      (message "Global EGAF scale: %d%%" (round (* next 100.0))))))

(defun egaf-zoom-reset (&optional app)
  "Reset UI scale for current EGAF APP to `inherit' (or global `egaf-scale')."
  (interactive)
  (let ((target (or app (egaf-buffer-app))))
    (if (egaf-app-p target)
        (progn
          (egaf-set-scale target 'inherit)
          (message "EGAF scale reset (%d%%)"
                   (round (* (egaf-app-effective-scale target) 100.0))))
      (setopt egaf-scale 'auto)
      (message "Global EGAF scale reset (auto)"))))

(defun egaf--scene-state-for (app &optional style-override scale-override)
  "Build current scene state plist for APP."
  (let ((st (or style-override (egaf-app-style app))))
    (list :hovered-key (egaf-app-hovered-key app)
          :hovered-keys (egaf-app-hovered-keys app)
          :active-key (egaf-app-active-key app)
          :focused-id (egaf-app-focused-id app)
          :focus-visible (egaf-app-focus-visible app)
          :motion (egaf-app-motion app)
          :editable-map (egaf-app-editable-map app)
          :style st
          :ui-scale (or scale-override (egaf-app-cached-scale app))
          :inspector (egaf--inspector-state app)
          :file-cache (egaf-app-file-cache app)
          :on-image-ready (egaf--on-image-ready-for app))))

(defun egaf--recommit-scene (app)
  "Re-flush APP's existing laid-out `lbox' (hover/active/focus/transition)."
  (egaf--with-frame-gc
    (when (and (egaf-live-p app) (egaf--app-has-views-p app))
      (egaf--cancel-recommit-timer app)
      (let ((st (egaf-app-style app)))
        (when (and (egaf-app-canvas app)
                   (egfx-live-p (egaf-app-canvas app))
                   (egaf-app-lbox app))
          (egaf--sync-scroll-coords app)
          (egaf--scene-flush
           (egaf-app-scene app)
           (egaf-app-canvas app)
           (egaf-app-lbox app)
           (plist-get st :bg)
           (egaf--scene-state-for app st))
          (egaf--sync-ime-cursor-spot app))
        (unless (egaf--app-active-peer app)
          (dolist (peer (egaf-app-peers app))
            (when (and (egfx-live-p (egaf--peer-view-canvas peer))
                       (egaf--peer-view-lbox peer))
              (egaf--call-with-peer-view
               app peer
               (lambda () (egaf--recommit-scene app))))))))))

(defun egaf--prepare-virtual-node (node style vw)
  "Expand `component', `:class', `($ :var)', and font/color on virtual NODE."
  (when (egaf-node-p node)
    (pcase (egaf-node-type node)
      ('provide
       (let* ((ext (plist-get (egaf-node-props node) :context))
              (next-ctx (egaf--context-extend egaf--current-context ext))
              (next-st (or (plist-get next-ctx :style) style))
              (egaf--current-context next-ctx)
              (chs (cl-loop for ch in (egaf-node-children node)
                            for res = (egaf--prepare-virtual-node ch next-st vw)
                            when res collect res)))
         (if (= (length chs) 1)
             (car chs)
           (egaf--node-make :type 'box :key (egaf-node-key node)
                            :props '(:direction column) :children chs))))
      ('component
       (let* ((pl (egaf-node-props node))
              (cname (plist-get pl :comp-name))
              (cfn (plist-get pl :comp-fn))
              (cprops (plist-get pl :comp-props))
              (cchildren (egaf-node-children node))
              (inst (egaf--instance-make
                     :path-key "virtual"
                     :comp-name cname
                     :comp-fn cfn
                     :props cprops
                     :children cchildren
                     :context egaf--current-context))
              (raw (let ((egaf--current-instance inst))
                     (funcall cfn cprops cchildren)))
              (casc (if-let* ((sheet (or (plist-get cprops :styles)
                                         (plist-get egaf--current-context :styles))))
                        (and (egaf-node-p raw)
                             (egaf-css-cascade-tree
                              raw sheet (plist-get egaf--current-context :css-vars)))
                      raw)))
         (egaf--prepare-virtual-node casc style vw)))
      (ntype
       (let* ((raw-pl (egaf-node-props node))
              (exp-pl (egaf-expand-node-style raw-pl style vw)))
         (when (and style (memq ntype '(text rich-text editable)))
           (let ((need-col (null (plist-get exp-pl :color)))
                 (need-fnt (null (plist-get exp-pl :font)))
                 (scoped-font (if (egaf-style-get style :mono-all)
                                  (egaf-style-get style :font-mono)
                                (egaf-style-get style :font-sans))))
             (when (or need-col (and need-fnt scoped-font))
               (setq exp-pl (copy-sequence exp-pl))
               (when need-col
                 (setq exp-pl (plist-put exp-pl :color (egaf-style-get style :text))))
               (when (and need-fnt scoped-font)
                 (setq exp-pl (plist-put exp-pl :font scoped-font))))))
         (let* ((eff-type (if (eq ntype 'box)
                              (egaf--infer-box-type 'box exp-pl)
                            ntype))
                (chs (egaf-node-children node)))
           (egaf--node-make
            :type eff-type
            :key (egaf-node-key node)
            :id (egaf-node-id node)
            :props exp-pl
            :children (and chs (mapcar (lambda (c) (egaf--prepare-virtual-node c style vw))
                                       chs)))))))))

(defun egaf--relayout-only (app)
  "Re-run pure layout + GPU scene delta on APP's `concrete-tree' (virtual scroll)."
  (egaf--with-frame-gc
    (when (and (egaf-live-p app) (egaf-app-concrete-tree app))
      (let* ((vw (egaf-app-width app))
             (vh (egaf-app-height app))
             (style (egaf-app-style app))
             (base-conc (egaf-app-base-concrete app))
             (ov-conc (egaf-app-ov-concrete app))
             (egaf--current-app app)
             (egaf--current-context
              (egaf--app-root-context app vw vh (egaf-app-cached-scale app) style))
             (egaf--virtual-row-prepare-sig (cons style vw))
             (egaf--virtual-row-prepare-fn
              (lambda (n) (egaf--prepare-virtual-node n style vw)))
             (base-lb (and base-conc
                           (egaf-layout base-conc vw vh
                                        :scroll-offsets (egaf-app-scroll-offsets app))))
             (lbox (if (and base-lb
                            (not (eq (egaf-node-type (egaf-lbox-node base-lb)) 'scroll)))
                       (progn
                         (setf (egaf-app-base-lbox app) base-lb)
                         (if ov-conc
                             (egaf-layout-overlay-tree
                              base-lb ov-conc vw vh
                              :scroll-offsets (egaf-app-scroll-offsets app))
                           base-lb))
                     (setf (egaf-app-base-lbox app) nil)
                     (egaf-layout (egaf-app-concrete-tree app) vw vh
                                  :scroll-offsets (egaf-app-scroll-offsets app)))))
        (when lbox
          (setf (egaf-app-lbox app) lbox)
          (unless (egaf--app-active-peer app)
            (egaf--sync-editables app lbox))
          (egaf--recommit-scene app))))))

(defun egaf--min-viewport-dim (app)
  "Return minimum positive layout dimension in pixels for APP."
  (if (and (egaf-app-p app)
           (or (egaf-app-inline app)
               (< (or (egaf-app-width app) 120.0) 120.0)
               (< (or (egaf-app-height app) 120.0) 120.0)))
      16.0
    120.0))

(defun egaf--ensure-layout-tree (app)
  "Compute APP's concrete tree and `egaf-lbox' without requiring a GPU canvas."
  (when (egaf-live-p app)
    (setf (egaf-app-dirty app) nil
          (egaf-app-dirty-scroll-coords app) nil)
    (let* ((min-dim (egaf--min-viewport-dim app))
           (vw (max min-dim (float (or (egaf-app-width app) 1000.0))))
           (vh (max min-dim (float (or (egaf-app-height app) 680.0))))
           (style (egaf-app-style app))
           (sc (float (or (egaf-app-cached-scale app) 1.0)))
           (root-ctx (egaf--app-root-context app vw vh sc style))
           (egaf--current-context root-ctx)
           (egaf--current-app app)
           (reff (or (egaf-app-root-effect app)
                     (setf (egaf-app-root-effect app)
                           (egaf-reactive-effect-create
                            (lambda () (egaf--enqueue-app-commit app t))
                            :phase 1
                            :scope nil))))
           (base-tree
            (if (or (egaf-app-root-dirty app) (null (egaf-app-raw-tree app)))
                (let* ((t-ren0 (and egaf--bench-sink (float-time)))
                       (built (progn
                                (setf (egaf-app-root-dirty app) nil
                                      (egaf-effect-state reff) 0)
                                (egaf--with-observer reff
                                  (funcall (egaf-app-render-fn app) app style vw vh)))))
                  (when t-ren0
                    (aset egaf--bench-sink 0
                          (+ (aref egaf--bench-sink 0) (* 1000.0 (- (float-time) t-ren0))))
                    (aset egaf--bench-sink 7 (1+ (aref egaf--bench-sink 7))))
                  (setf (egaf-app-raw-tree app) built)
                  built)
              (egaf-app-raw-tree app)))
           (styled-tree (if-let* ((sheet (egaf-app-styles app)))
                            (and (egaf-node-p base-tree)
                                 (egaf-css-cascade-tree base-tree sheet))
                          base-tree))
           (ov-nodes (egaf--build-runtime-overlay-nodes app style vw vh))
           (full-raw (if (and ov-nodes (egaf-node-p styled-tree))
                         (egaf--node-make
                          :type (egaf-node-type styled-tree)
                          :key (egaf-node-key styled-tree)
                          :id (egaf-node-id styled-tree)
                          :props (egaf-node-props styled-tree)
                          :children (append (egaf-node-children styled-tree) ov-nodes))
                       styled-tree))
           (concrete (and (egaf-node-p full-raw)
                          (egaf--reconcile-root
                           full-raw root-ctx app (egaf-app-instances app)
                           (lambda (_inst) (egaf--mark-dirty app)))))
           (egaf--virtual-row-prepare-sig (cons style vw))
           (egaf--virtual-row-prepare-fn
            (lambda (n) (egaf--prepare-virtual-node n style vw)))
           (lbox (and concrete
                      (egaf-layout concrete vw vh
                                   :scroll-offsets (egaf-app-scroll-offsets app)))))
      (setf (egaf-app-concrete-tree app) concrete)
      (when lbox
        (setf (egaf-app-lbox app) lbox)
        (egaf--sync-ensure-visible app lbox)
        (egaf--sync-editables app lbox)
        (egaf--sync-emulation-keymaps app))
      lbox)))

(defun egaf--flush-headless-peers (app)
  "Reconcile root + stateful components and flush peer views on headless APP."
  (let* ((first-peer (cl-find-if (lambda (p)
                                   (let ((pcv (egaf--peer-view-canvas p)))
                                     (and pcv (egfx-live-p pcv))))
                                 (egaf-app-peers app)))
         (min-dim (egaf--min-viewport-dim app))
         (prev-sc (float (or (egaf-app-cached-scale app) 1.0)))
         (prev-vw (float (or (egaf-app-width app) 1000.0)))
         (prev-vh (float (or (egaf-app-height app) 680.0)))
         (ext-first (and first-peer (egaf--peer-view-external first-peer)))
         (sc (if ext-first
                 (egaf--resolve-external-scale app)
               (float (or (and first-peer (egaf--peer-view-cached-scale first-peer))
                          prev-sc 1.0))))
         (first-sz (and first-peer
                        (egfx-canvas-size (egaf--peer-view-canvas first-peer))))
         (vw (max min-dim
                  (if (and ext-first first-sz (numberp (car first-sz)) (> (car first-sz) 0))
                      (/ (float (car first-sz)) sc)
                    (float (or (and first-peer (egaf--peer-view-width first-peer))
                               prev-vw 1000.0)))))
         (vh (max min-dim
                  (if (and ext-first first-sz (numberp (cdr first-sz)) (> (cdr first-sz) 0))
                      (/ (float (cdr first-sz)) sc)
                    (float (or (and first-peer (egaf--peer-view-height first-peer))
                               prev-vh 680.0)))))
         (size-changed (or (> (abs (- sc prev-sc)) 0.001)
                           (> (abs (- vw prev-vw)) 0.05)
                           (> (abs (- vh prev-vh)) 0.05)))
         (style (egaf-app-style app))
         (root-ctx (egaf--app-root-context app vw vh sc style))
         (egaf--current-context root-ctx)
         (egaf--current-app app))
    (setf (egaf-app-cached-scale app) sc
          (egaf-app-width app) vw
          (egaf-app-height app) vh)
    (cl-incf (egaf-app-render-count app))
    (let* ((need-root (or (egaf-app-root-dirty app)
                          size-changed
                          (null (egaf-app-raw-tree app))))
           (reff (or (egaf-app-root-effect app)
                     (setf (egaf-app-root-effect app)
                           (egaf-reactive-effect-create
                            (lambda () (egaf--enqueue-app-commit app t))
                            :phase 1
                            :scope nil))))
           (base-tree
            (if need-root
                (progn
                  (setf (egaf-app-root-dirty app) nil
                        (egaf-effect-state reff) 0)
                  (let ((built (egaf--with-observer reff
                                 (funcall (egaf-app-render-fn app) app style vw vh))))
                    (setf (egaf-app-raw-tree app) built)
                    built))
              (egaf-app-raw-tree app)))
           (styled-tree (if-let* ((sheet (egaf-app-styles app)))
                            (and (egaf-node-p base-tree)
                                 (egaf-css-cascade-tree base-tree sheet))
                          base-tree))
           (ov-nodes (egaf--build-runtime-overlay-nodes app style vw vh))
           (full-raw (cond
                      ((not (and ov-nodes (egaf-node-p styled-tree)))
                       styled-tree)
                      ((memq (egaf-node-type styled-tree) '(box grid))
                       (egaf--node-make
                        :type (egaf-node-type styled-tree)
                        :key (egaf-node-key styled-tree)
                        :id (egaf-node-id styled-tree)
                        :props (egaf-node-props styled-tree)
                        :children (append (egaf-node-children styled-tree) ov-nodes)))
                      (t
                       (egaf-zstack :key 'egaf-overlay-host :width 'fill :height 'fill
                                    styled-tree ov-nodes))))
           (concrete (and (egaf-node-p full-raw)
                          (egaf--reconcile-root
                           full-raw root-ctx app (egaf-app-instances app)
                           (lambda (_inst) (egaf--mark-dirty app))))))
      (setf (egaf-app-concrete-tree app) concrete))
    (dolist (peer (copy-sequence (egaf-app-peers app)))
      (when (memq peer (egaf-app-peers app))
        (egaf--flush-peer-view app peer)))
    (when (and first-peer (fboundp 'egaf--dom-notify-flush))
      (egaf--call-with-peer-view
       app first-peer
       (lambda () (egaf--dom-notify-flush app))))))

(defun egaf--flush-app (app)
  "Run minimal reconcile (root or dirty components) -> layout -> GPU commit."
  (egaf--with-frame-gc
    (cond
     ((and (egaf-live-p app)
           (or (egaf-app-headless app) (null (egaf-app-canvas app)))
           (egaf--app-has-views-p app))
      (egaf--cancel-recommit-timer app)
      (egaf--cancel-flush-timer app)
      (setq egaf--pending-apps (delq app egaf--pending-apps))
      (setf (egaf-app-dirty app) nil
            (egaf-app-dirty-scroll-coords app) nil
            (egaf-app-last-flush-time app) (float-time))
      (egaf--flush-headless-peers app))
     ((and (egaf-live-p app)
           (not (egaf-app-headless app))
           (egaf-app-canvas app))
    (egaf--cancel-recommit-timer app)
    (egaf--cancel-flush-timer app)
    (setq egaf--pending-apps (delq app egaf--pending-apps))
    (setf (egaf-app-dirty app) nil
          (egaf-app-dirty-scroll-coords app) nil
          (egaf-app-last-flush-time app) (float-time))
    (let* ((cv (egaf-app-canvas app))
           (min-dim (egaf--min-viewport-dim app))
           (sc (egaf-app-effective-scale app))
           (prev-sc (float (or (egaf-app-cached-scale app) 1.0)))
           (sz (or (egfx-canvas-size cv)
                   (cons (* (egaf-app-width app) prev-sc)
                         (* (egaf-app-height app) prev-sc))))
           (raw-w (float (or (car-safe sz) (* (egaf-app-width app) prev-sc) 1000.0)))
           (raw-h (float (or (cdr-safe sz) (* (egaf-app-height app) prev-sc) 680.0)))
           (vw (max min-dim (/ raw-w sc)))
           (vh (max min-dim (/ raw-h sc)))
           (scale-changed (> (abs (- sc prev-sc)) 0.001))
           (size-changed (or scale-changed
                             (> (abs (- vw (egaf-app-width app))) 0.05)
                             (> (abs (- vh (egaf-app-height app))) 0.05)))
           (style (egaf-app-style app))
           (root-ctx (egaf--app-root-context app vw vh sc style))
           (egaf--current-context root-ctx)
           (egaf--current-app app))
      (setf (egaf-app-cached-scale app) sc
            (egaf-app-width app) vw
            (egaf-app-height app) vh)
      (cl-incf (egaf-app-render-count app))
      (let* ((need-root (or (egaf-app-root-dirty app)
                            size-changed
                            (null (egaf-app-raw-tree app))))
             (need-base (or need-root
                            (egaf-app-base-dirty app)
                            (null (egaf-app-base-concrete app))
                            (null (egaf-app-base-lbox app))))
             (reff (or (egaf-app-root-effect app)
                       (setf (egaf-app-root-effect app)
                             (egaf-reactive-effect-create
                              (lambda () (egaf--enqueue-app-commit app t))
                              :phase 1
                              :scope nil))))
             (base-tree
              (if need-root
                  (let* ((t-ren0 (and egaf--bench-sink (float-time)))
                         (built (progn
                                  (setf (egaf-app-root-dirty app) nil
                                        (egaf-effect-state reff) 0)
                                  (egaf--with-observer reff
                                    (funcall (egaf-app-render-fn app) app style vw vh)))))
                    (when t-ren0
                      (aset egaf--bench-sink 0
                            (+ (aref egaf--bench-sink 0) (* 1000.0 (- (float-time) t-ren0))))
                      (aset egaf--bench-sink 7 (1+ (aref egaf--bench-sink 7))))
                    (setf (egaf-app-raw-tree app) built)
                    built)
                (egaf-app-raw-tree app)))
             (styled-tree
              (if (and (not need-root)
                       (egaf-node-p (egaf-app-base-styled-tree app)))
                  (egaf-app-base-styled-tree app)
                (let ((st-tree (if-let* ((sheet (egaf-app-styles app)))
                                   (and (egaf-node-p base-tree)
                                        (egaf-css-cascade-tree base-tree sheet))
                                 base-tree)))
                  (setf (egaf-app-base-styled-tree app) st-tree)
                  st-tree)))
             (base-conc
              (if need-base
                  (progn
                    (setf (egaf-app-base-dirty app) nil)
                    (let ((bc (and (egaf-node-p styled-tree)
                                   (egaf--reconcile-root
                                    styled-tree root-ctx app (egaf-app-instances app)
                                    (lambda (_inst) (egaf--mark-dirty app))))))
                      (setf (egaf-app-base-concrete app) bc)
                      bc))
                (egaf-app-base-concrete app)))
             (ov-nodes (egaf--build-runtime-overlay-nodes app style vw vh))
             (ov-insts (egaf-app-overlay-instances app))
             (ov-conc
              (if ov-nodes
                  (let* ((ov-raw (egaf-zstack :key 'egaf-overlay-host
                                              :width 'fill :height 'fill
                                              ov-nodes))
                         (ov-styled (if-let* ((sheet (egaf-app-styles app)))
                                        (egaf-css-cascade-tree ov-raw sheet)
                                      ov-raw)))
                    (egaf--reconcile-root
                     ov-styled root-ctx app ov-insts
                     (lambda (_inst) (egaf--enqueue-app-commit app nil t))))
                (when (and (hash-table-p ov-insts) (> (hash-table-count ov-insts) 0))
                  (egaf--unmount-all-instances ov-insts))
                nil))
             (concrete (egaf--compose-concrete-with-overlays base-conc ov-conc)))
        (setf (egaf-app-ov-concrete app) ov-conc
              (egaf-app-concrete-tree app) concrete
              (egaf-app-last-overlay-only app) (not need-base))
        (if (and egaf--sync-peer-input-p (egaf-app-peers app))
            (progn
              (dolist (peer (copy-sequence (egaf-app-peers app)))
                (when (memq peer (egaf-app-peers app))
                  (egaf--flush-peer-view app peer)))
              (egaf--schedule-primary-commit app))
          (egaf--commit-primary-concrete app)
          (when (egaf-app-peers app)
            (dolist (peer (copy-sequence (egaf-app-peers app)))
              (when (memq peer (egaf-app-peers app))
                (egaf--flush-peer-view app peer)))))))))))

(defun egaf--audit-visible-rect (lb)
  "Return screen-clipped visible `(X Y W H)' rect for LB, or nil if 0-sized."
  (let ((ax (egaf-lbox-abs-x lb))
        (ay (egaf-lbox-abs-y lb))
        (w (egaf-lbox-w lb))
        (h (egaf-lbox-h lb)))
    (when (and (numberp ax) (numberp ay) (numberp w) (numberp h)
               (> w 0.5) (> h 0.5))
      (let ((vr (egaf--intersect-clip (egaf-lbox-clip-rect lb) (list ax ay w h))))
        (when (and (> (nth 2 vr) 0.5) (> (nth 3 vr) 0.5))
          vr)))))

(defun egaf--audit-painted-bounds (lb)
  "Return union `(X Y W H)' of visible painted bounds for LB and flow descendants."
  (let* ((node (egaf-lbox-node lb))
         (props (and node (egaf-node-props node)))
         (opac (if (and props (plist-member props :opacity))
                   (float (or (plist-get props :opacity) 1.0))
                 1.0)))
    (when (> opac 0.01)
      (let* ((self-vr (egaf--audit-visible-rect lb))
             (x0 (and self-vr (nth 0 self-vr)))
             (y0 (and self-vr (nth 1 self-vr)))
             (x1 (and self-vr (+ (nth 0 self-vr) (nth 2 self-vr))))
             (y1 (and self-vr (+ (nth 1 self-vr) (nth 3 self-vr)))))
        (dolist (ch (egaf-lbox-children lb))
          (let* ((cn (egaf-lbox-node ch))
                 (cp (and cn (egaf-node-props cn))))
            (unless (memq (plist-get cp :position) '(absolute portal))
              (when-let* ((cr (egaf--audit-painted-bounds ch)))
                (let ((cx0 (nth 0 cr))
                      (cy0 (nth 1 cr))
                      (cx1 (+ (nth 0 cr) (nth 2 cr)))
                      (cy1 (+ (nth 1 cr) (nth 3 cr))))
                  (setq x0 (if x0 (min x0 cx0) cx0)
                        y0 (if y0 (min y0 cy0) cy0)
                        x1 (if x1 (max x1 cx1) cx1)
                        y1 (if y1 (max y1 cy1) cy1)))))))
        (when (and x0 y0 x1 y1 (> (- x1 x0) 0.5) (> (- y1 y0) 0.5))
          (list x0 y0 (- x1 x0) (- y1 y0)))))))

(defun egaf-layout-audit (app-or-lbox)
  "Audit APP-OR-LBOX for flow sibling overlaps, text bleed, or clipped controls.
Returns nil when the layout is clean, or a list of diagnostic violation plists
with `:kind' in `(sibling-overlap content-bleed control-clipped)'."
  (let* ((root
          (cond
           ((egaf-lbox-p app-or-lbox) app-or-lbox)
           (t
            (when-let* ((app (egaf-app-find app-or-lbox)))
              (when (egaf-app-root-dirty app)
                (egaf--flush-app app))
              (egaf-app-lbox app)))))
         (issues nil))
    (when root
      (cl-labels
          ((label-of (lb)
             (or (egaf-lbox-id lb) (egaf-lbox-key lb)
                 (and (egaf-lbox-node lb) (egaf-node-type (egaf-lbox-node lb)))))
           (walk (lb in-h-scroll in-v-scroll)
             (let* ((node (egaf-lbox-node lb))
                    (ntype (and node (egaf-node-type node)))
                    (props (and node (egaf-node-props node)))
                    (opac (if (and props (plist-member props :opacity))
                              (float (or (plist-get props :opacity) 1.0))
                            1.0)))
               (when (and node (> opac 0.01) (not (eq ntype 'portal)))
                 (let* ((is-z (eq (plist-get props :direction) 'z))
                        (is-scroll (eq ntype 'scroll))
                        (next-hs (or in-h-scroll
                                     (and is-scroll
                                          (memq (plist-get props :overflow-x)
                                                '(scroll auto)))))
                        (next-vs (or in-v-scroll
                                     (and is-scroll
                                          (not (eq (plist-get props :overflow-y)
                                                   'hidden)))))
                        (w (egaf-lbox-w lb))
                        (h (egaf-lbox-h lb))
                        (is-ctrl (and (or (functionp (plist-get props :on-click))
                                          (eq ntype 'editable))
                                      (> w 2.0) (> h 2.0))))
                   ;; 1. Detect clipped interactive controls outside scroll axes.
                   (when (and is-ctrl (not (and next-hs next-vs)))
                     (let* ((ax (egaf-lbox-abs-x lb))
                            (ay (egaf-lbox-abs-y lb))
                            (vr (and (numberp ax) (numberp ay)
                                     (egaf--intersect-clip
                                      (egaf-lbox-clip-rect lb)
                                      (list ax ay w h))))
                            (vw (if vr (nth 2 vr) 0.0))
                            (vh (if vr (nth 3 vr) 0.0)))
                       (when (or (and (not next-hs) (< vw (- w 2.5)))
                                 (and (not next-vs) (< vh (- h 2.5))))
                         (push (list :kind 'control-clipped
                                     :node (label-of lb)
                                     :rect (list (round ax) (round ay) (round w) (round h))
                                     :visible (and vr (mapcar #'round vr)))
                               issues))))
                   ;; 2. Detect flow sibling overlaps & unclipped content bleed.
                   (unless is-z
                     (let* ((flow-kids
                             (cl-loop
                              for ch in (egaf-lbox-children lb)
                              for ck = (egaf-lbox-key ch)
                              for cn = (egaf-lbox-node ch)
                              for cp = (and cn (egaf-node-props cn))
                              when (and cn
                                        (not (eq (egaf-node-type cn) 'portal))
                                        (not (and (stringp ck)
                                                  (string-suffix-p ":layer" ck)))
                                        (not (memq (plist-get cp :position)
                                                   '(absolute portal)))
                                        (> (egaf-lbox-w ch) 0.5)
                                        (> (egaf-lbox-h ch) 0.5))
                              collect (list ch
                                            (egaf--audit-visible-rect ch)
                                            (egaf--audit-painted-bounds ch))))
                            (tail flow-kids))
                       (while tail
                         (let* ((a-rec (car tail))
                                (a (nth 0 a-rec))
                                (avr (nth 1 a-rec))
                                (apb (nth 2 a-rec)))
                           (dolist (b-rec (cdr tail))
                             (let* ((b (nth 0 b-rec))
                                    (bvr (nth 1 b-rec))
                                    (bpb (nth 2 b-rec)))
                               (cond
                                ((and avr bvr
                                      (let ((ix (- (min (+ (nth 0 avr) (nth 2 avr))
                                                        (+ (nth 0 bvr) (nth 2 bvr)))
                                                   (max (nth 0 avr) (nth 0 bvr))))
                                            (iy (- (min (+ (nth 1 avr) (nth 3 avr))
                                                        (+ (nth 1 bvr) (nth 3 bvr)))
                                                   (max (nth 1 avr) (nth 1 bvr)))))
                                        (when (and (> ix 1.5) (> iy 1.5))
                                          (push (list :kind 'sibling-overlap
                                                      :parent (label-of lb)
                                                      :a (label-of a)
                                                      :b (label-of b)
                                                      :overlap (list (round ix) (round iy)))
                                                issues)
                                          t))))
                                ((and apb bpb
                                      (let ((ix (- (min (+ (nth 0 apb) (nth 2 apb))
                                                        (+ (nth 0 bpb) (nth 2 bpb)))
                                                   (max (nth 0 apb) (nth 0 bpb))))
                                            (iy (- (min (+ (nth 1 apb) (nth 3 apb))
                                                        (+ (nth 1 bpb) (nth 3 bpb)))
                                                   (max (nth 1 apb) (nth 1 bpb)))))
                                        (when (and (> ix 2.0) (> iy 2.0))
                                          (push (list :kind 'content-bleed
                                                      :parent (label-of lb)
                                                      :a (label-of a)
                                                      :b (label-of b)
                                                      :overlap (list (round ix) (round iy)))
                                                issues)
                                          t))))))))
                           (setq tail (cdr tail)))))
                   (dolist (ch (egaf-lbox-children lb))
                     (walk ch next-hs next-vs)))))))
        (walk root nil nil)))
    (nreverse issues)))

(defun egaf-refresh (app)
  "Force full root render -> keyed component reconcile -> layout -> GPU commit."
  (when (egaf-live-p app)
    (setf (egaf-app-root-dirty app) t
          (egaf-app-base-dirty app) t)
    (when (egaf--app-has-views-p app)
      (if (egaf--app-active-peer app)
          (setf (egaf-app-dirty app) t)
        (egaf--flush-app app)))))

;;;; Emacs Hybrid Minibuffer Input (Optional Fallback) & Base Mode

(defvar egaf--remote-minibuffer-runner nil
  "Optional `(lambda (session app fn))' running minibuffer callbacks remotely.")

(defun egaf-call-with-minibuffer (app fn)
  "Invoke zero-arg FN safely for Emacs minibuffer prompts from EGAF callbacks.
When called synchronously inside native `egfx' pipe event dispatch, defers FN
onto the top-level Emacs event loop (`run-at-time 0') with `inhibit-quit' nil
and selects APP's host window/frame so minibuffer prompts never block or lose
focus inside `egfx-events' process filters.  Runs synchronously in batch/mock."
  (when (functionp fn)
    (let ((sess egaf--active-remote-session))
      (if (and sess (functionp egaf--remote-minibuffer-runner))
          (funcall egaf--remote-minibuffer-runner sess app fn)
        (let ((run-now
               (lambda ()
                 (let ((inhibit-quit nil))
                   (when (and app (egaf-live-p app))
                     (let* ((buf (egaf-app-buffer app))
                            (win (or (and (window-live-p (egaf-app-window app))
                                          (egaf-app-window app))
                                     (and (buffer-live-p buf)
                                          (get-buffer-window buf t)))))
                       (when (window-live-p win)
                         (let* ((fr (window-frame win))
                                (pf (or (and (fboundp 'frame-parent) (frame-parent fr)) fr)))
                           (when (and (frame-live-p pf) (not (eq (selected-frame) pf)))
                             (select-frame pf))
                           (when (eq (window-frame win) (selected-frame))
                             (select-window win))))))
                   (condition-case nil
                       (funcall fn)
                     (quit nil))))))
          (if (and (not noninteractive)
                   (fboundp 'egfx-in-event-dispatch-p)
                   (egfx-in-event-dispatch-p))
              (progn
                (run-at-time 0 nil run-now)
                nil)
            (funcall run-now)))))))

(defun egaf-prompt-input (app state-key prompt &optional on-submit)
  "Edit text state STATE-KEY on APP using Emacs native minibuffer."
  (egaf-call-with-minibuffer
   app
   (lambda ()
     (let* ((cur (or (egaf-get app state-key) ""))
            (val (read-string prompt cur)))
       (egaf-set app state-key val)
       (when (functionp on-submit)
         (funcall on-submit val))
       val))))

(defun egaf--fallback-non-egaf-buffer (&optional exclude-buf)
  "Return a live non-internal buffer (or `*scratch*') replacing EXCLUDE-BUF."
  (or (cl-find-if
       (lambda (b)
         (and (buffer-live-p b)
              (not (eq b exclude-buf))
              (let ((nm (buffer-name b)))
                (and (not (string-prefix-p " " nm))
                     (not (string= nm "egfx-events"))))
              (with-current-buffer b
                (not (and (derived-mode-p 'egaf-mode)
                          (or (null egaf--buffer-app)
                              (egaf-headless-p egaf--buffer-app)))))))
       (buffer-list))
      (get-buffer-create "*scratch*")))

(defun egaf--yield-dead-buffer-windows (buf)
  "Yield any windows stranded on unmounted `egaf-mode' buffer BUF."
  (when (buffer-live-p buf)
    (dolist (w (get-buffer-window-list buf nil t))
      (when (window-live-p w)
        (if (and (window-parameter w 'window-side)
                 (not (one-window-p t (window-frame w))))
            (ignore-errors (delete-window w))
          (ignore-errors (switch-to-prev-buffer w 'bury))
          (when (eq (window-buffer w) buf)
            (set-window-buffer w (egaf--fallback-non-egaf-buffer buf))))))
    (ignore-errors (bury-buffer buf))))

(defun egaf--drain-retired-canvases (&rest _)
  "Close retired native GPU canvases inside the replacement redisplay turn."
  (remove-hook 'pre-redisplay-functions #'egaf--drain-retired-canvases)
  (when (and (null egaf--retired-buffers) (timerp egaf--retire-timer))
    (ignore-errors (cancel-timer egaf--retire-timer))
    (setq egaf--retire-timer nil))
  (let ((cvs (nreverse egaf--retired-canvases)))
    (setq egaf--retired-canvases nil)
    (dolist (cv cvs)
      (when (and cv (egfx-live-p cv))
        (ignore-errors (egfx-close cv))))))

(defun egaf--on-retire-timer ()
  "Yield windows stranded on dead unmounted buffers and drain retired canvases."
  (setq egaf--retire-timer nil)
  (let ((bufs (nreverse egaf--retired-buffers))
        (yielded nil))
    (setq egaf--retired-buffers nil)
    (dolist (b bufs)
      (when (and (buffer-live-p b)
                 (with-current-buffer b
                   (and (derived-mode-p 'egaf-mode)
                        (null egaf--buffer-app)))
                 (get-buffer-window-list b nil t))
        (setq yielded t)
        (egaf--yield-dead-buffer-windows b)))
    (when (and yielded (not noninteractive))
      (ignore-errors (redisplay))))
  (egaf--drain-retired-canvases))

(defun egaf--retire-canvas (cv &optional buf)
  "Close CV cleanly without exposing BUF before Emacs paints its replacement."
  (when (and cv (egfx-live-p cv))
    (ignore-errors (egfx-set-ime-cursor-rect cv nil))
    (let* ((surf (egfx-canvas-surface cv))
           (be (and surf (egfx-surface-backend surf)))
           (last-g (and surf (egfx-surface-last-geometry surf))))
      (if (and (not noninteractive)
               (display-graphic-p)
               (memq be '(native-gpu native-container))
               last-g
               (plist-get last-g :visible))
          (let ((frozen (copy-sequence last-g)))
            (ignore-errors
              (egfx-configure cv
                              :in (list :rect-fn (lambda () frozen))
                              :on-click nil
                              :on-double-click nil
                              :on-pointer-down nil
                              :on-pointer-up nil
                              :on-hover nil
                              :on-drag nil
                              :on-wheel nil
                              :on-resize nil
                              :on-key nil
                              :on-gamepad nil
                              :on-native-event nil))
            (cl-pushnew cv egaf--retired-canvases :test #'eq)
            (when (and (bufferp buf)
                       (not (eq buf egaf--remounting-buffer)))
              (cl-pushnew buf egaf--retired-buffers :test #'eq))
            (add-hook 'pre-redisplay-functions #'egaf--drain-retired-canvases -90)
            (unless (timerp egaf--retire-timer)
              (setq egaf--retire-timer
                    (run-at-time 0 nil #'egaf--on-retire-timer))))
        (ignore-errors (egfx-close cv))))))

(defun egaf-unmount (app)
  "Cleanly unmount APP, disposing timers, scopes, component instances, and canvas."
  (when (egaf-app-p app)
    (let ((egaf--in-unmount t))
      (when (egaf-live-p app)
        (ignore-errors (run-hook-with-args 'egaf-app-unmount-hook app)))
      (remhash app egaf--app-remote-sessions)
      (let ((dead-keys nil))
        (maphash (lambda (k v)
                   (when (eq v app) (push k dead-keys)))
                 egaf--session-apps)
        (dolist (k dead-keys)
          (remhash k egaf--session-apps)))
      (when-let* ((nm (egaf-app-name app)))
        (when (eq (gethash nm egaf--live-apps) app)
          (remhash nm egaf--live-apps)
          (let ((replacement nil))
            (maphash (lambda (k v)
                       (when (and (null replacement)
                                  (eq (cdr-safe k) nm)
                                  (not (eq v app))
                                  (egaf-live-p v))
                         (setq replacement v)))
                     egaf--session-apps)
            (when replacement
              (puthash nm replacement egaf--live-apps)))))
      (setq egaf--pending-apps (delq app egaf--pending-apps))
      (dolist (entry (egaf-app-overlays app))
        (when-let* ((tm (plist-get (cdr entry) :timer)))
          (when (timerp tm) (ignore-errors (cancel-timer tm)))))
      (setf (egaf-app-overlays app) nil)
      (when (timerp (egaf-app-tooltip-timer app))
        (ignore-errors (cancel-timer (egaf-app-tooltip-timer app)))
        (setf (egaf-app-tooltip-timer app) nil))
      (egaf--cancel-recommit-timer app)
      (egaf--cancel-flush-timer app)
      (when (timerp (egaf-app-persist-timer app))
        (ignore-errors (cancel-timer (egaf-app-persist-timer app)))
        (setf (egaf-app-persist-timer app) nil)
        (egaf--persist-save-now app))
      (when (fboundp 'egaf--dom-cleanup)
        (egaf--dom-cleanup app))
      (setf (egaf-app-dirty-scroll-coords app) nil)
      (when (timerp (egaf-app-poll-timer app))
        (ignore-errors (cancel-timer (egaf-app-poll-timer app)))
        (setf (egaf-app-poll-timer app) nil))
      (when-let* ((sc (egaf-app-scene app))
                  (sb-tms (egaf--scene-scrollbar-timers sc)))
        (maphash (lambda (_k tm)
                   (when (timerp tm) (ignore-errors (cancel-timer tm))))
                 sb-tms)
        (clrhash sb-tms))
      ;; Never unmask a standalone `egaf-mode' buffer during unmount: erase its
      ;; projected DOM shadow text immediately and keep its solid `:bg' stealth
      ;; mask intact so closing or switching windows can never flash DOM glyphs.
      (when-let* ((buf (egaf-app-buffer app)))
        (when (and (not (egaf-app-inline app)) (buffer-live-p buf))
          (with-current-buffer buf
            (when (bound-and-true-p egaf-dom-view-mode)
              (setq-local egaf-dom-view-mode nil))
            (let ((inhibit-read-only t)
                  (inhibit-modification-hooks t)
                  (buffer-undo-list t))
              (remove-overlays)
              (erase-buffer)
              (set-buffer-modified-p nil))
            (if-let* ((bg (plist-get (egaf-app-style app) :bg)))
                (egaf--sync-buffer-bg app bg)
              (setq-local cursor-type nil
                          cursor-in-non-selected-windows nil)))))
      (when (and (egaf-app-inline app) (egaf-app-face-cookie app))
        (when-let* ((buf (egaf-app-buffer app)))
          (when (buffer-live-p buf)
            (with-current-buffer buf
              (ignore-errors
                (face-remap-remove-relative (egaf-app-face-cookie app))))))
        (setf (egaf-app-face-cookie app) nil))
      (when-let* ((reff (egaf-app-root-effect app)))
        (ignore-errors (egaf-reactive-effect-stop reff t))
        (setf (egaf-app-root-effect app) nil))
      (when-let* ((sc (egaf-app-scope app)))
        (ignore-errors (egaf-scope-stop sc))
        (setf (egaf-app-scope app) nil))
      (when (functionp (egaf-app-on-unmount app))
        (ignore-errors (funcall (egaf-app-on-unmount app) app))
        (setf (egaf-app-on-unmount app) nil))
      (when (egaf-app-motion app)
        (egaf--motion-clear (egaf-app-motion app)))
      (let ((buf (egaf-app-buffer app)))
        (dolist (peer (copy-sequence (egaf-app-peers app)))
          (egaf--destroy-peer-view peer buf))
        (setf (egaf-app-peers app) nil
              (egaf-app-window-hosted app) nil)
        (setq egaf--window-hosted-apps (delq app egaf--window-hosted-apps))
        (egaf--update-window-hooks)
        (egaf--unmount-all-instances (egaf-app-instances app))
        (when (hash-table-p (egaf-app-overlay-instances app))
          (egaf--unmount-all-instances (egaf-app-overlay-instances app)))
        (let ((cv (egaf-app-canvas app)))
          (setf (egaf-app-headless app) nil
                (egaf-app-canvas app) nil
                (egaf-app-lbox app) nil
                (egaf-app-base-lbox app) nil
                (egaf-app-raw-tree app) nil
                (egaf-app-base-styled-tree app) nil
                (egaf-app-base-concrete app) nil
                (egaf-app-ov-concrete app) nil
                (egaf-app-concrete-tree app) nil)
          (when (and buf (buffer-live-p buf))
            (with-current-buffer buf
              (setq egaf--emulation-maps nil
                    egaf--inline-apps (delq app egaf--inline-apps))
              (when (eq egaf--buffer-app app)
                (setq egaf--buffer-app nil))))
          (when (and cv (egfx-live-p cv))
            (egaf--retire-canvas cv buf))))))
  t)

(defun egaf--buffer-cleanup ()
  "Buffer-local `kill-buffer-hook' unmounting any live `egaf-app' instances."
  (when (null (buffer-base-buffer))
    (let ((buf (current-buffer)))
      (when egaf--buffer-app
        (egaf-unmount egaf--buffer-app))
      (dolist (inl (copy-sequence egaf--inline-apps))
        (when (egaf-live-p inl)
          (egaf-unmount inl)))
      (setq egaf--inline-apps nil)
      (when (derived-mode-p 'egaf-mode)
        (dolist (w (get-buffer-window-list buf nil t))
          (when (and (window-live-p w)
                     (window-parameter w 'window-side)
                     (not (one-window-p t (window-frame w))))
            (ignore-errors (delete-window w))))))))

(defun egaf--bookmark-make-record ()
  "Construct an Emacs `bookmark.el' record for the current `egaf-mode' buffer."
  (let* ((app (egaf-buffer-app))
         (app-name (and app (egaf-app-name app)))
         (buf-name (buffer-name)))
    (unless app
      (user-error "Current buffer does not host a live EGAF application"))
    (let* ((custom (when (functionp (egaf-app-bookmark-make app))
                     (funcall (egaf-app-bookmark-make app) app)))
           (title (cond
                   ((and (consp custom) (stringp (car custom))) (car custom))
                   (app-name (format "EGAF: %s" app-name))
                   (t (format "EGAF: %s" buf-name))))
           (payload (cond
                     ((and (consp custom) (stringp (car custom))) (cdr custom))
                     ((listp custom) custom)
                     (t (when-let* ((tab (egaf-untracked (egaf-get app :tab))))
                          (list (cons 'tab tab)))))))
      (cons title
            (append (list (cons 'handler #'egaf-bookmark-jump-handler)
                          (cons 'egaf-app app-name)
                          (cons 'egaf-buffer buf-name))
                    payload)))))

(defun egaf-bookmark-jump-handler (bookmark)
  "Restore an EGAF application view from Emacs BOOKMARK (`C-x r b')."
  (let* ((alist (if (and (consp bookmark) (stringp (car bookmark)))
                    (cdr bookmark)
                  bookmark))
         (app-name (alist-get 'egaf-app alist))
         (buf-name (alist-get 'egaf-buffer alist))
         (app (cond
               (app-name (egaf-app-ensure app-name))
               (buf-name (egaf-app-find buf-name))
               (t nil))))
    (unless app
      (user-error "Cannot restore EGAF bookmark for `%S'" (or app-name buf-name)))
    (if (functionp (egaf-app-bookmark-jump app))
        (funcall (egaf-app-bookmark-jump app) app alist)
      (when-let* ((tab (alist-get 'tab alist)))
        (egaf-set app :tab tab)))
    (when-let* ((buf (egaf-app-buffer app)))
      (when (buffer-live-p buf)
        (set-buffer buf)))))

(defvar-keymap egaf-mode-map
  :doc "Base keymap for `egaf-mode' buffers."
  "TAB"       (lambda () (interactive)
                (if (and (bound-and-true-p egaf-dom-enabled)
                         (not (and egaf--buffer-app
                                   (egaf-app-focus-trap-active egaf--buffer-app)))
                         (fboundp 'egaf-dom-next-action))
                    (call-interactively #'egaf-dom-next-action)
                  (when egaf--buffer-app (egaf-focus-next egaf--buffer-app nil))))
  "<backtab>" (lambda () (interactive)
                (if (and (bound-and-true-p egaf-dom-enabled)
                         (not (and egaf--buffer-app
                                   (egaf-app-focus-trap-active egaf--buffer-app)))
                         (fboundp 'egaf-dom-prev-action))
                    (call-interactively #'egaf-dom-prev-action)
                  (when egaf--buffer-app (egaf-focus-next egaf--buffer-app t))))
  "RET"       (lambda () (interactive)
                (when egaf--buffer-app
                  (if (or (egaf--focused-editable-entry egaf--buffer-app)
                          (and (egaf-app-focus-visible egaf--buffer-app)
                               (egaf-app-focused-id egaf--buffer-app))
                          (not (fboundp 'egaf-dom-activate-at-point)))
                      (egaf-activate-focused egaf--buffer-app)
                    (egaf-dom-activate-at-point))))
  "j"         (lambda (&optional arg) (interactive "p")
                (when (fboundp 'egaf-dom-next-line)
                  (egaf-dom-next-line arg)))
  "k"         (lambda (&optional arg) (interactive "p")
                (when (fboundp 'egaf-dom-prev-line)
                  (egaf-dom-prev-line arg)))
  "<escape>"  (lambda () (interactive)
                (when egaf--buffer-app (egaf-dismiss-or-escape egaf--buffer-app)))
  "C-g"       (lambda () (interactive)
                (if (and egaf--buffer-app (egaf-dismiss-or-escape egaf--buffer-app))
                    nil
                  (keyboard-quit)))
  "M-w"       (lambda () (interactive)
                (if (fboundp 'egaf-dom-copy)
                    (call-interactively #'egaf-dom-copy)
                  (when egaf--buffer-app
                    (egaf-copy-focused-or-hovered egaf--buffer-app))))
  "C-y"       (lambda () (interactive)
                (when (fboundp 'egaf-dom-yank)
                  (call-interactively #'egaf-dom-yank)))
  "C-x C-q"   (lambda () (interactive)
                (when (fboundp 'egaf-dom-toggle-edit)
                  (call-interactively #'egaf-dom-toggle-edit)))
  "<remap> <scroll-up-command>"
              (lambda (&optional arg) (interactive "^P")
                (if (fboundp 'egaf-dom-scroll-up)
                    (egaf-dom-scroll-up (and arg (prefix-numeric-value arg)))
                  (scroll-up-command arg)))
  "<remap> <scroll-down-command>"
              (lambda (&optional arg) (interactive "^P")
                (if (fboundp 'egaf-dom-scroll-down)
                    (egaf-dom-scroll-down (and arg (prefix-numeric-value arg)))
                  (scroll-down-command arg)))
  "<remap> <recenter-top-bottom>"
              (lambda (&optional arg) (interactive "P")
                (when (fboundp 'egaf-dom-recenter)
                  (egaf-dom-recenter arg)))
  "<remap> <kill-ring-save>"
              (lambda () (interactive)
                (if (fboundp 'egaf-dom-copy)
                    (call-interactively #'egaf-dom-copy)
                  (when egaf--buffer-app
                    (egaf-copy-focused-or-hovered egaf--buffer-app))))
  "<remap> <yank>"
              (lambda () (interactive)
                (when (fboundp 'egaf-dom-yank)
                  (call-interactively #'egaf-dom-yank)))
  "<remap> <read-only-mode>"
              (lambda () (interactive)
                (when (fboundp 'egaf-dom-toggle-edit)
                  (call-interactively #'egaf-dom-toggle-edit)))
  "C-c v"     (lambda () (interactive)
                (when (fboundp 'egaf-dom-toggle-caret)
                  (call-interactively #'egaf-dom-toggle-caret)))
  "C-c C-j"   (lambda () (interactive)
                (when (fboundp 'egaf-dom-goto-collection)
                  (call-interactively #'egaf-dom-goto-collection)))
  "C-c C-a"   (lambda () (interactive)
                (when (fboundp 'egaf-app-execute-action)
                  (call-interactively #'egaf-app-execute-action)))
  "C-c @"     #'egaf-send-context-at-point
  "<f12>"     (lambda () (interactive)
                (when egaf--buffer-app (egaf-toggle-inspector egaf--buffer-app)))
  "g"         (lambda () (interactive)
                (when egaf--buffer-app (egaf-refresh egaf--buffer-app)))
  "q"         (lambda () (interactive)
                (unless (and egaf--buffer-app
                             (egaf-dismiss-or-escape egaf--buffer-app))
                  (quit-window)))
  "Q"         #'kill-current-buffer
  "C-x C-+"   #'egaf-zoom-in
  "C-x C-="   #'egaf-zoom-in
  "C-x C--"   #'egaf-zoom-out
  "C-x C-0"   #'egaf-zoom-reset)

(defun egaf--sync-window-chrome (buf)
  "Suppress fringes, margins, and scroll-bars on windows showing BUF."
  (when (buffer-live-p buf)
    (dolist (w (get-buffer-window-list buf nil t))
      (when (window-live-p w)
        (set-window-fringes w 0 0)
        (set-window-margins w nil nil)
        (when (fboundp 'set-window-scroll-bars)
          (set-window-scroll-bars w 0 nil 0 nil))))))

(defun egaf--sync-current-buffer-chrome (&optional _win)
  "Sync zero-fringe/margin/scrollbar chrome and ensure GUI mount when visible."
  (when (derived-mode-p 'egaf-mode)
    (when egaf--emulation-maps
      (egaf--ensure-emulation-registered))
    (let ((buf (current-buffer)))
      (egaf--sync-window-chrome buf)
      (when (and (not noninteractive)
                 (not egaf--in-unmount)
                 (not egaf--in-sync-windows)
                 (not (eq buf egaf--remounting-buffer))
                 (not (eq buf egaf--opening-buffer))
                 (not (eq egfx-default-backend 'mock))
                 (not (bound-and-true-p egaf-dom-view-mode)))
        (when-let* ((wins (egaf--live-buffer-windows buf))
                    (gwin (cl-find-if (lambda (w)
                                        (display-graphic-p (window-frame w)))
                                      wins)))
          (cond
           ;; 1. Headless app buffer became visible in a graphic window:
           ;;    promote seamlessly in place so raw DOM buffer never shows!
           ((and (egaf-app-p egaf--buffer-app)
                 (egaf-headless-p egaf--buffer-app)
                 (not (eq (plist-get (egaf-app-host-options egaf--buffer-app)
                                     :backend)
                          'mock)))
            (let ((app egaf--buffer-app))
              (egaf--install-app-keymaps buf app)
              (egaf--attach-canvas-to-app app :window gwin)
              (run-hook-with-args 'egaf-app-mount-hook app)))
           ;; 2. Live window-hosted app buffer re-entered a window (`C-x b', etc.)
           ((and (egaf-app-p egaf--buffer-app)
                 (egaf-live-p egaf--buffer-app)
                 (egaf-app-window-hosted egaf--buffer-app))
            (egaf--sync-app-windows egaf--buffer-app))
           ;; 3. Previously unmounted `egaf-defapp' buffer revisited via `C-x b'
           ((and (null egaf--buffer-app)
                 egaf--buffer-app-name
                 (gethash egaf--buffer-app-name egaf--app-specs)
                 (not (memq buf egaf--retired-buffers)))
            (with-selected-window gwin
              (egaf--invoke-app-opener egaf--buffer-app-name nil)))))))))

(defun egaf--disable-modal ()
  "Keep modal prose, line-wrap, fringes, and margins off in EGAF buffers."
  (when (derived-mode-p 'egaf-mode)
    (when (and (bound-and-true-p auto-modal-mode)
               (fboundp 'auto-modal-mode))
      (auto-modal-mode -1))
    (when (and (bound-and-true-p visual-line-mode)
               (fboundp 'visual-line-mode))
      (visual-line-mode -1))
    (when (and (bound-and-true-p hl-line-mode)
               (fboundp 'hl-line-mode))
      (hl-line-mode -1))
    (when (and (bound-and-true-p display-line-numbers-mode)
               (fboundp 'display-line-numbers-mode))
      (display-line-numbers-mode -1))
    (when (and (bound-and-true-p whitespace-mode)
               (fboundp 'whitespace-mode))
      (whitespace-mode -1))
    (let ((dom-view-p (bound-and-true-p egaf-dom-view-mode)))
      (setq-local cursor-type (when dom-view-p
                                (or (default-value 'cursor-type) '(bar . 2)))
                  cursor-in-non-selected-windows (and dom-view-p t)
                  truncate-lines t
                  word-wrap nil
                  left-fringe-width 0
                  right-fringe-width 0
                  left-margin-width 0
                  right-margin-width 0
                  fringe-indicator-alist nil
                  fringe-cursor-alist nil
                  indicate-empty-lines nil
                  indicate-buffer-boundaries nil
                  show-trailing-whitespace nil
                  vertical-scroll-bar nil
                  horizontal-scroll-bar nil
                  tab-line-format nil))
    (when (and (egaf-app-p egaf--buffer-app)
               (not (egaf-app-inline egaf--buffer-app)))
      (when-let* ((bg (plist-get (egaf-app-style egaf--buffer-app) :bg)))
        (egaf--sync-buffer-bg egaf--buffer-app bg)))
    (egaf--sync-window-chrome (current-buffer))))

(define-derived-mode egaf-mode special-mode "EGAF"
  "Base major mode for GPU-rendered EGAF applications."
  :group 'egaf
  (egaf--disable-modal)
  (setq-local buffer-read-only t
              cursor-type nil
              cursor-in-non-selected-windows nil
              truncate-lines t
              word-wrap nil
              left-fringe-width 0
              right-fringe-width 0
              left-margin-width 0
              right-margin-width 0
              fringe-indicator-alist nil
              fringe-cursor-alist nil
              indicate-empty-lines nil
              indicate-buffer-boundaries nil
              vertical-scroll-bar nil
              horizontal-scroll-bar nil
              show-trailing-whitespace nil
              header-line-format nil
              tab-line-format nil
              bookmark-make-record-function #'egaf--bookmark-make-record)
  (egaf--ensure-emulation-registered)
  (add-hook 'pre-command-hook #'egaf--pre-command-ensure-keymap nil t)
  (add-hook 'after-change-major-mode-hook #'egaf--disable-modal 95 t)
  (add-hook 'window-configuration-change-hook #'egaf--sync-current-buffer-chrome nil t)
  (add-hook 'window-buffer-change-functions #'egaf--sync-current-buffer-chrome nil t)
  (add-hook 'kill-buffer-hook #'egaf--buffer-cleanup nil t))

(defun egaf-buffer-app (&optional buffer)
  "Return the live `egaf-app' mounted in BUFFER (default current buffer)."
  (let ((b (or buffer (current-buffer))))
    (when (buffer-live-p b)
      (with-current-buffer b
        (and (egaf-live-p egaf--buffer-app) egaf--buffer-app)))))

(defun egaf--copy-scroll-offsets (src)
  "Return a shallow copy of `scroll-offsets' hash table SRC."
  (let ((dst (make-hash-table :test #'equal)))
    (when (hash-table-p src)
      (maphash (lambda (k v)
                 (puthash k (if (consp v) (cons (car v) (cdr v)) v) dst))
               src))
    dst))

(defvar egaf--peer-pointer-table (make-hash-table :test #'eq :weakness 'key)
  "Weak per-peer 10-slot pointer, press, and drag capture state table.")

(defvar egaf--peer-memo-table (make-hash-table :test #'eq :weakness 'key)
  "Weak per-peer reconcile, static-node, and layout memoization table.")

(defun egaf--peer-pointer-vec (peer)
  "Return isolated 10-slot pointer/press/drag state vector for PEER."
  (or (gethash peer egaf--peer-pointer-table)
      (puthash peer (vector nil nil nil nil 0.0 0.0 0.0 0.0 nil nil)
               egaf--peer-pointer-table)))

(defun egaf--peer-memo-vec (peer)
  "Return isolated 9-slot reconcile & layout memo vector for PEER."
  (or (gethash peer egaf--peer-memo-table)
      (puthash peer
               (vector (make-hash-table :test #'eq :weakness 'key :size 512)
                       (make-hash-table :test #'eq :weakness 'key :size 512)
                       (make-hash-table :test #'equal :size 64)
                       nil 0.0 0.0 1.0 nil nil)
               egaf--peer-memo-table)))

(defun egaf--swap-peer-slots (app peer)
  "Swap per-window viewport and pointer-capture state between APP and PEER."
  (let ((pv (egaf--peer-pointer-vec peer)))
    (cl-rotatef (egaf-app-window app) (egaf--peer-view-window peer))
    (cl-rotatef (egaf-app-canvas app) (egaf--peer-view-canvas peer))
    (cl-rotatef (egaf-app-scene app) (egaf--peer-view-scene peer))
    (cl-rotatef (egaf-app-motion app) (egaf--peer-view-motion peer))
    (cl-rotatef (egaf-app-lbox app) (egaf--peer-view-lbox peer))
    (cl-rotatef (egaf-app-concrete-tree app) (egaf--peer-view-concrete-tree peer))
    (cl-rotatef (egaf-app-scroll-offsets app) (egaf--peer-view-scroll-offsets peer))
    (cl-rotatef (egaf-app-dirty-scroll-coords app) (egaf--peer-view-dirty-scroll-coords peer))
    (cl-rotatef (egaf-app-width app) (egaf--peer-view-width peer))
    (cl-rotatef (egaf-app-height app) (egaf--peer-view-height peer))
    (cl-rotatef (egaf-app-cached-scale app) (egaf--peer-view-cached-scale peer))
    (cl-rotatef (egaf-app-hovered-key app) (egaf--peer-view-hovered-key peer))
    (cl-rotatef (egaf-app-hovered-keys app) (egaf--peer-view-hovered-keys peer))
    (cl-rotatef (egaf-app-hovered-id app) (egaf--peer-view-hovered-id peer))
    (cl-rotatef (egaf-app-hovered-lbox app) (egaf--peer-view-hovered-lbox peer))
    (cl-rotatef (egaf-app-last-cursor app) (egaf--peer-view-last-cursor peer))
    (cl-rotatef (egaf-app-last-pointer-x app) (egaf--peer-view-last-pointer-x peer))
    (cl-rotatef (egaf-app-last-pointer-y app) (egaf--peer-view-last-pointer-y peer))
    (cl-rotatef (egaf-app-wheel-latch app) (egaf--peer-view-wheel-latch peer))
    (cl-rotatef (egaf-app-recommit-timer app) (egaf--peer-view-recommit-timer peer))
    (cl-rotatef (egaf-app-active-key app) (aref pv 0))
    (cl-rotatef (egaf-app-press-target-key app) (aref pv 1))
    (cl-rotatef (egaf-app-press-click-targets app) (aref pv 2))
    (cl-rotatef (egaf-app-drag-lbox app) (aref pv 3))
    (cl-rotatef (egaf-app-drag-start-x app) (aref pv 4))
    (cl-rotatef (egaf-app-drag-start-y app) (aref pv 5))
    (cl-rotatef (egaf-app-press-down-x app) (aref pv 6))
    (cl-rotatef (egaf-app-press-down-y app) (aref pv 7))
    (cl-rotatef (egaf-app-drag-text-anchor app) (aref pv 8))
    (cl-rotatef (egaf-app-drag-editable app) (aref pv 9))))

(defun egaf--call-with-peer-view (app peer fn)
  "Execute zero-arg FN with PEER temporarily swapped into APP's viewport slots."
  (if (not (and (egaf-app-p app) (egaf--peer-view-p peer)))
      (funcall fn)
    (let* ((mv (egaf--peer-memo-vec peer))
           (ext (egaf--peer-view-external peer))
           (egaf--active-peer peer)
           (egaf--active-remote-session (or (and (consp ext) ext)
                                            egaf--active-remote-session))
           (egaf--layout-isolated-p nil)
           (egaf--layout-memo-table (aref mv 0))
           (egaf--reconcile-static-cache (aref mv 1)))
      (egaf--swap-peer-slots app peer)
      (unwind-protect
          (funcall fn)
        (egaf--swap-peer-slots app peer)))
    (when (and (null (egaf--app-active-peer app))
               (egaf-live-p app)
               (or (egaf-app-dirty app) (egaf-app-root-dirty app)))
      (egaf--schedule-app-flush app))))

(defun egaf--peer-for-canvas (app cv)
  "Return the `egaf--peer-view' on APP owning canvas CV, or nil."
  (and cv (cl-find cv (egaf-app-peers app) :key #'egaf--peer-view-canvas :test #'eq)))

(defun egaf--peer-for-window (app win)
  "Return the `egaf--peer-view' on APP anchored to Emacs WIN, or nil."
  (and win (cl-find win (egaf-app-peers app) :key #'egaf--peer-view-window :test #'eq)))

(defun egaf--activate-peer-view (app peer)
  "Promote secondary split-window PEER to APP's active primary viewport in O(1)."
  (when (and (egaf-app-p app)
             (egaf--peer-view-p peer)
             (memq peer (egaf-app-peers app)))
    (let ((vp-diff (or (> (abs (- (egaf-app-width app)
                                  (egaf--peer-view-width peer)))
                          0.05)
                       (> (abs (- (egaf-app-height app)
                                  (egaf--peer-view-height peer)))
                          0.05)
                       (> (abs (- (egaf-app-cached-scale app)
                                  (egaf--peer-view-cached-scale peer)))
                          0.001))))
      (when (and (egaf-app-scene app)
                 (egaf-app-canvas app)
                 (egfx-live-p (egaf-app-canvas app)))
        (ignore-errors
          (egaf--scene-clear-visual-text (egaf-app-scene app) (egaf-app-canvas app)))
        (ignore-errors
          (egfx-set-ime-cursor-rect (egaf-app-canvas app) nil)))
      (egaf--swap-peer-slots app peer)
      (when vp-diff
        (setf (egaf-app-root-dirty app) t))
      (egaf--sync-ime-cursor-spot app)
      (when (fboundp 'egaf--dom-notify-view-switch)
        (egaf--dom-notify-view-switch app)))
    t))

(defun egaf--focus-canvas-view (app cv)
  "Select CV's window and promote CV to APP's active viewport when clicked."
  (when (and (egaf-live-p app) cv)
    (cond
     ((eq cv (egaf-app-canvas app))
      (let ((win (egaf-app-window app))
            (buf (egaf-app-buffer app)))
        (when (and (window-live-p win)
                   (eq (window-buffer win) buf)
                   (not (eq win (selected-window))))
          (select-window win))))
     (t
      (when-let* ((peer (egaf--peer-for-canvas app cv)))
        (unless (egaf--peer-view-external peer)
          (let ((pwin (egaf--peer-view-window peer))
                (buf (egaf-app-buffer app)))
            (when (and (window-live-p pwin)
                       (eq (window-buffer pwin) buf)
                       (not (eq pwin (selected-window))))
              (select-window pwin)))
          (egaf--activate-peer-view app peer)))))))

(defun egaf--call-with-canvas-view (app cv fn)
  "Run zero-arg FN against whichever view (primary or peer) owns canvas CV."
  (cond
   ((or (null cv) (eq cv (egaf-app-canvas app)))
    (funcall fn))
   (t
    (if-let* ((peer (egaf--peer-for-canvas app cv)))
        (egaf--call-with-peer-view app peer fn)
      (funcall fn)))))

(defun egaf--destroy-peer-view (peer &optional buf)
  "Dispose timers, animations, and GPU canvas owned by secondary PEER."
  (when (egaf--peer-view-p peer)
    (when (timerp (egaf--peer-view-recommit-timer peer))
      (ignore-errors (cancel-timer (egaf--peer-view-recommit-timer peer)))
      (setf (egaf--peer-view-recommit-timer peer) nil))
    (when-let* ((sc (egaf--peer-view-scene peer))
                (sb-tms (egaf--scene-scrollbar-timers sc)))
      (maphash (lambda (_k tm)
                 (when (timerp tm) (ignore-errors (cancel-timer tm))))
               sb-tms)
      (clrhash sb-tms))
    (when (egaf--peer-view-motion peer)
      (ignore-errors (egaf--motion-clear (egaf--peer-view-motion peer)))
      (setf (egaf--peer-view-motion peer) nil))
    (let ((cv (egaf--peer-view-canvas peer)))
      (setf (egaf--peer-view-canvas peer) nil
            (egaf--peer-view-lbox peer) nil
            (egaf--peer-view-concrete-tree peer) nil)
      (when (and cv (egfx-live-p cv))
        (if buf
            (egaf--retire-canvas cv buf)
          (ignore-errors (egfx-set-ime-cursor-rect cv nil))
          (ignore-errors (egfx-close cv)))))))

(defun egaf--flush-peer-view (app peer)
  "Reconcile, lay out, and commit secondary or external PEER for APP."
  (let ((cv (egaf--peer-view-canvas peer))
        (pwin (egaf--peer-view-window peer))
        (ext-p (egaf--peer-view-external peer)))
    (when (and (egaf-live-p app)
               cv (egfx-live-p cv))
      (when (timerp (egaf--peer-view-recommit-timer peer))
        (ignore-errors (cancel-timer (egaf--peer-view-recommit-timer peer)))
        (setf (egaf--peer-view-recommit-timer peer) nil))
      (setf (egaf--peer-view-dirty-scroll-coords peer) nil)
      (let* ((mv (egaf--peer-memo-vec peer))
             (pv (egaf--peer-pointer-vec peer))
             (min-dim (egaf--min-viewport-dim app))
             (pf (and (window-live-p pwin) (window-frame pwin)))
             (sc (if ext-p
                     (egaf--resolve-external-scale app)
                   (egaf-scale (and (frame-live-p pf) (or (frame-parent pf) pf))
                               (egaf-app-scale-spec app))))
             (prev-sc (float (or (egaf--peer-view-cached-scale peer) sc 1.0)))
             (sz (or (egfx-canvas-size cv)
                     (cons (* (egaf--peer-view-width peer) prev-sc)
                           (* (egaf--peer-view-height peer) prev-sc))))
             (raw-w (float (or (car-safe sz) (* (egaf-app-width app) sc) 1000.0)))
             (raw-h (float (or (cdr-safe sz) (* (egaf-app-height app) sc) 680.0)))
             (vw (max min-dim (/ raw-w sc)))
             (vh (max min-dim (/ raw-h sc)))
             (style (egaf-app-style app))
             (same-vp (and (egaf-app-concrete-tree app)
                           (<= (abs (- vw (egaf-app-width app))) 0.05)
                           (<= (abs (- vh (egaf-app-height app))) 0.05)
                           (<= (abs (- sc (egaf-app-cached-scale app))) 0.001)))
             (egaf--reconcile-static-cache (aref mv 1))
             (concrete
              (if same-vp
                  (egaf-app-concrete-tree app)
                (let* ((peer-ctx (list :app app :vw vw :vh vh :ui-scale sc
                                       :style style
                                       :styles (egaf-app-styles app)
                                       :palette (plist-get style :palette)
                                       :aesthetic (plist-get style :aesthetic)))
                       (egaf--current-context peer-ctx)
                       (egaf--current-app app)
                       (app-raw (egaf-app-raw-tree app))
                       (styled-tree
                        (if (and app-raw
                                 (egaf-node-p (aref mv 8))
                                 (eq app-raw (aref mv 3))
                                 (<= (abs (- vw (aref mv 4))) 0.05)
                                 (<= (abs (- vh (aref mv 5))) 0.05)
                                 (<= (abs (- sc (aref mv 6))) 0.001)
                                 (eq style (aref mv 7)))
                            (aref mv 8)
                          (let* ((base-tree (egaf-untracked
                                              (funcall (egaf-app-render-fn app)
                                                       app style vw vh)))
                                 (casc (if-let* ((sheet (egaf-app-styles app)))
                                           (and (egaf-node-p base-tree)
                                                (egaf-css-cascade-tree base-tree sheet))
                                         base-tree)))
                            (aset mv 3 app-raw)
                            (aset mv 4 vw)
                            (aset mv 5 vh)
                            (aset mv 6 sc)
                            (aset mv 7 style)
                            (aset mv 8 casc)
                            casc)))
                       (ov-nodes (egaf--build-runtime-overlay-nodes app style vw vh))
                       (full-raw (cond
                                  ((not (and ov-nodes (egaf-node-p styled-tree)))
                                   styled-tree)
                                  ((memq (egaf-node-type styled-tree) '(box grid))
                                   (egaf--node-make
                                    :type (egaf-node-type styled-tree)
                                    :key (egaf-node-key styled-tree)
                                    :id (egaf-node-id styled-tree)
                                    :props (egaf-node-props styled-tree)
                                    :children (append (egaf-node-children styled-tree)
                                                      ov-nodes)))
                                  (t
                                   (egaf-zstack :key 'egaf-overlay-host
                                                :width 'fill :height 'fill
                                                styled-tree ov-nodes)))))
                  (and (egaf-node-p full-raw)
                       (egaf--expand-for-viewport
                        full-raw peer-ctx app (egaf-app-instances app)
                        (aref mv 2))))))
             (egaf--virtual-row-prepare-sig (cons style vw))
             (egaf--virtual-row-prepare-fn
              (lambda (n) (egaf--prepare-virtual-node n style vw)))
             (egaf--layout-isolated-p nil)
             (egaf--layout-memo-table (aref mv 0))
             (lbox (and concrete
                        (egaf-layout concrete vw vh
                                     :scroll-offsets (egaf--peer-view-scroll-offsets peer)))))
        (setf (egaf--peer-view-cached-scale peer) sc
              (egaf--peer-view-width peer) vw
              (egaf--peer-view-height peer) vh
              (egaf--peer-view-concrete-tree peer) concrete)
        (when lbox
          (setf (egaf--peer-view-lbox peer) lbox)
          (when (and (or (egaf-app-headless app) (null (egaf-app-canvas app)))
                     (eq peer (car (egaf-app-peers app))))
            (setf (egaf-app-lbox app) lbox
                  (egaf-app-concrete-tree app) concrete)
            (egaf--sync-ensure-visible app lbox)
            (egaf--sync-editables app lbox)
            (egaf--sync-focus-trap app lbox)
            (egaf--sync-emulation-keymaps app))
          (when (or (egaf--peer-view-hovered-keys peer)
                    (and (numberp (egaf--peer-view-last-pointer-x peer))
                         (numberp (egaf--peer-view-last-pointer-y peer))))
            (let* ((px (egaf--peer-view-last-pointer-x peer))
                   (py (egaf--peer-view-last-pointer-y peer))
                   (fresh-chain (when (and (numberp px) (numberp py))
                                  (egaf--hit-chain lbox px py)))
                   (fresh-keys
                    (if (and (numberp px) (numberp py))
                        (mapcar #'egaf-lbox-key
                                (cl-remove-if-not #'egaf--interactive-p fresh-chain))
                      (cl-remove-if-not (lambda (k) (egaf--find-lbox-by-key lbox k))
                                        (egaf--peer-view-hovered-keys peer))))
                   (top-lb (and (car fresh-keys) (egaf--find-lbox-by-key lbox (car fresh-keys)))))
              (setf (egaf--peer-view-hovered-keys peer) fresh-keys
                    (egaf--peer-view-hovered-key peer) (car fresh-keys)
                    (egaf--peer-view-hovered-id peer) (and top-lb (egaf-lbox-id top-lb)))
              (when (and (numberp px) (numberp py) (null (aref pv 3)))
                (let ((cur (egaf--cursor-for-chain fresh-chain)))
                  (unless (eq cur (egaf--peer-view-last-cursor peer))
                    (setf (egaf--peer-view-last-cursor peer) cur)
                    (egfx-set-cursor cv cur))))))
          (egaf--scene-flush
           (egaf--peer-view-scene peer) cv lbox (plist-get style :bg)
           (list :hovered-key (egaf--peer-view-hovered-key peer)
                 :hovered-keys (egaf--peer-view-hovered-keys peer)
                 :active-key (aref pv 0)
                 :focused-id (egaf-app-focused-id app)
                 :focus-visible (egaf-app-focus-visible app)
                 :motion (egaf--peer-view-motion peer)
                 :editable-map (egaf-app-editable-map app)
                 :style style
                 :ui-scale sc
                 :inspector nil
                 :file-cache (egaf-app-file-cache app)
                 :on-image-ready (egaf--on-image-ready-for app)))
          (when ext-p
            (egaf--call-with-peer-view
             app peer
             (lambda ()
               (egaf--sync-editables app lbox)
               (egaf--sync-ime-cursor-spot app)))))))))

(defun egaf--handle-remote-key-event (app cv ev)
  "Route remote key-down EV on external canvas CV through APP's keymaps."
  (when (and (egaf-live-p app)
             (eq (plist-get ev :type) 'key-down))
    (let* ((kstr (plist-get ev :key))
           (peer (or (egaf--app-active-peer app)
                     (egaf--peer-for-canvas app cv)))
           (ext-p (and peer (egaf--peer-view-external peer)))
           (ed-focused (egaf--focused-editable-entry app)))
      (when (and (stringp kstr) (not (string-empty-p kstr)))
        (cond
         ;; Never let a remote browser kill or bury the host Emacs buffer.
         ((and ext-p (not ed-focused) (equal kstr "Q"))
          nil)
         ((and ext-p (not ed-focused) (equal kstr "q"))
          (egaf-dismiss-or-escape app))
         ((and (not ed-focused) (member kstr '("<escape>" "ESC")))
          (egaf-dismiss-or-escape app))
         (t
          (when (egaf--peer-view-p peer)
            (egaf--sync-editables app (egaf-app-lbox app)))
          (egaf-dispatch-key app kstr)
          (egaf--sync-ime-cursor-spot app)))))))

(defun egaf--build-app-canvas (app target-in &rest opts)
  "Construct an `egfx-canvas' for APP on TARGET-IN routing events per view."
  (let* ((cv-cell (list nil))
         (resolved-style (egaf-app-style app))
         (cv (egfx-canvas
              :in target-in
              :columns (or (plist-get opts :columns) 60)
              :rows (or (plist-get opts :rows) 14)
              :width (round (or (plist-get opts :width) (egaf-app-width app) 1000.0))
              :height (round (or (plist-get opts :height) (egaf-app-height app) 680.0))
              :backend (plist-get opts :backend)
              :fallback (plist-get opts :fallback)
              :background (plist-get resolved-style :bg)
              :key-mode (or (plist-get opts :key-mode) 'emacs)
              :occlusion (plist-get opts :occlusion)
              :multi-window (or (plist-get opts :multi-window) 'active-only)
              :on-scene (plist-get opts :on-scene)
              :on-click
              (lambda (ev)
                (egaf--with-frame-gc
                  (egaf--focus-canvas-view app (car cv-cell))
                  (egaf--call-with-canvas-view
                   app (car cv-cell)
                   (lambda ()
                     (egaf--handle-click app (egaf--scale-pointer-event app ev))))))
              :on-double-click
              (lambda (ev)
                (egaf--with-frame-gc
                  (egaf--focus-canvas-view app (car cv-cell))
                  (egaf--call-with-canvas-view
                   app (car cv-cell)
                   (lambda ()
                     (egaf--handle-double-click app (egaf--scale-pointer-event app ev))))))
              :on-pointer-down
              (lambda (ev)
                (egaf--with-frame-gc
                  (egaf--focus-canvas-view app (car cv-cell))
                  (egaf--call-with-canvas-view
                   app (car cv-cell)
                   (lambda ()
                     (egaf--handle-pointer-down app (egaf--scale-pointer-event app ev))))))
              :on-pointer-up
              (lambda (ev)
                (egaf--with-frame-gc
                  (egaf--call-with-canvas-view
                   app (car cv-cell)
                   (lambda ()
                     (egaf--handle-pointer-up app (egaf--scale-pointer-event app ev))))))
              :on-hover
              (lambda (ev)
                (egaf--with-frame-gc
                  (egaf--call-with-canvas-view
                   app (car cv-cell)
                   (lambda ()
                     (egaf--handle-hover app (egaf--scale-pointer-event app ev))))))
              :on-drag
              (lambda (ev)
                (egaf--with-frame-gc
                  (egaf--call-with-canvas-view
                   app (car cv-cell)
                   (lambda ()
                     (egaf--handle-drag app (egaf--scale-pointer-event app ev))))))
              :on-wheel
              (lambda (ev)
                (egaf--with-frame-gc
                  (egaf--call-with-canvas-view
                   app (car cv-cell)
                   (lambda ()
                     (egaf--handle-wheel app (egaf--scale-pointer-event app ev t))))))
              :on-resize
              (lambda (_cv w h)
                (when (and (egaf-app-p app) (> w 0) (> h 0))
                  (let ((this-cv (car cv-cell)))
                    (cond
                     ((eq this-cv (egaf-app-canvas app))
                      (let ((sc (egaf-app-effective-scale app)))
                        (setf (egaf-app-cached-scale app) sc
                              (egaf-app-width app) (/ (float w) sc)
                              (egaf-app-height app) (/ (float h) sc)))
                      (when (egaf-live-p app)
                        (egaf-refresh app)))
                     (t
                      (when-let* ((peer (egaf--peer-for-canvas app this-cv)))
                        (let* ((pwin (egaf--peer-view-window peer))
                               (pf (and (window-live-p pwin) (window-frame pwin)))
                               (sc (if (egaf--peer-view-external peer)
                                       (egaf--resolve-external-scale app)
                                     (egaf-scale (and (frame-live-p pf) (or (frame-parent pf) pf))
                                                 (egaf-app-scale-spec app)))))
                          (setf (egaf--peer-view-cached-scale peer) sc
                                (egaf--peer-view-width peer) (/ (float w) sc)
                                (egaf--peer-view-height peer) (/ (float h) sc)))
                        (when (and (egaf-live-p app) (not egaf--in-sync-windows))
                          (egaf--flush-peer-view app peer))))))))
              :on-key
              (lambda (ev)
                (egaf--with-frame-gc
                  (egaf--call-with-canvas-view
                   app (car cv-cell)
                   (lambda ()
                     (run-hook-with-args 'egaf-key-event-hook app ev)
                     (if (functionp (egaf-app-on-key app))
                         (funcall (egaf-app-on-key app) ev)
                       (egaf--handle-remote-key-event app (car cv-cell) ev))))))
              :on-gamepad (egaf-app-on-gamepad app)
              :on-native-event
              (lambda (ev)
                (pcase (plist-get ev :type)
                  ('ime-preedit
                   (egaf--with-frame-gc
                     (egaf--call-with-canvas-view
                      app (car cv-cell)
                      (lambda ()
                        (egaf--handle-ime-preedit app ev)
                        (egaf--sync-ime-cursor-spot app)))))
                  ('text-input
                   (egaf--with-frame-gc
                     (egaf--call-with-canvas-view
                      app (car cv-cell)
                      (lambda ()
                        (let ((txt (plist-get ev :text)))
                          (when (and (stringp txt) (> (length txt) 0))
                            (egaf--sync-editables app (egaf-app-lbox app))
                            (when-let* ((ed (egaf--focused-editable-entry app)))
                              (egaf--editable-store-entry
                               app (append '(:preedit nil :preedit-caret nil) ed))
                              (egaf-editable-type app nil txt)
                              (egaf--sync-ime-cursor-spot app))))))))
                  ('closed
                   (let ((this-cv (car cv-cell)))
                     (cond
                      ((when-let* ((peer (egaf--peer-for-canvas app this-cv)))
                         (setf (egaf-app-peers app) (delq peer (egaf-app-peers app)))
                         (egaf--destroy-peer-view peer)
                         t))
                      ((and (eq this-cv (egaf-app-canvas app))
                            (cl-find-if-not #'egaf--peer-view-external
                                            (egaf-app-peers app)))
                       (let ((next-peer (cl-find-if-not #'egaf--peer-view-external
                                                        (egaf-app-peers app))))
                         (egaf--activate-peer-view app next-peer)
                         (setf (egaf-app-peers app) (delq next-peer (egaf-app-peers app)))
                         (egaf--destroy-peer-view next-peer)))
                      ((and (eq this-cv (egaf-app-canvas app))
                            (egaf-app-peers app))
                       (setf (egaf-app-canvas app) nil
                             (egaf-app-window app) nil
                             (egaf-app-headless app) t))
                      ((egaf-live-p app)
                       (egaf-unmount app))))))))))
    (setcar cv-cell cv)
    cv))

(defun egaf--create-peer-view (app win)
  "Mount and flush a new secondary split-window `egaf--peer-view' on APP for WIN."
  (let* ((buf (egaf-app-buffer app))
         (opts (egaf-app-host-options app))
         (pf (and (window-live-p win) (window-frame win)))
         (sc (egaf-scale (and (frame-live-p pf) (or (frame-parent pf) pf))
                         (egaf-app-scale-spec app)))
         (cv (with-current-buffer buf
               (apply #'egaf--build-app-canvas app win opts)))
         (sz (egfx-canvas-size cv))
         (vw (if (and sz (numberp (car sz)) (> (car sz) 0))
                 (/ (float (car sz)) sc)
               (egaf-app-width app)))
         (vh (if (and sz (numberp (cdr sz)) (> (cdr sz) 0))
                 (/ (float (cdr sz)) sc)
               (egaf-app-height app)))
         (peer (egaf--peer-view-make
                :window win
                :canvas cv
                :scene (egaf--scene-make)
                :scroll-offsets (egaf--copy-scroll-offsets (egaf-app-scroll-offsets app))
                :width vw
                :height vh
                :cached-scale sc)))
    (setf (egaf--peer-view-motion peer)
          (egaf--motion-make
           :canvas cv
           :on-tick (lambda ()
                      (when (and (egaf-live-p app) (egfx-live-p cv))
                        (egaf--call-with-canvas-view
                         app cv
                         (lambda () (egaf--recommit-scene app)))))))
    (setf (egaf-app-peers app) (append (egaf-app-peers app) (list peer)))
    (egaf--flush-peer-view app peer)
    (when (and (buffer-live-p buf)
               (buffer-local-value 'egaf-dom-view-mode buf)
               (egfx-live-p cv))
      (ignore-errors (egfx-configure cv :visible nil)))
    peer))

(cl-defun egaf--attach-remote-peer (app &key id (width 1280.0) (height 800.0) scale on-scene)
  "Attach an external `'remote' peer viewport onto live or headless APP.
WIDTH and HEIGHT are raw CSS viewport dimensions in pixels; logical `dp'
dimensions are derived automatically from APP's resolved UI scale."
  (unless (and (egaf-app-p app) (egaf-live-p app))
    (user-error "Cannot attach remote peer to dead EGAF app: %S" app))
  (let* ((had-views (egaf--app-has-views-p app))
         (buf (egaf-app-buffer app))
         (min-dim (egaf--min-viewport-dim app))
         (raw-w (max min-dim (float (or width 1280.0))))
         (raw-h (max min-dim (float (or height 800.0))))
         (sc (max 0.5 (float (or scale (egaf--resolve-external-scale app) 1.0))))
         (vw (max min-dim (/ raw-w sc)))
         (vh (max min-dim (/ raw-h sc)))
         (cv (with-current-buffer buf
               (egaf--build-app-canvas
                app 'detached
                :backend 'remote
                :width (round raw-w)
                :height (round raw-h)
                :on-scene on-scene)))
         (peer (egaf--peer-view-make
                :window nil
                :external (or id 'remote)
                :canvas cv
                :scene (egaf--scene-make)
                :scroll-offsets (egaf--copy-scroll-offsets (egaf-app-scroll-offsets app))
                :width vw
                :height vh
                :cached-scale sc)))
    (setf (egaf--peer-view-motion peer)
          (egaf--motion-make
           :canvas cv
           :on-tick (lambda ()
                      (when (and (egaf-live-p app) (egfx-live-p cv))
                        (egaf--call-with-canvas-view
                         app cv
                         (lambda () (egaf--recommit-scene app)))))))
    (setf (egaf-app-peers app) (append (egaf-app-peers app) (list peer)))
    (if (or (egaf-app-headless app) (null (egaf-app-raw-tree app)))
        (egaf-refresh app)
      (egaf--flush-peer-view app peer))
    (when (and (egaf-app-headless app) (not had-views))
      (run-hook-with-args 'egaf-app-mount-hook app))
    (cons peer cv)))

(defun egaf--detach-remote-peer (app peer)
  "Detach and destroy external remote PEER from APP."
  (when (and (egaf-app-p app) (egaf--peer-view-p peer))
    (setf (egaf-app-peers app) (delq peer (egaf-app-peers app)))
    (egaf--destroy-peer-view peer)))

(defun egaf--live-buffer-windows (buf)
  "Return all live Emacs windows currently displaying BUF."
  (when (buffer-live-p buf)
    (cl-remove-if-not #'window-live-p (get-buffer-window-list buf nil t))))

(defun egaf--desired-primary-window (app wins)
  "Choose which window in WINS should act as APP's active primary viewport."
  (let ((sel (selected-window)))
    (cond
     ((memq sel wins) sel)
     ((and (minibuffer-window-active-p sel)
           (let ((mw (minibuffer-selected-window)))
             (and (memq mw wins) mw))))
     ((memq (egaf-app-window app) wins) (egaf-app-window app))
     (t (car wins)))))

(defun egaf--sync-app-windows (app)
  "Ensure every live Emacs window showing APP's buffer owns a live GPU viewport."
  (when (and (not egaf--in-sync-windows)
             (egaf-app-p app)
             (egaf-app-window-hosted app)
             (not (egaf-app-headless app))
             (not (egaf-app-inline app))
             (egaf-live-p app))
    (let* ((buf (egaf-app-buffer app))
           (wins (egaf--live-buffer-windows buf)))
      (when (buffer-live-p buf)
        (let* ((cur-win (egaf-app-window app))
               (local-peers (cl-remove-if #'egaf--peer-view-external
                                          (egaf-app-peers app)))
               (desired (and wins (egaf--desired-primary-window app wins))))
          ;; O(1) zero-allocation fast path when window assignment is unchanged.
          (unless (and (eq cur-win desired)
                       (if (null (cdr wins))
                           (null local-peers)
                         (and (= (length local-peers) (1- (length wins)))
                              (cl-every (lambda (p)
                                          (memq (egaf--peer-view-window p) wins))
                                        local-peers)
                              (cl-every #'egfx-live-p
                                        (mapcar #'egaf--peer-view-canvas local-peers)))))
            (let ((egaf--in-sync-windows t))
              (egaf--sync-window-chrome buf)
              ;; 1. Prune local window peers whose window closed or switched buffer.
              (dolist (p (copy-sequence (egaf-app-peers app)))
                (unless (or (egaf--peer-view-external p)
                            (and (memq (egaf--peer-view-window p) wins)
                                 (egfx-live-p (egaf--peer-view-canvas p))))
                  (setf (egaf-app-peers app) (delq p (egaf-app-peers app)))
                  (egaf--destroy-peer-view p)))
              (cond
               ;; 2. Buffer currently offscreen in all windows: keep primary warm.
               ((null wins)
                (setf (egaf-app-window app) nil))
               (t
                ;; 3. Align active primary viewport with `desired'.
                (cond
                 ((and (eq (egaf-app-window app) desired)
                       (egfx-live-p (egaf-app-canvas app)))
                  nil)
                 ;; `desired' already owns a live peer: promote in O(1)!
                 ((when-let* ((existing-peer (egaf--peer-for-window app desired)))
                    (let ((old-still-shown (memq (egaf-app-window app) wins)))
                      (egaf--activate-peer-view app existing-peer)
                      (unless old-still-shown
                        (setf (egaf-app-peers app)
                              (delq existing-peer (egaf-app-peers app)))
                        (egaf--destroy-peer-view existing-peer)))
                    t))
                 ;; Old primary window is STILL displaying `buf' too (e.g. user
                 ;; switched a second window to `buf'): mount new view on
                 ;; `desired' and promote it while keeping old primary as a peer!
                 ((and (memq (egaf-app-window app) wins)
                       (egfx-live-p (egaf-app-canvas app)))
                  (let ((new-peer (egaf--create-peer-view app desired)))
                    (egaf--activate-peer-view app new-peer)))
                 ;; Old primary window is offscreen/gone: re-anchor primary canvas.
                 ((egfx-live-p (egaf-app-canvas app))
                  (setf (egaf-app-window app) desired)
                  (egfx-configure (egaf-app-canvas app)
                                  :in desired
                                  :visible (not (buffer-local-value
                                                 'egaf-dom-view-mode buf)))
                  (when (or (egaf-app-dirty app) (egaf-app-root-dirty app))
                    (egaf--flush-app app))
                  (egfx-refresh (egaf-app-canvas app)))
                 (t
                  (apply #'egaf--attach-canvas-to-app app :window desired
                         (egaf-app-host-options app))))
                ;; Sync primary geometry first so equal-width splits hit the
                ;; zero-reconcile `same-vp' fast path on new peer creation!
                (when (egfx-live-p (egaf-app-canvas app))
                  (egfx-refresh (egaf-app-canvas app)))
                ;; 4. Mount peer views for any remaining split windows showing `buf'.
                (dolist (w wins)
                  (unless (or (eq w (egaf-app-window app))
                              (egaf--peer-for-window app w))
                    (egaf--create-peer-view app w))))))))))))

(defun egaf--hook-sync-windows (&rest _args)
  "Global Emacs hook keeping split windows in sync for all live EGAF buffers."
  (when (and egaf--window-hosted-apps (not egaf--in-sync-windows))
    (dolist (app (copy-sequence egaf--window-hosted-apps))
      (if (and (egaf-app-p app)
               (egaf-app-window-hosted app)
               (egaf-live-p app))
          (ignore-errors (egaf--sync-app-windows app))
        (setq egaf--window-hosted-apps (delq app egaf--window-hosted-apps))))
    (unless egaf--window-hosted-apps
      (egaf--update-window-hooks))))

(defun egaf--update-window-hooks ()
  "Install global EGAF split-window hooks when active, remove when idle."
  (cond
   ((and egaf--window-hosted-apps (not egaf--window-hooks-installed))
    (setq egaf--window-hooks-installed t)
    (add-hook 'pre-redisplay-functions #'egaf--hook-sync-windows -20)
    (add-hook 'window-configuration-change-hook #'egaf--hook-sync-windows)
    (add-hook 'window-buffer-change-functions #'egaf--hook-sync-windows)
    (add-hook 'window-size-change-functions #'egaf--hook-sync-windows))
   ((and (null egaf--window-hosted-apps) egaf--window-hooks-installed)
    (setq egaf--window-hooks-installed nil)
    (remove-hook 'pre-redisplay-functions #'egaf--hook-sync-windows)
    (remove-hook 'window-configuration-change-hook #'egaf--hook-sync-windows)
    (remove-hook 'window-buffer-change-functions #'egaf--hook-sync-windows)
    (remove-hook 'window-size-change-functions #'egaf--hook-sync-windows))))

(cl-defun egaf--attach-canvas-to-app (app &key window in backend fallback
                                          (columns 60) (rows 14)
                                          (multi-window 'active-only)
                                          (occlusion t) (key-mode 'emacs))
  "Attach a live `egfx-canvas' to APP (promoting a headless app seamlessly)."
  (let* ((buf (egaf-app-buffer app))
         (use-mock (or (eq backend 'mock) (eq egfx-default-backend 'mock)))
         (eff-backend (or backend (if use-mock 'mock 'native-gpu)))
         (eff-fallback (or fallback (if use-mock '(mock) '(ascii))))
         (target-in (cond
                     (in in)
                     (use-mock 'detached)
                     (t (or window (get-buffer-window buf) (selected-window)))))
         (win-hosted-p (and (windowp target-in)
                            (not (or (eq in 'point) (overlayp in)))
                            t))
         (width (round (or (egaf-app-width app) 1000.0)))
         (height (round (or (egaf-app-height app) 680.0)))
         (resolved-style (egaf-app-style app))
         (host-opts (list :columns columns :rows rows
                          :width width :height height
                          :backend eff-backend :fallback eff-fallback
                          :key-mode key-mode :occlusion occlusion
                          :multi-window multi-window)))
    ;; Dispose timers, motion state, peers, and retained GPU diff cache from any
    ;; prior canvas so the freshly created canvas receives 100% of items, groups,
    ;; bg, and visual-text overlays on its first flush.
    (egaf--cancel-recommit-timer app)
    (egaf--cancel-flush-timer app)
    (dolist (peer (copy-sequence (egaf-app-peers app)))
      (egaf--destroy-peer-view peer))
    (setf (egaf-app-peers app) nil)
    (when (timerp (egaf-app-persist-timer app))
      (ignore-errors (cancel-timer (egaf-app-persist-timer app)))
      (setf (egaf-app-persist-timer app) nil)
      (egaf--persist-save-now app))
    (when (egaf-app-motion app)
      (egaf--motion-clear (egaf-app-motion app))
      (setf (egaf-app-motion app) nil))
    (egaf--scene-reset (egaf-app-scene app))
    (when (fboundp 'egaf--dom-reset-visuals)
      (egaf--dom-reset-visuals app))
    (setf (egaf-app-window app) (and (windowp target-in) target-in)
          (egaf-app-window-hosted app) win-hosted-p
          (egaf-app-host-options app) host-opts
          (egaf-app-headless app) nil
          (egaf-app-inline app) (or (eq in 'point) (overlayp in))
          (egaf-app-root-dirty app) t
          (egaf-app-hovered-key app) nil
          (egaf-app-hovered-keys app) nil
          (egaf-app-hovered-id app) nil
          (egaf-app-hovered-lbox app) nil
          (egaf-app-active-key app) nil
          (egaf-app-press-target-key app) nil
          (egaf-app-press-click-targets app) nil
          (egaf-app-last-cursor app) 'default)
    (with-current-buffer buf
      (unless (egaf-app-inline app)
        (egaf--sync-window-chrome buf))
      (add-hook 'kill-buffer-hook #'egaf--buffer-cleanup nil t)
      (let ((cv (apply #'egaf--build-app-canvas app target-in host-opts)))
        (when-let* ((sz (egfx-canvas-size cv)))
          (when (and (numberp (car sz)) (> (car sz) 0)
                     (numberp (cdr sz)) (> (cdr sz) 0))
            (let ((sc (egaf-app-effective-scale app)))
              (setf (egaf-app-cached-scale app) sc
                    (egaf-app-width app) (/ (float (car sz)) sc)
                    (egaf-app-height app) (/ (float (cdr sz)) sc)))))
        (setf (egaf-app-canvas app) cv
              (egaf-app-motion app)
              (egaf--motion-make
               :canvas cv
               :on-tick (lambda ()
                          (when (and (egaf-live-p app) (egfx-live-p cv))
                            (egaf--call-with-canvas-view
                             app cv
                             (lambda () (egaf--recommit-scene app)))))))
        (if (egaf-app-inline app)
            (cl-pushnew app egaf--inline-apps)
          (setq egaf--buffer-app app)
          (when (egaf-app-name app)
            (setq-local egaf--buffer-app-name (egaf-app-name app))))
        (when win-hosted-p
          (cl-pushnew app egaf--window-hosted-apps :test #'eq)
          (egaf--update-window-hooks))
        (egaf--sync-buffer-bg app (plist-get resolved-style :bg))
        (when (and (bound-and-true-p egaf-dom-view-mode) (egfx-live-p cv))
          (ignore-errors (egfx-configure cv :visible nil)))
        (when (and (not use-mock) (display-graphic-p))
          (let ((be (plist-get (egfx-canvas-info cv) :backend)))
            (unless (memq be '(native-gpu native-container))
              (message "[egaf] Hardware GPU backend unavailable (active: %s); run M-x egfx-install-native RET egfx or M-x egfx-doctor"
                       be)))))
      (egaf-refresh app)
      (when win-hosted-p
        (egaf--sync-app-windows app))
      (when egaf--retired-canvases
        (egaf--drain-retired-canvases)))
    app))

(cl-defun egaf-mount (&key name buffer window in render state store styles
                           palette aesthetic typography style-overrides
                           backend fallback headless
                           node sync-keys
                           (scale 'inherit)
                           (width 1000) (height 680)
                           (columns 60) (rows 14)
                           (multi-window 'active-only) (occlusion t)
                           (key-mode 'emacs) on-gamepad on-key
                           on-escape on-unmount)
  "Mount a reactive EGAF application on an `egfx-canvas' (or `:headless t').
IN specifies target host (`window' default, `point' for inline document
embedding, `detached', or any `egfx-canvas' `:in' target).
RENDER is `(lambda (app style width height) -> egaf-node)'."
  (unless (functionp render)
    (user-error "egaf-mount requires a :render function"))
  (let* ((buf (or buffer (current-buffer)))
         (pal-source palette)
         (init-pal (cond
                    ((and (keywordp palette) (not (memq palette '(:dark :light :emacs))))
                     (or (plist-get state palette) egaf-default-palette))
                    ((egaf-signal-p palette)
                     (or (egaf-untracked (egaf-value palette)) egaf-default-palette))
                    (t (or palette egaf-default-palette))))
         (typo-source typography)
         (init-typo (cond
                     ((keywordp typography)
                      (or (plist-get state typography) egaf-default-typography))
                     ((egaf-signal-p typography)
                      (or (egaf-untracked (egaf-value typography)) egaf-default-typography))
                     (t typography)))
         (pal-spec init-pal)
         (aes-spec (or aesthetic egaf-default-aesthetic))
         (typo-spec init-typo)
         (resolved-style (egaf-style-resolve pal-spec aes-spec style-overrides typo-spec))
         (compiled-styles (and styles
                               (if (egaf-css-stylesheet-p styles)
                                   styles
                                 (egaf-stylesheet styles))))
         (st-tbl (make-hash-table :test #'equal))
         (inline-p (or (eq in 'point) (overlayp in)))
         (app (egaf--app-make
               :name name
               :headless (not (null headless))
               :inline inline-p
               :buffer buf
               :window window
               :render-fn render
               :action-table (make-hash-table :test #'eq)
               :query-table (make-hash-table :test #'eq)
               :palette-spec pal-spec
               :palette-source pal-source
               :aesthetic-spec aes-spec
               :typography-spec typo-spec
               :typography-source typo-source
               :style-overrides style-overrides
               :style resolved-style
               :styles compiled-styles
               :store store
               :state st-tbl
               :scope (egaf-effect-scope :detached t)
               :instances (make-hash-table :test #'equal)
               :scroll-offsets (make-hash-table :test #'equal)
               :editable-map (make-hash-table :test #'equal)
               :scene (egaf--scene-make)
               :file-cache (make-hash-table :test #'equal)
               :width (float width)
               :height (float height)
               :scale-spec scale
               :cached-scale (egaf-scale nil scale)
               :node (if (or (null node) (equal node "local")) nil node)
               :sync-keys sync-keys
               :on-escape on-escape
               :on-unmount on-unmount
               :on-gamepad on-gamepad
               :on-key on-key)))
    (setf (egaf-app-motion app)
          (egaf--motion-make
           :canvas nil
           :on-tick (lambda ()
                      (when (egaf-live-p app)
                        (egaf--recommit-scene app)))))
    (let ((p state))
      (while p
        (puthash (car p)
                 (egaf--ref-create :value (cadr p) :test #'equal)
                 st-tbl)
        (setq p (cddr p))))
    (when (or (and (keywordp pal-source)
                   (not (memq pal-source '(:dark :light :emacs))))
              (egaf-signal-p pal-source))
      (egaf-scope-run
       (egaf-app-scope app)
       (lambda ()
         (egaf-watch
          (if (keywordp pal-source)
              (lambda () (egaf-get app pal-source))
            pal-source)
          (lambda (th _old)
            (when th (egaf-set-palette app th)))))))
    (when (or (keywordp typo-source)
              (egaf-signal-p typo-source))
      (egaf-scope-run
       (egaf-app-scope app)
       (lambda ()
         (egaf-watch
          (if (keywordp typo-source)
              (lambda () (egaf-get app typo-source))
            typo-source)
          (lambda (tp _old)
            (when tp (egaf-set-typography app tp)))))))
    (when headless
      (setf (egaf-app-host-options app)
            (list :columns columns :rows rows
                  :width (round (float width)) :height (round (float height))
                  :backend backend :fallback fallback
                  :key-mode key-mode :occlusion occlusion
                  :multi-window multi-window)))
    (with-current-buffer buf
      (when (and (not inline-p) egaf--buffer-app)
        (let ((egaf--remounting-buffer buf))
          (egaf-unmount egaf--buffer-app)))
      (add-hook 'kill-buffer-hook #'egaf--buffer-cleanup nil t)
      (if inline-p
          (cl-pushnew app egaf--inline-apps)
        (setq egaf--buffer-app app)
        (when name
          (setq-local egaf--buffer-app-name name))))
    (egaf--sync-buffer-bg app (plist-get resolved-style :bg))
    (when name
      (if-let* ((sctx egaf--session-open-context)
                (sess (plist-get sctx :session)))
          (progn
            (puthash (cons sess name) app egaf--session-apps)
            (puthash app sess egaf--app-remote-sessions)
            (let ((cur (gethash name egaf--live-apps)))
              (unless (and (egaf-app-p cur) (egaf-live-p cur))
                (puthash name app egaf--live-apps))))
        (puthash name app egaf--live-apps)))
    (when (and sync-keys (functionp egaf-state-sync-function))
      (dolist (k sync-keys)
        (ignore-errors (funcall egaf-state-sync-function 'hydrate app k))))
    (unless headless
      (egaf--attach-canvas-to-app
       app :window window :in in :backend backend :fallback fallback
       :columns columns :rows rows
       :multi-window multi-window :occlusion occlusion :key-mode key-mode))
    app))

;;;; App Registry, Programmable Action/Query Bus & Keymaps

(defun egaf--norm-id (id)
  "Normalize action or query ID (keyword, symbol, or string) to a `:keyword'."
  (cond
   ((keywordp id) id)
   ((symbolp id) (intern (concat ":" (symbol-name id))))
   ((stringp id)
    (let ((s (string-trim id)))
      (intern (if (string-prefix-p ":" s) s (concat ":" s)))))
   (t (user-error "Invalid EGAF action/query identifier: %S" id))))

(defun egaf--fn-first-doc-line (fn)
  "Extract single-line summary docstring from FN, or empty string."
  (let ((raw (and (functionp fn) (ignore-errors (documentation fn t)))))
    (if (and (stringp raw) (not (string-empty-p raw)))
        (car (split-string raw "\n"))
      "")))

(defun egaf--parse-action-spec (entry &optional custom-p)
  "Normalize action ENTRY into `(:id ID :fn FN :doc DOC :keys KEYS :custom P)'."
  (when (consp entry)
    (let* ((id (egaf--norm-id (car entry)))
           (cons-fn-p (functionp (cdr entry)))
           (fn (if cons-fn-p (cdr entry) (cadr entry)))
           (pl (unless cons-fn-p (cddr entry)))
           (doc (or (plist-get pl :doc) (egaf--fn-first-doc-line fn)))
           (keys (plist-get pl :keys)))
      (when (functionp fn)
        (list :id id :fn fn :doc (or doc "") :keys keys :custom (not (null custom-p)))))))

(defun egaf--parse-query-spec (entry &optional custom-p)
  "Normalize query spec ENTRY into `(:id ID :fn FN :doc DOC :custom P)'."
  (when (consp entry)
    (let* ((id (egaf--norm-id (car entry)))
           (cons-fn-p (functionp (cdr entry)))
           (fn (if cons-fn-p (cdr entry) (cadr entry)))
           (pl (unless cons-fn-p (cddr entry)))
           (doc (or (plist-get pl :doc) (egaf--fn-first-doc-line fn))))
      (when (functionp fn)
        (list :id id :fn fn :doc (or doc "") :custom (not (null custom-p)))))))

(defun egaf--install-actions-on-app (app specs &optional custom-p)
  "Install list of action SPECS onto live APP."
  (let ((tbl (egaf-app-action-table app))
        (order (egaf-app-action-order app)))
    (dolist (raw specs)
      (when-let* ((norm (if (and (consp raw) (eq (car raw) :id))
                            raw
                          (egaf--parse-action-spec raw custom-p)))
                  (id (plist-get norm :id)))
        (puthash id norm tbl)
        (unless (memq id order)
          (setq order (append order (list id))))))
    (setf (egaf-app-action-order app) order)))

(defun egaf--install-queries-on-app (app specs &optional custom-p)
  "Install list of query SPECS onto live APP."
  (let ((tbl (egaf-app-query-table app))
        (order (egaf-app-query-order app)))
    (dolist (raw specs)
      (when-let* ((norm (if (and (consp raw) (eq (car raw) :id))
                            raw
                          (egaf--parse-query-spec raw custom-p)))
                  (id (plist-get norm :id)))
        (puthash id norm tbl)
        (unless (memq id order)
          (setq order (append order (list id))))))
    (setf (egaf-app-query-order app) order)))

(defun egaf--resolve-user-keymap (km-spec)
  "Resolve KM-SPEC (keymap object or bound keymap variable symbol) to keymap."
  (cond
   ((keymapp km-spec) km-spec)
   ((and (symbolp km-spec) (boundp km-spec) (keymapp (symbol-value km-spec)))
    (symbol-value km-spec))
   (t nil)))

(defun egaf--transient-item-binding (app-name it)
  "Compile transient row item IT for APP-NAME into `(VEC . COMMAND)' or nil."
  (when (and (consp it) (stringp (car it)) (not (string-empty-p (car it))))
    (when-let* ((vec (ignore-errors (kbd (car it)))))
      (when (> (length vec) 0)
        (let* ((rest (nthcdr 2 it))
               (is-act (eq (car rest) :action)))
          (if is-act
              (let ((act (cadr rest))
                    (args (plist-get (cddr rest) :args)))
                (cons vec
                      (lambda ()
                        (interactive)
                        (let* ((ba (egaf-buffer-app))
                               (aid (egaf--norm-id act))
                               (target (if (and ba (gethash aid (egaf-app-action-table ba)))
                                           ba
                                         app-name)))
                          (apply #'egaf-app-call target act args)))))
            (let* ((raw-cmd (car rest))
                   (cmd (if (and (consp raw-cmd)
                                 (memq (car raw-cmd) '(function quote)))
                            (cadr raw-cmd)
                          raw-cmd)))
              (when cmd
                (cons vec
                      (if (or (symbolp cmd) (commandp cmd))
                          cmd
                        (lambda ()
                          (interactive)
                          (when (functionp cmd)
                            (funcall cmd)))))))))))))

(defun egaf--register-app-transient (app-name panel-sym banner-fn rows)
  "Register `egaf-ui-define-transient' PANEL-SYM for APP-NAME and sync live maps."
  (puthash app-name
           (list :panel panel-sym :banner banner-fn :rows rows)
           egaf--app-transients)
  (dolist (sym (list app-name (intern (format "%s-sidebar" app-name))))
    (when-let* ((live (egaf-app-find sym))
                (buf (egaf-app-buffer live)))
      (when (buffer-live-p buf)
        (egaf--install-app-keymaps buf live))))
  panel-sym)

(defun egaf--install-app-keymaps (buf app)
  "Compose `:keymap', action `:keys', `:shortcuts', transient keys, and mode map."
  (when (and (buffer-live-p buf) (egaf-app-p app))
    (with-current-buffer buf
      (let* ((maps nil)
             (app-name (egaf-app-name app))
             (own-tr (and app-name (gethash app-name egaf--app-transients)))
             (parent-tr
              (and (null own-tr)
                   app-name
                   (string-suffix-p "-sidebar" (symbol-name app-name))
                   (gethash (intern (string-remove-suffix
                                     "-sidebar" (symbol-name app-name)))
                            egaf--app-transients)))
             (user-km (egaf--resolve-user-keymap (egaf-app-keymap app)))
             (act-km (make-sparse-keymap))
             (has-act-keys nil)
             (sc-km (make-sparse-keymap))
             (has-sc nil)
             (tr-km (make-sparse-keymap))
             (has-tr nil))
        (when-let* ((panel (plist-get (or own-tr parent-tr) :panel)))
          (setq has-tr t)
          (define-key tr-km (kbd "?") panel))
        (when own-tr
          (dolist (row (plist-get own-tr :rows))
            (dolist (grp row)
              (dolist (it (cdr grp))
                (when-let* ((cell (egaf--transient-item-binding app-name it))
                            (vec (car cell))
                            (cmd (cdr cell)))
                  (unless (eq (lookup-key egaf-mode-map vec) cmd)
                    (setq has-tr t)
                    (define-key tr-km vec cmd)))))))
        (dolist (pair (egaf-app-shortcuts app))
          (let ((kstr (car pair))
                (handler (cdr pair)))
            (when (and (stringp kstr) (functionp handler))
              (setq has-sc t)
              (define-key sc-km (kbd kstr)
                          (lambda ()
                            (interactive)
                            (when-let* ((a (egaf-buffer-app)))
                              (funcall handler a)))))))
        (dolist (id (egaf-app-action-order app))
          (when-let* ((ent (gethash id (egaf-app-action-table app)))
                      (ks (plist-get ent :keys)))
            (dolist (kstr (if (listp ks) ks (list ks)))
              (when (and (stringp kstr) (not (string-empty-p kstr)))
                (setq has-act-keys t)
                (let ((act-id id))
                  (define-key act-km (kbd kstr)
                              (lambda ()
                                (interactive)
                                (when-let* ((a (egaf-buffer-app)))
                                  (egaf-app-call a act-id)))))))))
        (when has-tr (push tr-km maps))
        (when has-sc (push sc-km maps))
        (when has-act-keys (push act-km maps))
        (when user-km (push user-km maps))
        (use-local-map
         (if maps
             (make-composed-keymap maps egaf-mode-map)
           egaf-mode-map))))))

(defun egaf--register-app-spec (name &rest plist)
  "Register `egaf-defapp' specification PLIST under symbol NAME."
  (puthash name (append (list :name name) plist) egaf--app-specs)
  name)

(defun egaf--invoke-app-opener (name headless-p)
  "Invoke registered opener for app symbol NAME with HEADLESS-P."
  (when-let* ((spec (gethash name egaf--app-specs))
              (opener (plist-get spec :opener)))
    (funcall opener headless-p)))

(defun egaf-registered-apps ()
  "Return sorted list of application symbols registered via `egaf-defapp'."
  (let ((names nil))
    (maphash (lambda (k _v) (push k names)) egaf--app-specs)
    (sort names (lambda (a b) (string< (symbol-name a) (symbol-name b))))))

(defun egaf--all-live-apps (&optional app-name)
  "Return deduplicated list of all live primary and session `egaf-app' instances.
When APP-NAME symbol is non-nil, restrict results to instances of APP-NAME."
  (let ((seen (make-hash-table :test #'eq))
        (out nil))
    (cl-flet ((collect (app)
                (when (and (egaf-app-p app)
                           (egaf-live-p app)
                           (not (gethash app seen))
                           (or (null app-name) (eq (egaf-app-name app) app-name)))
                  (puthash app t seen)
                  (push app out))))
      (if app-name
          (collect (gethash app-name egaf--live-apps))
        (maphash (lambda (_k app) (collect app)) egaf--live-apps))
      (maphash (lambda (_k app) (collect app)) egaf--session-apps))
    (nreverse out)))

(defun egaf--open-session-app (app-name session-id &optional buffer-name)
  "Return or headlessly mount an isolated `egaf-app' for APP-NAME and SESSION-ID."
  (or (let ((hit (gethash (cons session-id app-name) egaf--session-apps)))
        (and (egaf-app-p hit) (egaf-live-p hit) hit))
      (progn
        (unless (gethash app-name egaf--app-specs)
          (when (locate-library (symbol-name app-name))
            (require app-name nil t)))
        (unless (gethash app-name egaf--app-specs)
          (user-error "EGAF application `%s' is not registered" app-name))
        (let* ((bname (or buffer-name
                          (format " *egaf-session:%s:%s*" app-name session-id)))
               (egaf--session-open-context
                (list :session session-id :buffer bname))
               (egaf--active-remote-session session-id))
          (egaf--invoke-app-opener app-name t)))))

(defun egaf-app-find (&optional app-or-name)
  "Resolve APP-OR-NAME (`egaf-app', symbol, buffer, string, or nil) to live app."
  (cond
   ((null app-or-name)
    (egaf-buffer-app))
   ((egaf-app-p app-or-name)
    (and (egaf-live-p app-or-name) app-or-name))
   ((bufferp app-or-name)
    (egaf-buffer-app app-or-name))
   ((stringp app-or-name)
    (when-let* ((b (get-buffer app-or-name)))
      (egaf-buffer-app b)))
   ((symbolp app-or-name)
    (or (and egaf--active-remote-session
             (let ((sa (gethash (cons egaf--active-remote-session app-or-name)
                                egaf--session-apps)))
               (and (egaf-live-p sa) sa)))
        (let ((live (gethash app-or-name egaf--live-apps)))
          (and (egaf-live-p live) live))
        (let ((any-sess nil))
          (maphash (lambda (k v)
                     (when (and (null any-sess)
                                (eq (cdr-safe k) app-or-name)
                                (egaf-live-p v))
                       (setq any-sess v)))
                   egaf--session-apps)
          any-sess)
        (when-let* ((spec (gethash app-or-name egaf--app-specs))
                    (bname (plist-get spec :buffer))
                    (b (and (stringp bname) (get-buffer bname))))
          (egaf-buffer-app b))
        (when-let* ((b (get-buffer (format "*%s*" app-or-name))))
          (egaf-buffer-app b))))
   (t nil)))

(cl-defun egaf-app-ensure (app-name &key headless)
  "Return live `egaf-app' for APP-NAME, starting or promoting it if needed.
When HEADLESS is non-nil and APP-NAME is not yet running, boots APP-NAME
silently in the background without opening a window or GPU canvas."
  (if (not (symbolp app-name))
      (or (egaf-app-find app-name)
          (user-error "Cannot ensure non-symbol EGAF app `%S'" app-name))
    (let ((existing (egaf-app-find app-name)))
      (cond
       ((and existing (or headless (not (egaf-headless-p existing))))
        existing)
       (t
        (unless (gethash app-name egaf--app-specs)
          (when (locate-library (symbol-name app-name))
            (require app-name nil t)))
        (unless (gethash app-name egaf--app-specs)
          (user-error "EGAF application `%s' is not registered" app-name))
        (egaf--invoke-app-opener app-name (not (null headless))))))))

(cl-defun egaf-register-action (app-name action fn &key doc keys)
  "Register or override programmable ACTION on APP-NAME (`egaf-defapp' or app).
FN is called as `(FN APP &rest ARGS)'.  When KEYS (a key string or list of
key strings) is provided, binds it in APP-NAME's buffer keymap automatically."
  (unless (functionp fn)
    (user-error "egaf-register-action: FN must be a function"))
  (let* ((norm (list :id (egaf--norm-id action)
                     :fn fn
                     :doc (or doc (egaf--fn-first-doc-line fn))
                     :keys keys
                     :custom t))
         (id (plist-get norm :id))
         (sym (if (egaf-app-p app-name) (egaf-app-name app-name) app-name)))
    (when (symbolp sym)
      (let* ((cur (gethash sym egaf--custom-actions))
             (filtered (cl-remove id cur :key (lambda (e) (plist-get e :id)))))
        (puthash sym (append filtered (list norm)) egaf--custom-actions)))
    (when-let* ((live (egaf-app-find app-name)))
      (egaf--install-actions-on-app live (list norm) t)
      (egaf--install-app-keymaps (egaf-app-buffer live) live))
    id))

(cl-defun egaf-register-query (app-name query fn &key doc)
  "Register or override domain QUERY on APP-NAME (`egaf-defapp' or live app).
FN is called as `(FN APP &rest ARGS)' and returns pure Elisp data."
  (unless (functionp fn)
    (user-error "egaf-register-query: FN must be a function"))
  (let* ((norm (list :id (egaf--norm-id query)
                     :fn fn
                     :doc (or doc (egaf--fn-first-doc-line fn))
                     :custom t))
         (id (plist-get norm :id))
         (sym (if (egaf-app-p app-name) (egaf-app-name app-name) app-name)))
    (when (symbolp sym)
      (let* ((cur (gethash sym egaf--custom-queries))
             (filtered (cl-remove id cur :key (lambda (e) (plist-get e :id)))))
        (puthash sym (append filtered (list norm)) egaf--custom-queries)))
    (when-let* ((live (egaf-app-find app-name)))
      (egaf--install-queries-on-app live (list norm) t))
    id))

(defun egaf-app-actions (&optional app-or-name)
  "Return self-documenting action catalog `((ID :doc DOC :keys KEYS) ...)'."
  (if-let* ((live (egaf-app-find app-or-name)))
      (cl-loop for id in (egaf-app-action-order live)
               for ent = (gethash id (egaf-app-action-table live))
               when ent
               collect (list id
                             :doc (plist-get ent :doc)
                             :keys (plist-get ent :keys)
                             :custom (plist-get ent :custom)))
    (when (symbolp app-or-name)
      (unless (gethash app-or-name egaf--app-specs)
        (when (locate-library (symbol-name app-or-name))
          (require app-or-name nil t)))
      (let* ((spec (gethash app-or-name egaf--app-specs))
             (base (and spec (plist-get spec :actions)))
             (cust (gethash app-or-name egaf--custom-actions))
             (tbl (make-hash-table :test #'eq))
             (order nil))
        (dolist (raw (if (functionp base) (funcall base) base))
          (when-let* ((n (egaf--parse-action-spec raw nil))
                      (id (plist-get n :id)))
            (puthash id n tbl)
            (unless (memq id order) (push id order))))
        (setq order (nreverse order))
        (dolist (n cust)
          (let ((id (plist-get n :id)))
            (puthash id n tbl)
            (unless (memq id order) (setq order (append order (list id))))))
        (mapcar (lambda (id)
                  (let ((ent (gethash id tbl)))
                    (list id
                          :doc (plist-get ent :doc)
                          :keys (plist-get ent :keys)
                          :custom (plist-get ent :custom))))
                order)))))

(defconst egaf--builtin-queries
  '((:state   :doc "Untracked reactive `:state' snapshot plist")
    (:store   :doc "Untracked `:store' snapshot plist")
    (:stats   :doc "Runtime render, layout, focus, and headless diagnostics")
    (:nodes   :doc "Laid-out semantic `:id' nodes with types, labels, and rects")
    (:actions :doc "Registered programmable actions with docs and shortcut keys")
    (:queries :doc "Registered domain and built-in introspection queries"))
  "Built-in introspection queries available on every EGAF application.")

(defun egaf-app-queries (&optional app-or-name)
  "Return self-documenting query catalog `((ID :doc DOC) ...)' for APP-OR-NAME."
  (let ((domain
         (if-let* ((live (egaf-app-find app-or-name)))
             (cl-loop for id in (egaf-app-query-order live)
                      for ent = (gethash id (egaf-app-query-table live))
                      when ent
                      collect (list id
                                    :doc (plist-get ent :doc)
                                    :custom (plist-get ent :custom)))
           (when (symbolp app-or-name)
             (unless (gethash app-or-name egaf--app-specs)
               (when (locate-library (symbol-name app-or-name))
                 (require app-or-name nil t)))
             (let* ((spec (gethash app-or-name egaf--app-specs))
                    (base (and spec (plist-get spec :queries)))
                    (cust (gethash app-or-name egaf--custom-queries))
                    (tbl (make-hash-table :test #'eq))
                    (order nil))
               (dolist (raw (if (functionp base) (funcall base) base))
                 (when-let* ((n (egaf--parse-query-spec raw nil))
                             (id (plist-get n :id)))
                   (puthash id n tbl)
                   (unless (memq id order) (push id order))))
               (setq order (nreverse order))
               (dolist (n cust)
                 (let ((id (plist-get n :id)))
                   (puthash id n tbl)
                   (unless (memq id order) (setq order (append order (list id))))))
               (mapcar (lambda (id)
                         (let ((ent (gethash id tbl)))
                           (list id
                                 :doc (plist-get ent :doc)
                                 :custom (plist-get ent :custom))))
                       order))))))
    (append domain
            (cl-remove-if (lambda (bq) (assq (car bq) domain))
                          egaf--builtin-queries))))

(defun egaf--resolve-target-app (app-or-name)
  "Resolve APP-OR-NAME to live `egaf-app', auto-starting symbols headlessly."
  (or (egaf-app-find app-or-name)
      (and (symbolp app-or-name)
           (egaf-app-ensure app-or-name :headless t))
      (user-error "EGAF application `%S' is not running or registered" app-or-name)))

(defun egaf-app-call (app-or-name action &rest args)
  "Invoke programmable ACTION with ARGS on APP-OR-NAME.
Auto-starts registered `egaf-defapp' symbols headlessly when not yet open,
and runs `egaf-before-action-hook' and `egaf-after-action-hook'."
  (let* ((app (egaf--resolve-target-app app-or-name))
         (id (egaf--norm-id action))
         (ent (gethash id (egaf-app-action-table app))))
    (unless ent
      (user-error "Unknown action `%s' on `%s' (available: %s)"
                  id (or (egaf-app-name app) (buffer-name (egaf-app-buffer app)))
                  (mapconcat #'symbol-name (egaf-app-action-order app) ", ")))
    (run-hook-with-args 'egaf-before-action-hook app id args)
    (let* ((egaf-current-target-node (egaf-app-node app))
           (res (apply (plist-get ent :fn) app args)))
      (run-hook-with-args 'egaf-after-action-hook app id args res)
      res)))

(defun egaf-set-app-node (app-or-name node)
  "Bind execution target NODE (`nil', `\"local\"', or Mesh host) on APP-OR-NAME."
  (let* ((app (egaf--resolve-target-app app-or-name))
         (norm (if (or (null node) (and (stringp node)
                                        (or (string-empty-p node)
                                            (equal node "local"))))
                   nil
                 node)))
    (unless (equal (egaf-app-node app) norm)
      (setf (egaf-app-node app) norm)
      (egaf-set app :target-node (or norm "local"))
      (when (functionp (egaf-app-poll-tick app))
        (funcall (egaf-app-poll-tick app) t))
      (egaf-refresh app))
    (or norm "local")))

(defun egaf-apply-remote-state (app-or-name key value)
  "Apply incoming synced VALUE to reactive state KEY on live APP-OR-NAME."
  (when-let* ((app (egaf-app-find app-or-name)))
    (let ((egaf--suppress-state-sync t))
      (egaf-set app key value))))

(defun egaf-send-context-at-point (&optional app)
  "Send structured EGAF UI context at point to the active AI terminal (`C-c @')."
  (interactive)
  (let* ((a (or app (egaf-buffer-app)))
         (buf (if a (egaf-app-buffer a) (current-buffer)))
         (obj (and (fboundp 'egaf-dom-object-at)
                   (ignore-errors (egaf-dom-object-at (point) buf))))
         (col (and (fboundp 'egaf-dom-collection-at)
                   (ignore-errors (egaf-dom-collection-at (point) buf))))
         (ctx (list :kind 'egaf-app
                    :app (and a (or (egaf-app-name a) (buffer-name buf)))
                    :node (or (and a (egaf-app-node a)) "local")
                    :focused-id (and a (egaf-app-focused-id a))
                    :collection col
                    :object obj)))
    (unless (functionp egaf-send-context-function)
      (require 'egfx-mesh nil t))
    (if (functionp egaf-send-context-function)
        (funcall egaf-send-context-function ctx)
      (user-error "Load `egfx-mesh' to send EGAF context to an AI terminal"))))

(defun egaf-app-state-plist (&optional app-or-name keys)
  "Return untracked reactive state snapshot plist for APP-OR-NAME.
When KEYS (a list of state keywords) is non-nil, project only KEYS."
  (let* ((app (egaf--resolve-target-app app-or-name))
         (tbl (egaf-app-state app))
         (out nil))
    (if keys
        (dolist (k keys)
          (let ((v (egaf-untracked (egaf-get app k 'egaf--missing))))
            (unless (eq v 'egaf--missing)
              (setq out (cons v (cons k out))))))
      (let ((all-keys nil))
        (maphash (lambda (k cell)
                   (unless (eq (egaf-sig-peek cell) 'egaf--missing)
                     (push k all-keys)))
                 tbl)
        (setq all-keys (sort all-keys (lambda (a b)
                                        (string< (format "%s" a) (format "%s" b)))))
        (dolist (k all-keys)
          (setq out (cons (egaf-sig-peek (gethash k tbl)) (cons k out))))))
    (nreverse out)))

(defun egaf-app-nodes (&optional app-or-name)
  "Return laid-out semantic `:id' nodes in APP-OR-NAME as descriptor plists."
  (let ((app (egaf--resolve-target-app app-or-name))
        (acc nil))
    (when (or (null (egaf-app-lbox app))
              (and (egaf-app-headless app) (egaf-app-dirty app)))
      (egaf--ensure-layout-tree app))
    (egaf--sync-scroll-coords app)
    (cl-labels
        ((walk (lb)
           (when lb
             (when-let* ((id (egaf-lbox-id lb)))
               (push (list :id id
                           :type (egaf-node-type (egaf-lbox-node lb))
                           :text (egaf--collect-lbox-text lb)
                           :focused (equal id (egaf-app-focused-id app))
                           :rect (list (egaf-lbox-abs-x lb)
                                       (egaf-lbox-abs-y lb)
                                       (egaf-lbox-w lb)
                                       (egaf-lbox-h lb)))
                     acc))
             (dolist (ch (egaf-lbox-children lb))
               (walk ch)))))
      (walk (egaf-app-lbox app)))
    (nreverse acc)))

(defun egaf-app-query (app-or-name query &rest args)
  "Evaluate domain or built-in QUERY with ARGS on APP-OR-NAME.
Built-in queries on every app: `:state', `:store', `:stats', `:nodes',
`:actions', and `:queries'."
  (let* ((app (egaf--resolve-target-app app-or-name))
         (id (egaf--norm-id query))
         (ent (gethash id (egaf-app-query-table app))))
    (cond
     (ent
      (apply (plist-get ent :fn) app args))
     ((eq id :state)
      (egaf-app-state-plist app (car args)))
     ((eq id :store)
      (and (egaf-app-store app) (egaf-store-snapshot (egaf-app-store app))))
     ((eq id :stats)
      (egaf-app-stats app))
     ((eq id :nodes)
      (egaf-app-nodes app))
     ((eq id :actions)
      (egaf-app-actions app))
     ((eq id :queries)
      (egaf-app-queries app))
     (t
      (user-error "Unknown query `%s' on `%s'"
                  id (or (egaf-app-name app) (buffer-name (egaf-app-buffer app))))))))

(defun egaf-app-click (app-or-name node-id)
  "Programmatically click semantic NODE-ID on APP-OR-NAME without stealing focus."
  (egaf--with-frame-gc
    (let ((app (egaf--resolve-target-app app-or-name)))
    (when (or (null (egaf-app-lbox app))
              (and (egaf-app-headless app) (egaf-app-dirty app)))
      (egaf--ensure-layout-tree app))
    (egaf--sync-scroll-coords app)
    (let* ((r (egaf-layout-rect app node-id))
           (cx (and r (+ (nth 0 r) (* 0.5 (nth 2 r)))))
           (cy (and r (+ (nth 1 r) (* 0.5 (nth 3 r)))))
           (hit (and cx cy (egaf--hit-chain (egaf-app-lbox app) cx cy)))
           (in-hit (and hit
                        (cl-some (lambda (lb)
                                   (or (equal (egaf-lbox-id lb) node-id)
                                       (equal (egaf-lbox-key lb) node-id)))
                                 hit))))
      (cond
       (in-hit
        (save-selected-window
          (egaf--handle-pointer-down app (list :type 'pointer-down :button 'left :x cx :y cy))
          (egaf--handle-pointer-up app (list :type 'pointer-up :button 'left :x cx :y cy))
          (egaf--handle-click app (list :type 'click :button 'left :x cx :y cy)))
        t)
       (t
        (when-let* ((chain (reverse (egaf--lbox-ancestor-chain (egaf-app-lbox app) node-id))))
          (with-current-buffer (egaf-app-buffer app)
            (egaf--dispatch-chain
             app chain 'click :on-click-capture :on-click
             (list :type 'click :button 'left :x (or cx 0.0) :y (or cy 0.0))
             nil))
          t)))))))

(defun egaf-app-set-input (app-or-name input-id text &optional submit)
  "Programmatically set `egaf-editable' INPUT-ID on APP-OR-NAME to TEXT.
When SUBMIT is non-nil, also invokes `:on-submit' on INPUT-ID."
  (let ((app (egaf--resolve-target-app app-or-name))
        (str (or text "")))
    (when (or (null (egaf-app-lbox app))
              (and (egaf-app-headless app) (egaf-app-dirty app)))
      (egaf--ensure-layout-tree app))
    (let ((entry (gethash input-id (egaf-app-editable-map app))))
      (unless entry
        (user-error "Editable `%S' not found in `%s'"
                    input-id (or (egaf-app-name app) (buffer-name (egaf-app-buffer app)))))
      (egaf--editable-commit-text app entry str (length str) nil)
      (when submit
        (when-let* ((node (plist-get entry :node))
                    (cb (plist-get (egaf-node-props node) :on-submit)))
          (funcall cb str)))
      str)))

;;;; Declarative State Persistence & Application Shell (`egaf-app-open` & `egaf-defapp`)

(defun egaf--persist-parse-spec (persist name use-mock)
  "Resolve `:persist' spec PERSIST for app NAME into `(KEYS . FILE-OR-NIL)'."
  (when persist
    (let* ((plist-p (and (consp persist)
                         (keywordp (car persist))
                         (or (plist-member persist :keys)
                             (plist-member persist :file))))
           (keys (if plist-p (plist-get persist :keys) persist))
           (raw-file (and plist-p (plist-get persist :file)))
           (explicit-file (cond ((functionp raw-file) (funcall raw-file))
                                ((stringp raw-file) raw-file)
                                (t nil)))
           (file (cond
                  (explicit-file (expand-file-name explicit-file))
                  ((or noninteractive use-mock) nil)
                  (t (locate-user-emacs-file
                      (format "egaf/%s-state.el" (or name "app")))))))
      (when (and (consp keys) file)
        (cons keys file)))))

(defun egaf--persist-hydrate (state-plist keys file)
  "Overlay persisted KEYS from FILE onto initial STATE-PLIST."
  (if (not (and file (file-readable-p file)))
      state-plist
    (let ((saved (condition-case nil
                     (with-temp-buffer
                       (insert-file-contents file)
                       (goto-char (point-min))
                       (read (current-buffer)))
                   (error nil))))
      (if (not (and (consp saved) (keywordp (car saved))))
          state-plist
        (let ((out (copy-sequence state-plist)))
          (dolist (k keys)
            (when (plist-member saved k)
              (setq out (plist-put out k (plist-get saved k)))))
          out)))))

(defun egaf--persist-save-now (app)
  "Write APP's persisted `:persist' state keys atomically (`0600') to disk."
  (when (and (egaf-app-p app)
             (egaf-app-persist-keys app)
             (stringp (egaf-app-persist-file app)))
    (let* ((file (egaf-app-persist-file app))
           (dir (file-name-directory file))
           (tmp (format "%s.tmp.%d" file (emacs-pid)))
           (snap nil))
      (dolist (k (egaf-app-persist-keys app))
        (let ((v (egaf-untracked (egaf-get app k 'egaf--missing))))
          (unless (eq v 'egaf--missing)
            (setq snap (cons v (cons k snap))))))
      (setq snap (nreverse snap))
      (condition-case nil
          (progn
            (when dir (make-directory dir t))
            (let ((coding-system-for-write 'utf-8-unix)
                  (print-length nil)
                  (print-level nil))
              (with-temp-buffer
                (insert ";; EGAF persisted application state -*- lexical-binding: t; -*-\n")
                (prin1 snap (current-buffer))
                (insert "\n")
                (write-region (point-min) (point-max) tmp nil 'silent)))
            (ignore-errors (set-file-modes tmp #o600))
            (rename-file tmp file t))
        (error
         (ignore-errors (delete-file tmp)))))))

(defun egaf--persist-flush-all-on-exit ()
  "Flush any pending debounced `:persist' writes across live apps on Emacs exit."
  (dolist (app (egaf--all-live-apps))
    (when (timerp (egaf-app-persist-timer app))
      (ignore-errors (cancel-timer (egaf-app-persist-timer app)))
      (setf (egaf-app-persist-timer app) nil)
      (egaf--persist-save-now app))))

(add-hook 'kill-emacs-hook #'egaf--persist-flush-all-on-exit)

(defun egaf--persist-install-watchers (app keys file)
  "Watch persisted state KEYS on APP and debounce writes to FILE."
  (when (and keys (stringp file))
    (setf (egaf-app-persist-keys app) keys
          (egaf-app-persist-file app) file)
    (let ((schedule-save
           (lambda (&rest _)
             (when (egaf-app-p app)
               (when (timerp (egaf-app-persist-timer app))
                 (ignore-errors (cancel-timer (egaf-app-persist-timer app))))
               (if noninteractive
                   (egaf--persist-save-now app)
                 (setf (egaf-app-persist-timer app)
                       (run-at-time
                        0.20 nil
                        (lambda ()
                          (when (egaf-app-p app)
                            (setf (egaf-app-persist-timer app) nil)
                            (egaf--persist-save-now app))))))))))
      (egaf-scope-run
       (egaf-app-scope app)
       (lambda ()
         (dolist (k keys)
           (let ((key k))
             (egaf-watch (lambda () (egaf-get app key))
                         schedule-save))))))))

(defun egaf--start-app-poll (app poll-spec)
  "Start periodic poller POLL-SPEC on APP.
POLL-SPEC is either a function (1.5s interval) or a plist with keys
`:interval', `:fn', `:key', `:immediate', and `:background'.
When `:background' is non-nil (or APP is headless), polling continues even
when APP's buffer is not displayed in a visible window."
  (when poll-spec
    (let* ((fn (if (functionp poll-spec) poll-spec (plist-get poll-spec :fn)))
           (sec-raw (if (listp poll-spec) (or (plist-get poll-spec :interval) 1.5) 1.5))
           (st-key (and (listp poll-spec) (plist-get poll-spec :key)))
           (bg-ok (and (listp poll-spec) (plist-get poll-spec :background)))
           (imm (if (and (listp poll-spec) (plist-member poll-spec :immediate))
                    (plist-get poll-spec :immediate)
                  t)))
      (when (functionp fn)
        (let* ((busy nil)
               (async-p (let ((ar (func-arity fn)))
                          (and (numberp (car ar)) (>= (car ar) 2))))
               (commit (lambda (val)
                         (setq busy nil)
                         (when (and st-key (egaf-live-p app))
                           (egaf-set app st-key val))))
               (tick nil))
          (setq tick
                (lambda (&optional force)
                  (when (egaf-live-p app)
                    (let* ((buf (egaf-app-buffer app))
                           (vis (and (buffer-live-p buf) (get-buffer-window buf t)))
                           (paused (egaf-untracked (egaf-get app :paused))))
                      (when (and (not busy)
                                 (or force
                                     (and (or vis bg-ok (egaf-app-headless app)
                                              (cl-some #'egaf--peer-view-external
                                                       (egaf-app-peers app)))
                                          (not paused))))
                        (setq busy t)
                        (condition-case _err
                            (let ((egaf-current-target-node (egaf-app-node app))
                                  (egaf--active-remote-session
                                   (or (gethash app egaf--app-remote-sessions)
                                       egaf--active-remote-session)))
                              (if async-p
                                  (funcall fn app commit)
                                (let ((res (funcall fn app)))
                                  (funcall commit res))))
                          (error (setq busy nil))))))))
          (setf (egaf-app-poll-tick app) tick)
          (when imm
            (funcall tick t))
          (let ((sec (if (functionp sec-raw) (funcall sec-raw app) sec-raw)))
            (when (and (numberp sec) (> sec 0))
              (setf (egaf-app-poll-timer app)
                    (run-at-time sec sec tick)))))))))

(cl-defun egaf-app-open (&key name buffer render state store styles
                              palette aesthetic typography style-overrides
                              keymap shortcuts actions queries
                              bookmark-make bookmark-jump
                              poll persist on-mount on-unmount on-escape
                              node sync-keys
                              side (side-width 42) toggle headless
                              (width 1080) (height 720)
                              backend)
  "Open, focus, toggle, or headlessly start a complete EGAF application.
When HEADLESS is non-nil, initializes reactive state, actions, queries,
`:on-mount', and `:poll' silently without creating a window or GPU canvas;
a subsequent non-headless `egaf-app-open' upgrades that instance in place."
  (let* ((sess-buf (and egaf--session-open-context
                        (plist-get egaf--session-open-context :buffer)))
         (eff-buffer (or sess-buf buffer))
         (buf-name (or (and (bufferp eff-buffer) (buffer-name eff-buffer))
                       eff-buffer
                       (and name (format "*%s*" name))
                       "*egaf-app*"))
         (existing-buf (if (bufferp eff-buffer) eff-buffer (get-buffer buf-name)))
         (use-mock (or (eq backend 'mock) (eq egfx-default-backend 'mock))))
    (if (and (not headless) toggle existing-buf
             (or (get-buffer-window existing-buf t)
                 (and use-mock
                      (let ((ea (egaf-buffer-app existing-buf)))
                        (and ea (not (egaf-headless-p ea)))))))
        (progn
          (dolist (w (get-buffer-window-list existing-buf nil t))
            (when (and (window-live-p w)
                       (window-parameter w 'window-side)
                       (not (one-window-p t (window-frame w))))
              (ignore-errors (delete-window w))))
          (kill-buffer existing-buf)
          nil)
      (let* ((fresh-buf-p (null existing-buf))
             (buf (if (bufferp eff-buffer) eff-buffer (get-buffer-create buf-name)))
             (egaf--opening-buffer buf)
             (existing (egaf-buffer-app buf))
             (_ (with-current-buffer buf
                  (setq egaf--retired-buffers (delq buf egaf--retired-buffers))
                  (unless (derived-mode-p 'egaf-mode)
                    (egaf-mode))
                  (when name
                    (setq-local egaf--buffer-app-name name))
                  ;; Re-opening the GUI app explicitly exits raw DOM text view.
                  (when (and (not headless)
                             (bound-and-true-p egaf-dom-view-mode)
                             (fboundp 'egaf-dom-view-mode))
                    (egaf-dom-view-mode -1))
                  ;; Pre-apply stealth face mask BEFORE `switch-to-buffer' +
                  ;; `(redisplay t)' so collapsing the minibuffer never paints
                  ;; raw DOM glyphs or mismatched background even for 1 frame.
                  (when (and (not use-mock) (display-graphic-p)
                             (egfx-available-p 'native-gpu))
                    (if (and existing (egaf-live-p existing))
                        (when-let* ((ebg (plist-get (egaf-app-style existing) :bg)))
                          (egaf--sync-buffer-bg existing ebg))
                      (let* ((pre-pal (if (or (null palette) (keywordp palette)
                                              (egaf-signal-p palette))
                                          egaf-default-palette
                                        palette))
                             (pre-bg (plist-get
                                      (egaf-style-resolve
                                       pre-pal
                                       (or aesthetic egaf-default-aesthetic)
                                       style-overrides nil)
                                      :bg)))
                        (egaf--apply-stealth-mask-in-buffer pre-bg))))))
             (win
              (cond
               (headless
                (when fresh-buf-p
                  (ignore-errors (bury-buffer buf)))
                nil)
               (side
                (let ((w (display-buffer-in-side-window
                          buf `((side . ,side)
                                (slot . 0)
                                (window-width . ,side-width)
                                (window-parameters . ((no-delete-other-windows . t)))))))
                  (when (window-live-p w) (select-window w))
                  w))
               (use-mock nil)
               (t
                (switch-to-buffer buf)
                (selected-window)))))
        ;; When invoked interactively (e.g. from `M-x' with `vertico' / `ivy'
        ;; having expanded the minibuffer to 10+ lines), flush Emacs redisplay
        ;; once BEFORE measuring `window-inside-pixel-edges' or attaching the
        ;; native GPU subview so the collapsed 1-line echo area repaints cleanly
        ;; with zero stale completion candidates or 1-line bottom geometry drift.
        ;; Because `buf' is already pre-masked to solid `:bg' above, `(redisplay t)'
        ;; never paints raw DOM characters while collapsing the minibuffer.
        (when (and (not headless) (not use-mock) (not noninteractive)
                   (window-live-p win)
                   (null (frame-parent (window-frame win)))
                   (window-system (window-frame win)))
          (message nil)
          (redisplay t))
        (cond
         ;; Case 1: Already live! Either return headless/GUI instance, promote
         ;; headless -> GUI, or re-attach canvas when previous window was closed
         ;; via `q' (`quit-window') / `C-x 0'.
         ((and existing (egaf-live-p existing))
          (when (and name (null (egaf-app-name existing)))
            (setf (egaf-app-name existing) name)
            (if-let* ((sctx egaf--session-open-context)
                      (sess (plist-get sctx :session)))
                (progn
                  (puthash (cons sess name) existing egaf--session-apps)
                  (puthash existing sess egaf--app-remote-sessions))
              (puthash name existing egaf--live-apps)))
          (cond
           (headless
            existing)
           ((egaf-headless-p existing)
            (egaf--install-app-keymaps buf existing)
            (egaf--attach-canvas-to-app
             existing :window win :backend backend)
            (run-hook-with-args 'egaf-app-mount-hook existing)
            existing)
           ((and (window-live-p win)
                 (not use-mock)
                 (not (eq (egaf-app-window existing) win)))
            (if (and (egaf-app-window-hosted existing)
                     (egfx-live-p (egaf-app-canvas existing)))
                (progn
                  (egaf--sync-app-windows existing)
                  (egaf-refresh existing))
              (when-let* ((old-cv (egaf-app-canvas existing)))
                (ignore-errors (egfx-close old-cv)))
              (egaf--attach-canvas-to-app
               existing :window win :backend backend))
            existing)
           (t
            (egaf-refresh existing)
            existing)))
         ;; Case 2: Fresh mount (headless or GUI).
         (t
          (with-current-buffer buf
            (unless (derived-mode-p 'egaf-mode)
              (egaf-mode)))
          (let* ((raw-init (if (functionp state) (funcall state) state))
                 (p-spec (egaf--persist-parse-spec persist name use-mock))
                 (st-init (if p-spec
                              (egaf--persist-hydrate raw-init (car p-spec) (cdr p-spec))
                            raw-init))
                 (act-list (if (functionp actions) (funcall actions) actions))
                 (qry-list (if (functionp queries) (funcall queries) queries))
                 (app (egaf-mount
                       :name name
                       :headless headless
                       :buffer buf
                       :window win
                       :backend backend
                       :width width
                       :height height
                       :palette palette
                       :aesthetic aesthetic
                       :typography typography
                       :style-overrides style-overrides
                       :styles styles
                       :state st-init
                       :store store
                       :node node
                       :sync-keys sync-keys
                       :on-escape on-escape
                       :on-unmount on-unmount
                       :render render)))
            (when p-spec
              (egaf--persist-install-watchers app (car p-spec) (cdr p-spec)))
            (setf (egaf-app-keymap app) keymap
                  (egaf-app-shortcuts app) shortcuts
                  (egaf-app-bookmark-make app) bookmark-make
                  (egaf-app-bookmark-jump app) bookmark-jump)
            (egaf--install-actions-on-app app act-list nil)
            (when name
              (egaf--install-actions-on-app
               app (gethash name egaf--custom-actions) t))
            (egaf--install-queries-on-app app qry-list nil)
            (when name
              (egaf--install-queries-on-app
               app (gethash name egaf--custom-queries) t))
            (egaf--install-app-keymaps buf app)
            (when (functionp on-mount)
              (let ((egaf-current-target-node (egaf-app-node app)))
                (funcall on-mount app)))
            (egaf--start-app-poll app poll)
            (run-hook-with-args 'egaf-app-mount-hook app)
            app)))))))

(defmacro egaf-defapp (name &rest spec)
  "Define an interactive EGAF GUI application command NAME from declarative SPEC.
Also registers NAME in the global EGAF registry so Elisp scripts can inspect
and drive NAME headlessly via `egaf-app-ensure', `egaf-app-call', and
`egaf-app-query' even before its GUI window is opened."
  (declare (indent 1))
  (let* ((doc (or (plist-get spec :doc)
                  (format "Open the `%s' EGAF graphical application." name)))
         (buf-default (format "*%s*" name))
         (buf-expr (if (plist-member spec :buffer)
                       (plist-get spec :buffer)
                     buf-default))
         (act-expr (plist-get spec :actions))
         (qry-expr (plist-get spec :queries))
         (km-expr (plist-get spec :keymap))
         (sc-expr (plist-get spec :shortcuts))
         (side-p (not (null (plist-member spec :side))))
         (clean-spec (let ((out nil) (p spec))
                       (while p
                         (unless (eq (car p) :doc)
                           (setq out (cons (cadr p) (cons (car p) out))))
                         (setq p (cddr p)))
                       (nreverse out))))
    `(progn
       (egaf--register-app-spec
        ',name
        :doc ,doc
        :buffer ,buf-expr
        :side ,side-p
        :keymap ,(when km-expr `(lambda () ,km-expr))
        :shortcuts ,(when sc-expr `(lambda () ,sc-expr))
        :actions ,(when act-expr `(lambda () ,act-expr))
        :queries ,(when qry-expr `(lambda () ,qry-expr))
        :opener (lambda (&optional headless-p)
                  (cl-flet (($ (key &optional fallback) (list '$ key fallback)))
                    (ignore #'$)
                    (egaf-app-open
                     :name ',name
                     :headless headless-p
                     ,@(if (plist-member clean-spec :buffer)
                           clean-spec
                         (append (list :buffer buf-default) clean-spec))))))
       (defun ,name ()
         ,doc
         (interactive)
         (when-let* ((app (egaf--invoke-app-opener ',name nil)))
           (egaf-app-buffer app))))))

(defvar egaf--theme-refresh-timer nil
  "Coalesced timer refreshing live `'emacs'-palette EGAF apps on theme switch.")

(defun egaf--flush-emacs-theme-change ()
  "Repaint all live EGAF apps tracking the active Emacs color palette."
  (setq egaf--theme-refresh-timer nil)
  (let ((seen (make-hash-table :test #'eq)))
    (cl-flet ((refresh-one (app)
                (when (and app
                           (not (gethash app seen))
                           (egaf-live-p app)
                           (eq (egaf-app-palette-spec app) 'emacs))
                  (puthash app t seen)
                  (egaf--apply-style app))))
      (dolist (buf (buffer-list))
        (when (buffer-live-p buf)
          (with-current-buffer buf
            (refresh-one egaf--buffer-app))))
      (maphash (lambda (_name app) (refresh-one app)) egaf--live-apps))))

(defun egaf--on-emacs-theme-change (&rest _)
  "Schedule coalesced refresh of live EGAF apps after Emacs theme changes."
  (unless (timerp egaf--theme-refresh-timer)
    (setq egaf--theme-refresh-timer
          (run-at-time 0 nil #'egaf--flush-emacs-theme-change))))

(when (boundp 'enable-theme-functions)
  (add-hook 'enable-theme-functions #'egaf--on-emacs-theme-change))
(when (boundp 'disable-theme-functions)
  (add-hook 'disable-theme-functions #'egaf--on-emacs-theme-change))

(provide 'egaf-runtime)
;;; egaf-runtime.el ends here
