;;; egaf-store.el --- Path-level fine-grained reactive store -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Path-level reactive state store built over EGAF's reactive cell graph.
;; Updating a nested path notifies only observers subscribed to that path, its
;; ancestors, and its descendants, never unrelated sibling branches.

;;; Code:

(require 'cl-lib)
(require 'egaf-signal)

(define-error 'egaf-store-error "Invalid EGAF Store operation"
  'egaf-reactive-error)

(cl-defstruct (egaf-store (:constructor egaf--store-create) (:copier nil))
  "A path-level fine-grained reactive store."
  root initial cells name)

(defun egaf-store--plist-p (value)
  "Return non-nil when VALUE is nil or a keyword plist."
  (and (proper-list-p value)
       (zerop (% (length value) 2))
       (let ((tail value)
             (ok t))
         (while (and ok tail)
           (unless (keywordp (car tail))
             (setq ok nil))
           (setq tail (cddr tail)))
         ok)))

(defun egaf-store--deep-copy (value)
  "Return a detached copy of nested plists/lists in VALUE."
  (cond
   ((consp value) (copy-tree value t))
   ((vectorp value) (vconcat (mapcar #'egaf-store--deep-copy value)))
   (t value)))

(defun egaf-store--normalize-path (path)
  "Normalize PATH into a proper list of keyword segments."
  (let ((segments
         (cond
          ((null path) nil)
          ((keywordp path) (list path))
          ((proper-list-p path)
           (if (and (= (length path) 1) (listp (car path)))
               (car path)
             path))
          (t (signal 'egaf-store-error
                     (list "Store path must be a keyword or list of keywords" path))))))
    (dolist (seg segments)
      (unless (keywordp seg)
        (signal 'egaf-store-error
                (list "Store path segment must be a keyword" seg path))))
    segments))

(defun egaf-store--read-in (tree path)
  "Read value at normalized keyword PATH inside nested plist TREE."
  (let ((cur tree))
    (while (and path (egaf-store--plist-p cur))
      (setq cur (plist-get cur (pop path))))
    (if path nil cur)))

(defun egaf-store--write-in (tree path value)
  "Return a new nested plist tree with PATH set to VALUE."
  (if (null path)
      (progn
        (unless (egaf-store--plist-p value)
          (signal 'egaf-store-error
                  (list "Store root state must be a keyword plist" value)))
        value)
    (let* ((key (car path))
           (rest (cdr path))
           (base (if (egaf-store--plist-p tree) (copy-sequence tree) nil))
           (child (if rest
                      (egaf-store--write-in (plist-get base key) rest value)
                    value)))
      (plist-put base key child))))

(defun egaf-store--prefix-p (prefix path)
  "Return non-nil when list PREFIX is a strict or equal prefix of PATH."
  (let ((p prefix)
        (q path)
        (ok t))
    (while (and ok p)
      (if (and q (eq (car p) (car q)))
          (setq p (cdr p) q (cdr q))
        (setq ok nil)))
    ok))

(defun egaf-store--require (store)
  "Validate STORE and return it."
  (unless (egaf-store-p store)
    (signal 'wrong-type-argument (list 'egaf-store-p store)))
  store)

(defun egaf-store--cell-for (store path)
  "Return or lazily allocate the internal ref cell for normalized PATH in STORE.
Allocates via `egaf--ref-create' directly so first reads inside pure `:render'
never violate render side-effect boundaries."
  (let* ((cells (egaf-store-cells store))
         (cell (gethash path cells)))
    (unless cell
      (setq cell (egaf--ref-create
                  :value (egaf-store--read-in (egaf-store-root store) path)
                  :test #'equal
                  :name (or (egaf-store-name store) path 'egaf-store)))
      (puthash path cell cells))
    cell))

(defun egaf-store--notify-affected (store path)
  "Update and notify cells affected by a write at normalized PATH in STORE.
Notifies PATH itself, existing ancestor prefixes, and existing descendant paths."
  (let* ((root (egaf-store-root store))
         (cells (egaf-store-cells store))
         (to-update nil))
    (maphash
     (lambda (cell-path cell)
       (when (or (egaf-store--prefix-p cell-path path)
                 (egaf-store--prefix-p path cell-path))
         (push (cons cell-path cell) to-update)))
     cells)
    (when to-update
      (egaf-batch
        (dolist (entry to-update)
          (let ((new-val (egaf-store--read-in root (car entry))))
            (egaf-set-value (cdr entry) new-val)))))))

(cl-defun egaf-store-create (initial-state &key name)
  "Create a path-level fine-grained reactive store from plist INITIAL-STATE.
INITIAL-STATE must be nil or a keyword plist (which may nest keyword plists).
NAME optionally labels diagnostics."
  (egaf--assert-not-rendering 'create-store)
  (unless (egaf-store--plist-p initial-state)
    (signal 'egaf-store-error
            (list "Store initial state must be a keyword plist or nil" initial-state)))
  (let ((copy (egaf-store--deep-copy initial-state)))
    (egaf--store-create
     :root copy
     :initial (egaf-store--deep-copy copy)
     :cells (make-hash-table :test #'equal)
     :name name)))

(defun egaf-store-get (store &rest path)
  "Read value at PATH in STORE and subscribe only to that path.
PATH may be zero or more keyword arguments (e.g. `:user :name') or a single
list of keywords (e.g. `(:user :name)').  Empty PATH reads the root plist."
  (egaf-store--require store)
  (let* ((norm (egaf-store--normalize-path path))
         (cell (egaf-store--cell-for store norm)))
    (egaf-value cell)))

(defun egaf-store-set (store path value)
  "Set PATH in STORE to VALUE and notify only affected path subscribers.
PATH is a keyword, list of keywords, or nil for the root plist.  Unchanged
values under `equal' perform no notifications.  Return VALUE."
  (egaf--assert-not-rendering 'store-set)
  (egaf-store--require store)
  (let* ((norm (egaf-store--normalize-path path))
         (old (egaf-store--read-in (egaf-store-root store) norm)))
    (unless (equal old value)
      (setf (egaf-store-root store)
            (egaf-store--write-in (egaf-store-root store) norm value))
      (egaf-store--notify-affected store norm))
    value))

(defun egaf-store-update (store path function &rest arguments)
  "Update PATH in STORE by applying FUNCTION to its current value and ARGUMENTS.
Return the new value."
  (egaf--assert-not-rendering 'store-update)
  (egaf-store--require store)
  (unless (functionp function)
    (signal 'wrong-type-argument (list 'functionp function)))
  (let* ((norm (egaf-store--normalize-path path))
         (cur (egaf-store--read-in (egaf-store-root store) norm))
         (next (apply function cur arguments)))
    (egaf-store-set store norm next)))

(defun egaf-store-patch (store &rest pairs)
  "Apply alternating PATH VALUE PAIRS to STORE inside one reactive batch.
Each PATH is a keyword or list of keywords.  Return STORE."
  (egaf--assert-not-rendering 'store-patch)
  (egaf-store--require store)
  (unless (zerop (% (length pairs) 2))
    (signal 'egaf-store-error
            (list "Store patch requires alternating PATH VALUE pairs" pairs)))
  (egaf-batch
    (let ((tail pairs))
      (while tail
        (let ((path (pop tail))
              (val (pop tail)))
          (egaf-store-set store path val)))))
  store)

(defun egaf-store-select (store path &optional projector)
  "Return a scoped `egaf-computed' reading PATH in STORE.
When PROJECTOR is non-nil, apply it to the value at PATH.  Results compare with
`equal' so downstream observers skip unchanged derived values."
  (egaf--assert-not-rendering 'store-select)
  (egaf-store--require store)
  (when (and projector (not (functionp projector)))
    (signal 'wrong-type-argument (list 'functionp projector)))
  (let ((norm (egaf-store--normalize-path path)))
    (egaf-computed
     (lambda ()
       (let ((val (egaf-store-get store norm)))
         (if projector (funcall projector val) val)))
     :test #'equal
     :name (or (egaf-store-name store) norm 'egaf-store-select))))

(defun egaf-store-snapshot (store)
  "Return an untracked deep copy of STORE's current root plist."
  (egaf-store--require store)
  (egaf-store--deep-copy (egaf-store-root store)))

(defun egaf-store-reset (store &optional new-state)
  "Reset STORE to NEW-STATE (or its initial state) inside one reactive batch.
Notifies only paths whose values actually changed.  Return STORE."
  (egaf--assert-not-rendering 'store-reset)
  (egaf-store--require store)
  (let ((target (if new-state
                    (progn
                      (unless (egaf-store--plist-p new-state)
                        (signal 'egaf-store-error
                                (list "Store reset state must be a keyword plist" new-state)))
                      (egaf-store--deep-copy new-state))
                  (egaf-store--deep-copy (egaf-store-initial store)))))
    (setf (egaf-store-root store) target)
    (egaf-batch
      (maphash
       (lambda (cell-path cell)
         (egaf-set-value cell (egaf-store--read-in target cell-path)))
       (egaf-store-cells store)))
    store))


;;;; Named Business Actions (`egaf-action-define' & `egaf-dispatch')

(define-error 'egaf-action-error "Invalid EGAF Action")

(defvar egaf--action-registry (make-hash-table :test #'eq)
  "Registry mapping action symbol -> handler function.")

(defvar egaf--allow-action-redefinition t
  "When non-nil, allow redefining actions during interactive development.")

(defvar egaf--current-app nil
  "Dynamically bound active `egaf-app' during render or dispatch.")

(defun egaf-action-register (name function)
  "Register FUNCTION as named EGAF Action NAME and return NAME."
  (unless (and (symbolp name) (not (keywordp name)) (functionp function))
    (signal 'egaf-action-error (list "Invalid Action registration" name)))
  (puthash name function egaf--action-registry)
  name)

(defmacro egaf-action-define (name arguments &rest body)
  "Define and register named EGAF Action NAME with ARGUMENTS and BODY.
When invoked via `egaf-dispatch', receives target APP/STORE as first argument."
  (declare (indent 2) (debug defun))
  (let ((doc (and (stringp (car body)) (cdr body) (pop body)))
        (fn-sym (intern (format "%s--egaf-action" name))))
    `(progn
       (defun ,fn-sym ,arguments
         ,(or doc (format "Run EGAF Action `%s'." name))
         ,@body)
       (egaf-action-register ',name #',fn-sym)
       ',name)))

(defun egaf-action-redefine-run (function)
  "Run FUNCTION while permitting action redefinition."
  (let ((egaf--allow-action-redefinition t))
    (funcall function)))

(defun egaf-dispatch (target-or-action &rest arguments)
  "Dispatch named action or function inside a coalesced reactive batch.
Supports `(egaf-dispatch STORE-OR-APP ACTION ARGS...)',
`(egaf-dispatch ACTION STORE-OR-APP ARGS...)', and
`(egaf-dispatch ACTION ARGS...)'."
  (cond
   ((functionp target-or-action)
    (egaf-call-with-batch
     (lambda () (apply target-or-action arguments))))
   ((and (symbolp target-or-action)
         (gethash target-or-action egaf--action-registry))
    (let* ((fn (gethash target-or-action egaf--action-registry))
           (first-arg (car arguments))
           (has-explicit-target
            (and arguments
                 (or (egaf-store-p first-arg)
                     (and (fboundp 'egaf-app-p)
                          (funcall 'egaf-app-p first-arg)))))
           (call-args (if (or has-explicit-target (null egaf--current-app))
                          arguments
                        (cons egaf--current-app arguments))))
      (egaf-call-with-batch
       (lambda () (apply fn call-args)))))
   (t
    (let* ((act-name (pop arguments))
           (fn (and (symbolp act-name) (gethash act-name egaf--action-registry))))
      (unless fn
        (signal 'egaf-action-error (list "Unknown EGAF Action" act-name)))
      (egaf-call-with-batch
       (lambda () (apply fn target-or-action arguments)))))))

(provide 'egaf-store)
;;; egaf-store.el ends here
