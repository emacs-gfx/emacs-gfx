;;; egaf-signal.el --- Fine-grained reactive refs, computeds, watchers & scopes -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; EGAF has one reactive graph.  Refs hold values, computeds cache derived
;; values lazily, and effects re-run when what they read changes.  A write
;; colors its direct observers dirty and their transitive observers "check";
;; queued effects then pull dirty computeds in dependency order, so an effect
;; whose computed inputs compare unchanged is skipped and no effect observes
;; a half-updated graph.
;;
;; Effects run in three phases: pre (watchers), render (Runtime bindings) and
;; post (post-flush watchers).  The outermost batch, or a write outside any
;; batch, drains the queues; between the render and post phases the drain
;; calls `egaf--drain-commit-function' so Runtimes write their buffers once.
;; Errors from individual effects are collected and the first is re-signaled
;; after the drain completes.
;;
;; Dependency lists are per observer.  Each source keeps a list of observers;
;; dropping a dependency removes the observer from short lists immediately and
;; lazily from long ones, so disposing many observers of one shared source is
;; amortized linear.

;;; Code:

(require 'cl-lib)
(require 'gv)

(define-error 'egaf-reactive-error "Invalid EGAF reactive operation")
(define-error 'egaf-render-side-effect-error
  "EGAF render must be side-effect free"
  'egaf-reactive-error)

;;;; Graph records

(cl-defstruct (egaf--source (:constructor nil) (:copier nil))
  "Common reactive source state."
  value test (version 0) subs (nsubs 0) (dead 0) (mark 0) name)

(cl-defstruct (egaf-ref (:include egaf--source)
                        (:constructor egaf--ref-create)
                        (:copier nil))
  "A writable shallow reactive cell.")

(cl-defstruct (egaf-computed (:include egaf--source)
                             (:constructor egaf--computed-create)
                             (:copier nil))
  "A lazy cached reactive value."
  getter deps (state 2) evaluated evaluating (active t))

(cl-defstruct (egaf-effect (:constructor egaf--effect-create) (:copier nil))
  "A dependency-tracked computation."
  fn deps (state 0) (phase 0) (id 0) home (active t) running on-stop
  owner data name)

(cl-defstruct (egaf-effect-scope (:constructor egaf--effect-scope-create)
                                 (:copier nil))
  "A tree of effects and cleanups with one disposal boundary."
  parent effects children cleanups name (active-p t))

;;;; Dynamic state

(defvar egaf--observer nil
  "The computed or effect collecting dependencies, or nil.")

(defvar egaf--observed nil
  "Sources read by `egaf--observer' during its current run.")

(defvar egaf--observe-stamp 0
  "Mark identifying the current tracking run.")

(defvar egaf--stamp 0
  "Monotonic mark counter for tracking and dependency diffs.")

(defvar egaf--effect-counter 0
  "Monotonic effect id; earlier effects run first within a phase.")

(defvar egaf--tracking-enabled-p t
  "Whether reactive reads may collect dependencies.")

(defvar egaf--active-scope nil
  "The Scope that owns newly created effects and cleanups.")

(defvar egaf--render-phase-p nil
  "Whether the current call is producing a View tree.")

(defvar egaf--batch-depth 0
  "Nesting depth of active batches.")

(defvar egaf--draining nil
  "Non-nil while queued effects are being drained.")

(defvar egaf--queues (vector nil nil nil)
  "Pending effects for the pre, render and post phases.")

(defvar egaf--ticks nil
  "Functions queued by `egaf-next-tick', most recent first.")

