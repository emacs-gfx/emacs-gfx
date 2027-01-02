;;; egaf.el --- Emacs Graphical Application Framework over EGFX -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Kinney Zhang

;; Author: Kinney Zhang <vhkdzszh@gmail.com>
;; Maintainer: Kinney Zhang <vhkdzszh@gmail.com>
;; Version: 0.1.41
;; URL: https://github.com/emacs-gfx/emacs-gfx
;; Keywords: gui, graphics, gpu, framework, tools
;; Package-Requires: ((emacs "29.1") (egfx "0.2.42"))

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Emacs Graphical Application Framework (EGAF): a universal, five-layer,
;; declarative GPU-accelerated GUI system for GNU Emacs 29.1+, built directly
;; on `egfx''s native retained GPU scene protocol (`egfx-scene-apply').
;;
;; Five-Layer Universal Architecture (upper layers never seal lower layers):
;; - L0 Universal GPU 2D Paint & Vector Substrate: full CSS Box Paint on any
;;   `egaf-box' (solid / angled linear / radial gradients, 4-corner independent
;;   border-radius, 4-side independent borders, outer `:ring', multi-layer
;;   `:shadow' & glow stacks, center-origin GPU `:transform', `<svg viewBox>'
;;   `egaf-vector', and `:draw' procedural `<canvas>' GPU escape hatch).
;; - L1 Universal 2D Box, Track Grid & Rich Inline Layout Engine: algebraic
;;   units (`px', `(:pct N)', `(:vw N)', `(:vh N)', `fill', `auto', `(:calc …)'),
;;   4-side `padding' & `margin' (including `auto' centering & push), Flexbox,
;;   full 2D CSS Track Grid (`(:fr N)', `(:minmax …)', `:col-span', `:row-span'),
;;   multi-span flowing `egaf-rich-text' with inline pills & links, `relative' /
;;   `absolute' / `sticky' / `egaf-portal' positioning, 2D `overflow-x' /
;;   `overflow-y' GPU scroll, and weak `:test eq' subtree layout memoization.
;; - L2 Stylesheet, Scoped `$var' Cascade & 60 FPS Transition Engine: reusable
;;   classes (`egaf-defstyle', `:class'), arbitrary scoped design variables
;;   (`egaf-vars', `($ :key fallback)'), universal pseudo-states (`:hover',
;;   `:active', `:focus', `:focus-visible', `:disabled', `:selected', `:checked'),
;;   `:container' width queries, and 60 FPS declarative `:transition'.
;; - L3 Reactive Signals, Keyed Components with Slots, Scoped Emacs Keymaps &
;;   Native In-Canvas Text Editor: `egaf-defcomponent' with named & scoped slots
;;   (`egaf-slot'), `:model' two-way signal binding, Emacs lifecycle hooks
;;   (`egaf-use-subscribe', `egaf-use-timer', `egaf-use-process',
;;   `egaf-use-buffer'), hierarchical Emacs `:keymap' routing, and GPU-rendered
;;   `egaf-editable' (live caret, mouse selection, Emacs chords, `kill-ring').
;; - L4 Zero-Style Headless Primitives -> Modular `egaf-ui-*' Component Kit:
;;   `egaf-headless-*' behavior engines, `egaf-ui-*' components, Emacs bridges,
;;   and `M-x egaf-gallery' showcasing five structurally distinct UI worlds.
;;
;; Public API
;;
;; Load this package with (require 'egaf) after adding `egfx' and this
;; package root to `load-path'.  Only the interfaces listed below are
;; supported for external consumers.  Do not require files below lisp/.
;;
;; --- Reactive Refs, Signals, Store, Async, Animation & Theme Kernels (L3) ---
;;
;; Function: egaf-ref-p (obj)
;; Return non-nil when OBJ is a writable reactive `egaf-ref'.
;;;###autoload (autoload 'egaf-ref-p "egaf" nil nil)
;;
;; Function: egaf-computed-p (obj)
;; Return non-nil when OBJ is a derived reactive `egaf-computed'.
;;;###autoload (autoload 'egaf-computed-p "egaf" nil nil)
;;
;; Function: egaf-ref (initial-value &key test name)
;; Create a writable shallow reactive cell initialized to INITIAL-VALUE.
;;;###autoload (autoload 'egaf-ref "egaf" nil nil)
;;
;; Function: egaf-value (source)
;; Read reactive value of SOURCE (`egaf-ref' or `egaf-computed'; supports `setf').
;;;###autoload (autoload 'egaf-value "egaf" nil nil)
;;
;; Function: egaf-set-value (source new-value)
;; Write NEW-VALUE into writable `egaf-ref' SOURCE and return NEW-VALUE.
;;;###autoload (autoload 'egaf-set-value "egaf" nil nil)
;;
;; Function: egaf-update-value (source function &rest arguments)
;; Transform writable `egaf-ref' SOURCE by applying FUNCTION to its value.
;;;###autoload (autoload 'egaf-update-value "egaf" nil nil)
;;
;; Macro: egaf-untracked (&rest body)
;; Evaluate BODY without collecting reactive dependencies.
;;
;; Function: egaf-computed (getter &key test name)
;; Create a lazy memoized derived reactive value computed by zero-arg GETTER.
;;;###autoload (autoload 'egaf-computed "egaf" nil nil)
;;
;; Function: egaf-watch (source callback &key immediate (flush 'pre) test name)
;; Watch reactive SOURCE and invoke CALLBACK `(new old)'; return stop function.
;;;###autoload (autoload 'egaf-watch "egaf" nil nil)
;;
;; Function: egaf-watch-effect (function &key (flush 'pre) name)
;; Run dependency-tracked effect FUNCTION immediately and on changes; return stop fn.
;;;###autoload (autoload 'egaf-watch-effect "egaf" nil nil)
;;
;; Function: egaf-selector (source &key (test 'equal) name)
;; Create an O(1) selection predicate function `(lambda (key) -> bool)' over SOURCE.
;;;###autoload (autoload 'egaf-selector "egaf" nil nil)
;;
;; Function: egaf-effect-scope (&key detached name)
;; Create a hierarchical reactive disposal scope.
;;;###autoload (autoload 'egaf-effect-scope "egaf" nil nil)
;;
;; Function: egaf-current-effect-scope ()
;; Return the currently active `egaf-effect-scope', or nil.
;;;###autoload (autoload 'egaf-current-effect-scope "egaf" nil nil)
;;
;; Function: egaf-scope-run (scope function)
;; Execute zero-arg FUNCTION inside reactive disposal SCOPE.
;;;###autoload (autoload 'egaf-scope-run "egaf" nil nil)
;;
;; Function: egaf-on-scope-dispose (function)
;; Register cleanup FUNCTION on the active `egaf-effect-scope'.
;;;###autoload (autoload 'egaf-on-scope-dispose "egaf" nil nil)
;;
;; Function: egaf-scope-stop (scope)
;; Dispose all effects, child scopes, and cleanups registered in SCOPE.
;;;###autoload (autoload 'egaf-scope-stop "egaf" nil nil)
;;
;; Macro: egaf-batch (&rest body)
;; Execute BODY coalescing all reactive ref, store, and app commits into one flush.
;;
;; Function: egaf-call-with-batch (function)
;; Call zero-arg FUNCTION inside a coalesced reactive batch.
;;;###autoload (autoload 'egaf-call-with-batch "egaf" nil nil)
;;
;; Function: egaf-next-tick (function)
;; Queue FUNCTION to run immediately after the current reactive commit settles.
;;;###autoload (autoload 'egaf-next-tick "egaf" nil nil)
;;
;; Function: egaf-transition-pending-p ()
;; Return non-nil while any deferred `egaf-start-transition' update is pending.
;;;###autoload (autoload 'egaf-transition-pending-p "egaf" nil nil)
;;
;; Function: egaf-start-transition (function &key pending on-complete)
;; Schedule non-urgent state update FUNCTION on the next event-loop turn.
;;;###autoload (autoload 'egaf-start-transition "egaf" nil nil)
;;
;; Function: egaf-signal-p (obj)
;; Return non-nil when OBJ is an `egaf-ref' or `egaf-computed'.
;;;###autoload (autoload 'egaf-signal-p "egaf" nil nil)
;;
;; Function: egaf-signal (initial)
;; Create a fine-grained reactive signal initialized to INITIAL.
;;;###autoload (autoload 'egaf-signal "egaf" nil nil)
;;
;; Function: egaf-sig-get (sig)
;; Read SIG's value, auto-registering a dependency inside active observers.
;;;###autoload (autoload 'egaf-sig-get "egaf" nil nil)
;;
;; Function: egaf-sig-peek (sig)
;; Read SIG's current value without tracking any dependency.
;;;###autoload (autoload 'egaf-sig-peek "egaf" nil nil)
;;
;; Function: egaf-sig-set (sig value)
;; Set SIG to VALUE and return VALUE; notify subscribers when changed.
;;;###autoload (autoload 'egaf-sig-set "egaf" nil nil)
;;
;; Function: egaf-sig-update (sig fn)
;; Update SIG by applying FN to its current value.
;;;###autoload (autoload 'egaf-sig-update "egaf" nil nil)
;;
;; Function: egaf-sig-subscribe (sig callback)
;; Subscribe CALLBACK (called with new value) to SIG; return disposer fn.
;;;###autoload (autoload 'egaf-sig-subscribe "egaf" nil nil)
;;
;; Function: egaf-effect (fn)
;; Run reactive side-effect FN immediately and on dependency changes; return disposer.
;;;###autoload (autoload 'egaf-effect "egaf" nil nil)
;;
;; Macro: egaf-batch-signals (&rest body)
;; Execute BODY coalescing all signal notifications until the outermost batch exits.
;;
;; Function: egaf-store-create (initial-state &key name)
;; Create a path-level reactive store initialized from plist INITIAL-STATE.
;;;###autoload (autoload 'egaf-store-create "egaf" nil nil)
;;
;; Function: egaf-store-get (store &rest path)
;; Read value at PATH from STORE, subscribing only to that path.
;;;###autoload (autoload 'egaf-store-get "egaf" nil nil)
;;
;; Function: egaf-store-set (store path value)
;; Set PATH in STORE to VALUE, notifying only readers of affected paths.
;;;###autoload (autoload 'egaf-store-set "egaf" nil nil)
;;
;; Function: egaf-store-update (store path function &rest arguments)
;; Update PATH in STORE by applying FUNCTION to its current value.
;;;###autoload (autoload 'egaf-store-update "egaf" nil nil)
;;
;; Function: egaf-store-patch (store &rest pairs)
;; Batch-apply multiple `PATH VALUE' PAIRS to STORE in a single commit.
;;;###autoload (autoload 'egaf-store-patch "egaf" nil nil)
;;
;; Function: egaf-store-select (store path &optional projector)
;; Return a memoized `egaf-computed' projecting PATH from STORE.
;;;###autoload (autoload 'egaf-store-select "egaf" nil nil)
;;
;; Function: egaf-store-snapshot (store)
;; Return an untracked deep snapshot plist of STORE.
;;;###autoload (autoload 'egaf-store-snapshot "egaf" nil nil)
;;
;; Function: egaf-store-reset (store &optional new-state)
;; Reset STORE back to its initial state or NEW-STATE.
;;;###autoload (autoload 'egaf-store-reset "egaf" nil nil)
;;
;; Function: egaf-action-register (name function)
;; Register named UI action NAME backed by FUNCTION.
;;;###autoload (autoload 'egaf-action-register "egaf" nil nil)
;;
;; Macro: egaf-action-define (name arguments &rest body)
;; Define and register named UI action NAME with ARGUMENTS and BODY.
;;
;; Function: egaf-dispatch (target-or-action &rest arguments)
;; Dispatch named symbol or function TARGET-OR-ACTION inside a reactive batch.
;;;###autoload (autoload 'egaf-dispatch "egaf" nil nil)
;;
;; Function: egaf-async (start)
;; Run cancelable asynchronous task START `(lambda (resolve reject on-cancel) ...)'.
;;;###autoload (autoload 'egaf-async "egaf" nil nil)
;;
;; Variable: egaf-current-target-node
;; Active execution node (`nil', `"local"', or remote Mesh host) for `egaf-process-run'.
;;
;; Variable: egaf-remote-process-runner
;; Optional remote runner function routing `egaf-process-run' to Mesh nodes.
;;
;; Function: egaf-process-run (command &key callback timeout environment directory (output 'string) (coding 'utf-8-unix) name node)
;; Spawn non-blocking local or remote `:node' subprocess COMMAND with `'string' or `'json' output.
;;;###autoload (autoload 'egaf-process-run "egaf" nil nil)
;;
;; Function: egaf-process-cancel (job)
;; Cancel running subprocess handle JOB started by `egaf-process-run'.
;;;###autoload (autoload 'egaf-process-cancel "egaf" nil nil)
;;
;; Function: egaf-process-live-p (job)
;; Return non-nil when subprocess handle JOB is still running.
;;;###autoload (autoload 'egaf-process-live-p "egaf" nil nil)
;;
;; Function: egaf-resource-result (value &key cleanup)
;; Wrap resource VALUE with an automatic disposal CLEANUP callback.
;;;###autoload (autoload 'egaf-resource-result "egaf" nil nil)
;;
;; Function: egaf-resource (loader &key (immediate t) scope name timeout keep-value)
;; Create a reactive async resource tracking status, value, error, and cancellation.
;;;###autoload (autoload 'egaf-resource "egaf" nil nil)
;;
;; Function: egaf-resource-status (resource)
;; Read reactive status (`idle', `pending', `ready', `error') of RESOURCE.
;;;###autoload (autoload 'egaf-resource-status "egaf" nil nil)
;;
;; Function: egaf-resource-value (resource)
;; Read reactive value of RESOURCE.
;;;###autoload (autoload 'egaf-resource-value "egaf" nil nil)
;;
;; Function: egaf-resource-error (resource)
;; Read reactive error value of RESOURCE, or nil.
;;;###autoload (autoload 'egaf-resource-error "egaf" nil nil)
;;
;; Function: egaf-resource-load (resource)
;; Trigger or reload RESOURCE, superseding any in-flight request.
;;;###autoload (autoload 'egaf-resource-load "egaf" nil nil)
;;
;; Function: egaf-resource-cancel (resource)
;; Cancel any in-flight load on RESOURCE.
;;;###autoload (autoload 'egaf-resource-cancel "egaf" nil nil)
;;
;; Function: egaf-resource-dispose (resource)
;; Cancel and dispose RESOURCE and any owned cleanup.
;;;###autoload (autoload 'egaf-resource-dispose "egaf" nil nil)
;;
;; Function: egaf-error-boundary-run (function handler &key name)
;; Run FUNCTION catching reactive/render errors via HANDLER.
;;;###autoload (autoload 'egaf-error-boundary-run "egaf" nil nil)
;;
;; Variable: egaf-image-cache-dir
;; Directory caching remote HTTP(S) images loaded automatically by `egaf-image'.
;;
;; Function: egaf-image-resolve-url (url &optional on-ready)
;; Resolve remote HTTP(S) image URL to a cached local file path asynchronously.
;;;###autoload (autoload 'egaf-image-resolve-url "egaf" nil nil)
;;
;; Function: egaf-image-cache-clear ()
;; Clear in-memory remote image cache tables.
;;;###autoload (autoload 'egaf-image-cache-clear "egaf" nil t)
;;
;; Function: egaf-image-natural-size (file)
;; Return `(WIDTH . HEIGHT)' in pixels for PNG/JPEG/GIF/WebP FILE, or nil.
;;;###autoload (autoload 'egaf-image-natural-size "egaf" nil nil)
;;
;; Function: egaf-encode-cursor (value)
;; Encode heterogeneous pagination cursor VALUE as an opaque string token.
;;;###autoload (autoload 'egaf-encode-cursor "egaf" nil nil)
;;
;; Function: egaf-decode-cursor (token)
;; Decode an opaque pagination cursor TOKEN produced by `egaf-encode-cursor'.
;;;###autoload (autoload 'egaf-decode-cursor "egaf" nil nil)
;;
;; Function: egaf-worker-p (cl-x)
;; Return non-nil when CL-X is a managed keep-alive `egaf-worker' RPC client.
;;;###autoload (autoload 'egaf-worker-p "egaf" nil nil)
;;
;; Function: egaf-worker-create (&key (name "egaf-worker") command environment directory (timeout 25.0) mock-handler on-event)
;; Create a managed keep-alive NDJSON worker RPC client with TTL cache and mock mode.
;;;###autoload (autoload 'egaf-worker-create "egaf" nil nil)
;;
;; Function: egaf-worker-call (worker op &optional params callback &key cache-key ttl force timeout)
;; Send RPC request OP with PARAMS plist to keep-alive NDJSON WORKER.
;;;###autoload (autoload 'egaf-worker-call "egaf" nil nil)
;;
;; Function: egaf-worker-clear-cache (worker &optional prefix)
;; Clear cached RPC responses on WORKER (optionally matching string PREFIX).
;;;###autoload (autoload 'egaf-worker-clear-cache "egaf" nil nil)
;;
;; Function: egaf-worker-stop (worker)
;; Terminate WORKER's subprocess, buffers, and pending requests cleanly.
;;;###autoload (autoload 'egaf-worker-stop "egaf" nil nil)
;;
;; --- Cross-Platform Node.js Runtime Discovery & Managed Installer (`egaf-nodejs') ---
;;
;; Variable: egaf-nodejs-program
;; Optional global Node.js 18+ executable path shared across EGAF applications.
;;
;; Variable: egaf-nodejs-runtime-dir
;; Optional directory storing EGAF's shared managed portable Node.js runtime.
;;
;; Variable: egaf-nodejs-mirror-urls
;; Ordered mirror base URLs tried when downloading portable Node.js 22 LTS.
;;
;; Hook: egaf-nodejs-ready-hook
;; Normal hook run with `(INFO)' when a Node.js 18+ runtime becomes available.
;;
;; Hook: egaf-nodejs-state-hook
;; Normal hook run with `(STATE)' when managed Node.js install state changes.
;;
;; Function: egaf-nodejs-cache-dir ()
;; Return directory storing EGAF's shared managed portable Node.js runtime.
;;;###autoload (autoload 'egaf-nodejs-cache-dir "egaf" nil nil)
;;
;; Function: egaf-nodejs-managed-executable (&optional platform)
;; Return path to cached managed portable Node.js if installed, or nil.
;;;###autoload (autoload 'egaf-nodejs-managed-executable "egaf" nil nil)
;;
;; Function: egaf-nodejs-info (&optional program min-major force)
;; Probe Node.js >= MIN-MAJOR (default 18) availability and return diagnostic plist.
;;;###autoload (autoload 'egaf-nodejs-info "egaf" nil nil)
;;
;; Function: egaf-nodejs-executable (&optional program min-major force)
;; Return verified Node.js >= MIN-MAJOR executable path for PROGRAM, or nil.
;;;###autoload (autoload 'egaf-nodejs-executable "egaf" nil nil)
;;
;; Function: egaf-nodejs-invalidate-cache ()
;; Clear cached Node.js probe results so subsequent calls re-probe immediately.
;;;###autoload (autoload 'egaf-nodejs-invalidate-cache "egaf" nil nil)
;;
;; Function: egaf-nodejs-install-state ()
;; Return a copy of the current managed Node.js install state plist.
;;;###autoload (autoload 'egaf-nodejs-install-state "egaf" nil nil)
;;
;; Function: egaf-nodejs-install-async (&key callback on-progress force program-var)
;; Asynchronously download and verify EGAF's shared portable Node.js 22 LTS.
;;;###autoload (autoload 'egaf-nodejs-install-async "egaf" nil nil)
;;
;; Function: egaf-nodejs-install (&optional force)
;; Install EGAF's shared portable Node.js 22 LTS runtime (non-blocking in GUI).
;;;###autoload (autoload 'egaf-nodejs-install "egaf" nil t)
;;
;; Function: egaf-nodejs-select-executable (&optional program-var)
;; Prompt for a local Node.js 18+ executable (or directory), persist and activate it.
;;;###autoload (autoload 'egaf-nodejs-select-executable "egaf" nil t)
;;
;; Function: egaf-nodejs-locate-script (package rel-path &optional package-root)
;; Locate bundled worker script REL-PATH for PACKAGE across ELPA, dev, and straight/elpaca.
;;;###autoload (autoload 'egaf-nodejs-locate-script "egaf" nil nil)
;;
;; --- Dual-Runtime SQLite WAL Persistence & Incremental Sync Watermarks (`egaf-db') ---
;;
;; Function: egaf-db-p (cl-x)
;; Return non-nil when CL-X is a pooled `egaf-db' SQLite WAL handle.
;;;###autoload (autoload 'egaf-db-p "egaf" nil nil)
;;
;; Function: egaf-db-path (cl-x)
;; Return the expanded SQLite file path of `egaf-db' handle CL-X.
;;
;; Function: egaf-db-available-p ()
;; Return non-nil when GNU Emacs built-in C SQLite3 support is available.
;;;###autoload (autoload 'egaf-db-available-p "egaf" nil nil)
;;
;; Function: egaf-db-default-path (app-slug &optional filename)
;; Return canonical `0700' SQLite file path for APP-SLUG and FILENAME.
;;;###autoload (autoload 'egaf-db-default-path "egaf" nil nil)
;;
;; Function: egaf-db-node-module ()
;; Return absolute path to EGAF's shared Node 22+ `scripts/egaf-db.mjs' module.
;;;###autoload (autoload 'egaf-db-node-module "egaf" nil nil)
;;
;; Function: egaf-db-live-p (db)
;; Return non-nil when DB is an open `egaf-db' backed by a live connection.
;;;###autoload (autoload 'egaf-db-live-p "egaf" nil nil)
;;
;; Function: egaf-db-open (path &key migrations (busy-timeout 3000) readonly)
;; Open or reuse pooled SQLite WAL database at PATH and apply MIGRATIONS.
;;;###autoload (autoload 'egaf-db-open "egaf" nil nil)
;;
;; Function: egaf-db-close (db-or-path)
;; Close pooled `egaf-db' handle or file path DB-OR-PATH.
;;;###autoload (autoload 'egaf-db-close "egaf" nil nil)
;;
;; Function: egaf-db-close-all ()
;; Close all pooled `egaf-db' SQLite handles.
;;;###autoload (autoload 'egaf-db-close-all "egaf" nil nil)
;;
;; Macro: egaf-db-with-transaction (db &rest body)
;; Execute BODY atomically inside a SQLite transaction on `egaf-db' DB.
;;
;; Function: egaf-db-exec (db sql &optional params)
;; Execute DDL/DML statement SQL with PARAMS on `egaf-db' DB.
;;;###autoload (autoload 'egaf-db-exec "egaf" nil nil)
;;
;; Function: egaf-db-query (db sql &optional params &key columns plist)
;; Run SELECT query SQL with PARAMS on `egaf-db' DB (returning rows or plists).
;;;###autoload (autoload 'egaf-db-query "egaf" nil nil)
;;
;; Function: egaf-db-query-one (db sql &optional params &key columns plist)
;; Return the first row of SELECT query SQL with PARAMS on DB, or nil.
;;;###autoload (autoload 'egaf-db-query-one "egaf" nil nil)
;;
;; Function: egaf-db-get-meta (db key &optional default)
;; Read JSON-decoded metadata KEY from `_egaf_meta' on DB, or DEFAULT.
;;;###autoload (autoload 'egaf-db-get-meta "egaf" nil nil)
;;
;; Function: egaf-db-put-meta (db key value)
;; Write JSON-encoded metadata VALUE under KEY in `_egaf_meta' on DB.
;;;###autoload (autoload 'egaf-db-put-meta "egaf" nil nil)
;;
;; Function: egaf-db-get-watermark (db scope series-key)
;; Read incremental sync watermark plist for `(SCOPE, SERIES-KEY)' on DB.
;;;###autoload (autoload 'egaf-db-get-watermark "egaf" nil nil)
;;
;; Function: egaf-db-put-watermark (db scope series-key &key min-cursor max-cursor item-count (exhausted-head nil exh-supplied-p) (meta nil meta-supplied-p))
;; Upsert incremental sync watermark `(SCOPE, SERIES-KEY)' on DB.
;;;###autoload (autoload 'egaf-db-put-watermark "egaf" nil nil)
;;
;; Function: egaf-db-stats (db &optional tables)
;; Return storage and row-count diagnostics plist for `egaf-db' DB and TABLES.
;;;###autoload (autoload 'egaf-db-stats "egaf" nil nil)
;;
;; Function: egaf-animation-interpolate (from to progress)
;; Interpolate numbers, `#RRGGBB' colors, plists, or lists between FROM and TO.
;;;###autoload (autoload 'egaf-animation-interpolate "egaf" nil nil)
;;
;; Function: egaf-transition (source &key (duration 0.2) (easing 'ease-out) (delay 0) name on-complete)
;; Return a reactive ref smoothly tweening toward reactive SOURCE over DURATION.
;;;###autoload (autoload 'egaf-transition "egaf" nil nil)
;;
;; Function: egaf-spring (source &key stiffness damping mass (precision 0.01) preset name on-complete)
;; Return a velocity-preserving physical spring ref tracking reactive SOURCE.
;;;###autoload (autoload 'egaf-spring "egaf" nil nil)
;;
;; Function: egaf-animation-frames (frames &key (interval 0.1) (loop t) name on-complete)
;; Step through discrete FRAMES every INTERVAL seconds as a reactive ref.
;;;###autoload (autoload 'egaf-animation-frames "egaf" nil nil)
;;
;; Function: egaf-animation-tick (callback &key (interval 0) name)
;; Run frame tick CALLBACK `(dt elapsed)' until stopped; return stop function.
;;;###autoload (autoload 'egaf-animation-tick "egaf" nil nil)
;;
;; Function: egaf-animation-timeline (steps &key loop name on-complete)
;; Play multi-step declarative keyframe STEPS as a reactive ref.
;;;###autoload (autoload 'egaf-animation-timeline "egaf" nil nil)
;;
;; Function: egaf-animation-stop (source)
;; Stop active animation driving reactive ref SOURCE at its current value.
;;;###autoload (autoload 'egaf-animation-stop "egaf" nil nil)
;;
;; Function: egaf-animation-finish (source)
;; Jump active animation SOURCE immediately to its target value.
;;;###autoload (autoload 'egaf-animation-finish "egaf" nil nil)
;;
;; Function: egaf-animation-active-p (source)
;; Return non-nil while animation SOURCE is actively interpolating.
;;;###autoload (autoload 'egaf-animation-active-p "egaf" nil nil)
;;
;; Function: egaf-appearance (&optional frame)
;; Return system/frame appearance (`dark' or `light') for FRAME.
;;;###autoload (autoload 'egaf-appearance "egaf" nil nil)
;;
;; Function: egaf-color-contrast (from to)
;; Return WCAG contrast ratio (1.0..21.0) between colors FROM and TO.
;;;###autoload (autoload 'egaf-color-contrast "egaf" nil nil)
;;
;; Function: egaf-color-legible (color background &optional ratio)
;; Adjust COLOR to meet WCAG contrast RATIO (default 4.5) over BACKGROUND.
;;;###autoload (autoload 'egaf-color-legible "egaf" nil nil)
;;
;; Function: egaf-host-theme-palette (&rest options)
;; Derive an OKLCH-calmed, WCAG-legible semantic color palette from Emacs faces.
;;;###autoload (autoload 'egaf-host-theme-palette "egaf" nil nil)
;;
;; Function: egaf-host-theme-css-vars (&rest options)
;; Return `--egaf-*' ECSS custom property declarations for host theme palette.
;;;###autoload (autoload 'egaf-host-theme-css-vars "egaf" nil nil)
;;
;; Function: egaf-host-theme-ref (&rest options)
;; Return a reactive `egaf-computed' tracking live Emacs theme changes.
;;;###autoload (autoload 'egaf-host-theme-ref "egaf" nil nil)
;;
;; Function: egaf-stylesheet (&rest rules)
;; Compile ECSS selector RULES `(SELECTOR PROP VAL ...)' into a stylesheet.
;;;###autoload (autoload 'egaf-stylesheet "egaf" nil nil)
;;
;; Function: egaf-css-read-rules (source)
;; Parse CSS text string SOURCE into normalized EGAF ECSS rule forms.
;;;###autoload (autoload 'egaf-css-read-rules "egaf" nil nil)
;;
;; Function: egaf-css-file-read (file)
;; Read and parse `.css' FILE into normalized EGAF ECSS rule forms.
;;;###autoload (autoload 'egaf-css-file-read "egaf" nil nil)
;;
;; Function: egaf-css-cascade-tree (root stylesheet &optional custom-vars)
;; Cascade ECSS STYLESHEET and `--*' CUSTOM-VARS across `egaf-node' tree ROOT.
;;;###autoload (autoload 'egaf-css-cascade-tree "egaf" nil nil)
;;
;; --- Stylesheets, Scoped `$var' Cascade & Optional Token Presets (L2) ---
;;
;; Variable: egaf-default-palette
;; Default color palette (`emacs' following Emacs theme, `dark', `light', or custom token plist).
;;
;; Variable: egaf-default-aesthetic
;; Default aesthetic preset (`modern', `editorial', `brutalist', `terminal', or registered name).
;;
;; Variable: egaf-font-family
;; Optional default UI font family stack for EGAF text.
;;
;; Variable: egaf-mono-font-family
;; Optional monospace font family stack for code and keycaps.
;;
;; Variable: egaf-cjk-optical-scale-alist
;; Optical scale factors equalizing CJK glyph face size against modern Latin.
;;
;; Function: egaf-cjk-optical-scale (family)
;; Return optical `@scale' factor for CJK font FAMILY (default 1.0).
;;;###autoload (autoload 'egaf-cjk-optical-scale "egaf" nil nil)
;;
;; Variable: egaf-latin-font-catalog
;; Curated screen-grade Latin font catalog for custom Latin x CJK pairing.
;;
;; Variable: egaf-cjk-font-catalog
;; Curated screen-grade CJK font catalog (excluding legacy bitmap/print fonts).
;;
;; Function: egaf-font-installed-p (family)
;; Return non-nil when font FAMILY (or any catalog alias) is installed.
;;;###autoload (autoload 'egaf-font-installed-p "egaf" nil nil)
;;
;; Function: egaf-available-font-choices (axis)
;; Return curated `(FAMILY :label STR :installed BOOL ...)' choices for `'latin' or `'cjk'.
;;;###autoload (autoload 'egaf-available-font-choices "egaf" nil nil)
;;
;; Function: egaf-typography-pair (latin cjk)
;; Build an optically balanced `:typography' plist pairing LATIN and CJK.
;;;###autoload (autoload 'egaf-typography-pair "egaf" nil nil)
;;
;; Variable: egaf-typography-presets
;; Curated CJK x Latin typography presets (`wenkai', `source-sans', `source-serif', `sarasa', `emacs', `system').
;;
;; Variable: egaf-typography-aliases
;; Compatibility aliases mapping legacy typography preset symbols to canonical IDs.
;;
;; Function: egaf-normalize-typography-id (spec)
;; Normalize symbol SPEC across `egaf-typography-aliases' when needed.
;;;###autoload (autoload 'egaf-normalize-typography-id "egaf" nil nil)
;;
;; Variable: egaf-default-typography
;; Default typography preset (`system', preset symbol, stack string, or plist).
;;
;; Variable: egaf-appearance-file
;; File persisting user-saved global EGAF appearance preferences (`0600').
;;
;; Function: egaf-save-global-appearance (&rest prefs)
;; Persist global EGAF appearance PREFS (`:palette', `:typography', `:scale') atomically.
;;;###autoload (autoload 'egaf-save-global-appearance "egaf" nil nil)
;;
;; Function: egaf-load-global-appearance (&optional file)
;; Load saved global EGAF appearance defaults from FILE (`egaf-appearance-file').
;;;###autoload (autoload 'egaf-load-global-appearance "egaf" nil nil)
;;
;; Variable: egaf-scrim-opacity
;; Backdrop scrim opacity (`0.0' to `1.0', default `0.22') behind modal popups.
;;
;; Variable: egaf-tooltip-style
;; Hover `:tooltip' display policy (`echo', `statusbar', `floating', or nil).
;;
;; Function: egaf-typography-preset (spec)
;; Resolve typography SPEC (preset symbol, stack string, or plist) to a token plist.
;;;###autoload (autoload 'egaf-typography-preset "egaf" nil nil)
;;
;; Variable: egaf-motion-enabled
;; When non-nil, enable smooth 60 FPS spring, tween, and declarative transitions.
;;
;; Function: egaf-color-alpha (color alpha)
;; Return COLOR with opacity ALPHA (0.0..1.0) encoded as `#RRGGBBAA'.
;;;###autoload (autoload 'egaf-color-alpha "egaf" nil nil)
;;
;; Function: egaf-color-mix (color-a color-b ratio)
;; Linearly interpolate RGB between COLOR-A and COLOR-B by RATIO (0.0..1.0).
;;;###autoload (autoload 'egaf-color-mix "egaf" nil nil)
;;
;; Function: egaf-color-lerp (color-a color-b ratio)
;; Linearly interpolate full RGBA between COLOR-A and COLOR-B by RATIO (0.0..1.0).
;;;###autoload (autoload 'egaf-color-lerp "egaf" nil nil)
;;
;; Function: egaf-color-ambient-gradient (color &optional angle)
;; Build a WCAG-safe dark ambient gradient `(:linear ANGLE TOP BOT)' from COLOR.
;;;###autoload (autoload 'egaf-color-ambient-gradient "egaf" nil nil)
;;
;; Function: egaf-register-class (name style-plist)
;; Register a reusable L2 style class NAME with STYLE-PLIST (`:class' lookup).
;;;###autoload (autoload 'egaf-register-class "egaf" nil nil)
;;
;; Macro: egaf-defstyle (name &rest style-plist)
;; Define and register a reusable L2 style class NAME with STYLE-PLIST.
;;
;; Function: egaf-class-get (name)
;; Return registered style plist for class NAME, or nil.
;;;###autoload (autoload 'egaf-class-get "egaf" nil nil)
;;
;; Function: egaf-var (key &optional fallback)
;; Construct a scoped design variable reference `($ KEY FALLBACK)'.
;;;###autoload (autoload 'egaf-var "egaf" nil nil)
;;
;; Function: egaf-resolve-vars (form vars)
;; Recursively resolve `($ :key fallback)' references in FORM against VARS plist.
;;;###autoload (autoload 'egaf-resolve-vars "egaf" nil nil)
;;
;; Function: egaf-expand-node-style (props vars &optional avail-w)
;; Expand `:class', `:container' queries, and `($ :var)' references in PROPS.
;;;###autoload (autoload 'egaf-expand-node-style "egaf" nil nil)
;;
;; Function: egaf-register-style (name &key (extends 'modern) palette tokens render-overrides)
;; Register a named optional token preset NAME extending EXTENDS.
;;;###autoload (autoload 'egaf-register-style "egaf" nil nil)
;;
;; Function: egaf-style-resolve (&optional palette aesthetic overrides typography)
;; Resolve PALETTE x AESTHETIC x TYPOGRAPHY x OVERRIDES into a flat token plist.
;;;###autoload (autoload 'egaf-style-resolve "egaf" nil nil)
;;
;; Function: egaf-style-get (style key &optional default)
;; Return token KEY from resolved STYLE plist, or DEFAULT if absent.
;;;###autoload (autoload 'egaf-style-get "egaf" nil nil)
;;
;; Function: egaf-style-override (style slot)
;; Return custom widget renderer override function for SLOT in STYLE, or nil.
;;;###autoload (autoload 'egaf-style-override "egaf" nil nil)
;;
;; Function: egaf-breakpoint (&optional width)
;; Return mobile-first width tier symbol (`xs', `sm', `md', `lg', or `xl').
;;;###autoload (autoload 'egaf-breakpoint "egaf" nil nil)
;;
;; Function: egaf-responsive (spec &optional width)
;; Resolve mobile-first cascading value from breakpoint plist SPEC for WIDTH.
;;;###autoload (autoload 'egaf-responsive "egaf" nil nil)
;;
;; Variable: egaf-scrollbar-visibility
;; Overlay scrollbar visibility policy (`auto' default, `always', or `never').
;;
;; Variable: egaf-scale
;; Global UI density & HiDPI scale (`auto' default, number multiplier, or `(:fixed . N)').
;;
;; Variable: egaf-scale-change-hook
;; Normal hook run after `egaf-scale' changes via `setopt' / Customize.
;;
;; Function: egaf-scale (&optional frame override)
;; Return effective UI scale factor for FRAME (combining DPI, font height, and OVERRIDE).
;;;###autoload (autoload 'egaf-scale "egaf" nil nil)
;;
;; Function: egaf-dp->px (dp &optional frame override)
;; Convert density-independent logical pixels DP to FRAME coordinate pixels.
;;;###autoload (autoload 'egaf-dp->px "egaf" nil nil)
;;
;; Function: egaf-resolve-dim (spec &key (axis 'x) default-dp container-px min-dp max-dp frame scale-override)
;; Resolve Emacs-idiomatic dimension SPEC (`auto', cols/lines, ratio, em, dp, px) to pixels.
;;;###autoload (autoload 'egaf-resolve-dim "egaf" nil nil)
;;
;; --- Universal Declarative Node, Rich Text, Editable & Vector DSL (L0 & L1) ---
;;
;; Function: egaf-box (&rest args)
;; Create a universal L0/L1 box node supporting full CSS Box Paint and layout.
;;;###autoload (autoload 'egaf-box "egaf" nil nil)
;;
;; Function: egaf-vstack (&rest args)
;; Create a vertical Flex stack container (`:direction column') from ARGS.
;;;###autoload (autoload 'egaf-vstack "egaf" nil nil)
;;
;; Function: egaf-hstack (&rest args)
;; Create a horizontal Flex stack container (`:direction row') from ARGS.
;;;###autoload (autoload 'egaf-hstack "egaf" nil nil)
;;
;; Function: egaf-zstack (&rest args)
;; Create a layered overlay stack (`:direction z') from ARGS.
;;;###autoload (autoload 'egaf-zstack "egaf" nil nil)
;;
;; Function: egaf-grid (&rest args)
;; Create a 2D CSS Track & Bento Grid container (`:cols', `:col-span', `:row-span').
;;;###autoload (autoload 'egaf-grid "egaf" nil nil)
;;
;; Function: egaf-scroll (&rest args)
;; Create a GPU-clipped 1D/2D scrollable viewport container from ARGS.
;;;###autoload (autoload 'egaf-scroll "egaf" nil nil)
;;
;; Function: egaf-portal (&rest args)
;; Create a top-level Portal overlay hoisted above parent clips and z-layers.
;;;###autoload (autoload 'egaf-portal "egaf" nil nil)
;;
;; Function: egaf-text (content &rest props)
;; Create a native GPU text leaf node displaying CONTENT with style PROPS.
;;;###autoload (autoload 'egaf-text "egaf" nil nil)
;;
;; Function: egaf-rich-text (&rest args)
;; Create a multi-span flowing inline paragraph mixing fonts, code pills, and links.
;;;###autoload (autoload 'egaf-rich-text "egaf" nil nil)
;;
;; Function: egaf-editable (&rest props)
;; Create a native in-canvas GPU text editor (`:model', live caret, selection, IME).
;;;###autoload (autoload 'egaf-editable "egaf" nil nil)
;;
;; Function: egaf-vector (&rest args)
;; Create a `<svg viewBox>' scalable vector canvas rendering normalized SDF shapes.
;;;###autoload (autoload 'egaf-vector "egaf" nil nil)
;;
;; Function: egaf-image (file &rest props)
;; Create a GPU-textured rounded image leaf node for FILE with PROPS.
;;;###autoload (autoload 'egaf-image "egaf" nil nil)
;;
;; Function: egaf-icon (name &rest props)
;; Create a crisp SDF vector icon leaf node for built-in icon NAME with PROPS.
;;;###autoload (autoload 'egaf-icon "egaf" nil nil)
;;
;; Function: egaf-shape (kind &rest props)
;; Create a custom SDF vector shape leaf node of KIND with PROPS.
;;;###autoload (autoload 'egaf-shape "egaf" nil nil)
;;
;; Function: egaf-spacer (&rest props)
;; Create a flexible spacer leaf node (defaults to `:flex 1.0') with PROPS.
;;;###autoload (autoload 'egaf-spacer "egaf" nil nil)
;;
;; Function: egaf-divider (&rest props)
;; Create a crisp 1px horizontal or vertical divider leaf node with PROPS.
;;;###autoload (autoload 'egaf-divider "egaf" nil nil)
;;
;; --- Component Entity Tree, Named/Scoped Slots, Vars & Lifecycle Hooks (L3) ---
;;
;; Function: egaf-component (name fn &rest args)
;; Construct a stateful component invocation node for NAME using renderer FN.
;;;###autoload (autoload 'egaf-component "egaf" nil nil)
;;
;; Macro: egaf-defcomponent (name params &rest body)
;; Define a stateful keyed EGAF component NAME accepting PARAMS and evaluating BODY.
;;
;; Macro: egaf-provide (context-plist &rest body)
;; Provide scoped Context values (including `:style' and `:vars') to BODY.
;;
;; Macro: egaf-vars (vars-plist &rest body)
;; Bind scoped CSS-like design variables VARS-PLIST (`($ :key)') across BODY.
;;
;; Function: egaf-use-context (key &optional default)
;; Read Context KEY from the nearest enclosing `egaf-provide' or app root.
;;;###autoload (autoload 'egaf-use-context "egaf" nil nil)
;;
;; Function: egaf-use-app ()
;; Return the currently rendering `egaf-app' instance from Context.
;;;###autoload (autoload 'egaf-use-app "egaf" nil nil)
;;
;; Function: egaf-use-style ()
;; Return the active resolved style plist from Context (or default style).
;;;###autoload (autoload 'egaf-use-style "egaf" nil nil)
;;
;; Function: egaf-use-vars ()
;; Return the active scoped `$var' plist from enclosing `egaf-vars'.
;;;###autoload (autoload 'egaf-use-vars "egaf" nil nil)
;;
;; Function: egaf-slot (&optional name scope fallback)
;; Render named or default slot NAME inside a component, passing optional SCOPE.
;;;###autoload (autoload 'egaf-slot "egaf" nil nil)
;;
;; Function: egaf-use-signal (slot initial)
;; Return or create a component-local `egaf-ref' for SLOT initialized to INITIAL.
;;;###autoload (autoload 'egaf-use-signal "egaf" nil nil)
;;
;; Function: egaf-use-ref (slot initial)
;; Return or create a component-local writable `egaf-ref' for SLOT.
;;;###autoload (autoload 'egaf-use-ref "egaf" nil nil)
;;
;; Function: egaf-use-computed (slot fn)
;; Return or create a component-local `egaf-computed' for SLOT backed by FN.
;;;###autoload (autoload 'egaf-use-computed "egaf" nil nil)
;;
;; Function: egaf-use-memo (slot deps fn)
;; Memoize zero-arg FN under SLOT across renders while DEPS remains `equal'.
;;;###autoload (autoload 'egaf-use-memo "egaf" nil nil)
;;
;; Function: egaf-use-poll (slot interval-sec loader-fn &key (immediate t) paused initial on-data)
;; Poll sync/async LOADER-FN every INTERVAL-SEC (auto-pausing when hidden).
;;;###autoload (autoload 'egaf-use-poll "egaf" nil nil)
;;
;; Function: egaf-use-state (slot initial)
;; Return `(VALUE . SETTER)' backed by a component-local signal for SLOT.
;;;###autoload (autoload 'egaf-use-state "egaf" nil nil)
;;
;; Function: egaf-use-subscribe (slot hook-sym fn)
;; Subscribe FN to Emacs hook HOOK-SYM for the component's lifetime with auto cleanup.
;;;###autoload (autoload 'egaf-use-subscribe "egaf" nil nil)
;;
;; Function: egaf-use-timer (slot seconds repeat-p fn)
;; Run timer FN every SECONDS while mounted and cancel automatically on unmount.
;;;###autoload (autoload 'egaf-use-timer "egaf" nil nil)
;;
;; Function: egaf-use-process (slot command &key on-line)
;; Spawn async subprocess COMMAND tied to component lifetime; return lines signal.
;;;###autoload (autoload 'egaf-use-process "egaf" nil nil)
;;
;; Variable: egaf-buffer-sync-debounce
;; Default debounce interval in seconds for `egaf-use-buffer' (default 0.15; nil/0 = immediate).
;;
;; Function: egaf-use-buffer (slot buffer-or-name &key (debounce egaf-buffer-sync-debounce))
;; Reactively observe Emacs BUFFER-OR-NAME edits (debounced by DEBOUNCE seconds).
;;;###autoload (autoload 'egaf-use-buffer "egaf" nil nil)
;;
;; Function: egaf-use-effect (slot deps fn)
;; Run side-effect FN when DEPS changes; run returned cleanup on re-run or unmount.
;;;###autoload (autoload 'egaf-use-effect "egaf" nil nil)
;;
;; Function: egaf-use-unmount (slot fn)
;; Register cleanup function FN to execute when the component instance unmounts.
;;;###autoload (autoload 'egaf-use-unmount "egaf" nil nil)
;;
;; Function: egaf-use-viewport ()
;; Return active logical viewport dimensions `(WIDTH . HEIGHT)' in context.
;;;###autoload (autoload 'egaf-use-viewport "egaf" nil nil)
;;
;; --- Pure-Data Universal Layout Engine (L1) ---
;;
;; Variable: egaf-layout-engine
;; Active layout engine backend (`elisp' or custom layout function).
;;
;; Function: egaf-layout-clear-memo ()
;; Clear the weak subtree layout memoization cache.
;;;###autoload (autoload 'egaf-layout-clear-memo "egaf" nil nil)
;;
;; Function: egaf-layout (root width height &key scroll-offsets)
;; Lay out declarative tree ROOT within logical viewport WIDTH x HEIGHT.
;;;###autoload (autoload 'egaf-layout "egaf" nil nil)
;;
;; Function: egaf-lbox-find (lbox id)
;; Find first `egaf-lbox' with semantic `:id' equal to ID in LBOX tree.
;;;###autoload (autoload 'egaf-lbox-find "egaf" nil nil)
;;
;; --- Reactive Runtime, Events, Keymaps, Editable, Scroll, Motion & Inspector ---
;;
;; Variable: egaf-mode-map
;; Base keymap for `egaf-mode' buffers.
;;
;; Hook: egaf-app-mount-hook
;; Normal hook run with `(APP)' when an EGAF app mounts or attaches a canvas.
;;
;; Hook: egaf-app-unmount-hook
;; Normal hook run with `(APP)' right before an EGAF app unmounts.
;;
;; Hook: egaf-outside-click-functions
;; Abnormal hook run with `(TARGET-APP EVENT)' on `pointer-down'; non-nil consumes click.
;;
;; Hook: egaf-key-event-hook
;; Abnormal hook run with `(APP EVENT)' on native `key-down' and `key-up' events.
;;
;; Hook: egaf-before-action-hook
;; Abnormal hook run with `(APP ACTION ARGS)' before `egaf-app-call'.
;;
;; Hook: egaf-after-action-hook
;; Abnormal hook run with `(APP ACTION ARGS RESULT)' after `egaf-app-call'.
;;
;; Variable: egaf-state-sync-function
;; Optional hook `(ACTION APP KEY &optional VALUE)' syncing `:sync-keys' across Mesh devices.
;;
;; Variable: egaf-send-context-function
;; Optional bridge `(CONTEXT-PLIST)' sending EGAF UI context to an AI terminal (`C-c @').
;;
;; Function: egaf-mode ()
;; Base major mode for GPU-rendered EGAF applications.
;;;###autoload (autoload 'egaf-mode "egaf" nil t)
;;
;; Function: egaf-mount (&key name buffer window in render state store styles palette aesthetic typography style-overrides backend fallback headless node sync-keys (scale 'inherit) (width 1000) (height 680) (columns 60) (rows 14) (multi-window 'active-only) (occlusion t) (key-mode 'emacs) on-gamepad on-key on-escape on-unmount)
;; Mount a reactive GPU `egaf-app' inside BUFFER / WINDOW (or `:headless t').
;;;###autoload (autoload 'egaf-mount "egaf" nil nil)
;;
;; Function: egaf-app-open (&key name buffer render state store styles palette aesthetic typography style-overrides keymap shortcuts actions queries bookmark-make bookmark-jump poll persist on-mount on-unmount on-escape node sync-keys side (side-width 42) toggle headless (width 1080) (height 720) backend)
;; Open, focus, toggle, or headlessly start a full EGAF application buffer.
;;;###autoload (autoload 'egaf-app-open "egaf" nil nil)
;;
;; Macro: egaf-defapp (name &rest spec)
;; Define and register an interactive EGAF GUI application command NAME.
;;
;; Function: egaf-unmount (app)
;; Cleanly unmount APP, running component cleanups, stopping motion, closing canvas.
;;;###autoload (autoload 'egaf-unmount "egaf" nil nil)
;;
;; Function: egaf-headless-p (app)
;; Return non-nil when APP is running headlessly without a GPU canvas.
;;;###autoload (autoload 'egaf-headless-p "egaf" nil nil)
;;
;; Function: egaf-has-view-p (app)
;; Return non-nil when APP owns at least one live local or remote viewport.
;;;###autoload (autoload 'egaf-has-view-p "egaf" nil nil)
;;
;; Function: egaf-live-p (app)
;; Return non-nil when APP is a live mounted or headless `egaf-app'.
;;;###autoload (autoload 'egaf-live-p "egaf" nil nil)
;;
;; Function: egaf-buffer-app (&optional buffer)
;; Return the live `egaf-app' mounted in BUFFER (default current buffer).
;;;###autoload (autoload 'egaf-buffer-app "egaf" nil nil)
;;
;; Function: egaf-app-name (cl-x)
;; Return the registered application symbol of `egaf-app' CL-X, or nil.
;;
;; Function: egaf-app-buffer (cl-x)
;; Return the Emacs buffer hosting mounted `egaf-app' CL-X.
;;
;; Function: egaf-app-store (cl-x)
;; Return the optional `egaf-store' attached to mounted `egaf-app' CL-X.
;;
;; Function: egaf-app-node (cl-x)
;; Return the execution target node (`nil' or remote Mesh host) of `egaf-app' CL-X.
;;
;; Function: egaf-set-app-node (app-or-name node)
;; Bind execution target NODE (`nil', `"local"', or remote Mesh host) on APP-OR-NAME.
;;;###autoload (autoload 'egaf-set-app-node "egaf" nil nil)
;;
;; Function: egaf-apply-remote-state (app-or-name key value)
;; Apply incoming synced VALUE to reactive state KEY on live APP-OR-NAME.
;;;###autoload (autoload 'egaf-apply-remote-state "egaf" nil nil)
;;
;; Function: egaf-send-context-at-point (&optional app)
;; Send structured EGAF UI context at point to the active AI terminal (`C-c @').
;;;###autoload (autoload 'egaf-send-context-at-point "egaf" nil t)
;;
;; Function: egaf-registered-apps ()
;; Return sorted list of application symbols registered via `egaf-defapp'.
;;;###autoload (autoload 'egaf-registered-apps "egaf" nil nil)
;;
;; Function: egaf-app-find (&optional app-or-name)
;; Resolve APP-OR-NAME (`egaf-app', symbol, buffer, string, or nil) to live app.
;;;###autoload (autoload 'egaf-app-find "egaf" nil nil)
;;
;; Function: egaf-app-ensure (app-name &key headless)
;; Return live `egaf-app' for APP-NAME, starting or promoting it if needed.
;;;###autoload (autoload 'egaf-app-ensure "egaf" nil nil)
;;
;; Function: egaf-register-action (app-name action fn &key doc keys)
;; Register or override programmable ACTION on APP-NAME (`egaf-defapp' or app).
;;;###autoload (autoload 'egaf-register-action "egaf" nil nil)
;;
;; Function: egaf-register-query (app-name query fn &key doc)
;; Register or override domain QUERY on APP-NAME (`egaf-defapp' or app).
;;;###autoload (autoload 'egaf-register-query "egaf" nil nil)
;;
;; Function: egaf-app-actions (&optional app-or-name)
;; Return self-documenting action catalog `((ID :doc DOC :keys KEYS) ...)'.
;;;###autoload (autoload 'egaf-app-actions "egaf" nil nil)
;;
;; Function: egaf-app-queries (&optional app-or-name)
;; Return self-documenting query catalog `((ID :doc DOC) ...)' for APP-OR-NAME.
;;;###autoload (autoload 'egaf-app-queries "egaf" nil nil)
;;
;; Function: egaf-app-call (app-or-name action &rest args)
;; Invoke programmable ACTION with ARGS on APP-OR-NAME (auto-starting headlessly).
;;;###autoload (autoload 'egaf-app-call "egaf" nil nil)
;;
;; Function: egaf-app-query (app-or-name query &rest args)
;; Evaluate domain or built-in QUERY with ARGS on APP-OR-NAME.
;;;###autoload (autoload 'egaf-app-query "egaf" nil nil)
;;
;; Function: egaf-app-state-plist (&optional app-or-name keys)
;; Return an untracked reactive state snapshot plist for APP-OR-NAME.
;;;###autoload (autoload 'egaf-app-state-plist "egaf" nil nil)
;;
;; Function: egaf-app-nodes (&optional app-or-name)
;; Return laid-out semantic `:id' node descriptors in APP-OR-NAME.
;;;###autoload (autoload 'egaf-app-nodes "egaf" nil nil)
;;
;; Function: egaf-app-click (app-or-name node-id)
;; Programmatically click semantic NODE-ID on APP-OR-NAME without stealing focus.
;;;###autoload (autoload 'egaf-app-click "egaf" nil nil)
;;
;; Function: egaf-app-set-input (app-or-name input-id text &optional submit)
;; Programmatically set `egaf-editable' INPUT-ID on APP-OR-NAME to TEXT.
;;;###autoload (autoload 'egaf-app-set-input "egaf" nil nil)
;;
;; Function: egaf-bookmark-jump-handler (bookmark)
;; Restore an EGAF application view from Emacs BOOKMARK (`C-x r b').
;;;###autoload (autoload 'egaf-bookmark-jump-handler "egaf" nil nil)
;;
;; Function: egaf-refresh (app)
;; Run reconcile -> layout -> incremental GPU scene commit on APP.
;;;###autoload (autoload 'egaf-refresh "egaf" nil nil)
;;
;; Function: egaf-get (app key &optional default)
;; Read reactive state value for KEY in APP, auto-tracking inside components.
;;;###autoload (autoload 'egaf-get "egaf" nil nil)
;;
;; Function: egaf-set (app key value)
;; Set reactive state KEY to VALUE in APP, scheduling re-render if changed.
;;;###autoload (autoload 'egaf-set "egaf" nil nil)
;;
;; Function: egaf-update (app key fn)
;; Transform reactive state KEY in APP by applying FN to its current value.
;;;###autoload (autoload 'egaf-update "egaf" nil nil)
;;
;; Function: egaf-bind (app key)
;; Return the reactive `egaf-ref' cell backing state KEY on APP.
;;;###autoload (autoload 'egaf-bind "egaf" nil nil)
;;
;; Variable: egaf-tooltip-render-function
;; Optional `(lambda (text rect style vw vh) -> egaf-node)' tooltip renderer.
;;
;; Function: egaf-overlay-set (app slot node &key on-dismiss duration)
;; Mount declarative overlay NODE (or builder `(lambda (style vw vh))') in SLOT.
;;;###autoload (autoload 'egaf-overlay-set "egaf" nil nil)
;;
;; Function: egaf-overlay-clear (app &optional slot)
;; Clear active overlay SLOT (or all interactive overlay slots if nil) on APP.
;;;###autoload (autoload 'egaf-overlay-clear "egaf" nil nil)
;;
;; Function: egaf-close-overlays (app)
;; Close any active runtime popup menu, confirmation modal, or tooltip on APP.
;;;###autoload (autoload 'egaf-close-overlays "egaf" nil nil)
;;
;; Function: egaf-dismiss-or-escape (&optional app)
;; Dismiss topmost active overlay, portal, or focused input on APP (`ESC').
;;;###autoload (autoload 'egaf-dismiss-or-escape "egaf" nil t)
;;
;; Function: egaf-style (app)
;; Return the resolved design token plist active on APP.
;;;###autoload (autoload 'egaf-style "egaf" nil nil)
;;
;; Function: egaf-set-palette (app palette)
;; Switch APP color palette (`dark', `light', `emacs', or plist) and redraw.
;;;###autoload (autoload 'egaf-set-palette "egaf" nil nil)
;;
;; Function: egaf-cycle-palette (&optional app palettes)
;; Cycle APP's active palette across PALETTES (default `(emacs dark light)').
;;;###autoload (autoload 'egaf-cycle-palette "egaf" nil t)
;;
;; Function: egaf-set-aesthetic (app aesthetic)
;; Switch APP aesthetic (`modern', `editorial', `brutalist', `terminal', or registered).
;;;###autoload (autoload 'egaf-set-aesthetic "egaf" nil nil)
;;
;; Function: egaf-set-typography (app typography)
;; Switch APP typography preset (symbol, stack string, or plist) and redraw.
;;;###autoload (autoload 'egaf-set-typography "egaf" nil nil)
;;
;; Function: egaf-cycle-typography (&optional app presets)
;; Cycle APP's active typography preset across PRESETS.
;;;###autoload (autoload 'egaf-cycle-typography "egaf" nil t)
;;
;; Function: egaf-set-style (app &rest args &key palette aesthetic typography overrides)
;; Atomically update PALETTE, AESTHETIC, TYPOGRAPHY, and/or OVERRIDES on APP and redraw.
;;;###autoload (autoload 'egaf-set-style "egaf" nil nil)
;;
;; Function: egaf-app-effective-scale (app)
;; Return resolved UI scale factor currently active for EGAF APP.
;;;###autoload (autoload 'egaf-app-effective-scale "egaf" nil nil)
;;
;; Function: egaf-set-scale (app scale)
;; Set per-app UI scale override SCALE on APP and redraw immediately.
;;;###autoload (autoload 'egaf-set-scale "egaf" nil nil)
;;
;; Function: egaf-set-bottom-inset (app inset)
;; Raise APP's bottom overlay safe-area INSET (in `1x dp') to at least INSET.
;;;###autoload (autoload 'egaf-set-bottom-inset "egaf" nil nil)
;;
;; Function: egaf-zoom-in (&optional app)
;; Increase UI scale by +10% for current EGAF APP (or global `egaf-scale').
;;;###autoload (autoload 'egaf-zoom-in "egaf" nil t)
;;
;; Function: egaf-zoom-out (&optional app)
;; Decrease UI scale by -10% for current EGAF APP (or global `egaf-scale').
;;;###autoload (autoload 'egaf-zoom-out "egaf" nil t)
;;
;; Function: egaf-zoom-reset (&optional app)
;; Reset UI scale for current EGAF APP to `inherit' (or global `egaf-scale' to `auto').
;;;###autoload (autoload 'egaf-zoom-reset "egaf" nil t)
;;
;; Function: egaf-canvas-of (app)
;; Return the underlying `egfx-canvas' owned by APP.
;;;###autoload (autoload 'egaf-canvas-of "egaf" nil nil)
;;
;; Function: egaf-layout-rect (app id)
;; Return resolved screen rect `(X Y W H)' for node ID in APP, or nil.
;;;###autoload (autoload 'egaf-layout-rect "egaf" nil nil)
;;
;; Function: egaf-scene-patch-item (app node-id &rest prop-overrides)
;; Patch retained GPU item properties for NODE-ID on APP in O(1) without layout.
;;;###autoload (autoload 'egaf-scene-patch-item "egaf" nil nil)
;;
;; Function: egaf-scene-patch-batch (app patches)
;; Apply a batch of O(1) compositor PATCHES `(NODE-ID :PROP VAL ...)' in one GPU commit.
;;;###autoload (autoload 'egaf-scene-patch-batch "egaf" nil nil)
;;
;; Function: egaf-layout-cols (app grid-id)
;; Return resolved column count of `egaf-grid' GRID-ID in APP, or 1.
;;;###autoload (autoload 'egaf-layout-cols "egaf" nil nil)
;;
;; Function: egaf-layout-audit (app-or-lbox)
;; Audit APP-OR-LBOX for flow sibling overlaps, content bleed, or clipped controls.
;;;###autoload (autoload 'egaf-layout-audit "egaf" nil nil)
;;
;; Function: egaf-app-stats (app)
;; Return diagnostic counters plist for APP (renders, flushes, ops, texts, portals).
;;;###autoload (autoload 'egaf-app-stats "egaf" nil nil)
;;
;; Function: egaf-toggle-inspector (&optional app)
;; Toggle the Live Layout & GPU Scene Inspector overlay on APP (`F12').
;;;###autoload (autoload 'egaf-toggle-inspector "egaf" nil t)
;;
;; Function: egaf-editable-type (app id-or-nil str)
;; Programmatically insert STR into focused or specified `egaf-editable' on APP.
;;;###autoload (autoload 'egaf-editable-type "egaf" nil nil)
;;
;; Function: egaf-buffer-editor-p (&optional buffer)
;; Return non-nil when BUFFER (default current) is an active `*egaf-edit*' buffer.
;;;###autoload (autoload 'egaf-buffer-editor-p "egaf" nil nil)
;;
;; Function: egaf-dispatch-key (app key-str)
;; Programmatically dispatch Emacs key description KEY-STR (e.g. `"C-a"', `"j"') on APP.
;;;###autoload (autoload 'egaf-dispatch-key "egaf" nil nil)
;;
;; Function: egaf-focus (app id)
;; Set keyboard focus in APP to node ID (or nil to clear).
;;;###autoload (autoload 'egaf-focus "egaf" nil nil)
;;
;; Function: egaf-focus-next (app &optional backward)
;; Cycle keyboard focus in APP respecting active Portal `:focus-trap'.
;;;###autoload (autoload 'egaf-focus-next "egaf" nil nil)
;;
;; Function: egaf-activate-focused (app)
;; Invoke `:on-click' on the currently focused node in APP, if any.
;;;###autoload (autoload 'egaf-activate-focused "egaf" nil nil)
;;
;; Function: egaf-copy-focused-or-hovered (&optional app)
;; Copy text of focused selection or hovered text node in APP to Emacs `kill-ring'.
;;;###autoload (autoload 'egaf-copy-focused-or-hovered "egaf" nil t)
;;
;; Function: egaf-scroll-offset (app scroll-id)
;; Return `(SX . SY)' current scroll offset for SCROLL-ID in APP.
;;;###autoload (autoload 'egaf-scroll-offset "egaf" nil nil)
;;
;; Function: egaf-scroll-to-2d (app scroll-id x y &optional animate slb-hint)
;; Scroll container SCROLL-ID in APP to 2D offset `(X, Y)'.
;;;###autoload (autoload 'egaf-scroll-to-2d "egaf" nil nil)
;;
;; Function: egaf-scroll-to (app scroll-id y &optional animate)
;; Scroll container SCROLL-ID in APP vertically to Y (optionally ANIMATE via spring).
;;;###autoload (autoload 'egaf-scroll-to "egaf" nil nil)
;;
;; Function: egaf-scroll-into-view (app scroll-id target-id &optional margin animate)
;; Ensure node TARGET-ID is visible inside scroll container SCROLL-ID in APP.
;;;###autoload (autoload 'egaf-scroll-into-view "egaf" nil nil)
;;
;; Function: egaf-preserve-scroll-anchor (app scroll-id)
;; Preserve bottom-relative scroll offset of SCROLL-ID across the next prepend.
;;;###autoload (autoload 'egaf-preserve-scroll-anchor "egaf" nil nil)
;;
;; Function: egaf-scroll-metrics (app scroll-id)
;; Return scroll geometry plist (`:scroll-y', `:max-scroll-y', `:content-h', etc.).
;;;###autoload (autoload 'egaf-scroll-metrics "egaf" nil nil)
;;
;; Function: egaf-scroll-children-geometry (app scroll-id)
;; Return `((ID Y H) ...)' for direct flow children inside SCROLL-ID in APP.
;;;###autoload (autoload 'egaf-scroll-children-geometry "egaf" nil nil)
;;
;; Function: egaf-animate-signal (app sig target &key (kind 'spring) (duration 0.2) (ease 'ease-out) (stiffness 260.0) (damping 28.0) on-done)
;; Smoothly animate numeric signal SIG on APP toward TARGET at 60 FPS.
;;;###autoload (autoload 'egaf-animate-signal "egaf" nil nil)
;;
;; Function: egaf-animate-state (app key target &key (kind 'spring) (duration 0.2) (ease 'ease-out) (stiffness 260.0) (damping 28.0) on-done)
;; Smoothly animate numeric reactive state KEY on APP toward TARGET at 60 FPS.
;;;###autoload (autoload 'egaf-animate-state "egaf" nil nil)
;;
;; Function: egaf-stop-propagation (event)
;; Stop Capture/Bubble propagation for synthetic input EVENT plist.
;;;###autoload (autoload 'egaf-stop-propagation "egaf" nil nil)
;;
;; Function: egaf-call-with-minibuffer (app fn)
;; Invoke zero-arg FN safely for Emacs minibuffer prompts outside `egfx' filters.
;;;###autoload (autoload 'egaf-call-with-minibuffer "egaf" nil nil)
;;
;; Function: egaf-prompt-input (app state-key prompt &optional on-submit)
;; Edit text state STATE-KEY on APP using Emacs native minibuffer with full IME.
;;;###autoload (autoload 'egaf-prompt-input "egaf" nil nil)
;;
;; --- Zero-Style Headless Behavioral Primitives (L4a) ---
;;
;; Function: egaf-headless-button (&rest args)
;; Zero-style accessible button engine managing press/hover/focus/RET/SPC behavior.
;;;###autoload (autoload 'egaf-headless-button "egaf" nil nil)
;;
;; Function: egaf-headless-switch (&rest args)
;; Zero-style boolean switch engine supporting `:model' and render-prop children.
;;;###autoload (autoload 'egaf-headless-switch "egaf" nil nil)
;;
;; Function: egaf-headless-popover (&rest args)
;; Zero-style anchored Portal popover engine with outside-click dismissal.
;;;###autoload (autoload 'egaf-headless-popover "egaf" nil nil)
;;
;; Function: egaf-headless-select (&rest args)
;; Zero-style keyboard-navigable (`j'/`k'/`RET'/`ESC') Portal select engine.
;;;###autoload (autoload 'egaf-headless-select "egaf" nil nil)
;;
;; Function: egaf-headless-dialog (&rest args)
;; Zero-style focus-trapped modal dialog engine with `ESC' and backdrop dismissal.
;;;###autoload (autoload 'egaf-headless-dialog "egaf" nil nil)
;;
;; Function: egaf-headless-tabs (&rest args)
;; Zero-style roving-focus tab list & panel engine supporting `:model'.
;;;###autoload (autoload 'egaf-headless-tabs "egaf" nil nil)
;;
;; Function: egaf-headless-split (&rest args)
;; Zero-style mouse-draggable resizable split container (`ew-resize' / `ns-resize').
;;;###autoload (autoload 'egaf-headless-split "egaf" nil nil)
;;
;; --- Modular Styled UI Component Suite (`egaf-ui-*', L4b) ---
;;
;; Function: egaf-ui-badge (text &key (variant 'neutral) icon dot key id (size 'sm) style)
;; Create a pill badge displaying TEXT styled from active Context style.
;;;###autoload (autoload 'egaf-ui-badge "egaf" nil nil)
;;
;; Function: egaf-ui-keycap (label &key key id (size 20.0) style)
;; Create a subtle keyboard shortcut keycap badge displaying LABEL.
;;;###autoload (autoload 'egaf-ui-keycap "egaf" nil nil)
;;
;; Function: egaf-ui-button (label &key (variant 'secondary) (size 'md) icon icon-right dot dot-color badge keycap disabled active tooltip radius width key id data on-click (focusable t) style)
;; Create an interactive button respecting active style and `:render-button' override.
;;;###autoload (autoload 'egaf-ui-button "egaf" nil nil)
;;
;; Function: egaf-ui-icon-button (icon &key (size 30.0) (variant 'secondary) active active-color active-border color hover-bg active-bg radius tooltip key id data on-click (focusable t) style)
;; Create a compact square or circular icon button displaying ICON.
;;;###autoload (autoload 'egaf-ui-icon-button "egaf" nil nil)
;;
;; Function: egaf-ui-drag-handle (&key (size 13.0) color disabled tooltip key id style)
;; Render a crisp 6-dot vertical drag grip handle signifying drag-to-reorder.
;;;###autoload (autoload 'egaf-ui-drag-handle "egaf" nil nil)
;;
;; Function: egaf-ui-segmented (items &rest args)
;; Create a zero-jump segmented tab control supporting `:bind'.
;;;###autoload (autoload 'egaf-ui-segmented "egaf" nil nil)
;;
;; Function: egaf-ui-tabs (items &rest args)
;; Create an underline or pill horizontal tab bar supporting `:bind'.
;;;###autoload (autoload 'egaf-ui-tabs "egaf" nil nil)
;;
;; Function: egaf-ui-card (&rest args)
;; Create an elevated surface card respecting active style and `:render-card' override.
;;;###autoload (autoload 'egaf-ui-card "egaf" nil nil)
;;
;; Function: egaf-ui-section-header (title &key subtitle on-click right key id style)
;; Create a section heading row with optional chevron action and right controls.
;;;###autoload (autoload 'egaf-ui-section-header "egaf" nil nil)
;;
;; Function: egaf-ui-search-bar (&rest args)
;; Create an interactive search bar with `:submit-label', `:debounce', and `egaf-editable'.
;;;###autoload (autoload 'egaf-ui-search-bar "egaf" nil nil)
;;
;; Function: egaf-ui-input (&rest args)
;; Create a labeled in-canvas text input widget supporting `:bind'.
;;;###autoload (autoload 'egaf-ui-input "egaf" nil nil)
;;
;; Function: egaf-ui-textarea (&key bind model value label (rows 4) (placeholder "Multiline text…") width height flex font read-only key id on-change on-submit style)
;; Create a multi-line in-canvas text editor with undo and `C-c '' buffer sync.
;;;###autoload (autoload 'egaf-ui-textarea "egaf" nil nil)
;;
;; Function: egaf-ui-toggle (&rest args)
;; Create a compact-hit toggle switch supporting `:bind'.
;;;###autoload (autoload 'egaf-ui-toggle "egaf" nil nil)
;;
;; Function: egaf-ui-checkbox (&rest args)
;; Create a compact-hit checkbox with crisp SDF checkmark icon and `:bind'.
;;;###autoload (autoload 'egaf-ui-checkbox "egaf" nil nil)
;;
;; Function: egaf-ui-progress (value &key label color (height 7.0) width show-pct key id style)
;; Create a progress bar for VALUE in 0.0..1.0.
;;;###autoload (autoload 'egaf-ui-progress "egaf" nil nil)
;;
;; Function: egaf-ui-progress-ring (value &key (size 34.0) (thickness 2.4) icon label color track-color bg hover-bg inner-color tooltip on-click key id (focusable t) style)
;; Create a circular annulus progress ring button for VALUE in 0.0..1.0.
;;;###autoload (autoload 'egaf-ui-progress-ring "egaf" nil nil)
;;
;; Function: egaf-ui-slider (&rest args)
;; Create an interactive click-and-drag slider supporting `:bind'.
;;;###autoload (autoload 'egaf-ui-slider "egaf" nil nil)
;;
;; Function: egaf-ui-range-slider (&rest args)
;; Create a dual-handle interval/trim range slider supporting `:bind' `(START . END)'.
;;;###autoload (autoload 'egaf-ui-range-slider "egaf" nil nil)
;;
;; Function: egaf-ui-swatch-picker (&rest args)
;; Create a solid or gradient swatch preset picker supporting `:bind'.
;;;###autoload (autoload 'egaf-ui-swatch-picker "egaf" nil nil)
;;
;; Function: egaf-ui-timeline (&rest args)
;; Create a multi-track non-linear timeline with zoomed windowing and isolated scrubbing.
;;;###autoload (autoload 'egaf-ui-timeline "egaf" nil nil)
;;
;; Function: egaf-ui-waveform (&rest args)
;; Create an interactive peak/histogram waveform scrubber with click/drag seeking.
;;;###autoload (autoload 'egaf-ui-waveform "egaf" nil nil)
;;
;; Function: egaf-ui-avatar (image &key (size 36.0) (radius 999.0) rotation fallback-text fallback-icon bg fg ring-color (ring-width 0.0) on-click tooltip key id style)
;; Create a circular or rounded-square avatar / cover disc from file or URL.
;;;###autoload (autoload 'egaf-ui-avatar "egaf" nil nil)
;;
;; Function: egaf-ui-media-card (&rest args)
;; Create a poster / album / podcast cover card in `'below' or `'overlay' mode.
;;;###autoload (autoload 'egaf-ui-media-card "egaf" nil nil)
;;
;; Function: egaf-ui-empty-state (title &key subtitle icon action key style)
;; Create a centered empty-state placeholder with ICON, TITLE, SUBTITLE, and ACTION.
;;;###autoload (autoload 'egaf-ui-empty-state "egaf" nil nil)
;;
;; Function: egaf-ui-skeleton (&key (width 'fill) (height 14.0) (radius 6.0) circle (lines 1) (gap 8.0) animate key id style)
;; Render a theme-aware skeleton loading placeholder bar, circle, or text stack.
;;;###autoload (autoload 'egaf-ui-skeleton "egaf" nil nil)
;;
;; Function: egaf-ui-fold-strip (&rest args)
;; Create a responsive N-row collapsible strip computing exact column capacity from width.
;;;###autoload (autoload 'egaf-ui-fold-strip "egaf" nil nil)
;;
;; Function: egaf-ui-settings-section (title &rest args)
;; Create a grouped preferences card titled TITLE with setting rows in ARGS.
;;;###autoload (autoload 'egaf-ui-settings-section "egaf" nil nil)
;;
;; Function: egaf-ui-settings-row (label control &key description badge key id style)
;; Create an adaptive horizontal/stacked preference row with LABEL and CONTROL.
;;;###autoload (autoload 'egaf-ui-settings-row "egaf" nil nil)
;;
;; Function: egaf-ui-toolbar (&key left center right (height 44.0) (padding '(0 14)) (breakpoint 760.0) key id style)
;; Create a responsive 3-slot desktop toolbar (`(:fr 1) auto (:fr 1)').
;;;###autoload (autoload 'egaf-ui-toolbar "egaf" nil nil)
;;
;; Function: egaf-ui-scope-bar (&key left right (height 32.0) (padding '(3 14)) key id style)
;; Create a secondary 32px scope, filter, and telemetry bar.
;;;###autoload (autoload 'egaf-ui-scope-bar "egaf" nil nil)
;;
;; Function: egaf-ui-statusbar (&key left right (height 26.0) (padding '(0 14)) key id style)
;; Create a compact bottom desktop status bar.
;;;###autoload (autoload 'egaf-ui-statusbar "egaf" nil nil)
;;
;; Function: egaf-ui-sidebar-nav (&key brand groups bind value on-change (width 204.0) (compact-below 760.0) hide-below bg border-color active-bg active-color footer (scroll-id 'egaf-sidebar-scroll) key id style)
;; Create a responsive left navigation rail supporting `:bind', icons, and thumbs.
;;;###autoload (autoload 'egaf-ui-sidebar-nav "egaf" nil nil)
;;
;; Function: egaf-ui-bottom-nav (items &key bind value on-change (height 50.0) bg border-color active-color (safe-inset 0.0) key id style)
;; Create a bottom tab navigation bar and raise toast safe inset automatically.
;;;###autoload (autoload 'egaf-ui-bottom-nav "egaf" nil nil)
;;
;; Function: egaf-ui-split-pane (left right &key (ratio 0.25) ratio-model (orientation 'horizontal) (resizable t) key id style)
;; Create a live mouse-draggable two-pane split container separating LEFT and RIGHT.
;;;###autoload (autoload 'egaf-ui-split-pane "egaf" nil nil)
;;
;; Function: egaf-ui-dock-layout (center &key panels layout bind (left-ratio 0.20) (right-ratio 0.22) (bottom-ratio 0.36) (resizable t) key id style)
;; Arrange CENTER and dockable PANELS across `left', `right', `bottom', `maximized', or `hidden'.
;;;###autoload (autoload 'egaf-ui-dock-layout "egaf" nil nil)
;;
;; Function: egaf-ui-dock-drag-props (app panel-id &key current-slot (slots '(left bottom right)) host-id on-drop)
;; Build `:cursor' and `:on-drag' props for dragging PANEL-ID across dock drop zones.
;;;###autoload (autoload 'egaf-ui-dock-drag-props "egaf" nil nil)
;;
;; Function: egaf-ui-dock-slot-menu (app event-or-xy current-slot on-pick &key (slots '(left bottom right maximized hidden)) extra-items)
;; Open a Portal context menu on APP switching a dock panel across SLOTS.
;;;###autoload (autoload 'egaf-ui-dock-slot-menu "egaf" nil nil)
;;
;; Function: egaf-ui-dropdown (&rest args)
;; Stateful Portal dropdown component (`:items', `:value', `:width', `:on-change', `:key').
;;;###autoload (autoload 'egaf-ui-dropdown "egaf" nil nil)
;;
;; Function: egaf-ui-popover (open &key anchor (placement 'bottom-start) (offset 6.0) (width 320.0) (z 155) (flip t) (dismiss-on-outside t) on-dismiss body key id style)
;; Render an anchored elevated popover card via `egaf-portal' when OPEN is true.
;;;###autoload (autoload 'egaf-ui-popover "egaf" nil nil)
;;
;; Function: egaf-ui-context-menu (open x y items &key on-close key style)
;; Create a top-level Portal right-click context menu anchored at `(X, Y)'.
;;;###autoload (autoload 'egaf-ui-context-menu "egaf" nil nil)
;;
;; Function: egaf-ui-popup-menu (app event-or-xy items)
;; Open a runtime-managed Portal context menu on APP at EVENT-OR-XY.
;;;###autoload (autoload 'egaf-ui-popup-menu "egaf" nil nil)
;;
;; Function: egaf-theme-icon (theme &optional style)
;; Return state-reflective vector icon (`contrast', `sun', or `moon') for THEME.
;;;###autoload (autoload 'egaf-theme-icon "egaf" nil nil)
;;
;; Function: egaf-theme-label (theme &optional long)
;; Return natural Chinese display label for THEME (`原生', `浅色', `深色', etc.).
;;;###autoload (autoload 'egaf-theme-label "egaf" nil nil)
;;
;; Function: egaf-ui-typography-button (&key app presets current apply-typography (size 'xs) (variant 'ghost) (radius 8.0) prefix label compact on-select tooltip key id style)
;; Create a standard `[Aa 字体名]' switcher opening a live-font preview menu.
;;;###autoload (autoload 'egaf-ui-typography-button "egaf" nil nil)
;;
;; Function: egaf-ui-theme-button (&key app themes current apply-theme (size 'xs) (variant 'ghost) (radius 8.0) compact cycle on-select tooltip key id style)
;; Create a state-reflective `[◐ 原生 / ☀ 浅色 / ☾ 深色]' theme switcher button.
;;;###autoload (autoload 'egaf-ui-theme-button "egaf" nil nil)
;;
;; Function: egaf-ui-appearance-button (&key app themes current-theme apply-theme presets current-typography apply-typography (label "外观") (size 'xs) (variant 'ghost) (radius 8.0) compact on-theme-select on-font-select on-open-settings (settings-label "更多偏好设置…") (settings-shortcut ",") tooltip key id style)
;; Create a unified `[Aa 外观]' control opening a live Quick Appearance Popover.
;;;###autoload (autoload 'egaf-ui-appearance-button "egaf" nil nil)
;;
;; Function: egaf-ui-appearance-settings-section (&key app (title "外观与中英排版") (subtitle "定制明暗主题、精选字体栈与中英文光学配平") themes current-theme apply-theme presets current-typography apply-typography (show-combinator t) (show-scale t) (show-global-save t) on-change key id style)
;; Create a framework-standard `Appearance & CJK×Latin Typography' settings card.
;;;###autoload (autoload 'egaf-ui-appearance-settings-section "egaf" nil nil)
;;
;; Function: egaf-ui-preferences-open (&optional app &key (title "偏好设置") subtitle themes current-theme apply-theme presets current-typography apply-typography extra-sections (width 640.0))
;; Open a standard centered Portal Preferences dialog on single-view EGAF APP.
;;;###autoload (autoload 'egaf-ui-preferences-open "egaf" nil t)
;;
;; Function: egaf-ui-modal (open &key title subtitle (width 460.0) on-close footer key body style)
;; Create a top-level Focus-Trapped Portal modal dialog when OPEN is non-nil.
;;;###autoload (autoload 'egaf-ui-modal "egaf" nil nil)
;;
;; Function: egaf-ui-confirm (app &key title subtitle (confirm-label "Confirm") (cancel-label "Cancel") danger extra-buttons on-confirm on-cancel)
;; Open a runtime-managed focus-trapped confirmation dialog on APP.
;;;###autoload (autoload 'egaf-ui-confirm "egaf" nil nil)
;;
;; Function: egaf-ui-prompt (app &key title subtitle (placeholder "请输入…") (initial "") choices (confirm-label "确定") (cancel-label "取消") on-submit on-cancel)
;; Open a focus-trapped in-canvas GPU text prompt modal on APP.
;;;###autoload (autoload 'egaf-ui-prompt "egaf" nil nil)
;;
;; Function: egaf-ui-toast (visible message &key (variant 'info) icon key on-dismiss style)
;; Create a declarative floating bottom-right toast banner when VISIBLE is non-nil.
;;;###autoload (autoload 'egaf-ui-toast "egaf" nil nil)
;;
;; Function: egaf-ui-notify (app message &key (variant 'info) (duration 2.4) icon (placement 'bottom-right) bottom-offset)
;; Show a runtime-managed auto-expiring floating toast MESSAGE respecting bottom safe area.
;;;###autoload (autoload 'egaf-ui-notify "egaf" nil nil)
;;
;; Function: egaf-ui-drawer (open &key (side 'right) (width 380.0) (height 380.0) title subtitle header-right on-close body footer (z 210) key id style)
;; Render a flush slide-over side or bottom drawer overlay when OPEN is non-nil.
;;;###autoload (autoload 'egaf-ui-drawer "egaf" nil nil)
;;
;; Function: egaf-ui-omnibox-open (&key (name 'egaf-omnibox) host-app (initial-query "") items query-fn (debounce 0.08) (placeholder "Search…") (close-label "关闭") status-fn right-hint footer-hint (empty-text "No matching results") (searching-text "Searching…") (item-height 34.0) (width 652) (height 440) (top-ratio 0.13) palette aesthetic typography style-overrides render-item on-select extra-keys backend headless)
;; Open or toggle a centered GPU searchable picker (`egaf-popup') with auto-scroll.
;;;###autoload (autoload 'egaf-ui-omnibox-open "egaf" nil nil)
;;
;; Function: egaf-ui-nodejs-banner (&rest args)
;; Self-contained Node.js 18+ setup banner with 1-click portable runtime installer.
;;;###autoload (autoload 'egaf-ui-nodejs-banner "egaf" nil nil)
;;
;; Function: egaf-ui-table (&rest args)
;; Create a sticky-header, sortable, `j'/`k'-navigable data table component.
;;;###autoload (autoload 'egaf-ui-table "egaf" nil nil)
;;
;; Function: egaf-ui-virtual-list (app items &key (item-height 36.0) height (flex 1.0) (scroll-id 'vlist) (overscan 5) empty-node render-item dom-collection dom-title dom-id dom-format-item dom-editable on-select on-activate on-dom-commit key id style)
;; Create a layout-time elastic virtual list handling 10,000+ ITEMS.
;;;###autoload (autoload 'egaf-ui-virtual-list "egaf" nil nil)
;;
;; Function: egaf-ui-reorder-list (&rest args)
;; Render a mouse-draggable reorderable vertical list with live drop indicator.
;;;###autoload (autoload 'egaf-ui-reorder-list "egaf" nil nil)
;;
;; Function: egaf-ui-kv-list (pairs &key (row-height 24.0) (font-size 12.0) (tabular t) mono key id style)
;; Render aligned key-value telemetry rows with tabular figures.
;;;###autoload (autoload 'egaf-ui-kv-list "egaf" nil nil)
;;
;; Function: egaf-ui-data-table (&rest args)
;; Production virtualized, sortable, column-resizable, tree-capable data table.
;;;###autoload (autoload 'egaf-ui-data-table "egaf" nil nil)
;;
;; Function: egaf-ui-chart (&rest args)
;; Declarative pixel-exact GPU chart with isolated local hover scrubbing.
;;;###autoload (autoload 'egaf-ui-chart "egaf" nil nil)
;;
;; --- Bidirectional Semantic Text-DOM & `wdired'-Style Editing (`egaf-dom') ---
;;
;; Variable: egaf-dom-enabled
;; Non-nil enables live Text-DOM shadow buffer projection and bidirectional sync.
;;
;; Variable: egaf-dom-max-items
;; Maximum items projected per virtualized collection into the Text-DOM buffer.
;;
;; Variable: egaf-dom-sync-delay
;; Coalescing delay in seconds before structural UI commits rewrite buffer text.
;;
;; Variable: egaf-visual-caret
;; Four-state GPU cursor visibility policy (`auto' default, `window', `always', or nil).
;;
;; Function: egaf-interaction-state (&optional app-or-name)
;; Return active interaction state symbol (`navigation', `text', `input', or `dom-edit').
;;;###autoload (autoload 'egaf-interaction-state "egaf" nil nil)
;;
;; Function: egaf-dom-toggle-caret (&optional app-or-name)
;; Toggle read-only pane-locked `text' cursor state on APP-OR-NAME (`C-c v').
;;;###autoload (autoload 'egaf-dom-toggle-caret "egaf" nil t)
;;
;; Function: egaf-dom-pane-at (&optional pos buffer)
;; Return semantic pane identifier (`'egaf-pane') at POS in BUFFER, or nil.
;;;###autoload (autoload 'egaf-dom-pane-at "egaf" nil nil)
;;
;; Variable: egaf-dom-after-project-hook
;; Normal hook run in the EGAF buffer after Spatial Buffer projection completes.
;;
;; Variable: egaf-dom-commit-hook
;; Abnormal hook run with `(APP DIFF-RESULTS)' after `egaf-dom-commit'.
;;
;; Variable: egaf-edit-mode
;; Buffer-local flag non-nil while in-GUI `egaf-edit-mode' (`C-x C-q') is active.
;;
;; Variable: egaf-edit-mode-map
;; Keymap active while `egaf-edit-mode' (`C-x C-q') edits the live GPU view.
;;
;; Variable: egaf-dom-view-mode
;; Buffer-local flag non-nil only when explicit raw DOM text view is toggled on.
;;
;; Function: egaf-dom-toggle-view (&optional app-or-name)
;; Explicitly toggle between the 60 FPS GPU GUI and underlying DOM text buffer.
;;;###autoload (autoload 'egaf-dom-toggle-view "egaf" nil t)
;;
;; Function: egaf-dom-ensure-synced (&optional app-or-name)
;; Synchronize APP-OR-NAME's Spatial Buffer and return the buffer.
;;;###autoload (autoload 'egaf-dom-ensure-synced "egaf" nil nil)
;;
;; Function: egaf-dom-object-at (&optional pos buffer)
;; Return the backing domain object plist at POS in BUFFER (default `point').
;;;###autoload (autoload 'egaf-dom-object-at "egaf" nil nil)
;;
;; Function: egaf-dom-collection-at (&optional pos buffer)
;; Return the semantic collection symbol at POS in BUFFER (default `point').
;;;###autoload (autoload 'egaf-dom-collection-at "egaf" nil nil)
;;
;; Function: egaf-dom-items (&optional collection app-or-name)
;; Return list of backing domain objects in COLLECTION for APP-OR-NAME.
;;;###autoload (autoload 'egaf-dom-items "egaf" nil nil)
;;
;; Function: egaf-dom-goto-collection (collection &optional app-or-name)
;; Move `point' to the first row of COLLECTION in APP-OR-NAME (`C-c C-j').
;;;###autoload (autoload 'egaf-dom-goto-collection "egaf" nil t)
;;
;; Function: egaf-dom-activate-at-point ()
;; Invoke the UI control or collection row action at `point' (`RET').
;;;###autoload (autoload 'egaf-dom-activate-at-point "egaf" nil t)
;;
;; Function: egaf-dom-next-line (&optional arg)
;; Move cursor down ARG lines in Spatial Buffer (`j').
;;;###autoload (autoload 'egaf-dom-next-line "egaf" nil t)
;;
;; Function: egaf-dom-prev-line (&optional arg)
;; Move cursor up ARG lines in Spatial Buffer (`k').
;;;###autoload (autoload 'egaf-dom-prev-line "egaf" nil t)
;;
;; Function: egaf-dom-scroll-up (&optional arg)
;; Scroll GPU viewport and cursor forward by ARG lines or one page (`C-v').
;;;###autoload (autoload 'egaf-dom-scroll-up "egaf" nil t)
;;
;; Function: egaf-dom-scroll-down (&optional arg)
;; Scroll GPU viewport and cursor backward by ARG lines or one page (`M-v').
;;;###autoload (autoload 'egaf-dom-scroll-down "egaf" nil t)
;;
;; Function: egaf-dom-recenter (&optional arg)
;; Recenter enclosing GPU scroll viewport around cursor (`C-l').
;;;###autoload (autoload 'egaf-dom-recenter "egaf" nil t)
;;
;; Function: egaf-dom-next-action (&optional backward)
;; Jump `point' to next interactive control, field, or row (`TAB').
;;;###autoload (autoload 'egaf-dom-next-action "egaf" nil t)
;;
;; Function: egaf-dom-prev-action ()
;; Jump `point' to previous interactive control, field, or row (`S-TAB').
;;;###autoload (autoload 'egaf-dom-prev-action "egaf" nil t)
;;
;; Function: egaf-dom-copy (&optional beg end)
;; Copy selected substring or domain item(s) preserving `'egaf-object' (`M-w').
;;;###autoload (autoload 'egaf-dom-copy "egaf" nil t)
;;
;; Function: egaf-dom-yank (&optional collection)
;; Yank killed domain object(s) or text lines into COLLECTION (`C-y').
;;;###autoload (autoload 'egaf-dom-yank "egaf" nil t)
;;
;; Function: egaf-dom-edit (&optional app-or-name)
;; Enter in-GUI live visual edit mode (`C-x C-q') without hiding the GPU canvas.
;;;###autoload (autoload 'egaf-dom-edit "egaf" nil t)
;;
;; Function: egaf-dom-toggle-edit ()
;; Toggle in-GUI `egaf-edit-mode' (`C-x C-q'): enter edit mode, or commit if active.
;;;###autoload (autoload 'egaf-dom-toggle-edit "egaf" nil t)
;;
;; Function: egaf-dom-commit ()
;; Validate and commit live `C-x C-q' edits (`C-c C-c') to state and backends.
;;;###autoload (autoload 'egaf-dom-commit "egaf" nil t)
;;
;; Function: egaf-dom-abort ()
;; Abort `egaf-edit-mode' (`C-c C-k'), discarding drafts and restoring GPU view.
;;;###autoload (autoload 'egaf-dom-abort "egaf" nil t)
;;
;; Function: egaf-dom-draft-items (app collection fallback-items)
;; Return live `C-x C-q' draft items for COLLECTION on APP, or FALLBACK-ITEMS.
;;
;; Function: egaf-dom-align-space (column)
;; Return a 2-space separator whose display tabstop aligns cleanly to COLUMN.
;;;###autoload (autoload 'egaf-dom-draft-items "egaf" nil nil)
;;
;; Function: egaf-dom-draft-field (app field fallback-value)
;; Return live `C-x C-q' draft string for FIELD on APP, or FALLBACK-VALUE.
;;;###autoload (autoload 'egaf-dom-draft-field "egaf" nil nil)
;;
;; Function: egaf-dom-apply-edit (app-or-name edit-fn &optional collection)
;; Run Emacs text transformation EDIT-FN on APP-OR-NAME (or COLLECTION) and commit.
;;;###autoload (autoload 'egaf-dom-apply-edit "egaf" nil nil)
;;
;; Function: egaf-dom-node (&rest props)
;; Construct a zero-layout semantic descriptor node with PROPS.
;;;###autoload (autoload 'egaf-dom-node "egaf" nil nil)
;;
;; --- Emacs Ecosystem Bridges ---
;;
;; Function: egaf-app-execute-action (&optional app-or-name)
;; Interactively choose and invoke a programmable action on APP-OR-NAME (`C-c C-a').
;;;###autoload (autoload 'egaf-app-execute-action "egaf" nil t)
;;
;; Macro: egaf-ui-define-transient (name app-name doc &rest body)
;; Define a centered EGAF GPU Command & Help Palette NAME driving APP-NAME.
;;
;; Function: egaf-open-text-view (buffer-name content &key mode keymap header-line (pop t) line)
;; Project structured EGAF data CONTENT into native Emacs BUFFER-NAME.
;;;###autoload (autoload 'egaf-open-text-view "egaf" nil nil)
;;
;; Function: egaf-command-keys (command)
;; Return a human-readable primary keybinding string for Emacs COMMAND, or nil.
;;;###autoload (autoload 'egaf-command-keys "egaf" nil nil)
;;
;; Function: egaf-ui-command-button (command &key label icon (variant 'secondary) (size 'md) width key id style)
;; Create a GPU button bound to Emacs COMMAND with live keybinding keycap.
;;;###autoload (autoload 'egaf-ui-command-button "egaf" nil nil)
;;
;; Function: egaf-mount-sidebar (&key (buffer "*egaf-sidebar*") render (side 'right) (width 38) state palette aesthetic style-overrides)
;; Mount an EGAF GPU application inside a docked Emacs side-window.
;;;###autoload (autoload 'egaf-mount-sidebar "egaf" nil nil)
;;
;; Function: egaf-mount-inline (&key buffer render (columns 58) (rows 10) state palette aesthetic style-overrides)
;; Embed an interactive EGAF GPU widget inline at point in BUFFER (e.g. Org/Markdown).
;;;###autoload (autoload 'egaf-mount-inline "egaf" nil nil)
;;
;; Function: egaf-workspace-sidebar ()
;; Toggle or open the live GPU Emacs Workspace Sidebar beside code windows.
;;;###autoload (autoload 'egaf-workspace-sidebar "egaf" nil t)
;;
;; --- Floating Child-Frame Popup Host (`egaf-popup') ---
;;
;; Function: egaf-popup-p (cl-x)
;; Return non-nil when CL-X is a floating `egaf-popup' handle.
;;;###autoload (autoload 'egaf-popup-p "egaf" nil nil)
;;
;; Function: egaf-popup-live-p (popup)
;; Return non-nil when POPUP is currently open and backed by a live `egaf-app'.
;;;###autoload (autoload 'egaf-popup-live-p "egaf" nil nil)
;;
;; Function: egaf-popup-active ()
;; Return the topmost currently open `egaf-popup' on the stack, or nil.
;;;###autoload (autoload 'egaf-popup-active "egaf" nil nil)
;;
;; Function: egaf-popup-dismiss-outside (&optional target-app event)
;; Dismiss active `egaf-popup' when a pointer press lands on another TARGET-APP.
;;;###autoload (autoload 'egaf-popup-dismiss-outside "egaf" nil nil)
;;
;; Function: egaf-popup-app (cl-x)
;; Return the underlying `egaf-app' mounted inside `egaf-popup' CL-X.
;;;###autoload (autoload 'egaf-popup-app "egaf" nil nil)
;;
;; Function: egaf-popup-frame (cl-x)
;; Return the floating `child-frame' of `egaf-popup' CL-X, or nil in mock mode.
;;;###autoload (autoload 'egaf-popup-frame "egaf" nil nil)
;;
;; Function: egaf-popup-parent-frame (cl-x)
;; Return the parent Emacs frame of `egaf-popup' CL-X.
;;;###autoload (autoload 'egaf-popup-parent-frame "egaf" nil nil)
;;
;; Function: egaf-popup-source-window (cl-x)
;; Return the Emacs window that was active when `egaf-popup' CL-X opened.
;;;###autoload (autoload 'egaf-popup-source-window "egaf" nil nil)
;;
;; Function: egaf-popup-open (&key (name 'egaf-popup) render state store styles palette aesthetic typography style-overrides scale (width 780) (height 496) (placement 'center) anchor-window (margin 12) (top-ratio 0.16) input-id keymap on-self-insert on-edit-key on-outside-click on-close (close-on-outside-click t) modeless resizable (min-width 240) (min-height 180) (max-width 1400) (max-height 1200) on-resize scrim-app backend headless parent-frame)
;; Open or reuse a pooled floating `child-frame' EGAF popup surface.
;;;###autoload (autoload 'egaf-popup-open "egaf" nil nil)
;;
;; Function: egaf-popup-position (popup)
;; Return current `(X . Y)' coordinates of POPUP on its host frame or viewport.
;;;###autoload (autoload 'egaf-popup-position "egaf" nil nil)
;;
;; Function: egaf-popup-move (popup x y)
;; Move an open `egaf-popup' to parent-frame pixel coordinates `(X . Y)' and clamp.
;;;###autoload (autoload 'egaf-popup-move "egaf" nil nil)
;;
;; Function: egaf-popup-resize (popup width height &optional placement anchor-window)
;; Resize an open `egaf-popup' to WIDTH x HEIGHT pixels and update placement.
;;;###autoload (autoload 'egaf-popup-resize "egaf" nil nil)
;;
;; Function: egaf-popup-close (popup &optional abort)
;; Hide POPUP (keeping its pooled frame warm) and restore parent focus/bindings.
;;;###autoload (autoload 'egaf-popup-close "egaf" nil nil)
;;
;; Function: egaf-popup-destroy (popup-or-name &optional parent-frame)
;; Permanently unmount and delete pooled popup POPUP-OR-NAME.
;;;###autoload (autoload 'egaf-popup-destroy "egaf" nil nil)
;;
;; Function: egaf-popup-read (&rest open-args)
;; Open a floating EGAF popup with OPEN-ARGS and block via `recursive-edit'.
;;;###autoload (autoload 'egaf-popup-read "egaf" nil nil)
;;
;; Function: egaf-popup-finish (popup value)
;; Resolve a blocking `egaf-popup-read' POPUP with VALUE and close it.
;;;###autoload (autoload 'egaf-popup-finish "egaf" nil nil)
;;
;; Function: egaf-popup-abort (popup)
;; Abort POPUP, closing it and exiting any blocking `egaf-popup-read' with `quit'.
;;;###autoload (autoload 'egaf-popup-abort "egaf" nil nil)
;;
;; --- Interactive Five-World Studio, Scaffolder & Architecture Sandbox ---
;;
;; Function: egaf-bench-measure (app thunk &key label (flush-dom t))
;; Measure exclusive EGAF render, reconcile, layout, scene, DOM, and GC timings.
;;;###autoload (autoload 'egaf-bench-measure "egaf" nil nil)
;;
;; Function: egaf-bench-run (app-or-name &key scenarios (iterations 1) (warmup t) (flush-dom t))
;; Run automated multi-scenario interaction stress benchmark on APP-OR-NAME.
;;;###autoload (autoload 'egaf-bench-run "egaf" nil nil)
;;
;; Function: egaf-bench-format-report (report)
;; Format an `egaf-bench-run' or `egaf-bench-all' result into Markdown tables.
;;;###autoload (autoload 'egaf-bench-format-report "egaf" nil nil)
;;
;; Function: egaf-bench-app (&optional app-or-name)
;; Interactively benchmark APP-OR-NAME and display `*EGAF Benchmark*' report.
;;;###autoload (autoload 'egaf-bench-app "egaf" nil t)
;;
;; Function: egaf-bench-all (&key apps scenarios (iterations 1))
;; Benchmark multiple EGAF applications and return structured report plists.
;;;###autoload (autoload 'egaf-bench-all "egaf" nil nil)
;;
;; Function: egaf-new-app (name &optional directory)
;; Scaffold a zero-warning, responsive EGAF GUI application package in DIRECTORY.
;;;###autoload (autoload 'egaf-new-app "egaf" nil t)
;;
;; Function: egaf-gallery ()
;; Open EGAF Studio showcasing five diverse Web-class UI worlds and L0-L4 sandbox.
;;;###autoload (autoload 'egaf-gallery "egaf" nil t)
;;
;; --- Remote Host Adapter SPI (`egaf-remote') ---
;;
;; Function: egaf-remote-active-session ()
;; Return active `(HOST-KEY . ID)' remote session token, or nil.
;;;###autoload (autoload 'egaf-remote-active-session "egaf" nil nil)
;;
;; Function: egaf-remote-with-session (session fn &key sync-input headless-theme)
;; Execute zero-arg FN inside remote SESSION context.
;;;###autoload (autoload 'egaf-remote-with-session "egaf" nil nil)
;;
;; Function: egaf-remote-register-host (host-key &key popup-session popup-lifecycle popup-live minibuffer-runner text-view-runner)
;; Register external remote host adapter callbacks under symbol HOST-KEY.
;;;###autoload (autoload 'egaf-remote-register-host "egaf" nil nil)
;;
;; Function: egaf-remote-unregister-host (host-key)
;; Unregister external remote host adapter HOST-KEY.
;;;###autoload (autoload 'egaf-remote-unregister-host "egaf" nil nil)
;;
;; Function: egaf-remote-app-catalog (&optional allowed-apps)
;; Return metadata plist list for registered EGAF apps (filtered by ALLOWED-APPS).
;;;###autoload (autoload 'egaf-remote-app-catalog "egaf" nil nil)
;;
;; Function: egaf-remote-open-session (app-name session-id &key isolate headless-theme)
;; Return or headlessly mount APP-NAME for remote SESSION-ID.
;;;###autoload (autoload 'egaf-remote-open-session "egaf" nil nil)
;;
;; Function: egaf-remote-live-apps (&optional app-name)
;; Return all live primary and session `egaf-app' instances (or for APP-NAME).
;;;###autoload (autoload 'egaf-remote-live-apps "egaf" nil nil)
;;
;; Function: egaf-remote-attach-view (app &key id (width 1280.0) (height 800.0) scale on-scene)
;; Attach an external `'remote' viewport onto APP, returning `(VIEW . CANVAS)'.
;;;###autoload (autoload 'egaf-remote-attach-view "egaf" nil nil)
;;
;; Function: egaf-remote-detach-view (app view)
;; Detach and destroy external remote VIEW from APP.
;;;###autoload (autoload 'egaf-remote-detach-view "egaf" nil nil)
;;
;; Function: egaf-remote-view-scroll-zones (view)
;; Collect scroll-zone descriptor plists from external VIEW's retained scene.
;;;###autoload (autoload 'egaf-remote-view-scroll-zones "egaf" nil nil)
;;
;; Function: egaf-remote-app-appearance (app)
;; Return appearance snapshot plist `(:theme :font-preset :scale :bg)' for APP.
;;;###autoload (autoload 'egaf-remote-app-appearance "egaf" nil nil)
;;
;; Function: egaf-remote-apply-appearance (app &key theme font-preset scale headless-theme)
;; Apply per-device THEME, FONT-PRESET, SCALE, or HEADLESS-THEME onto APP.
;;;###autoload (autoload 'egaf-remote-apply-appearance "egaf" nil nil)
;;
;; Function: egaf-remote-app-route (app)
;; Return `(TITLE . ALIST)' route record from APP's `:bookmark-make', or nil.
;;;###autoload (autoload 'egaf-remote-app-route "egaf" nil nil)
;;
;; Function: egaf-remote-jump-route (app record)
;; Restore APP navigation state from RECORD alist via `:bookmark-jump'.
;;;###autoload (autoload 'egaf-remote-jump-route "egaf" nil nil)
;;
;; Function: egaf-remote-popup-op (op popup &rest args)
;; Execute remote popup host operation OP on POPUP with ARGS.
;;;###autoload (autoload 'egaf-remote-popup-op "egaf" nil nil)

;;; Code:

(eval-and-compile
  (let ((lisp-dir
         (catch 'found
           (dolist (file (list (bound-and-true-p byte-compile-current-file)
                               (and load-file-name
                                    (not (string-suffix-p ".eln" load-file-name))
                                    load-file-name)
                               (locate-library "egaf")
                               buffer-file-name))
             (when (stringp file)
               (let* ((dir (file-name-directory file))
                      (sub (and dir (expand-file-name "lisp" dir))))
                 (when (and sub
                            (file-directory-p sub)
                            (or (file-exists-p (expand-file-name "egaf.el" dir))
                                (file-exists-p (expand-file-name "egaf.elc" dir))))
                   (throw 'found sub)))))))
        (mods '(egaf-signal egaf-store egaf-async egaf-nodejs egaf-db egaf-animation egaf-theme
                egaf-css-selector egaf-css-cascade egaf-css egaf-style
                egaf-node egaf-component egaf-layout egaf-motion egaf-scene
                egaf-runtime egaf-popup egaf-headless
                egaf-ui-controls egaf-ui-data egaf-ui-overlays egaf-ui
                egaf-dom egaf-emacs egaf-bench egaf-scaffold egaf-gallery egaf-remote)))
    (when lisp-dir
      (add-to-list 'load-path lisp-dir))
    ;; Invalidate stale Emacs 31 `load-path-filter-cache-directory-files' caches
    ;; so newly added sibling `lisp/*.el' modules always resolve cleanly.
    (when (bound-and-true-p load-path-filter--cache)
      (set 'load-path-filter--cache nil))
    ;; During live in-session upgrades (`package-upgrade', `egfx-install-update'),
    ;; `byte-recompile-directory' compiles `egaf.el' before `lisp/*.el'.  When an
    ;; older `egaf' is already loaded, scrub stale `cl-defstruct' slot inliners
    ;; (including retired slots such as `egaf-app-effective-scale') and load the
    ;; new `lisp/*.el' sources in dependency order so every `.elc' in `egaf' and
    ;; downstream packages compiles against the new struct layouts and macros.
    (when (and lisp-dir
               (bound-and-true-p byte-compile-current-file)
               (catch 'stale
                 (dolist (m mods)
                   (when (featurep m)
                     (let ((loaded (catch 'lh
                                     (dolist (e load-history)
                                       (when (member (cons 'provide m) (cdr e))
                                         (throw 'lh (car e)))))))
                       (when (or (not (stringp loaded))
                                 (not (file-equal-p (file-name-directory loaded)
                                                    lisp-dir)))
                         (throw 'stale t)))))))
      (require 'egfx)
      (mapatoms
       (lambda (sym)
         (let ((cm (get sym 'compiler-macro)))
           (when (and (symbolp cm)
                      (string-prefix-p "egaf-" (symbol-name sym))
                      (string-suffix-p "--inliner" (symbol-name cm)))
             (put sym 'compiler-macro nil)
             (put sym 'byte-optimizer nil)
             (put sym 'side-effect-free nil)
             (put sym 'document-generalized-variable nil)))))
      (dolist (m mods)
        (let ((src (expand-file-name (concat (symbol-name m) ".el") lisp-dir)))
          (when (file-exists-p src)
            (load src nil t t)))))))

(require 'egfx)
(require 'egaf-signal)
(require 'egaf-store)
(require 'egaf-async)
(require 'egaf-nodejs)
(require 'egaf-db)
(require 'egaf-animation)
(require 'egaf-theme)
(require 'egaf-css-selector)
(require 'egaf-css-cascade)
(require 'egaf-css)
(require 'egaf-style)
(require 'egaf-node)
(require 'egaf-component)
(require 'egaf-layout)
(require 'egaf-motion)
(require 'egaf-scene)
(require 'egaf-runtime)
(require 'egaf-popup)
(require 'egaf-headless)
(require 'egaf-ui)
(require 'egaf-dom)
(require 'egaf-emacs)
(require 'egaf-bench)
(require 'egaf-scaffold)
(require 'egaf-gallery)
(require 'egaf-remote)

(provide 'egaf)
;;; egaf.el ends here
