;;; egaf-component.el --- L3 Stateful keyed components, slots, $vars & hooks -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Stateful entity component & cascade reconciliation system for EGAF:
;; - Keyed persistent `egaf-instance' tree with isolated local signals
;;   (`egaf-use-signal', `egaf-use-state') and subtree caching (`cached-tree').
;; - Named & Scoped Slots (`egaf-slot' + `:slots', Vue 3 style) so components
;;   expose open structural extension points instead of hardcoded markup.
;; - Scoped Design Variables (`egaf-vars' / `egaf-use-vars') + L2 `:class' &
;;   `($ :var)' expansion onto primitive nodes during reconciliation.
;; - Emacs lifecycle hooks (`egaf-use-subscribe', `egaf-use-timer',
;;   `egaf-use-process', `egaf-use-buffer', `egaf-use-effect',
;;   `egaf-use-unmount') with automatic teardown on component unmount.

;;; Code:

(require 'cl-lib)
(require 'egaf-signal)
(require 'egaf-async)
(require 'egaf-css)
(require 'egaf-style)
(require 'egaf-node)

(declare-function egaf-app-buffer "egaf-runtime" (cl-x))

(cl-defstruct (egaf-instance (:constructor egaf--instance-make) (:copier nil))
  "Persistent mounted instance of a stateful EGAF component."
  path-key
  comp-name
  comp-fn
  props
  children
  context
  (signals (make-hash-table :test #'equal))
  (memos (make-hash-table :test #'equal))
  (effects (make-hash-table :test #'equal))
  (hook-subs (make-hash-table :test #'equal))
  (timers (make-hash-table :test #'equal))
  (processes (make-hash-table :test #'equal))
  (scope nil)
  (render-effect nil)
  (sig-disposers nil)
  (unmount-fns nil)
  (dirty t)
  (raw-tree nil)
  (cached-tree nil)
  (child-keys nil)
  (uses-viewport nil)
  (render-count 0)
  notify-fn)

(defvar egaf--current-instance nil
  "Active `egaf-instance' currently executing its render function.")

(defvar egaf--current-context nil
  "Active inherited Context plist during EGAF tree reconciliation.")

(defvar egaf--current-app nil
  "Active `egaf-app' during EGAF tree reconciliation.")

(defvar egaf--secondary-viewport-render-p nil
  "Non-nil during read-only secondary split-window viewport expansion.")

;;;; Public Hooks, Slots & Context Readers

(defun egaf-use-context (key &optional default)
  "Read KEY from the nearest enclosing `egaf-provide' Context, or DEFAULT."
  (when (memq key '(:vw :vh))
    (setq egaf--tracking-viewport-read t))
  (if (plist-member egaf--current-context key)
      (plist-get egaf--current-context key)
    default))

(defun egaf-use-app ()
  "Return the currently rendering `egaf-app' from Context."
  (or egaf--current-app (egaf-use-context :app)))

(defun egaf-use-style ()
  "Return the active resolved EGAF style plist from Context."
  (let ((st (egaf-use-context :style)))
    (if (and (listp st) (plist-get st :bg))
        st
      (egaf-style-resolve (egaf-use-context :palette)
                          (or (and (symbolp st) st)
                              (egaf-use-context :aesthetic))))))

(defun egaf--effective-vars (context)
  "Return merged design variables (`:style' tokens + scoped `:vars') in CONTEXT."
  (let ((st (plist-get context :style))
        (uv (plist-get context :vars)))
    (cond
     ((and st uv) (egaf--merge-plists st uv))
     (uv uv)
     (t st))))

(defun egaf-use-vars ()
  "Return active scoped design variable plist inside a component render."
  (egaf--effective-vars egaf--current-context))

(defun egaf-slot (&optional name scope fallback)
  "Render named or default slot NAME (default `:default') with optional SCOPE.
Inside `egaf-defcomponent', callers pass default children directly or pass
`:slots (list :header NODE-OR-FN :default (lambda (scope) ...))'.
Falls back to FALLBACK when the requested slot is not provided."
  (unless egaf--current-instance
    (user-error "egaf-slot must be called inside an `egaf-defcomponent' render"))
  (let* ((sname (or name :default))
         (sname-kw (if (keywordp sname) sname
                     (intern (concat ":" (symbol-name sname)))))
         (sname-sym (if (keywordp sname)
                        (intern (substring (symbol-name sname) 1))
                      sname))
         (props (egaf-instance-props egaf--current-instance))
         (slots (plist-get props :slots))
         (slot-val (and (listp slots)
                        (if (plist-member slots sname-kw)
                            (plist-get slots sname-kw)
                          (plist-get slots sname-sym))))
         (ch (egaf-instance-children egaf--current-instance)))
    (cond
     ((functionp slot-val)
      (funcall slot-val scope))
     (slot-val
      slot-val)
     ((and (eq sname-kw :default) ch)
      ch)
     ((functionp fallback)
      (funcall fallback scope))
     (t
      fallback))))

(defun egaf-use-signal (slot initial)
  "Return a persistent local `egaf-ref' signal for SLOT on current component.
INITIAL is used only when the component mounts (may be a value or thunk)."
  (unless egaf--current-instance
    (user-error "egaf-use-signal must be called inside an `egaf-defcomponent' render"))
  (let* ((tbl (egaf-instance-signals egaf--current-instance))
         (sig (gethash slot tbl)))
    (or sig
        (let ((fresh (egaf--ref-create
                      :value (if (functionp initial)
                                 (egaf-untracked (funcall initial))
                               initial)
                      :test #'equal)))
          (puthash slot fresh tbl)
          fresh))))

(defun egaf-use-ref (slot initial)
  "Return a persistent local writable `egaf-ref' for SLOT on current component."
  (egaf-use-signal slot initial))

(defun egaf-use-computed (slot fn)
  "Return a persistent local `egaf-computed' for SLOT backed by zero-arg FN."
  (unless egaf--current-instance
    (user-error "egaf-use-computed must be called inside an `egaf-defcomponent' render"))
  (let* ((inst egaf--current-instance)
         (tbl (egaf-instance-signals inst))
         (key (cons 'computed slot))
         (existing (gethash key tbl)))
    (or existing
        (let* ((sc (or (egaf-instance-scope inst)
                       (setf (egaf-instance-scope inst)
                             (egaf-effect-scope :detached t))))
               (comp (let ((egaf--render-phase-p nil))
                       (egaf-scope-run sc
                         (lambda () (egaf-computed fn :test #'equal))))))
          (puthash key comp tbl)
          comp))))

(defun egaf-use-memo (slot deps fn)
  "Memoize zero-arg FN under SLOT, recomputing only when DEPS changes (`equal')."
  (unless egaf--current-instance
    (user-error "egaf-use-memo must be called inside an `egaf-defcomponent' render"))
  (let* ((eff-slot (if egaf--secondary-viewport-render-p
                       (cons 'egaf--sec-vp slot)
                     slot))
         (tbl (egaf-instance-memos egaf--current-instance))
         (prev (gethash eff-slot tbl)))
    (if (and prev (equal (car prev) deps))
        (cdr prev)
      (let ((val (funcall fn)))
        (puthash eff-slot (cons deps val) tbl)
        val))))

(cl-defun egaf-use-poll (slot interval-sec loader-fn
                              &key (immediate t) paused initial on-data)
  "Poll LOADER-FN every INTERVAL-SEC under SLOT; return reactive data `egaf-ref'.
Automatically pauses ticks while the mounted app buffer has no visible window,
resuming seamlessly when shown.  LOADER-FN may be either a 0-arg synchronous
thunk `(lambda () DATA)' or a 1-arg async function `(lambda (done) ...)' that
calls `(funcall done DATA)' when finished."
  (unless egaf--current-instance
    (user-error "egaf-use-poll must be called inside an `egaf-defcomponent' render"))
  (let* ((app (egaf-use-app))
         (data-ref (egaf-use-signal (cons 'poll-data slot) initial))
         (busy-cell (egaf-use-memo (cons 'poll-busy slot) nil (lambda () (list nil))))
         (async-p (let ((ar (func-arity loader-fn)))
                    (and (numberp (car ar)) (>= (car ar) 1)))))
    (egaf-use-effect
     (cons 'poll-eff slot)
     (list interval-sec paused)
     (lambda ()
       (if (or paused (null interval-sec) (<= interval-sec 0))
           nil
         (let* ((cancelled nil)
                (commit (lambda (val)
                          (setcar busy-cell nil)
                          (unless cancelled
                            (egaf-sig-set data-ref val)
                            (when (functionp on-data)
                              (funcall on-data val)))))
                (tick (lambda (&optional force)
                        (when (and (not cancelled)
                                   (not (car busy-cell))
                                   (or force
                                       (null app)
                                       (and (fboundp 'egaf-has-view-p)
                                            (egaf-has-view-p app))
                                       (let ((b (egaf-app-buffer app)))
                                         (and (buffer-live-p b)
                                              (get-buffer-window b t)))))
                          (setcar busy-cell t)
                          (condition-case _err
                              (if async-p
                                  (funcall loader-fn commit)
                                (funcall commit (funcall loader-fn)))
                            (error (setcar busy-cell nil))))))
                (tm nil))
           (when immediate
             (funcall tick t))
           (setq tm (run-at-time interval-sec interval-sec tick))
           (lambda ()
             (setq cancelled t)
             (setcar busy-cell nil)
             (when (timerp tm) (cancel-timer tm)))))))
    data-ref))

(defun egaf-use-state (slot initial)
  "Return `(VALUE . SETTER)' backed by a local signal for SLOT."
  (let ((sig (egaf-use-signal slot initial)))
    (cons (egaf-sig-get sig)
          (lambda (next)
            (if (functionp next)
                (egaf-sig-update sig next)
              (egaf-sig-set sig next))))))

(defun egaf-use-subscribe (slot hook-sym fn)
  "Subscribe FN to Emacs hook HOOK-SYM under SLOT for the component's lifetime.
Automatically calls `remove-hook' when this component unmounts."
  (unless egaf--current-instance
    (user-error "egaf-use-subscribe must be called inside an `egaf-defcomponent' render"))
  (unless egaf--secondary-viewport-render-p
    (let* ((inst egaf--current-instance)
           (tbl (egaf-instance-hook-subs inst)))
      (unless (gethash slot tbl)
        (let* ((tag (cons inst slot))
               (wrapper (lambda (&rest args)
                          (ignore tag)
                          (apply fn args))))
          (add-hook hook-sym wrapper)
          (puthash slot (cons hook-sym wrapper) tbl)))))
  t)

(defun egaf-use-timer (slot seconds repeat-p fn)
  "Schedule an Emacs timer under SLOT running FN every SECONDS (if REPEAT-P).
Automatically cancels the timer when the component unmounts."
  (unless egaf--current-instance
    (user-error "egaf-use-timer must be called inside an `egaf-defcomponent' render"))
  (unless egaf--secondary-viewport-render-p
    (let* ((inst egaf--current-instance)
           (tbl (egaf-instance-timers inst)))
      (unless (gethash slot tbl)
        (let ((tm (run-at-time seconds (and repeat-p seconds) fn)))
          (puthash slot tm tbl)))))
  t)

(cl-defun egaf-use-process (slot command &key on-line)
  "Spawn async COMMAND under SLOT, returning a reactive signal of output text.
Automatically kills the subprocess when the component unmounts."
  (unless egaf--current-instance
    (user-error "egaf-use-process must be called inside an `egaf-defcomponent' render"))
  (let* ((inst egaf--current-instance)
         (ptbl (egaf-instance-processes inst))
         (out-sig (egaf-use-signal (cons 'proc-out slot) "")))
    (unless (or egaf--secondary-viewport-render-p (gethash slot ptbl))
      (let ((proc (make-process
                   :name (format "egaf-proc-%s" slot)
                   :command command
                   :noquery t
                   :connection-type 'pipe
                   :filter (lambda (_p chunk)
                             (let ((next (concat (egaf-sig-peek out-sig) chunk)))
                               (egaf-sig-set out-sig next)
                               (when (functionp on-line)
                                 (dolist (ln (split-string chunk "\n" t))
                                   (funcall on-line ln)))))
                   :sentinel #'ignore)))
        (puthash slot proc ptbl)))
    out-sig))

(defcustom egaf-buffer-sync-debounce 0.15
  "Default debounce delay in seconds for `egaf-use-buffer'.
Coalesces rapid bursts of `after-change-functions' edits before copying
buffer text into the reactive signal.  Set to 0 or nil to disable
debouncing by default; call sites can override per slot via `:debounce'."
  :type '(choice (const :tag "Immediate (no debounce)" nil)
                 (number :tag "Seconds"))
  :group 'egaf)

(cl-defun egaf-use-buffer (slot buffer-or-name &key (debounce egaf-buffer-sync-debounce))
  "Return a reactive signal mirroring BUFFER-OR-NAME's text under SLOT.
Coalesces rapid `after-change-functions' bursts by DEBOUNCE seconds (defaults
to `egaf-buffer-sync-debounce'; pass `:debounce 0' or `:debounce nil' for
immediate synchronization).  Automatically removes buffer-local hooks and
cancels any pending timer on unmount."
  (unless egaf--current-instance
    (user-error "egaf-use-buffer must be called inside an `egaf-defcomponent' render"))
  (let* ((buf (get-buffer buffer-or-name))
         (delay (and (numberp debounce) (> debounce 0) (float debounce)))
         (sig (egaf-use-signal
               (cons 'buf-txt slot)
               (lambda ()
                 (if (and buf (buffer-live-p buf))
                     (with-current-buffer buf
                       (buffer-substring-no-properties (point-min) (point-max)))
                   "")))))
    (when (and buf (buffer-live-p buf))
      (egaf-use-effect
       (cons 'buf-eff slot) (list buf delay)
       (lambda ()
         (let* ((timer nil)
                (sync (lambda ()
                        (setq timer nil)
                        (when (buffer-live-p buf)
                          (with-current-buffer buf
                            (egaf-sig-set
                             sig
                             (buffer-substring-no-properties
                              (point-min) (point-max)))))))
                (cb (lambda (&rest _)
                      (when (buffer-live-p buf)
                        (if delay
                            (progn
                              (when (timerp timer) (cancel-timer timer))
                              (setq timer (run-at-time delay nil sync)))
                          (funcall sync))))))
           (with-current-buffer buf
             (add-hook 'after-change-functions cb nil t))
           (lambda ()
             (when (timerp timer)
               (cancel-timer timer)
               (setq timer nil))
             (when (buffer-live-p buf)
               (with-current-buffer buf
                 (remove-hook 'after-change-functions cb t))))))))
    sig))

(defun egaf-use-effect (slot deps fn)
  "Run side-effect FN on mount and whenever DEPS changes under SLOT.
If FN returns a cleanup function, it runs before re-execution and on unmount."
  (unless egaf--current-instance
    (user-error "egaf-use-effect must be called inside an `egaf-defcomponent' render"))
  (unless egaf--secondary-viewport-render-p
    (let* ((inst egaf--current-instance)
           (tbl (egaf-instance-effects inst))
           (prev (gethash slot tbl)))
      (when (or (null prev) (not (equal (car prev) deps)))
        (when (functionp (cdr prev))
          (ignore-errors (funcall (cdr prev))))
        (let ((cleanup (funcall fn)))
          (puthash slot (cons deps (and (functionp cleanup) cleanup)) tbl)))))
  t)

(defun egaf-use-unmount (slot fn)
  "Register cleanup FN under SLOT to run when the current component unmounts."
  (unless egaf--current-instance
    (user-error "egaf-use-unmount must be called inside an `egaf-defcomponent' render"))
  (unless egaf--secondary-viewport-render-p
    (let* ((inst egaf--current-instance)
           (al (egaf-instance-unmount-fns inst))
           (cell (assoc slot al)))
      (if cell
          (setcdr cell fn)
        (setf (egaf-instance-unmount-fns inst) (cons (cons slot fn) al)))))
  t)

(defun egaf-use-viewport ()
  "Return active logical viewport dimensions `(WIDTH . HEIGHT)' in context."
  (setq egaf--tracking-viewport-read t)
  (cons (float (or (plist-get egaf--current-context :vw) 1000.0))
        (float (or (plist-get egaf--current-context :vh) 680.0))))

;;;; Component Definition & Context / Vars Macros

(defun egaf-component (name fn &rest args)
  "Create a stateful component node for NAME backed by render function FN."
  (let* ((split (egaf--split-props-and-children args))
         (props (car split))
         (children (egaf--flatten-children (cdr split)))
         (key (or (plist-get props :key) (plist-get props :id))))
    (egaf--node-make :type 'component
                     :key key
                     :id (plist-get props :id)
                     :props (list :comp-name name :comp-fn fn :comp-props props)
                     :children children)))

(defmacro egaf-defcomponent (name params &rest body)
  "Define a stateful, keyed, reusable EGAF component constructor NAME.
PARAMS is a `cl-defun'-style argument list receiving component props, with
optional `:children' bound automatically.  Inside BODY, use `egaf-slot',
`egaf-use-signal', `egaf-use-state', `egaf-use-style', `egaf-use-vars',
`egaf-use-context', `egaf-use-subscribe', `egaf-use-timer',
`egaf-use-process', `egaf-use-buffer', `egaf-use-effect', and
`egaf-use-unmount'."
  (declare (indent 2) (doc-string 3))
  (let* ((doc (and (stringp (car body)) (cdr body) (pop body)))
         (impl-sym (intern (format "%s--egaf-render" name)))
         (has-allow (memq '&allow-other-keys params))
         (has-key (memq '&key params))
         (has-rest (memq '&rest params))
         (impl-params (cond
                       (has-allow params)
                       (has-key (append params '(&allow-other-keys)))
                       (has-rest params)
                       ((null params) '(&rest _))
                       (t params))))
    `(progn
       (cl-defun ,impl-sym ,impl-params
         (cl-flet (($ (key &optional fallback) (list '$ key fallback)))
           (ignore #'$)
           ,@body))
       (defun ,name (&rest args)
         ,(or doc (format "Instantiate stateful EGAF component `%s'." name))
         (let* ((split (egaf--split-props-and-children args))
                (props (car split))
                (children (egaf--flatten-children (cdr split)))
                (key (or (plist-get props :key) (plist-get props :id))))
           (egaf--node-make
            :type 'component
            :key key
            :id (plist-get props :id)
            :props (list :comp-name ',name
                         :comp-fn (lambda (p ch)
                                    (apply #',impl-sym
                                           (if (plist-member p :children)
                                               p
                                             (if ch (append p (list :children ch)) p))))
                         :comp-props props)
            :children children))))))

(defun egaf--context-extend (base-ctx ext)
  "Extend BASE-CTX with EXT, resolving scoped `:style' and merging `:vars'."
  (let ((next (egaf--merge-plists base-ctx ext)))
    (when (or (plist-member ext :style)
              (plist-member ext :palette)
              (plist-member ext :aesthetic)
              (plist-member ext :style-overrides))
      (let* ((raw-st (plist-get ext :style))
             (pal (or (plist-get ext :palette) (plist-get next :palette)))
             (aes (or (and (symbolp raw-st) raw-st)
                      (plist-get ext :aesthetic)
                      (plist-get next :aesthetic)))
             (ov (plist-get ext :style-overrides))
             (resolved (if (and (listp raw-st) (plist-get raw-st :bg))
                           (if ov (egaf--merge-plists raw-st ov) raw-st)
                         (egaf-style-resolve pal aes ov))))
        (setq next (plist-put next :style resolved))
        (setq next (plist-put next :palette (plist-get resolved :palette)))
        (setq next (plist-put next :aesthetic (plist-get resolved :aesthetic)))))
    (when (plist-member ext :vars)
      (setq next (plist-put next :vars
                            (egaf--merge-plists (plist-get base-ctx :vars)
                                                (plist-get ext :vars)))))
    next))

(defmacro egaf-provide (context-plist &rest body)
  "Provide scoped CONTEXT-PLIST (`:style', `:palette', `:vars') to BODY."
  (declare (indent 1))
  (let ((ctx-sym (make-symbol "ctx")))
    `(cl-flet (($ (key &optional fallback) (list '$ key fallback)))
       (ignore #'$)
       (let* ((,ctx-sym ,context-plist)
              (egaf--current-context (egaf--context-extend egaf--current-context ,ctx-sym)))
         (egaf--make-provide-node ,ctx-sym (list ,@body))))))

(defmacro egaf-vars (vars-plist &rest body)
  "Provide scoped design variables VARS-PLIST (`($ :key)') to BODY."
  (declare (indent 1))
  `(egaf-provide (list :vars ,vars-plist) ,@body))

;;;; Instance Tree Reconciliation, Style Expansion & Lifecycle Teardown

(defun egaf--context-same-p (old-ctx new-ctx check-viewport)
  "Return non-nil when OLD-CTX and NEW-CTX match.
When CHECK-VIEWPORT is nil, `:vw' and `:vh' changes are ignored so components
and static subtrees that do not read viewport dimensions remain O(1) cached
across window resizes."
  (cond
   ((eq old-ctx new-ctx) t)
   (check-viewport (equal old-ctx new-ctx))
   (t
    (let ((same t)
          (p old-ctx))
      (while (and same p)
        (let ((k (car p))
              (v (cadr p)))
          (unless (memq k '(:vw :vh))
            (setq same (and (plist-member new-ctx k)
                            (equal v (plist-get new-ctx k))))))
        (setq p (cddr p)))
      (when same
        (setq p new-ctx)
        (while (and same p)
          (let ((k (car p)))
            (unless (memq k '(:vw :vh))
              (setq same (plist-member old-ctx k))))
          (setq p (cddr p))))
      same))))

(defun egaf--props-same-p (old-props new-props)
  "Return non-nil when component props OLD-PROPS and NEW-PROPS are unchanged.
Fast-paths pointer identity, honors explicit `:deps' memo keys, and compares
functions by identity so closures capturing app state never trigger deep walks."
  (cond
   ((eq old-props new-props) t)
   ((or (plist-member old-props :deps) (plist-member new-props :deps))
    (and (plist-member old-props :deps)
         (plist-member new-props :deps)
         (equal (plist-get old-props :deps) (plist-get new-props :deps))))
   (t
    (let ((a old-props)
          (b new-props)
          (same t))
      (while (and same a b)
        (let ((ka (car a)) (kb (car b))
              (va (cadr a)) (vb (cadr b)))
          (setq same (and (eq ka kb)
                          (if (or (functionp va) (functionp vb))
                              (eq va vb)
                            (equal va vb)))
                a (cddr a)
                b (cddr b))))
      (and same (null a) (null b))))))

(defun egaf--instance-dispose-signals (inst)
  "Release reactive dependencies owned by component instance INST."
  (when-let* ((eff (egaf-instance-render-effect inst)))
    (egaf-reactive-effect-stop eff t)
    (setf (egaf-instance-render-effect inst) nil))
  (dolist (disp (egaf-instance-sig-disposers inst))
    (ignore-errors (funcall disp)))
  (setf (egaf-instance-sig-disposers inst) nil))

(defun egaf--instance-unmount (inst)
  "Cleanly unmount INST: dispose scope, signals, effects, hooks, timers & procs."
  (egaf--instance-dispose-signals inst)
  (when-let* ((sc (egaf-instance-scope inst)))
    (ignore-errors (egaf-scope-stop sc))
    (setf (egaf-instance-scope inst) nil))
  (clrhash (egaf-instance-memos inst))
  (maphash (lambda (_slot pair)
             (when (functionp (cdr pair))
               (ignore-errors (funcall (cdr pair)))))
           (egaf-instance-effects inst))
  (clrhash (egaf-instance-effects inst))
  (maphash (lambda (_slot pair)
             (ignore-errors (remove-hook (car pair) (cdr pair))))
           (egaf-instance-hook-subs inst))
  (clrhash (egaf-instance-hook-subs inst))
  (maphash (lambda (_slot tm)
             (when tm (ignore-errors (cancel-timer tm))))
           (egaf-instance-timers inst))
  (clrhash (egaf-instance-timers inst))
  (maphash (lambda (_slot proc)
             (when (and proc (process-live-p proc))
               (ignore-errors (delete-process proc))))
           (egaf-instance-processes inst))
  (clrhash (egaf-instance-processes inst))
  (dolist (pair (egaf-instance-unmount-fns inst))
    (when (functionp (cdr pair))
      (ignore-errors (funcall (cdr pair)))))
  (setf (egaf-instance-unmount-fns inst) nil
        (egaf-instance-raw-tree inst) nil
        (egaf-instance-cached-tree inst) nil))

(defun egaf--unmount-all-instances (inst-table)
  "Unmount and clear every component instance in INST-TABLE."
  (when (hash-table-p inst-table)
    (let ((all nil))
      (maphash (lambda (_k inst) (push inst all)) inst-table)
      (clrhash inst-table)
      (dolist (inst all)
        (egaf--instance-unmount inst)))))

(defun egaf--mark-cached-subtree-live (inst-table inst visited)
  "Mark INST and all cached descendant component keys in VISITED."
  (puthash (egaf-instance-path-key inst) t visited)
  (dolist (ck (egaf-instance-child-keys inst))
    (when-let* ((child (gethash ck inst-table)))
      (egaf--mark-cached-subtree-live inst-table child visited))))

(defun egaf--subtree-has-dirty-child-p (inst-table inst)
  "Return non-nil when any cached descendant component of INST is dirty."
  (cl-some (lambda (ck)
             (when-let* ((child (gethash ck inst-table)))
               (or (egaf-instance-dirty child)
                   (egaf--subtree-has-dirty-child-p inst-table child))))
           (egaf-instance-child-keys inst)))

(defvar egaf--reconcile-static-cache (make-hash-table :test #'eq :weakness 'key)
  "Weak cache `RAW-NODE -> (CTX . CONCRETE-NODE)' for component-free subtrees.")

(defvar egaf--subtree-comp-cache (make-hash-table :test #'eq :weakness 'key)
  "Weak cache `RAW-NODE -> BOOL' indicating whether subtree has components.")

(defun egaf--subtree-has-component-p (node)
  "Return non-nil when NODE or any descendant is a `component' or `provide'."
  (when node
    (let ((hit (gethash node egaf--subtree-comp-cache 'miss)))
      (if (not (eq hit 'miss))
          hit
        (let ((res (or (memq (egaf-node-type node) '(component provide))
                       (cl-some #'egaf--subtree-has-component-p
                                (egaf-node-children node)))))
          (puthash node res egaf--subtree-comp-cache)
          res)))))

(defun egaf--reconcile-node (node path-key context app inst-table visited on-dirty)
  "Expand `provide', `component', `:class', and `($ :var)' in NODE under CONTEXT."
  (when node
    (pcase (egaf-node-type node)
      ('provide
       (let* ((next-ctx (egaf--context-extend context (plist-get (egaf-node-props node) :context)))
              (egaf--current-context next-ctx)
              (chs (cl-loop for idx from 0
                            for ch in (egaf-node-children node)
                            for ckey = (format "%s/p%d" path-key idx)
                            for res = (egaf--reconcile-node ch ckey next-ctx app inst-table visited on-dirty)
                            when res collect res)))
         (if (= (length chs) 1)
             (car chs)
           (egaf--node-make :type 'box :key (format "%s:prov" path-key)
                            :props '(:direction column)
                            :children chs))))
      ('component
       (let* ((pl (egaf-node-props node))
              (cname (plist-get pl :comp-name))
              (cfn (plist-get pl :comp-fn))
              (cprops (plist-get pl :comp-props))
              (cchildren (egaf-node-children node))
              (base-ckey (if (egaf-node-key node)
                             (format "%s/%s:%s" path-key cname (egaf-node-key node))
                           (format "%s/%s" path-key cname)))
              (ckey (if (not (gethash base-ckey visited))
                        base-ckey
                      (let ((n 2) (cand nil))
                        (while (gethash (setq cand (format "%s~%d" base-ckey n)) visited)
                          (cl-incf n))
                        cand)))
              (inst (gethash ckey inst-table)))
         (when (and inst (not (eq (egaf-instance-comp-name inst) cname)))
           (egaf--instance-unmount inst)
           (remhash ckey inst-table)
           (setq inst nil))
         (unless inst
           (setq inst (egaf--instance-make
                       :path-key ckey
                       :comp-name cname
                       :comp-fn cfn
                       :dirty t
                       :notify-fn on-dirty))
           (puthash ckey inst inst-table))
         (puthash ckey t visited)
         (let ((self-clean (and (not (egaf-instance-dirty inst))
                                (egaf-instance-cached-tree inst)
                                (egaf--props-same-p (egaf-instance-props inst) cprops)
                                (equal (egaf-instance-children inst) cchildren)
                                (egaf--context-same-p
                                 (egaf-instance-context inst) context
                                 (egaf-instance-uses-viewport inst)))))
           (if (and self-clean
                    (not (egaf--subtree-has-dirty-child-p inst-table inst)))
               (progn
                 (when (egaf-instance-uses-viewport inst)
                   (setq egaf--tracking-viewport-read t))
                 (when egaf--bench-sink
                   (aset egaf--bench-sink 9 (1+ (aref egaf--bench-sink 9))))
                 (egaf--mark-cached-subtree-live inst-table inst visited)
                 (egaf-instance-cached-tree inst))
             (let ((saved-vp egaf--tracking-viewport-read)
                   (inst-vp (and self-clean (egaf-instance-uses-viewport inst))))
               (unwind-protect
                   (progn
                     (setq egaf--tracking-viewport-read inst-vp)
                     (let* ((this-inst inst)
                            (sub-visited (make-hash-table :test #'equal))
                            (egaf--current-context context)
                            (egaf--current-app app)
                            (styled-raw
                             (if (and self-clean (egaf-node-p (egaf-instance-raw-tree inst)))
                                 (egaf-instance-raw-tree inst)
                               (setf (egaf-instance-props inst) cprops
                                     (egaf-instance-children inst) cchildren
                                     (egaf-instance-context inst) context)
                               (let* ((sc (or (egaf-instance-scope inst)
                                              (setf (egaf-instance-scope inst)
                                                    (egaf-effect-scope :detached t))))
                                      (reff (or (egaf-instance-render-effect inst)
                                                (setf (egaf-instance-render-effect inst)
                                                      (egaf-reactive-effect-create
                                                       (lambda ()
                                                         (setf (egaf-instance-dirty this-inst) t)
                                                         (when (functionp (egaf-instance-notify-fn this-inst))
                                                           (funcall (egaf-instance-notify-fn this-inst) this-inst)))
                                                       :phase 1
                                                       :scope nil))))
                                      (egaf--current-instance inst)
                                      (raw (progn
                                             (ignore sc)
                                             (setf (egaf-effect-state reff) 0)
                                             (egaf--with-observer reff
                                               (funcall cfn cprops cchildren))))
                                      (casc (if-let* ((sheet (or (plist-get cprops :styles)
                                                                 (plist-get context :styles))))
                                                (and (egaf-node-p raw)
                                                     (egaf-css-cascade-tree
                                                      raw sheet (plist-get context :css-vars)))
                                              raw)))
                                 (when egaf--bench-sink
                                   (aset egaf--bench-sink 8 (1+ (aref egaf--bench-sink 8))))
                                 (cl-incf (egaf-instance-render-count inst))
                                 (setf (egaf-instance-dirty inst) nil
                                       (egaf-instance-raw-tree inst) casc)
                                 casc)))
                            (expanded (and (egaf-node-p styled-raw)
                                           (egaf--reconcile-node styled-raw ckey context app
                                                                 inst-table sub-visited on-dirty)))
                            (child-keys nil))
                       (maphash (lambda (k _v)
                                  (puthash k t visited)
                                  (push k child-keys))
                                sub-visited)
                       (setq inst-vp egaf--tracking-viewport-read)
                       (setf (egaf-instance-uses-viewport inst) inst-vp
                             (egaf-instance-child-keys inst) child-keys
                             (egaf-instance-cached-tree inst) expanded)
                       expanded))
                 (setq egaf--tracking-viewport-read (or saved-vp inst-vp))))))))
      (_
       (let* ((static-p (not (egaf--subtree-has-component-p node)))
              (sc-hit (and static-p (gethash node egaf--reconcile-static-cache))))
         (if (and sc-hit (egaf--context-same-p (car sc-hit) context (cadr sc-hit)))
             (progn
               (when (cadr sc-hit)
                 (setq egaf--tracking-viewport-read t))
               (when egaf--bench-sink
                 (aset egaf--bench-sink 10 (1+ (aref egaf--bench-sink 10))))
               (cddr sc-hit))
           (let ((saved-vp egaf--tracking-viewport-read)
                 (sub-vp nil))
             (unwind-protect
                 (progn
                   (when static-p
                     (setq egaf--tracking-viewport-read nil))
                   (let* ((raw-pl (egaf-node-props node))
                          (node-vars (plist-get raw-pl :vars))
                          (eff-ctx (if node-vars
                                       (egaf--context-extend context (list :vars node-vars))
                                     context))
                          (vars (egaf--effective-vars eff-ctx))
                          (vw (plist-get eff-ctx :vw))
                          (exp-pl (egaf-expand-node-style raw-pl vars vw))
                          (st (plist-get eff-ctx :style))
                          (ntype (egaf-node-type node)))
                     ;; Inherit scoped `:color' and `:font' onto typography & editable nodes.
                     (when (and st (memq ntype '(text rich-text editable)))
                       (let ((need-col (null (plist-get exp-pl :color)))
                             (need-fnt (null (plist-get exp-pl :font)))
                             (scoped-font (if (egaf-style-get st :mono-all)
                                              (egaf-style-get st :font-mono)
                                            (egaf-style-get st :font-sans))))
                         (when (or need-col (and need-fnt scoped-font))
                           (setq exp-pl (copy-sequence exp-pl))
                           (when need-col
                             (setq exp-pl (plist-put exp-pl :color (egaf-style-get st :text))))
                           (when (and need-fnt scoped-font)
                             (setq exp-pl (plist-put exp-pl :font scoped-font))))))
                     ;; Re-infer container type if `:class' set `:display 'grid' or `:overflow 'scroll'!
                     (let* ((eff-type (if (eq ntype 'box)
                                          (egaf--infer-box-type 'box exp-pl)
                                        ntype))
                            (children (egaf-node-children node))
                            (res-node
                             (if (null children)
                                 (if (and (eq exp-pl raw-pl) (eq eff-type ntype))
                                     node
                                   (egaf--node-make :type eff-type
                                                    :key (egaf-node-key node)
                                                    :id (egaf-node-id node)
                                                    :props exp-pl
                                                    :children nil))
                               (let* ((egaf--current-context eff-ctx)
                                      (ch-changed nil)
                                      (new-ch (cl-loop for idx from 0
                                                       for ch in children
                                                       for ckey = (if (egaf-node-key ch)
                                                                      (format "%s/%s" path-key (egaf-node-key ch))
                                                                    (format "%s/#%d" path-key idx))
                                                       for res = (egaf--reconcile-node
                                                                  ch ckey eff-ctx app
                                                                  inst-table visited on-dirty)
                                                       do (unless (eq res ch) (setq ch-changed t))
                                                       when res collect res)))
                                 (if (and (eq exp-pl raw-pl) (eq eff-type ntype)
                                          (not ch-changed) (= (length new-ch) (length children)))
                                     node
                                   (egaf--node-make :type eff-type
                                                    :key (egaf-node-key node)
                                                    :id (egaf-node-id node)
                                                    :props exp-pl
                                                    :children new-ch))))))
                       (when static-p
                         (setq sub-vp egaf--tracking-viewport-read)
                         (puthash node (cons context (cons sub-vp res-node))
                                  egaf--reconcile-static-cache))
                       res-node)))
               (when static-p
                 (setq egaf--tracking-viewport-read (or saved-vp sub-vp)))))))))))

(defun egaf--reconcile-root (raw-tree root-context app inst-table on-dirty)
  "Reconcile RAW-TREE against INST-TABLE and unmount any removed components."
  (let* ((t0 (and egaf--bench-sink (float-time)))
         (visited (make-hash-table :test #'equal))
         (concrete (egaf--reconcile-node raw-tree "root" root-context app
                                         inst-table visited on-dirty))
         (stale nil))
    (maphash (lambda (k inst)
               (unless (gethash k visited)
                 (push (cons k inst) stale)))
             inst-table)
    (dolist (pair stale)
      (remhash (car pair) inst-table)
      (egaf--instance-unmount (cdr pair)))
    (when t0
      (aset egaf--bench-sink 1
            (+ (aref egaf--bench-sink 1) (* 1000.0 (- (float-time) t0)))))
    concrete))

(defun egaf--expand-node-for-viewport (node path-key context app inst-table visited &optional peer-comp-cache)
  "Expand NODE for a secondary viewport without mutating primary INST-TABLE."
  (when node
    (pcase (egaf-node-type node)
      ('provide
       (let* ((next-ctx (egaf--context-extend context (plist-get (egaf-node-props node) :context)))
              (egaf--current-context next-ctx)
              (chs (cl-loop for idx from 0
                            for ch in (egaf-node-children node)
                            for ckey = (format "%s/p%d" path-key idx)
                            for res = (egaf--expand-node-for-viewport
                                       ch ckey next-ctx app inst-table visited peer-comp-cache)
                            when res collect res)))
         (if (= (length chs) 1)
             (car chs)
           (egaf--node-make :type 'box :key (format "%s:prov" path-key)
                            :props '(:direction column)
                            :children chs))))
      ('component
       (let* ((pl (egaf-node-props node))
              (cname (plist-get pl :comp-name))
              (cfn (plist-get pl :comp-fn))
              (cprops (plist-get pl :comp-props))
              (cchildren (egaf-node-children node))
              (base-ckey (if (egaf-node-key node)
                             (format "%s/%s:%s" path-key cname (egaf-node-key node))
                           (format "%s/%s" path-key cname)))
              (ckey (if (not (gethash base-ckey visited))
                        base-ckey
                      (let ((n 2) (cand nil))
                        (while (gethash (setq cand (format "%s~%d" base-ckey n)) visited)
                          (cl-incf n))
                        cand)))
              (existing (gethash ckey inst-table))
              (valid-existing (and existing (eq (egaf-instance-comp-name existing) cname)))
              (clean-existing (and valid-existing
                                   (not (egaf-instance-dirty existing))
                                   (not (egaf--subtree-has-dirty-child-p inst-table existing))))
              (peer-hit (and peer-comp-cache clean-existing (gethash ckey peer-comp-cache)))
              (inst (if valid-existing
                        existing
                      (egaf--instance-make
                       :path-key ckey
                       :comp-name cname
                       :comp-fn cfn
                       :props cprops
                       :children cchildren
                       :context context))))
         (puthash ckey t visited)
         (cond
          ((and clean-existing
                (egaf-instance-cached-tree existing)
                (not (egaf-instance-uses-viewport existing))
                (egaf--props-same-p (egaf-instance-props existing) cprops)
                (equal (egaf-instance-children existing) cchildren)
                (egaf--context-same-p (egaf-instance-context existing) context nil))
           (egaf--mark-cached-subtree-live inst-table existing visited)
           (egaf-instance-cached-tree existing))
          ((and (vectorp peer-hit)
                (eq (aref peer-hit 0) existing)
                (= (aref peer-hit 1) (egaf-instance-render-count existing))
                (egaf--props-same-p (aref peer-hit 2) cprops)
                (equal (aref peer-hit 3) cchildren)
                (egaf--context-same-p (aref peer-hit 4) context t))
           (egaf--mark-cached-subtree-live inst-table existing visited)
           (aref peer-hit 5))
          (t
           (let* ((egaf--current-context context)
                  (egaf--current-app app)
                  (egaf--current-instance inst)
                  (raw (funcall cfn cprops cchildren))
                  (casc (if-let* ((sheet (or (plist-get cprops :styles)
                                             (plist-get context :styles))))
                            (and (egaf-node-p raw)
                                 (egaf-css-cascade-tree
                                  raw sheet (plist-get context :css-vars)))
                          raw))
                  (expanded (and (egaf-node-p casc)
                                 (egaf--expand-node-for-viewport
                                  casc ckey context app inst-table visited peer-comp-cache))))
             (when (and peer-comp-cache clean-existing expanded)
               (puthash ckey
                        (vector existing
                                (egaf-instance-render-count existing)
                                cprops cchildren context expanded)
                        peer-comp-cache))
             expanded)))))
      (_
       (let* ((static-p (not (egaf--subtree-has-component-p node)))
              (sc-hit (and static-p (gethash node egaf--reconcile-static-cache))))
         (if (and sc-hit (egaf--context-same-p (car sc-hit) context (cadr sc-hit)))
             (progn
               (when (cadr sc-hit)
                 (setq egaf--tracking-viewport-read t))
               (cddr sc-hit))
           (let ((saved-vp egaf--tracking-viewport-read)
                 (sub-vp nil))
             (unwind-protect
                 (progn
                   (when static-p
                     (setq egaf--tracking-viewport-read nil))
                   (let* ((raw-pl (egaf-node-props node))
                          (node-vars (plist-get raw-pl :vars))
                          (eff-ctx (if node-vars
                                       (egaf--context-extend context (list :vars node-vars))
                                     context))
                          (vars (egaf--effective-vars eff-ctx))
                          (vw (plist-get eff-ctx :vw))
                          (exp-pl (egaf-expand-node-style raw-pl vars vw))
                          (st (plist-get eff-ctx :style))
                          (ntype (egaf-node-type node)))
                     (when (and st (memq ntype '(text rich-text editable)))
                       (let ((need-col (null (plist-get exp-pl :color)))
                             (need-fnt (null (plist-get exp-pl :font)))
                             (scoped-font (if (egaf-style-get st :mono-all)
                                              (egaf-style-get st :font-mono)
                                            (egaf-style-get st :font-sans))))
                         (when (or need-col (and need-fnt scoped-font))
                           (setq exp-pl (copy-sequence exp-pl))
                           (when need-col
                             (setq exp-pl (plist-put exp-pl :color (egaf-style-get st :text))))
                           (when (and need-fnt scoped-font)
                             (setq exp-pl (plist-put exp-pl :font scoped-font))))))
                     (let* ((eff-type (if (eq ntype 'box)
                                          (egaf--infer-box-type 'box exp-pl)
                                        ntype))
                            (children (egaf-node-children node))
                            (res-node
                             (if (null children)
                                 (if (and (eq exp-pl raw-pl) (eq eff-type ntype))
                                     node
                                   (egaf--node-make :type eff-type
                                                    :key (egaf-node-key node)
                                                    :id (egaf-node-id node)
                                                    :props exp-pl
                                                    :children nil))
                               (let* ((egaf--current-context eff-ctx)
                                      (ch-changed nil)
                                      (new-ch (cl-loop for idx from 0
                                                       for ch in children
                                                       for ckey = (if (egaf-node-key ch)
                                                                      (format "%s/%s" path-key (egaf-node-key ch))
                                                                    (format "%s/#%d" path-key idx))
                                                       for res = (egaf--expand-node-for-viewport
                                                                  ch ckey eff-ctx app
                                                                  inst-table visited peer-comp-cache)
                                                       do (unless (eq res ch) (setq ch-changed t))
                                                       when res collect res)))
                                 (if (and (eq exp-pl raw-pl) (eq eff-type ntype)
                                          (not ch-changed) (= (length new-ch) (length children)))
                                     node
                                   (egaf--node-make :type eff-type
                                                    :key (egaf-node-key node)
                                                    :id (egaf-node-id node)
                                                    :props exp-pl
                                                    :children new-ch))))))
                       (when static-p
                         (setq sub-vp egaf--tracking-viewport-read)
                         (puthash node (cons context (cons sub-vp res-node))
                                  egaf--reconcile-static-cache))
                       res-node)))
               (when static-p
                 (setq egaf--tracking-viewport-read (or saved-vp sub-vp)))))))))))

(defun egaf--expand-for-viewport (raw-tree root-context app inst-table &optional peer-comp-cache)
  "Expand RAW-TREE for a secondary viewport read-only against INST-TABLE."
  (let ((egaf--secondary-viewport-render-p t)
        (visited (make-hash-table :test #'equal)))
    (egaf-untracked
      (egaf--expand-node-for-viewport
       raw-tree "root" root-context app inst-table visited peer-comp-cache))))

(provide 'egaf-component)
;;; egaf-component.el ends here