(defvar egaf--drain-commit-function nil
  "Function called when the pre and render queues are empty.
It returns non-nil when it did work, which restarts the drain loop.")

(defvar egaf--drain-around-function nil
  "Function called with the zero-argument drain loop, or nil.
The Runtime wraps a drain in one Ebox batch so it flushes once.")

(defvar egaf--effect-error-function nil
  "Function called with an effect and condition that escaped the effect.
It returns non-nil when it took ownership of the condition.")

(defvar egaf--drain-errors nil
  "Conditions collected by the current drain.")

(defvar egaf--drain-failed nil
  "Non-nil when a pre or render effect failed since the last drain commit.
The commit function reads and clears it to discard that work.")

(defvar egaf--bench-sink nil
  "Active 20-slot `egaf-bench' accumulator vector, or nil for zero overhead.")

(defvar egaf--bench-in-dom nil
  "Non-nil while timing an outer `egaf-dom' phase in `egaf-bench'.")

(defvar egaf--run-log nil
  "When non-nil, a cons whose car collects every effect that runs.")

(defun egaf--assert-not-rendering (operation)
  "Reject detectable side-effect OPERATION during pure render."
  (when egaf--render-phase-p
    (signal 'egaf-render-side-effect-error (list operation))))

(defun egaf--reactive-same-p (left right)
  "Return non-nil when LEFT and RIGHT are reactively unchanged.
Conses, vectors, records, hash tables, functions and editor handles compare
by identity; other values use `equal'."
  (if (or (consp left) (vectorp left) (recordp left) (hash-table-p left)
          (functionp left) (bufferp left) (markerp left) (windowp left)
          (framep left) (overlayp left) (processp left))
      (eq left right)
    (equal left right)))

;;;; Subscriptions

(defsubst egaf--track (source)
  "Record SOURCE as read by the current observer."
  (when (and egaf--observer egaf--tracking-enabled-p
             (not (eq (egaf--source-mark source) egaf--observe-stamp)))
    (setf (egaf--source-mark source) egaf--observe-stamp)
    (push source egaf--observed)))

(defun egaf--node-deps (node)
  "Return observer NODE's dependency list."
  (if (egaf-effect-p node) (egaf-effect-deps node) (egaf-computed-deps node)))

(defun egaf--node-live-p (node source)
  "Return non-nil when NODE still observes SOURCE."
  (if (egaf-effect-p node)
      (and (egaf-effect-active node) (memq source (egaf-effect-deps node)))
    (and (egaf-computed-active node) (memq source (egaf-computed-deps node)))))

(defun egaf--prune (source)
  "Drop SOURCE's observers that no longer depend on it."
  (let* ((subs (egaf--source-subs source))
         (seen (make-hash-table :test #'eq :size (max 16 (egaf--source-nsubs source))))
         kept
         (count 0))
    (dolist (node subs)
      (when (and (egaf--node-live-p node source)
                 (not (gethash node seen)))
        (puthash node t seen)
        (push node kept)
        (setq count (1+ count))))
    (setf (egaf--source-subs source) (nreverse kept)
          (egaf--source-nsubs source) count
          (egaf--source-dead source) 0)))

(defun egaf--unsubscribe (source node)
  "Stop SOURCE from notifying NODE."
  (if (<= (egaf--source-nsubs source) 16)
      (let ((subs (delq node (egaf--source-subs source))))
        (setf (egaf--source-subs source) subs
              (egaf--source-nsubs source) (length subs)))
    (cl-incf (egaf--source-dead source))
    (when (> (* 2 (egaf--source-dead source)) (egaf--source-nsubs source))
      (egaf--prune source))))

(defun egaf--subscribe (source node)
  "Make SOURCE notify NODE."
  (push node (egaf--source-subs source))
  (cl-incf (egaf--source-nsubs source)))

(defun egaf--set-deps (node new failed)
  "Install NEW as NODE's dependencies.
When FAILED is non-nil the run did not complete: keep old dependencies too."
  (let ((old (egaf--node-deps node)))
    ;; Fast path: the same reads in the same order.
    (let ((a old) (b new))
      (while (and a b (eq (car a) (car b)))
        (setq a (cdr a) b (cdr b)))
      (unless (and (null a) (null b))
        (let ((stamp (cl-incf egaf--stamp)))
          (dolist (s new) (setf (egaf--source-mark s) stamp))
          (dolist (s old)
            (if (eq (egaf--source-mark s) stamp)
                (setf (egaf--source-mark s) 0)
              (if failed
                  (push s new)
                (egaf--unsubscribe s node))))
          (dolist (s new)
            (when (eq (egaf--source-mark s) stamp)
              (setf (egaf--source-mark s) 0)
              (egaf--subscribe s node))))
        (if (egaf-effect-p node)
            (setf (egaf-effect-deps node) new)
          (setf (egaf-computed-deps node) new))))))

(defun egaf--release-deps (node)
  "Unsubscribe NODE from all its dependencies."
  (dolist (s (egaf--node-deps node))
    (egaf--unsubscribe s node))
  (if (egaf-effect-p node)
      (setf (egaf-effect-deps node) nil)
    (setf (egaf-computed-deps node) nil)))

(defmacro egaf--with-observer (node &rest body)
  "Run BODY collecting reads as NODE's dependencies; return BODY's value."
  (declare (indent 1) (debug t))
  (let ((ok (make-symbol "ok")) (result (make-symbol "result")))
    `(let ((egaf--observer ,node)
           (egaf--observed nil)
           (egaf--observe-stamp (cl-incf egaf--stamp))
           (,ok nil) ,result)
       (unwind-protect
           (setq ,result (progn ,@body) ,ok t)
         (egaf--set-deps egaf--observer (nreverse egaf--observed) (not ,ok)))
       ,result)))

(defmacro egaf-untracked (&rest body)
  "Evaluate BODY without collecting reactive dependencies."
  (declare (indent 0) (debug t))
  `(let ((egaf--observer nil)) ,@body))

;;;; Notification

(defun egaf--enqueue (effect)
  "Queue EFFECT in its phase."
  (let ((phase (egaf-effect-phase effect)))
    (aset egaf--queues phase (cons effect (aref egaf--queues phase)))))

(defun egaf--stale (node state)
  "Raise observer NODE to STATE (1 check, 2 dirty) and propagate."
  (if (egaf-effect-p node)
      (let ((old (egaf-effect-state node)))
        (when (< old state)
          (setf (egaf-effect-state node) state)
          (when (and (= old 0) (not (egaf-effect-running node)))
            (egaf--enqueue node))))
    (let ((old (egaf-computed-state node)))
      (when (< old state)
        (setf (egaf-computed-state node) state)
        (when (= old 0)
          (egaf--notify node 1))))))

(defun egaf--notify (source state)
  "Raise SOURCE's observers to STATE."
  (if (= 0 (egaf--source-dead source))
      (dolist (node (egaf--source-subs source))
        (egaf--stale node state))
    (let ((dead 0))
      (dolist (node (egaf--source-subs source))
        (if (egaf--node-live-p node source)
            (egaf--stale node state)
          (setq dead (1+ dead))))
      (when (> (* 2 dead) (egaf--source-nsubs source))
        (egaf--prune source)))))

;;;; Computed values

(defun egaf--computed-refresh (computed)
  "Bring COMPUTED up to date with its dependencies."
  (when (= (egaf-computed-state computed) 1)
    (let ((deps (egaf-computed-deps computed)))
      (while (and deps (= (egaf-computed-state computed) 1))
        (let ((s (car deps)))
          (when (egaf-computed-p s) (egaf--computed-refresh s)))
        (setq deps (cdr deps))))
    (when (= (egaf-computed-state computed) 1)
      (setf (egaf-computed-state computed) 0)))
  (when (= (egaf-computed-state computed) 2)
    (when (egaf-computed-evaluating computed)
      (signal 'egaf-reactive-error
              (list "Recursive computed evaluation"
                    (or (egaf-computed-name computed) computed))))
    (setf (egaf-computed-evaluating computed) t)
    (unwind-protect
        (let* ((old (egaf-computed-value computed))
               (new (if (egaf-computed-active computed)
                        (egaf--with-observer computed
                          (funcall (egaf-computed-getter computed)))
                      (egaf-untracked (funcall (egaf-computed-getter computed)))))
               (changed (or (not (egaf-computed-evaluated computed))
                            (not (funcall (or (egaf-computed-test computed)
                                              #'egaf--reactive-same-p)
                                          old new)))))
          (setf (egaf-computed-value computed) new
                (egaf-computed-evaluated computed) t
                (egaf-computed-state computed)
                (if (egaf-computed-active computed) 0 2))
          (when changed
            (cl-incf (egaf-computed-version computed))
            (dolist (node (egaf-computed-subs computed))
              (when (egaf--node-live-p node computed)
                (egaf--stale node 2)))))
      (setf (egaf-computed-evaluating computed) nil))))

;;;; Effects

(defun egaf--effect-run (effect)
  "Run EFFECT now, tracking its dependencies; return its function's value."
  (setf (egaf-effect-state effect) 0
        (egaf-effect-running effect) t)
  (when egaf--run-log (push effect (car egaf--run-log)))
  ;; One unwind form both records the dependencies and ends the run.
  (let ((egaf--observer effect)
        (egaf--observed nil)
        (egaf--observe-stamp (cl-incf egaf--stamp))
        (ok nil) result)
    (unwind-protect
        (setq result (funcall (egaf-effect-fn effect)) ok t)
      (egaf--set-deps effect (nreverse egaf--observed) (not ok))
      (setf (egaf-effect-running effect) nil)
      ;; A dependency changed while the effect ran: run it again.
      (when (and (/= 0 (egaf-effect-state effect)) (egaf-effect-active effect))
        (egaf--enqueue effect)))
    result))

(defun egaf--effect-update (effect)
  "Run queued EFFECT if a dependency really changed."
  (when (and (egaf-effect-active effect) (= (egaf-effect-state effect) 1))
    (let ((deps (egaf-effect-deps effect)))
      (while (and deps (= (egaf-effect-state effect) 1))
        (let ((s (car deps)))
          (when (egaf-computed-p s) (egaf--computed-refresh s)))
        (setq deps (cdr deps))))
    (when (= (egaf-effect-state effect) 1)
      (setf (egaf-effect-state effect) 0)))
  (when (and (egaf-effect-active effect) (= (egaf-effect-state effect) 2))
    (egaf--effect-run effect)))

(cl-defun egaf-reactive-effect-create (function &key (phase 0) owner data name
                                                (scope egaf--active-scope))
  "Create an effect running FUNCTION and return it without running it.
PHASE is 0 (pre), 1 (render) or 2 (post).  OWNER and DATA are opaque values
for the caller.  SCOPE owns the effect; nil leaves disposal to the caller."
  (let ((effect (egaf--effect-create :fn function :phase phase :owner owner
                                     :data data :name name
                                     :id (cl-incf egaf--effect-counter)
                                     :home scope)))
    (when scope
      (unless (egaf-effect-scope-active-p scope)
        (signal 'egaf-reactive-error (list "Inactive Scope" scope)))
      (push effect (egaf-effect-scope-effects scope)))
    effect))

(defun egaf-reactive-effect-run (effect)
  "Run EFFECT now with dependency tracking and return its value."
  (egaf--effect-run effect))

(defun egaf-reactive-effect-stop (effect &optional keep-scope)
  "Dispose EFFECT; run its stop function.
When KEEP-SCOPE is nil, also remove EFFECT from its owning Scope."
  (when (egaf-effect-active effect)
    (setf (egaf-effect-active effect) nil)
    (egaf--release-deps effect)
    (let ((scope (egaf-effect-home effect)))
      (when (and scope (not keep-scope))
        (setf (egaf-effect-scope-effects scope)
              (delq effect (egaf-effect-scope-effects scope)))))
    (when-let* ((stop (egaf-effect-on-stop effect)))
      (funcall stop))))

;;;; Draining

(defun egaf--effect-before-p (a b)
  "Return non-nil when effect A was created before B."
  (< (egaf-effect-id a) (egaf-effect-id b)))

(defun egaf--run-phase (phase)
  "Run the effects queued in PHASE."
  (let ((batch (aref egaf--queues phase)))
    (aset egaf--queues phase nil)
    (when (cdr batch)
      (setq batch (sort batch #'egaf--effect-before-p)))
    (dolist (effect batch)
      (condition-case err
          (egaf--effect-update effect)
        ((error quit)
         (setf (egaf-effect-state effect) 0)
         ;; A failed dependency refresh never reached the run itself.
         (when egaf--run-log (push effect (car egaf--run-log)))
         (unless (and egaf--effect-error-function
                      (funcall egaf--effect-error-function effect err))
           (when (< phase 2) (setq egaf--drain-failed t))
           (push err egaf--drain-errors)))))))

(defun egaf--drain-loop ()
  "Run the queued phases and commits until nothing remains."
  (let ((queues egaf--queues))
    (while (cond ((aref queues 0) (egaf--run-phase 0) t)
                 ((aref queues 1) (egaf--run-phase 1) t)
                 ((and egaf--drain-commit-function
                       (condition-case err
                           (funcall egaf--drain-commit-function)
                         ((error quit) (push err egaf--drain-errors) t))))
                 ((aref queues 2) (egaf--run-phase 2) t)))))

(defun egaf--drain ()
  "Run queued effects until the graph is settled; re-signal the first error.
Functions queued by `egaf-next-tick' run afterwards."
  (unless egaf--draining
    (unwind-protect
        (let ((egaf--draining t)
              (egaf--drain-errors nil)
              (egaf--drain-failed nil))
          (if egaf--drain-around-function
              (funcall egaf--drain-around-function #'egaf--drain-loop)
            (egaf--drain-loop))
          (when egaf--drain-errors
            (let ((first (car (last egaf--drain-errors))))
              (signal (car first) (cdr first)))))
      (egaf--run-ticks))))

(defun egaf--run-ticks ()
  "Run queued `egaf-next-tick' functions in order; re-signal the first error.
Functions queued while these run join the same pass."
  (let (failure)
    (while egaf--ticks
      (let ((ticks (nreverse egaf--ticks)))
        (setq egaf--ticks nil)
        (dolist (fn ticks)
          (condition-case err
              (funcall fn)
            ((error quit) (unless failure (setq failure err)))))))
    (when failure
      (signal (car failure) (cdr failure)))))

(defun egaf--settle ()
  "Drain queued effects unless a batch or drain is active."
  (when (and (= egaf--batch-depth 0) (not egaf--draining))
    (egaf--drain)))

(defun egaf-call-with-batch (function)
  "Call zero-argument FUNCTION with deferred reactive notifications.
Return FUNCTION's result after queued effects and Runtime updates finish.
Nested calls join the outer batch.  Ref writes are immediately readable,
but their effects wait until the outermost call completes.

If FUNCTION signals after writing refs, queued work still runs before the
original condition is re-signaled.  Written refs are not rolled back.  An
effect or Runtime error signals when FUNCTION itself completed normally.
Use outside rendering on the main Emacs event loop."
  (egaf--assert-not-rendering 'batch)
  (unless (functionp function)
    (signal 'wrong-type-argument (list 'functionp function)))
  (let ((ok nil) result)
    (unwind-protect
        (let ((egaf--batch-depth (1+ egaf--batch-depth)))
          (setq result (funcall function) ok t))
      (when (and (= egaf--batch-depth 0) (not egaf--draining))
        (if ok
            (egaf--drain)
          (ignore-errors (egaf--drain)))))
    result))

(defvar egaf--active-remote-session nil
  "Active external remote session ID (e.g. `(web . CID)') during dispatch.")

(defun egaf-next-tick (function)
  "Call zero-argument FUNCTION once pending reactive work is published.
Inside a batch, an event callback or an effect, FUNCTION runs after the
outermost batch has drained and every mounted Runtime has written its
buffer, so new Hosts have positions and scroll ranges.  Outside one,
nothing is pending and FUNCTION runs immediately.  Return nil."
  (egaf--assert-not-rendering 'next-tick)
  (unless (functionp function)
    (signal 'wrong-type-argument (list 'functionp function)))
  (if (or (> egaf--batch-depth 0) egaf--draining)
      (let ((sess egaf--active-remote-session))
        (push (if sess
                  (lambda ()
                    (let ((egaf--active-remote-session sess))
                      (funcall function)))
                function)
              egaf--ticks))
    (funcall function))
  nil)

(defmacro egaf-batch (&rest body)
  "Evaluate BODY with deferred reactive notifications and return its result.
Nested batches join the outermost one.  See `egaf-call-with-batch'."
  (declare (indent 0) (debug t))
  `(egaf-call-with-batch (lambda () ,@body)))

;;;; Public sources

(cl-defun egaf-ref (initial-value &key test name)
  "Create a writable shallow reactive cell containing INITIAL-VALUE.

Lists, vectors, hash tables, records, functions and editor handles compare by
identity; other values use equal.  Replacing an object notifies dependents
even when its contents match.
TEST optionally compares old and new values.  NAME is used in diagnostics."
  (egaf--assert-not-rendering 'create-ref)
  (when (and test (not (functionp test)))
    (signal 'wrong-type-argument (list 'functionp test)))
  (egaf--ref-create :value initial-value :test test :name name))

(cl-defun egaf-computed (getter &key test name)
  "Create a lazy cached value computed by zero-argument GETTER.

TEST optionally compares old and new values; consumers of an unchanged
result do not re-run.  NAME optionally labels the computed value.  The
active Scope owns the computed: stopping it releases its dependencies.

A computed created during Component setup runs its getter in that
Component's environment on every later run, so Context, Runtime and
`egaf-viewport' reads inside it keep working after the first run."
  (egaf--assert-not-rendering 'create-computed)
  (unless (functionp getter)
    (signal 'wrong-type-argument (list 'functionp getter)))
  (when (and test (not (functionp test)))
    (signal 'wrong-type-argument (list 'functionp test)))
  (let ((computed (egaf--computed-create
                   :getter (egaf--effect-environment getter)
                   :test test :name name)))
    (when (and egaf--active-scope (egaf-effect-scope-active-p egaf--active-scope))
      (push computed (egaf-effect-scope-effects egaf--active-scope)))
    computed))

(defun egaf--computed-stop (computed)
  "Release COMPUTED's dependencies; later reads recompute untracked."
  (when (egaf-computed-active computed)
    (setf (egaf-computed-active computed) nil
          (egaf-computed-state computed) 2)
    (egaf--release-deps computed)))

(defun egaf-value (source)
  "Read reactive SOURCE and track the read in the current effect."
  (cond
   ((egaf-ref-p source)
    (egaf--track source)
    (egaf-ref-value source))
   ((egaf-computed-p source)
    (unless (= 0 (egaf-computed-state source))
      (egaf--computed-refresh source))
    (egaf--track source)
    (egaf-computed-value source))
   (t (signal 'wrong-type-argument (list 'egaf-reactive-source-p source)))))

(defun egaf--check-value-write (source)
  "Require writable SOURCE outside View rendering."
  (when egaf--render-phase-p
    (signal 'egaf-render-side-effect-error
            (list 'write (and (egaf-ref-p source) (egaf-ref-name source)))))
  (unless (egaf-ref-p source)
    (signal 'egaf-reactive-error
            (list "Reactive value is read-only"
                  (if (egaf-computed-p source) (egaf-computed-name source)
                    (type-of source))))))

(defun egaf--ref-install (ref value)
  "Store VALUE in REF and bump its version without notifying observers."
  (setf (egaf-ref-value ref) value)
  (cl-incf (egaf-ref-version ref)))

(defun egaf-set-value (source new-value)
  "Set writable reactive SOURCE to NEW-VALUE and return NEW-VALUE."
  (egaf--check-value-write source)
  (unless (funcall (or (egaf-ref-test source) #'egaf--reactive-same-p)
                   (egaf-ref-value source) new-value)
    (setf (egaf-ref-value source) new-value)
    (cl-incf (egaf-ref-version source))
    (when (egaf-ref-subs source)
      (egaf--notify source 2)
      (egaf--settle)))
  new-value)

(gv-define-setter egaf-value (new-value source)
  `(egaf-set-value ,source ,new-value))

(defun egaf-update-value (source function &rest arguments)
  "Replace SOURCE with FUNCTION applied to its current value and ARGUMENTS.
Return the replacement value.  SOURCE must be a writable ref; rendering
rejects the operation before FUNCTION runs.  FUNCTION runs once and must
return a replacement without mutating the old value or performing effects.
An error from FUNCTION leaves SOURCE unchanged."
  (egaf--check-value-write source)
  (unless (functionp function)
    (signal 'wrong-type-argument (list 'functionp function)))
  (egaf-set-value source (apply function (egaf-untracked (egaf-value source))
                                arguments)))

;;;; Watchers

(defun egaf--watch-getter (source)
  "Return a zero-argument getter for watch SOURCE."
  (cond
   ((or (egaf-ref-p source) (egaf-computed-p source))
    (lambda () (egaf-value source)))
   ((functionp source) source)
   (t (signal 'egaf-reactive-error
              (list "Watch source must be reactive or callable" source)))))

(defun egaf--flush-phase (flush)
  "Return the effect phase for watcher FLUSH."
  (pcase flush
    ((or 'pre 'sync 'nil) 0)
    ('post 2)
    (_ (signal 'egaf-reactive-error (list "Invalid watcher flush" flush)))))

(defvar egaf--effect-environment-function nil
  "Function wrapping a reactive callback in its creation environment.
The Runtime layer installs it.  `egaf-watch', `egaf-watch-effect' and
`egaf-computed' created during a Component setup or a Runtime operation call
it so later reactive runs keep that operation's Context, Runtime and
lifecycle phase.  It must name a function of its own: pointing at
`egaf--effect-environment' itself would make that wrapper call itself.")

(defun egaf--effect-environment (function)
  "Return FUNCTION wrapped in the environment current at its creation."
  (let ((wrap egaf--effect-environment-function))
    (if (or (null wrap) (eq wrap 'egaf--effect-environment))
        function
      (funcall wrap function))))

(cl-defun egaf-watch
    (source callback &key immediate (flush 'pre) test name)
  "Watch SOURCE and call CALLBACK with NEW and OLD values.

SOURCE is a ref, computed or zero-argument function.  IMMEDIATE calls
CALLBACK for the initial value.  FLUSH is `pre' (before Runtimes write their
buffers) or `post' (after).  TEST compares values; it defaults to the
source's test.  NAME labels diagnostics.  When CALLBACK returns a function,
it runs before the next callback and when the watcher stops.  Return a
zero-argument stop function.

A watcher created during Component setup runs its source getter and its
callback in that Component's environment on every later run, so Context and
Runtime reads inside either keep working after the first run.  A callable
SOURCE therefore reads the Component's own viewport instead of falling back
to the Runtime canvas."
  (egaf--assert-not-rendering 'watch)
  (unless (functionp callback)
    (signal 'wrong-type-argument (list 'functionp callback)))
  (let* ((callback (egaf--effect-environment callback))
         ;; The getter runs outside the Component's dynamic environment at
         ;; flush time, so a callable SOURCE would resolve `egaf-viewport'
         ;; against nothing and fall back to the canvas.  `egaf-computed'
         ;; already retains the environment; keep the two paths symmetric.
         (getter (egaf--effect-environment (egaf--watch-getter source)))
         (same-p (or test
                     (and (egaf--source-p source) (egaf--source-test source))
                     #'egaf--reactive-same-p))
         (initialized nil) old cleanup effect)
    (setq effect
          (egaf-reactive-effect-create
           (lambda ()
             (let ((new (funcall getter)))
               (egaf-untracked
                (if (and initialized (funcall same-p old new))
                    nil
                  (let ((previous old) (first (not initialized)))
                    (setq old new initialized t)
                    (when (or immediate (not first))
                      (when cleanup
                        (let ((f cleanup)) (setq cleanup nil) (funcall f)))
                      (let ((result (funcall callback new previous)))
                        (when (functionp result) (setq cleanup result)))))))))
           :phase (egaf--flush-phase flush)
           :name (or name 'watch)))
    (setf (egaf-effect-on-stop effect)
          (lambda () (when cleanup (let ((f cleanup)) (setq cleanup nil) (funcall f)))))
    (egaf--effect-run effect)
    (lambda () (egaf-reactive-effect-stop effect))))

(cl-defun egaf-watch-effect (function &key (flush 'pre) name)
  "Run FUNCTION immediately and again after a reactive dependency change.

FLUSH is `pre' or `post' as in `egaf-watch'.  NAME optionally labels the
effect.  If FUNCTION returns a function, it cleans up the previous run and
runs when the effect stops.  Return a zero-argument stop function.

An effect created during Component setup runs in that Component's
environment on every later run, so Context and Runtime reads inside it keep
working after the first run."
  (egaf--assert-not-rendering 'watch-effect)
  (unless (functionp function)
    (signal 'wrong-type-argument (list 'functionp function)))
  (let ((function (egaf--effect-environment function))
        cleanup effect)
    (setq effect
          (egaf-reactive-effect-create
           (lambda ()
             (when cleanup
               (let ((f cleanup)) (setq cleanup nil) (egaf-untracked (funcall f))))
             (let ((result (funcall function)))
               (when (functionp result) (setq cleanup result))))
           :phase (egaf--flush-phase flush)
           :name (or name 'watch-effect)))
    (setf (egaf-effect-on-stop effect)
          (lambda () (when cleanup (let ((f cleanup)) (setq cleanup nil) (funcall f)))))
    (egaf--effect-run effect)
    (lambda () (egaf-reactive-effect-stop effect))))

(cl-defun egaf-selector (source &key (test 'equal) name)
  "Return a keyed membership reader over reactive SOURCE.
The result is a function of one KEY returning non-nil while SOURCE's value
equals KEY under TEST, a hash table test (`eq', `eql' or `equal').  Each
reader depends only on its own KEY, so changing SOURCE notifies the readers
of the previous and the new value instead of every reader.  The active Scope
owns the watcher; NAME labels diagnostics."
  (egaf--assert-not-rendering 'selector)
  (unless (memq test '(eq eql equal))
    (signal 'wrong-type-argument (list '(member eq eql equal) test)))
  (let* ((cells (make-hash-table :test test))
         (current (egaf-untracked (egaf-value source)))
         (sweep 256))
    (egaf-watch
     source
     (lambda (new _old)
       (let ((previous current))
         (setq current new)
         (when (> (hash-table-count cells) sweep)
           (let (idle)
             (maphash (lambda (key cell)
                        (unless (cl-some (lambda (node)
                                           (egaf--node-live-p node cell))
                                         (egaf--source-subs cell))
                          (push key idle)))
                      cells)
             (dolist (key idle) (remhash key cells))
             (setq sweep (max 256 (* 2 (hash-table-count cells))))))
         (egaf-batch
           (when-let* ((cell (gethash previous cells)))
             (egaf-set-value cell nil))
           (when-let* ((cell (gethash new cells)))
             (egaf-set-value cell t)))))
     :test (lambda (a b) (funcall test a b))
     :name (or name 'selector))
    (lambda (key)
      (let ((cell (gethash key cells)))
        (unless cell
          (setq cell (egaf--ref-create
                      :value (and (funcall test key current) t)
                      :name (or name 'selector)))
          (puthash key cell cells))
        (egaf-value cell)))))

;;;; Scopes

(cl-defun egaf-effect-scope (&key detached name)
  "Create a Scope named NAME, owned by the current Scope unless DETACHED."
  (egaf--assert-not-rendering 'create-scope)
  (let* ((parent (and (not detached) egaf--active-scope))
         (scope (egaf--effect-scope-create :parent parent :name name)))
    (when parent
      (unless (egaf-effect-scope-active-p parent)
        (signal 'egaf-reactive-error (list "Inactive parent Scope" parent)))
      (push scope (egaf-effect-scope-children parent)))
    scope))

(defun egaf-current-effect-scope ()
  "Return the active Scope, or nil outside scoped execution."
  egaf--active-scope)

(defun egaf-scope-run (scope function)
  "Run FUNCTION with SCOPE active and return its value.
Effects, computeds, watchers, child Scopes and cleanups created by FUNCTION
belong to SCOPE.  An inactive SCOPE signals `egaf-reactive-error'."
  (unless (and (egaf-effect-scope-p scope) (egaf-effect-scope-active-p scope))
    (signal 'egaf-reactive-error (list "Cannot enter an inactive Scope")))
  (let ((egaf--active-scope scope))
    (funcall function)))

(defun egaf-on-scope-dispose (function)
  "Register zero-argument FUNCTION for the current active Scope's disposal.
Return FUNCTION.  Cleanup runs once, in reverse registration order, after
child Scopes and effects stop.  A missing or stopped Scope signals an error.
Cleanup errors are collected by `egaf-scope-stop' without aborting teardown."
  (egaf--assert-not-rendering 'register-scope-cleanup)
  (unless (functionp function)
    (signal 'wrong-type-argument (list 'functionp function)))
  (unless (and egaf--active-scope
               (egaf-effect-scope-active-p egaf--active-scope))
    (signal 'egaf-reactive-error
            (list "Cleanup registration requires an active Scope")))
  (push function (egaf-effect-scope-cleanups egaf--active-scope))
  function)

(defun egaf-scope-stop (scope)
  "Dispose SCOPE and return cleanup conditions collected during teardown.
Stop child Scopes and owned effects, then run registered cleanup functions.
Errors and quits from cleanup are returned as condition data, not re-signaled;
remaining cleanup still runs.  Stopping an already stopped Scope returns nil.
After stopping, SCOPE cannot be entered or accept effects or cleanup."
  (egaf--assert-not-rendering 'stop-scope)
  (when (and (egaf-effect-scope-p scope) (egaf-effect-scope-active-p scope))
    (setf (egaf-effect-scope-active-p scope) nil)
    (let ((children (egaf-effect-scope-children scope))
          (nodes (egaf-effect-scope-effects scope))
          errors)
      (setf (egaf-effect-scope-children scope) nil
            (egaf-effect-scope-effects scope) nil)
      (dolist (child children)
        (setq errors (nconc errors (egaf-scope-stop child))))
      (dolist (node nodes)
        (condition-case err
            (if (egaf-effect-p node)
                (egaf-reactive-effect-stop node t)
              (egaf--computed-stop node))
          ((error quit) (push err errors))))
      (dolist (cleanup (egaf-effect-scope-cleanups scope))
        (condition-case err
            (funcall cleanup)
          ((error quit) (push err errors))))
      (setf (egaf-effect-scope-cleanups scope) nil)
      (when-let* ((parent (egaf-effect-scope-parent scope)))
        (setf (egaf-effect-scope-children parent)
              (delq scope (egaf-effect-scope-children parent))))
      (nreverse errors))))

(defvar egaf--transition-count 0
  "Number of deferred non-urgent transitions currently pending.")

(defvar egaf--transition-pending-ref nil
  "Shared reactive boolean ref tracking whether any transition is pending.")

(defun egaf--transition-pending-cell ()
  "Return the shared pending transition ref, creating it lazily."
  (or egaf--transition-pending-ref
      (setq egaf--transition-pending-ref
            (egaf--ref-create :value (> egaf--transition-count 0)
                              :name 'egaf-transition-pending))))

(defun egaf-transition-pending-p ()
  "Return non-nil while any deferred transition is pending.
Reads reactively so Views and effects update when deferred work settles."
  (egaf-value (egaf--transition-pending-cell)))

(cl-defun egaf-start-transition (function &key pending on-complete)
  "Schedule non-urgent state update FUNCTION on the next event-loop turn.
Keeps high-priority input responsive while signaling pending state through
`egaf-transition-pending-p' and optional writable ref PENDING.  When FUNCTION
completes inside one reactive batch, clears pending state and invokes optional
zero-argument ON-COMPLETE.  Return a zero-argument cancel function."
  (egaf--assert-not-rendering 'start-transition)
  (unless (functionp function)
    (signal 'wrong-type-argument (list 'functionp function)))
  (when (and pending (not (egaf-ref-p pending)))
    (signal 'wrong-type-argument (list 'egaf-ref-p pending)))
  (when (and on-complete (not (functionp on-complete)))
    (signal 'wrong-type-argument (list 'functionp on-complete)))
  (let* ((wrapped-fn (egaf--effect-environment function))
         (wrapped-done (and on-complete (egaf--effect-environment on-complete)))
         (cell (egaf--transition-pending-cell))
         (done nil)
         (timer nil)
         (finish
          (lambda ()
            (unless done
              (setq done t)
              (setq egaf--transition-count (max 0 (1- egaf--transition-count)))
              (egaf-batch
                (when pending
                  (egaf-set-value pending nil))
                (when (= egaf--transition-count 0)
                  (egaf-set-value cell nil)))))))
    (cl-incf egaf--transition-count)
    (egaf-batch
      (egaf-set-value cell t)
      (when pending
        (egaf-set-value pending t)))
    (setq timer
          (run-with-timer
           0 nil
           (lambda ()
             (unless done
               (setq timer nil)
               (let ((ok nil))
                 (unwind-protect
                     (progn
                       (egaf-call-with-batch wrapped-fn)
                       (setq ok t))
                   (funcall finish))
                 (when (and ok wrapped-done)
                   (funcall wrapped-done)))))))
    (lambda ()
      (when (timerp timer)
        (cancel-timer timer)
        (setq timer nil))
      (funcall finish))))


;;;; Backward-Compatible `egaf-signal' / `egaf-sig-*' Facade over Unified Graph

(defun egaf-signal-p (obj)
  "Return non-nil when OBJ is a reactive `egaf-ref' or `egaf-computed'."
  (or (egaf-ref-p obj) (egaf-computed-p obj)))

(defun egaf-signal (initial)
  "Create a writable reactive cell initialized to INITIAL (`equal' comparison)."
  (egaf--ref-create :value initial :test #'equal))

(defun egaf-sig-get (sig)
  "Read reactive value of SIG, tracking dependency in active observer."
  (egaf-value sig))

(defun egaf-sig-peek (sig)
  "Read current value of SIG without tracking any dependency."
  (egaf-untracked (egaf-value sig)))

(defun egaf-sig-set (sig value)
  "Write VALUE into writable ref SIG and return VALUE."
  (let ((egaf--render-phase-p nil))
    (egaf-set-value sig value)))

(defun egaf-sig-update (sig fn)
  "Update writable ref SIG by applying FN to its current value."
  (let ((egaf--render-phase-p nil))
    (egaf-update-value sig fn)))

(defun egaf-sig-subscribe (sig callback)
  "Subscribe CALLBACK `(lambda (new-val) ...)' to SIG; return stop function."
  (let ((egaf--render-phase-p nil))
    (egaf-watch sig (lambda (new _old) (funcall callback new)))))

(defun egaf-effect (fn)
  "Run reactive side-effect FN immediately and on dependency changes."
  (let ((egaf--render-phase-p nil))
    (egaf-watch-effect fn)))

(defmacro egaf-batch-signals (&rest body)
  "Execute BODY coalescing all reactive notifications until outermost batch exits."
  `(egaf-batch ,@body))

(provide 'egaf-signal)

;;; egaf-signal.el ends here
