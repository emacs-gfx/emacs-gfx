;;; egaf-css-cascade.el --- Full CSS cascade, custom properties, layers & schema engine for EGAF -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Geekinney
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; This module owns property schemas, stylesheets, cascade precedence,
;; inheritance, CSS-wide values, custom properties, and provenance.  All
;; computation is independent of buffers, text properties, and Ebox.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'egaf-css-selector)

(define-error 'egaf-css-invalid-property-schema
  "Invalid EGAF-CSS property schema" 'egaf-css-error)
(define-error 'egaf-css-invalid-declaration
  "Invalid EGAF-CSS declaration" 'egaf-css-error)
(define-error 'egaf-css-invalid-rule "Invalid EGAF-CSS rule" 'egaf-css-error)

(cl-defstruct (egaf-css-property-schema
               (:constructor egaf-css--make-property-schema))
  "Schema governing one namespaced cascade property."
  id owner initial inherits normalizer validator equality shorthand
  aliases impacts projections metadata)

(cl-defstruct (egaf-css-schema-package
               (:constructor egaf-css--make-schema-package)
               (:conc-name egaf-css--schema-package-))
  "Immutable property schema registry owned by one package."
  id table order)

(cl-defstruct (egaf-css-schema-set
               (:constructor egaf-css--make-schema-set)
               (:conc-name egaf-css--schema-set-))
  "Immutable composition of package-owned property schemas."
  package-ids table aliases order)

(cl-defstruct (egaf-css-stylesheet
               (:constructor egaf-css--make-stylesheet)
               (:conc-name egaf-css--stylesheet-))
  "Ordered rules and cascade layers with no global state."
  rules layers source-order)

(cl-defstruct (egaf-css-scope (:constructor egaf-css--make-scope))
  "A stylesheet mounted at a subject tree root."
  root stylesheet parent subjects)

(cl-defstruct (egaf-css-rule (:constructor egaf-css--make-rule))
  "One validated stylesheet rule."
  selector declarations origin layer layer-rank scope source-order)

(cl-defun egaf-css-scope-create (root stylesheet &key parent (subjects t))
  "Mount a snapshot of STYLESHEET at ROOT with optional PARENT scope.
SUBJECTS is t for all descendants, or a proper list of eligible subject
identities compared with `eq'.  The list is snapshotted; nil selects none.
Ordinary selector branches address strict descendants; `&' addresses ROOT.
Membership restricts declaration targets, not structural selector traversal
or inherited values.  Listed subjects must still lie within ROOT's tree.
Hosts retain ownership of subject identities and their adapter tree."
  (unless (and root (egaf-css-stylesheet-p stylesheet))
    (signal 'wrong-type-argument (list 'egaf-css-scope-create root stylesheet)))
  (when (and parent (not (egaf-css-scope-p parent)))
    (signal 'wrong-type-argument (list 'egaf-css-scope-p parent)))
  (unless (or (eq subjects t) (proper-list-p subjects))
    (signal 'wrong-type-argument (list 'listp subjects)))
  ;; A mounted scope is a value object.  Freeze the stylesheet at the mount
  ;; boundary so later mutations of the caller's builder cannot change an
  ;; already published scope.
  (let ((snapshot (egaf-css--make-stylesheet
                   :rules (mapcar #'copy-egaf-css-rule
                                  (egaf-css-stylesheet-rules stylesheet))
                   :layers (copy-tree (egaf-css-stylesheet-layers stylesheet))
                   :source-order (egaf-css--stylesheet-source-order stylesheet))))
    (egaf-css--make-scope
     :root root :stylesheet snapshot :parent parent
     :subjects (unless (eq subjects t)
                 (let ((members (make-hash-table :test #'eq)))
                   (dolist (subject subjects) (puthash subject t members))
                   members)))))

(defun egaf-css--scope-reference-p (selector)
  "Return whether SELECTOR contains a scope root reference."
  (and (consp selector)
       (or (eq (car selector) :scope-root)
           (and (eq (car selector) :state)
                (equal (nth 1 selector) "scope"))
           (cl-some #'egaf-css--scope-reference-p (cdr selector)))))

(defun egaf-css--subject-document-root (subject adapter)
  "Return the outermost parent of SUBJECT through ADAPTER."
  (let ((root subject) parent)
    (while (setq parent (egaf-css--subject-parent root adapter))
      (setq root parent))
    root))

(defun egaf-css--scope-selector (selector)
  "Anchor ordinary SELECTOR branches inside a mounted scope."
  (cond ((eq (car selector) :list)
         (cons :list (mapcar #'egaf-css--scope-selector (cdr selector))))
        ((egaf-css--scope-reference-p selector) selector)
        (t (list :descendant '(:scope-root) selector))))

(cl-defstruct (egaf-css-computed-style
               (:constructor egaf-css--make-computed-style)
               (:conc-name egaf-css--computed-style-))
  "Computed declarations, custom properties, metadata, and diagnostics."
  schemas values custom-properties active-properties specified-properties
  winners provenance diagnostics)

(cl-defstruct (egaf-css-computed-property-fact
               (:constructor egaf-css--make-computed-property-fact))
  "One detached typed value with its package-owned schema facts."
  (property nil :read-only t)
  (value nil :read-only t)
  (owner nil :read-only t)
  (impacts nil :read-only t)
  (projections nil :read-only t)
  (provenance nil :read-only t)
  (metadata nil :read-only t))

(cl-defstruct (egaf-css--wide (:constructor egaf-css--make-wide)) kind)
(cl-defstruct (egaf-css--important (:constructor egaf-css--make-important)) value)
(cl-defstruct (egaf-css--var-ref (:constructor egaf-css--make-var-ref))
  name fallback-present-p fallback)

(cl-defstruct (egaf-css--candidate (:constructor egaf-css--make-candidate))
  property value origin important inline layer layer-rank specificity
  scope-distance source-order declaration-order selector)

(defconst egaf-css--schema-option-keys
  '(:id :initial :inherits :normalizer :validator :equality :shorthand
    :aliases :impacts :projections :metadata)
  "Accepted keys in one package property definition.")

(defconst egaf-css--origins '(ua user author animation transition)
  "Supported standard CSS cascade origins.")

(defconst egaf-css--wide-kinds '(initial inherit unset revert revert-layer)
  "Supported CSS-wide value kinds.")

(defconst egaf-css--invalid (make-symbol "egaf-css-invalid-value"))
(defconst egaf-css--absent (make-symbol "egaf-css-absent-value"))

(defun egaf-css--schema-set-check (schemas)
  "Return SCHEMAS or signal when it is not a schema set."
  (unless (egaf-css-schema-set-p schemas)
    (signal 'wrong-type-argument (list 'egaf-css-schema-set-p schemas)))
  schemas)

(defun egaf-css--canonical-property-id-p (id)
  "Return non-nil when ID is a namespaced property symbol."
  (and (symbolp id)
       (let ((name (symbol-name id)))
         (and (string-match-p "/" name)
              (not (string-prefix-p "/" name))
              (not (string-suffix-p "/" name))))))

(defun egaf-css--custom-property-p (property)
  "Return non-nil when PROPERTY names a custom property."
  (and (symbolp property)
       (string-prefix-p "--" (symbol-name property))))

(defun egaf-css--options-valid-p (options)
  "Return non-nil when OPTIONS is an accepted property option plist."
  (and (listp options)
       (zerop (% (length options) 2))
       (cl-loop for key in options by #'cddr
                always (memq key egaf-css--schema-option-keys))))

(defun egaf-css--plist-unique-keys-p (plist)
  "Return non-nil when PLIST contains each key once."
  (let (seen valid)
    (setq valid t)
    (while (and plist valid)
      (let ((key (pop plist)))
        (pop plist)
        (setq valid (not (memq key seen)))
        (push key seen)))
    valid))

(defun egaf-css--unique-symbol-list-p (value &optional nonempty)
  "Return non-nil when VALUE is a unique symbol list.
When NONEMPTY is non-nil, reject an empty list."
  (and (proper-list-p value)
       (or (not nonempty) value)
       (cl-every (lambda (item)
                   (and (symbolp item) item))
                 value)
       (= (length value) (length (delete-dups (copy-sequence value))))))

(defun egaf-css--schema-option (options key fallback)
  "Return KEY from OPTIONS when present, otherwise FALLBACK."
  (if (plist-member options key) (plist-get options key) fallback))

(defun egaf-css--validate-schema-functions (options)
  "Validate callable schema fields in OPTIONS."
  (dolist (key '(:normalizer :validator :equality :shorthand))
    (let ((value (plist-get options key)))
      (unless (or (null value) (functionp value))
        (signal 'egaf-css-invalid-property-schema (list key value))))))

(defun egaf-css--normalize-schema-initial (initial normalizer validator)
  "Normalize and validate schema INITIAL with NORMALIZER and VALIDATOR."
  (let ((normalized
         (funcall normalizer (egaf-css--copy-boundary-data initial))))
    (unless (funcall validator normalized)
      (signal 'egaf-css-invalid-property-schema
              (list :invalid-initial initial)))
    (egaf-css--copy-boundary-data normalized)))

(defun egaf-css--build-property-schema (owner definition)
  "Build a validated property schema owned by OWNER from DEFINITION."
  (let ((id (plist-get definition :id)))
    (unless (and (egaf-css--canonical-property-id-p id)
                 (egaf-css--options-valid-p definition)
                 (egaf-css--plist-unique-keys-p definition)
                 (egaf-css--unique-symbol-list-p
                  (or (plist-get definition :aliases) nil))
                 (egaf-css--unique-symbol-list-p
                  (plist-get definition :impacts) t)
                 (egaf-css--unique-symbol-list-p
                  (or (plist-get definition :projections) nil)))
      (signal 'egaf-css-invalid-property-schema
              (list :property id definition)))
    (egaf-css--validate-schema-functions definition)
    (let* ((normalizer
            (egaf-css--schema-option definition :normalizer #'identity))
           (validator
            (egaf-css--schema-option
             definition :validator (lambda (_value) t)))
           (initial (egaf-css--normalize-schema-initial
                     (plist-get definition :initial) normalizer validator)))
      (egaf-css--make-property-schema
       :id id :owner owner :initial initial
       :inherits (and (plist-get definition :inherits) t)
       :normalizer normalizer :validator validator
       :equality (egaf-css--schema-option definition :equality #'equal)
       :shorthand (plist-get definition :shorthand)
       :aliases (egaf-css--copy-boundary-data (plist-get definition :aliases))
       :impacts (egaf-css--copy-boundary-data (plist-get definition :impacts))
       :projections (egaf-css--copy-boundary-data
                     (plist-get definition :projections))
      :metadata (egaf-css--copy-boundary-data
                  (plist-get definition :metadata))))))

(defun egaf-css--composition-collision (name kind existing-kind)
  "Signal NAME collision between KIND and EXISTING-KIND."
  (signal 'egaf-css-invalid-property-schema
          (list :collision name kind existing-kind)))

(defun egaf-css-schema-package-create (package-id definitions)
  "Create immutable PACKAGE-ID schema registry from DEFINITIONS."
  (unless (and (symbolp package-id) package-id (not (keywordp package-id)))
    (signal 'egaf-css-invalid-property-schema
            (list :package-id package-id)))
  (unless (proper-list-p definitions)
    (signal 'egaf-css-invalid-property-schema
            (list :definitions definitions)))
  (let ((table (make-hash-table :test #'eq))
        (aliases (make-hash-table :test #'eq))
        order)
    (dolist (definition definitions)
      (unless (proper-list-p definition)
        (signal 'egaf-css-invalid-property-schema
                (list :definition definition)))
      (let* ((schema (egaf-css--build-property-schema package-id definition))
             (id (egaf-css-property-schema-id schema)))
        (when (gethash id table)
          (signal 'egaf-css-invalid-property-schema
                  (list :duplicate-property id)))
        (when (gethash id aliases)
          (egaf-css--composition-collision id 'canonical 'alias))
        (puthash id schema table)
        (push id order)
        (dolist (alias (egaf-css-property-schema-aliases schema))
          (when (gethash alias table)
            (egaf-css--composition-collision alias 'alias 'canonical))
          (when (gethash alias aliases)
            (egaf-css--composition-collision alias 'alias 'alias))
          (puthash alias id aliases))))
    (egaf-css--make-schema-package
     :id package-id :table table :order (nreverse order))))

(defun egaf-css-schema-package-id (package)
  "Return immutable PACKAGE identity."
  (unless (egaf-css-schema-package-p package)
    (signal 'wrong-type-argument (list 'egaf-css-schema-package-p package)))
  (egaf-css--schema-package-id package))

(defun egaf-css-schema-package-property-ids (package)
  "Return canonical property identifiers owned by PACKAGE."
  (unless (egaf-css-schema-package-p package)
    (signal 'wrong-type-argument (list 'egaf-css-schema-package-p package)))
  (copy-sequence (egaf-css--schema-package-order package)))

(defun egaf-css-schema-set-compose (&rest packages)
  "Compose immutable PACKAGES into one atomic schema set."
  (let ((package-ids nil)
        (table (make-hash-table :test #'eq))
        (aliases (make-hash-table :test #'eq))
        order)
    (dolist (package packages)
      (unless (egaf-css-schema-package-p package)
        (signal 'wrong-type-argument (list 'egaf-css-schema-package-p package)))
      (let ((package-id (egaf-css--schema-package-id package)))
        (when (memq package-id package-ids)
          (signal 'egaf-css-invalid-property-schema
                  (list :duplicate-package package-id)))
        (push package-id package-ids))
      (dolist (id (egaf-css--schema-package-order package))
        (when (gethash id table)
          (egaf-css--composition-collision id 'canonical 'canonical))
        (when (gethash id aliases)
          (egaf-css--composition-collision id 'canonical 'alias))
        (let ((schema (gethash id (egaf-css--schema-package-table package))))
          (puthash id schema table)
          (push id order)
          (dolist (alias (egaf-css-property-schema-aliases schema))
            (when (gethash alias table)
              (egaf-css--composition-collision alias 'alias 'canonical))
            (when (gethash alias aliases)
              (egaf-css--composition-collision alias 'alias 'alias))
            (puthash alias id aliases)))))
    (egaf-css--make-schema-set
     :package-ids (nreverse package-ids) :table table :aliases aliases
     :order (nreverse order))))

(defun egaf-css--copy-property-schema (schema)
  "Return a defensive copy of SCHEMA."
  (let ((copy (copy-egaf-css-property-schema schema)))
    (setf (egaf-css-property-schema-initial copy)
          (egaf-css--copy-boundary-data
           (egaf-css-property-schema-initial schema))
          (egaf-css-property-schema-aliases copy)
          (egaf-css--copy-boundary-data (egaf-css-property-schema-aliases schema))
          (egaf-css-property-schema-impacts copy)
          (egaf-css--copy-boundary-data (egaf-css-property-schema-impacts schema))
          (egaf-css-property-schema-projections copy)
          (egaf-css--copy-boundary-data (egaf-css-property-schema-projections schema))
          (egaf-css-property-schema-metadata copy)
          (egaf-css--copy-boundary-data (egaf-css-property-schema-metadata schema)))
    copy))

(defun egaf-css-schema-set-package-ids (schemas)
  "Return package identities composed into SCHEMAS."
  (egaf-css--schema-set-check schemas)
  (copy-sequence (egaf-css--schema-set-package-ids schemas)))

(defun egaf-css-schema-set-canonical-id (schemas name)
  "Return canonical property identifier for NAME in SCHEMAS, or nil."
  (egaf-css--schema-set-check schemas)
  (cond ((gethash name (egaf-css--schema-set-table schemas)) name)
        ((gethash name (egaf-css--schema-set-aliases schemas)))))

(defun egaf-css-schema-set-property (schemas id)
  "Return a defensive property schema copy for ID or alias in SCHEMAS."
  (egaf-css--schema-set-check schemas)
  (when-let* ((canonical (egaf-css-schema-set-canonical-id schemas id))
              (schema (gethash canonical (egaf-css--schema-set-table schemas))))
    (egaf-css--copy-property-schema schema)))

(defun egaf-css-schema-set-property-ids (schemas)
  "Return property identifiers from SCHEMAS in registration order."
  (egaf-css--schema-set-check schemas)
  (copy-sequence (egaf-css--schema-set-order schemas)))

(defun egaf-css-schema-set-property-metadata (schemas id)
  "Return detached property metadata for ID in SCHEMAS."
  (egaf-css--schema-set-check schemas)
  (when-let* ((canonical (egaf-css-schema-set-canonical-id schemas id))
              (schema (gethash canonical (egaf-css--schema-set-table schemas))))
    (egaf-css--copy-boundary-data (egaf-css-property-schema-metadata schema))))

(defun egaf-css-wide-value (kind)
  "Return a tagged CSS-wide value of KIND."
  (unless (memq kind egaf-css--wide-kinds)
    (signal 'egaf-css-invalid-declaration (list :wide-value kind)))
  (egaf-css--make-wide :kind kind))

(defun egaf-css-important (value)
  "Return VALUE tagged as an important declaration."
  (egaf-css--make-important :value value))

(defun egaf-css-declaration-value-tagged-p (value)
  "Return whether VALUE carries EGAF-CSS semantics requiring cascade computation.
Importance, CSS-wide values and variable references must be computed before
projection.  This inspects only the declaration value, not nested ordinary
data, and neither resolves nor mutates VALUE."
  (or (egaf-css--important-p value) (egaf-css--wide-p value) (egaf-css--var-ref-p value)))

(defun egaf-css-declaration-value-valid-p (value predicate)
  "Check concrete declaration VALUE with PREDICATE before cascade computation.
An importance tag is transparent to validation.  CSS-wide values and custom
property references are context-dependent and return t without calling
PREDICATE; their resolved values must pass the schema validator during
`egaf-css-compute-style'.  Other values are passed unchanged to PREDICATE.
Return a boolean.  This does not resolve variables, evaluate value sources
or change VALUE, and errors from PREDICATE propagate."
  (let ((raw (if (egaf-css--important-p value)
                 (egaf-css--important-value value) value)))
    (or (egaf-css--wide-p raw) (egaf-css--var-ref-p raw)
        (and (funcall predicate raw) t))))

(defun egaf-css-var (name &rest fallback)
  "Return a custom property reference to NAME with optional FALLBACK."
  (unless (egaf-css--custom-property-p name)
    (signal 'egaf-css-invalid-declaration (list :custom-property name)))
  (when (> (length fallback) 1)
    (signal 'wrong-number-of-arguments
            (list 'egaf-css-var (+ 1 (length fallback)))))
  (egaf-css--make-var-ref
   :name name :fallback-present-p (and fallback t) :fallback (car fallback)))

(defun egaf-css--declaration-list-p (declarations)
  "Return non-nil when DECLARATIONS is an even property/value list."
  (and (listp declarations) (zerop (% (length declarations) 2))))

(defun egaf-css--schema-for (schemas property)
  "Return PROPERTY schema from SCHEMAS, or nil."
  (when-let* ((canonical (egaf-css-schema-set-canonical-id schemas property)))
    (gethash canonical (egaf-css--schema-set-table schemas))))

(defun egaf-css--validate-declaration-property (schemas property)
  "Return PROPERTY when it is valid for SCHEMAS."
  (unless (or (egaf-css--custom-property-p property)
              (egaf-css--schema-for schemas property))
    (signal 'egaf-css-invalid-declaration (list :unknown-property property)))
  property)

(defun egaf-css--unwrap-important (value)
  "Return VALUE paired with whether it carries an important tag."
  (if (egaf-css--important-p value)
      (cons (egaf-css--important-value value) t)
    (cons value nil)))

(defun egaf-css--tag-important (declarations important)
  "Tag DECLARATIONS as IMPORTANT when requested."
  (if (not important)
      declarations
    (cl-loop for (property value) on declarations by #'cddr
             append (list property (egaf-css-important value)))))

(defun egaf-css--validate-expanded-longhands (schemas shorthand declarations)
  "Validate SHORTHAND expansion DECLARATIONS against SCHEMAS."
  (unless (egaf-css--declaration-list-p declarations)
    (signal 'egaf-css-invalid-declaration
            (list :shorthand shorthand declarations)))
  (cl-loop for (property _value) on declarations by #'cddr
           for schema = (progn
                          (egaf-css--validate-declaration-property schemas property)
                          (egaf-css--schema-for schemas property))
           when (and schema (egaf-css-property-schema-shorthand schema))
           do (signal 'egaf-css-invalid-declaration
                      (list :nested-shorthand shorthand property))))

(defun egaf-css--expand-declaration (schemas property value)
  "Expand one PROPERTY VALUE declaration using SCHEMAS."
  (egaf-css--validate-declaration-property schemas property)
  (let* ((canonical (or (egaf-css-schema-set-canonical-id schemas property)
                        property))
         (schema (egaf-css--schema-for schemas canonical)))
    (if-let* ((expander (and schema
                            (egaf-css-property-schema-shorthand schema))))
        (pcase-let* ((`(,raw . ,important) (egaf-css--unwrap-important value))
                     (expanded
                      (egaf-css--copy-boundary-data
                       (funcall expander
                                (egaf-css--copy-boundary-data raw)))))
          (egaf-css--validate-expanded-longhands schemas canonical expanded)
          (egaf-css--tag-important
           (cl-loop for (longhand longhand-value) on expanded by #'cddr
                    append
                    (list (or (egaf-css-schema-set-canonical-id schemas longhand)
                              longhand)
                          longhand-value))
           important))
      (list canonical (egaf-css--copy-boundary-data value)))))

(defun egaf-css-expand-declarations (schemas declarations)
  "Validate and expand DECLARATIONS through SCHEMAS."
  (egaf-css--schema-set-check schemas)
  (unless (egaf-css--declaration-list-p declarations)
    (signal 'egaf-css-invalid-declaration (list :declarations declarations)))
  (let ((seen (make-hash-table :test #'eq)) result)
    (cl-loop
     for (source-property source-value) on declarations by #'cddr
     for expanded = (egaf-css--expand-declaration
                     schemas source-property source-value)
     do
     (cl-loop
      for (property value) on expanded by #'cddr
      for previous = (gethash property seen)
      do
      (when previous
        (signal 'egaf-css-invalid-declaration
                (list :duplicate-property property
                      :first-source previous
                      :second-source source-property)))
      (puthash property source-property seen)
      (push property result)
      (push value result)))
    (nreverse result)))

(defun egaf-css-merge-declarations (schemas &rest declaration-groups)
  "Merge DECLARATION-GROUPS into canonical longhands using SCHEMAS.
Groups are applied from left to right.  Later values replace earlier values for
the same expanded longhand, including explicit nil declarations."
  (egaf-css--schema-set-check schemas)
  (let (result)
    (dolist (declarations declaration-groups result)
      (cl-loop for (property value)
               on (egaf-css-expand-declarations schemas declarations) by #'cddr
               do (setq result (plist-put result property value))))))

(defun egaf-css-stylesheet-create ()
  "Create an empty independent stylesheet."
  (egaf-css--make-stylesheet :rules nil :layers nil :source-order 0))

(defun egaf-css--stylesheet-check (stylesheet)
  "Return STYLESHEET or signal when it is invalid."
  (unless (egaf-css-stylesheet-p stylesheet)
    (signal 'wrong-type-argument (list 'egaf-css-stylesheet-p stylesheet)))
  stylesheet)

(defun egaf-css--copy-rule (rule)
  "Return a defensive copy of RULE."
  (let ((copy (copy-egaf-css-rule rule)))
    (setf (egaf-css-rule-selector copy)
          (egaf-css--copy-boundary-data (egaf-css-rule-selector rule))
          (egaf-css-rule-declarations copy)
          (egaf-css--copy-boundary-data (egaf-css-rule-declarations rule))
          (egaf-css-rule-layer copy)
          (egaf-css--copy-boundary-data (egaf-css-rule-layer rule))
          (egaf-css-rule-scope copy)
          (egaf-css--copy-boundary-data (egaf-css-rule-scope rule)))
    copy))

(defun egaf-css-stylesheet-rules (stylesheet)
  "Return defensive rule copies from STYLESHEET."
  (egaf-css--stylesheet-check stylesheet)
  (mapcar #'egaf-css--copy-rule (egaf-css--stylesheet-rules stylesheet)))

(defun egaf-css--origin-layers (stylesheet origin)
  "Return internal STYLESHEET layer order for ORIGIN."
  (cdr (assq origin (egaf-css--stylesheet-layers stylesheet))))

(defun egaf-css--set-origin-layers (stylesheet origin layers)
  "Set STYLESHEET ORIGIN order to LAYERS."
  (if-let* ((cell (assq origin (egaf-css--stylesheet-layers stylesheet))))
      (setcdr cell layers)
    (setf (egaf-css--stylesheet-layers stylesheet)
          (append (egaf-css--stylesheet-layers stylesheet)
                  (list (cons origin layers))))))

(defun egaf-css-stylesheet-layers (stylesheet &optional origin)
  "Return STYLESHEET layers for ORIGIN in declared order.
ORIGIN defaults to `author'."
  (egaf-css--stylesheet-check stylesheet)
  (egaf-css--copy-boundary-data
   (egaf-css--origin-layers
    stylesheet (egaf-css--validate-origin (or origin 'author)))))

(defun egaf-css-stylesheet-clear (stylesheet)
  "Remove all rules and layers from STYLESHEET."
  (egaf-css--stylesheet-check stylesheet)
  (setf (egaf-css--stylesheet-rules stylesheet) nil
        (egaf-css--stylesheet-layers stylesheet) nil
        (egaf-css--stylesheet-source-order stylesheet) 0)
  stylesheet)

(defun egaf-css-stylesheet-declare-layers (stylesheet layers &optional origin)
  "Append unseen LAYERS to STYLESHEET for ORIGIN and return their order.
ORIGIN defaults to `author'."
  (egaf-css--stylesheet-check stylesheet)
  (setq origin (egaf-css--validate-origin (or origin 'author)))
  (unless (and (listp layers) (cl-every (lambda (layer) layer) layers))
    (signal 'egaf-css-invalid-rule (list :layers layers)))
  (let ((result (egaf-css--copy-boundary-data
                 (egaf-css--origin-layers stylesheet origin))))
    (dolist (layer layers)
      (unless (member layer result)
        (setq result
              (append result (list (egaf-css--copy-boundary-data layer))))))
    (egaf-css--set-origin-layers stylesheet origin result)
    (egaf-css--copy-boundary-data result)))

(defun egaf-css--validate-origin (origin)
  "Return ORIGIN when it is a standard cascade origin."
  (unless (memq origin egaf-css--origins)
    (signal 'egaf-css-invalid-rule (list :origin origin)))
  origin)

(defun egaf-css--prospective-layer-rank (stylesheet origin layer)
  "Return ORIGIN LAYER rank in STYLESHEET without mutation."
  (when layer
    (let ((layers (egaf-css--origin-layers stylesheet origin)))
      (or (cl-position layer layers :test #'equal) (length layers)))))

(defun egaf-css--commit-rule (stylesheet rule layer)
  "Commit RULE and optional new LAYER to STYLESHEET."
  (let* ((origin (egaf-css-rule-origin rule))
         (layers (egaf-css--origin-layers stylesheet origin)))
    (when (and layer (not (member layer layers)))
      (egaf-css--set-origin-layers
       stylesheet origin
       (append layers (list (egaf-css--copy-boundary-data layer))))))
  (setf (egaf-css--stylesheet-source-order stylesheet)
        (egaf-css-rule-source-order rule)
        (egaf-css--stylesheet-rules stylesheet)
        (append (egaf-css--stylesheet-rules stylesheet) (list rule))))

(cl-defun egaf-css-stylesheet-add-rule
    (stylesheet schemas selector declarations
                &key (origin 'author) layer scope)
  "Add SELECTOR and DECLARATIONS to STYLESHEET using SCHEMAS.
ORIGIN defaults to `author'.  LAYER follows declaration order.  SCOPE is an
optional selector limiting the rule to a matching subject or ancestor."
  (egaf-css--stylesheet-check stylesheet)
  (egaf-css--schema-set-check schemas)
  (let* ((selector (egaf-css-selector-normalize selector))
         (scope (and scope (egaf-css-selector-normalize scope)))
         (origin (egaf-css--validate-origin origin))
         (expanded (egaf-css-expand-declarations schemas declarations))
         (source-order (1+ (egaf-css--stylesheet-source-order stylesheet)))
         (rule (egaf-css--make-rule
                :selector selector :declarations expanded
                :origin origin :layer (egaf-css--copy-boundary-data layer)
                :layer-rank (egaf-css--prospective-layer-rank
                             stylesheet origin layer)
                :scope scope :source-order source-order)))
    (egaf-css--commit-rule stylesheet rule layer)
    (egaf-css--copy-rule rule)))

(defun egaf-css--scope-distance (scope subject adapter)
  "Return SUBJECT distance to matching SCOPE through ADAPTER, or nil."
  (if (null scope)
      most-positive-fixnum
    (cl-loop for current = subject then (egaf-css--subject-parent current adapter)
             for distance from 0 while current
             when (egaf-css-selector-match-p scope current adapter)
             return distance)))

(defun egaf-css--rule-match-facts (rule subject adapter)
  "Return RULE match facts for SUBJECT through ADAPTER, or nil."
  (when-let* ((specificity
              (egaf-css--selector-matched-specificity
               (egaf-css-rule-selector rule) subject adapter)))
    (let ((distance (egaf-css--scope-distance
                     (egaf-css-rule-scope rule) subject adapter)))
      (when (numberp distance) (cons specificity distance)))))

(defun egaf-css--candidate-from-rule
    (rule property value specificity distance declaration-order)
  "Create a candidate from RULE, PROPERTY, and VALUE.
SPECIFICITY, DISTANCE, and DECLARATION-ORDER are the match precedence facts."
  (pcase-let ((`(,raw . ,important) (egaf-css--unwrap-important value)))
    (egaf-css--make-candidate
     :property property :value raw
     :origin (egaf-css-rule-origin rule)
     :important important :inline nil :layer (egaf-css-rule-layer rule)
     :layer-rank (egaf-css-rule-layer-rank rule) :specificity specificity
     :scope-distance distance :source-order (egaf-css-rule-source-order rule)
     :declaration-order declaration-order
     :selector (egaf-css-rule-selector rule))))

(defun egaf-css--rule-candidates (rule subject adapter &optional scope-root)
  "Return candidates from RULE for SUBJECT through ADAPTER.
SCOPE-ROOT, when supplied, bounds traversal and sets scope proximity."
  (when (or (null scope-root)
            (cl-loop for current = subject then (egaf-css--subject-parent current adapter)
                     while current thereis (eq current scope-root)))
    (let* ((egaf-css--document-root (egaf-css--subject-document-root subject adapter))
           (rule (if scope-root
                     (let ((copy (copy-egaf-css-rule rule)))
                       (setf (egaf-css-rule-selector copy)
                             (egaf-css--scope-selector
                              (egaf-css-rule-selector copy)))
                       copy)
                   rule))
           (egaf-css--scope-root scope-root)
          (adapter (if scope-root
                       (let ((copy (copy-egaf-css-subject-adapter adapter))
                             (parent (egaf-css-subject-adapter-parent adapter)))
                         (setf (egaf-css-subject-adapter-parent copy)
                               (lambda (node)
                                 (unless (eq node scope-root)
                                   (funcall parent node))))
                         copy)
                     adapter)))
      (when-let* ((facts (egaf-css--rule-match-facts rule subject adapter)))
        (when scope-root
          (let ((mount-distance
                 (cl-loop for current = subject then
                          (egaf-css--subject-parent current adapter)
                          for distance from 0
                          when (eq current scope-root) return distance)))
            ;; A rule may itself carry a scope selector.  Keep that
            ;; proximity and add the mounted boundary distance instead of
            ;; replacing it.
            (setcdr facts (+ mount-distance (or (cdr facts) 0)))))
       (cl-loop for (property value) on (egaf-css-rule-declarations rule) by #'cddr
             for declaration-order from 0
             collect (egaf-css--candidate-from-rule
                      rule property value (car facts) (cdr facts)
                      declaration-order))))))

(defun egaf-css--max-source-order (rules)
  "Return greatest source order in RULES."
  (cl-loop for rule in rules maximize (egaf-css-rule-source-order rule) into value
           finally return (or value 0)))

(defun egaf-css--inline-candidates (schemas declarations source-order)
  "Return inline candidates from DECLARATIONS using SCHEMAS and SOURCE-ORDER."
  (when declarations
    (cl-loop for (property value)
             on (egaf-css-expand-declarations schemas declarations) by #'cddr
             for declaration-order from 0
             collect
             (pcase-let ((`(,raw . ,important) (egaf-css--unwrap-important value)))
               (egaf-css--make-candidate
                :property property :value raw
                :origin 'author
                :important important :inline t :layer nil :layer-rank nil
                :specificity '(0 0 0)
                :scope-distance most-positive-fixnum
                :source-order source-order :declaration-order declaration-order
                :selector :inline)))))

(defun egaf-css--collect-candidates
    (schemas subject adapter declarations rules &optional scopes)
  "Collect candidates for SUBJECT, DECLARATIONS, and RULES.
SCHEMAS validates inline declarations and ADAPTER exposes SUBJECT."
  (append
   (cl-loop for rule in rules
            append (egaf-css--rule-candidates rule subject adapter))
   ;; Each sheet numbers its rules independently.  Flatten their source
   ;; order here so a later mount wins a complete tie across sheets, too.
   (let ((offset (1+ (egaf-css--max-source-order rules))))
     (cl-loop for scope in scopes
              ;; The mounted sheet already owns a snapshot.  Public rule
              ;; queries copy it for callers, not for internal matching.
              for scoped-rules = (egaf-css--stylesheet-rules
                                  (egaf-css-scope-stylesheet scope))
              append
              (prog1
                  (cl-loop for rule in scoped-rules
                           when (or (null (egaf-css-scope-subjects scope))
                                    (gethash subject (egaf-css-scope-subjects scope)))
                           append
                           (let ((candidates (egaf-css--rule-candidates
                                              rule subject adapter
                                              (egaf-css-scope-root scope))))
                             (dolist (candidate candidates)
                               (cl-incf (egaf-css--candidate-source-order candidate)
                                        offset))
                             candidates))
                (cl-incf offset (1+ (egaf-css--max-source-order scoped-rules))))))
   (egaf-css--inline-candidates
    schemas declarations (1+ (egaf-css--max-source-order rules)))))

(defun egaf-css--cascade-level-rank (candidate)
  "Return standard CSS origin and importance rank for CANDIDATE."
  (let ((origin (egaf-css--candidate-origin candidate))
        (important (egaf-css--candidate-important candidate)))
    (cond ((eq origin 'transition) 7)
          ((and important (eq origin 'ua)) 6)
          ((and important (eq origin 'user)) 5)
          ((and important (eq origin 'author)) 4)
          ((eq origin 'animation) 3)
          ((eq origin 'author) 2)
          ((eq origin 'user) 1)
          ((eq origin 'ua) 0))))

(defun egaf-css--candidate-cascade-layer-rank (candidate)
  "Return cascade layer rank for CANDIDATE."
  (let ((layer (egaf-css--candidate-layer candidate))
        (rank (egaf-css--candidate-layer-rank candidate))
        (important (egaf-css--candidate-important candidate)))
    (cond ((egaf-css--candidate-inline candidate) 2000000)
          ((and important (null layer)) -1000000)
          ((null layer) 1000000)
          (important (- (or rank 0)))
          (t (or rank 0)))))

(defun egaf-css--compare-number (left right)
  "Compare LEFT and RIGHT, returning 1, -1, or 0."
  (cond ((> left right) 1) ((< left right) -1) (t 0)))

(defun egaf-css--rank-list-comparison (left right)
  "Compare numeric rank lists LEFT and RIGHT."
  (catch 'comparison
    (cl-mapc (lambda (a b)
               (let ((value (egaf-css--compare-number a b)))
                 (unless (zerop value) (throw 'comparison value))))
             left right)
    0))

(defun egaf-css--candidate-primary-ranks (candidate)
  "Return primary cascade ranks for CANDIDATE."
  (list (egaf-css--cascade-level-rank candidate)
        (egaf-css--candidate-cascade-layer-rank candidate)))

(defun egaf-css--candidate-higher-p (left right)
  "Return non-nil when candidate LEFT outranks RIGHT."
  (let ((rank (egaf-css--rank-list-comparison
               (egaf-css--candidate-primary-ranks left)
               (egaf-css--candidate-primary-ranks right))))
    (cond ((not (zerop rank)) (> rank 0))
          ((not (equal (egaf-css--candidate-specificity left)
                       (egaf-css--candidate-specificity right)))
           (egaf-css--specificity-greater-p
            (egaf-css--candidate-specificity left)
            (egaf-css--candidate-specificity right)))
          ((/= (egaf-css--candidate-scope-distance left)
               (egaf-css--candidate-scope-distance right))
           (< (egaf-css--candidate-scope-distance left)
              (egaf-css--candidate-scope-distance right)))
          ((/= (egaf-css--candidate-source-order left)
               (egaf-css--candidate-source-order right))
           (> (egaf-css--candidate-source-order left)
              (egaf-css--candidate-source-order right)))
          (t (> (egaf-css--candidate-declaration-order left)
                (egaf-css--candidate-declaration-order right))))))

(defun egaf-css--group-candidates (candidates)
  "Group and sort CANDIDATES by property."
  (let ((table (make-hash-table :test #'eq)))
    (dolist (candidate candidates)
      (let ((property (egaf-css--candidate-property candidate)))
        (puthash property (cons candidate (gethash property table)) table)))
    (maphash (lambda (property values)
               (puthash property
                        (sort values #'egaf-css--candidate-higher-p) table))
             table)
    table))

(defun egaf-css--skip-reverted-origin (candidates winner)
  "Remove WINNER origin from CANDIDATES."
  (seq-remove
   (lambda (candidate)
     (eq (egaf-css--candidate-origin candidate)
         (egaf-css--candidate-origin winner)))
   candidates))

(defun egaf-css--skip-reverted-layer (candidates winner)
  "Remove WINNER origin and layer from CANDIDATES."
  (seq-remove
   (lambda (candidate)
     (and (eq (egaf-css--candidate-origin candidate)
              (egaf-css--candidate-origin winner))
          (equal (egaf-css--candidate-layer candidate)
                 (egaf-css--candidate-layer winner))))
   candidates))

(defun egaf-css--resolve-source (value property subject resolver)
  "Resolve VALUE for PROPERTY and SUBJECT only through explicit RESOLVER."
  (if resolver
      (egaf-css--copy-boundary-data
       (funcall resolver (egaf-css--copy-boundary-data value) property subject))
    value))

(defun egaf-css--parent-values (parent-style)
  "Return computed values from PARENT-STYLE."
  (cond ((egaf-css-computed-style-p parent-style)
         (egaf-css--computed-style-values parent-style))
        ((listp parent-style) parent-style)))

(defun egaf-css--parent-custom-properties (parent-style)
  "Return custom properties from PARENT-STYLE."
  (when (egaf-css-computed-style-p parent-style)
    (egaf-css--computed-style-custom-properties parent-style)))

(defun egaf-css--parent-property-active-p (parent-style property)
  "Return non-nil when PARENT-STYLE actively supplies PROPERTY."
  (cond ((egaf-css-computed-style-p parent-style)
         (memq property (egaf-css--computed-style-active-properties parent-style)))
        ((listp parent-style) (and (plist-member parent-style property) t))))

(defun egaf-css--property-default (schema parent-style)
  "Return default value and source for SCHEMA using PARENT-STYLE."
  (let* ((property (egaf-css-property-schema-id schema))
         (values (egaf-css--parent-values parent-style)))
    (if (and (egaf-css-property-schema-inherits schema)
             (plist-member values property))
        (cons (if (egaf-css-computed-style-p parent-style)
                  (plist-get values property)
                (egaf-css--copy-boundary-data (plist-get values property)))
              'inherit)
      (cons (egaf-css-property-schema-initial schema) 'initial))))

(defun egaf-css--wide-default (wide schema parent-style)
  "Resolve non-revert WIDE value for SCHEMA using PARENT-STYLE."
  (pcase (egaf-css--wide-kind wide)
    ('initial (cons (egaf-css-property-schema-initial schema) 'initial))
    ('inherit
     (let ((values (egaf-css--parent-values parent-style))
           (property (egaf-css-property-schema-id schema)))
       (if (plist-member values property)
           (cons (if (egaf-css-computed-style-p parent-style)
                     (plist-get values property)
                   (egaf-css--copy-boundary-data (plist-get values property)))
                 'inherit)
         (cons (egaf-css-property-schema-initial schema) 'initial))))
    ('unset (if (egaf-css-property-schema-inherits schema)
                (egaf-css--wide-default (egaf-css-wide-value 'inherit)
                                    schema parent-style)
              (cons (egaf-css-property-schema-initial schema) 'initial)))))

(defun egaf-css--candidate-provenance (candidate &rest extra)
  "Return public provenance for CANDIDATE followed by EXTRA facts."
  (append
   (if candidate
       (list :source 'declaration
             :selector (egaf-css--copy-boundary-data
                        (egaf-css--candidate-selector candidate))
             :origin (egaf-css--candidate-origin candidate)
             :important (and (egaf-css--candidate-important candidate) t)
             :inline (and (egaf-css--candidate-inline candidate) t)
             :layer (egaf-css--copy-boundary-data
                     (egaf-css--candidate-layer candidate))
             :specificity (copy-sequence
                           (egaf-css--candidate-specificity candidate))
             :scope-distance (egaf-css--candidate-scope-distance candidate)
             :source-order (egaf-css--candidate-source-order candidate)
             :declaration-order (egaf-css--candidate-declaration-order candidate))
     '(:source initial :origin ua))
   extra))

(defun egaf-css--select-custom-candidate
    (candidates inherited property subject resolver)
  "Select custom PROPERTY from CANDIDATES and INHERITED values."
  (let ((remaining candidates) selected winner done)
    (while (and remaining (not done))
      (setq winner (pop remaining))
      (let ((value (egaf-css--resolve-source
                    (egaf-css--candidate-value winner) property subject resolver)))
        (if (not (egaf-css--wide-p value))
            (setq selected value done t)
          (pcase (egaf-css--wide-kind value)
            ('revert (setq remaining
                           (egaf-css--skip-reverted-origin remaining winner)))
            ('revert-layer (setq remaining
                                 (egaf-css--skip-reverted-layer remaining winner)))
            ((or 'inherit 'unset)
             (setq selected (gethash property inherited egaf-css--absent)
                   done t))
            ('initial (setq selected egaf-css--absent done t))))))
    (unless done
      (setq selected (gethash property inherited egaf-css--absent)
            winner nil))
    (cons selected winner)))

(defun egaf-css--custom-candidate-properties (candidate-table)
  "Return custom property keys from CANDIDATE-TABLE in stable order."
  (let (properties)
    (maphash (lambda (property _candidates)
               (when (egaf-css--custom-property-p property)
                 (push property properties)))
             candidate-table)
    (sort properties
          (lambda (left right)
            (string< (symbol-name left) (symbol-name right))))))

(defun egaf-css--custom-raw-table
    (candidate-table parent-style subject resolver provenance-p)
  "Build raw custom properties from CANDIDATE-TABLE.
PARENT-STYLE supplies inheritance.  SUBJECT and RESOLVER handle explicit value
sources.  Retain winner facts when PROVENANCE-P is non-nil."
  (let ((table (make-hash-table :test #'eq)) provenance)
    (cl-loop for (property value) on (egaf-css--parent-custom-properties parent-style)
             by #'cddr
             do (puthash property (egaf-css--copy-boundary-data value) table)
             when provenance-p
             do (setq provenance
                      (plist-put provenance property '(:source inherit))))
    (dolist (property (egaf-css--custom-candidate-properties candidate-table))
      (pcase-let ((`(,value . ,winner)
                   (egaf-css--select-custom-candidate
                    (gethash property candidate-table) table property
                    subject resolver)))
        (if (eq value egaf-css--absent)
            (remhash property table)
          (puthash property value table))
        (when provenance-p
          (setq provenance
                (plist-put provenance property
                           (if winner (egaf-css--candidate-provenance winner)
                             '(:source inherit)))))))
    (list table provenance)))

(defun egaf-css--record-cycle (stack name diagnostics)
  "Record a custom property cycle from STACK through NAME in DIAGNOSTICS."
  (let ((path (reverse (cons name stack))))
    (unless (member (list :type 'variable-cycle :path path) (car diagnostics))
      (push (list :type 'variable-cycle :path path) (car diagnostics)))))

(defun egaf-css--resolve-var-fallback
    (reference raw resolved stack diagnostics)
  "Resolve REFERENCE fallback using RAW, RESOLVED, STACK, and DIAGNOSTICS."
  (if (egaf-css--var-ref-fallback-present-p reference)
      (egaf-css--resolve-variable-value
       (egaf-css--var-ref-fallback reference) raw resolved stack diagnostics)
    egaf-css--invalid))

(defun egaf-css--resolve-custom-property
    (name raw resolved stack diagnostics)
  "Resolve custom property NAME using RAW, RESOLVED, STACK, and DIAGNOSTICS."
  (let ((memo (gethash name resolved egaf-css--absent)))
    (cond ((not (eq memo egaf-css--absent)) memo)
          ((memq name stack)
           (egaf-css--record-cycle stack name diagnostics)
           egaf-css--invalid)
          (t
           (let ((value (gethash name raw egaf-css--absent)))
             (if (eq value egaf-css--absent)
                 egaf-css--invalid
               (let ((answer (egaf-css--resolve-variable-value
                              value raw resolved (cons name stack)
                              diagnostics)))
                 (puthash name answer resolved)
                 answer)))))))

(defun egaf-css--resolve-compound-value
    (value raw resolved stack diagnostics)
  "Resolve custom references recursively inside VALUE.
RAW and RESOLVED are custom-property tables.  STACK detects cycles and
DIAGNOSTICS records them."
  (cond ((functionp value) value)
        ((vectorp value)
         (let ((items (mapcar
                       (lambda (item)
                         (egaf-css--resolve-variable-value
                          item raw resolved stack diagnostics))
                       (append value nil))))
           (if (memq egaf-css--invalid items) egaf-css--invalid (vconcat items))))
        ((consp value)
         (let ((car-value (egaf-css--resolve-variable-value
                           (car value) raw resolved stack diagnostics))
               (cdr-value (egaf-css--resolve-variable-value
                           (cdr value) raw resolved stack diagnostics)))
           (if (or (eq car-value egaf-css--invalid)
                   (eq cdr-value egaf-css--invalid))
               egaf-css--invalid
             (cons car-value cdr-value))))
        (t value)))

(defun egaf-css--resolve-variable-value
    (value raw resolved stack diagnostics)
  "Resolve custom references in VALUE using RAW and RESOLVED tables.
STACK detects cycles and DIAGNOSTICS records them."
  (if (not (egaf-css--var-ref-p value))
      (egaf-css--resolve-compound-value value raw resolved stack diagnostics)
    (let ((answer (egaf-css--resolve-custom-property
                   (egaf-css--var-ref-name value) raw resolved stack diagnostics)))
      (if (eq answer egaf-css--invalid)
          (egaf-css--resolve-var-fallback
           value raw resolved stack diagnostics)
        answer))))

(defun egaf-css--resolved-custom-properties (raw diagnostics)
  "Return resolved custom properties from RAW with DIAGNOSTICS."
  (let ((resolved (make-hash-table :test #'eq)) names result)
    (maphash (lambda (name _value) (push name names)) raw)
    (dolist (name (sort names
                        (lambda (left right)
                          (string< (symbol-name left) (symbol-name right)))))
      (let ((value (egaf-css--resolve-custom-property
                    name raw resolved nil diagnostics)))
        (unless (eq value egaf-css--invalid)
          (setq result (plist-put result name value)))))
    result))

(defun egaf-css--custom-value-tables (custom)
  "Build RAW and RESOLVED tables from computed CUSTOM properties."
  (let ((raw (make-hash-table :test #'eq))
        (resolved (make-hash-table :test #'eq)))
    (cl-loop for (name value) on custom by #'cddr
             do (puthash name value raw)
             do (puthash name value resolved))
    (cons raw resolved)))

(defun egaf-css--resolve-property-value
    (value schema parent-style custom-tables diagnostics)
  "Resolve VALUE for SCHEMA using PARENT-STYLE, CUSTOM-TABLES, and DIAGNOSTICS."
  (cond ((and (egaf-css--wide-p value)
              (memq (egaf-css--wide-kind value) '(initial inherit unset)))
         (egaf-css--wide-default value schema parent-style))
        (t
         (pcase-let ((`(,raw . ,resolved)
                      custom-tables))
           (cons (egaf-css--resolve-variable-value
                  value raw resolved nil diagnostics)
                 'declaration)))))

(defun egaf-css--normalize-property-value (schema value)
  "Normalize and validate VALUE for SCHEMA, or return invalid sentinel."
  (if (eq value egaf-css--invalid)
      value
    (let ((normalized
           (funcall (egaf-css-property-schema-normalizer schema)
                    (egaf-css--copy-boundary-data value))))
      (if (funcall (egaf-css-property-schema-validator schema) normalized)
          (egaf-css--copy-boundary-data normalized)
        egaf-css--invalid))))

(defun egaf-css--compute-candidate-value
    (candidate schema source parent-style custom-tables diagnostics)
  "Resolve CANDIDATE for SCHEMA and computation context.
SOURCE is the already resolved candidate value.  PARENT-STYLE and CUSTOM-TABLES
supply inherited values, and DIAGNOSTICS records variable failures."
  (ignore candidate)
  (let* ((resolved (egaf-css--resolve-property-value
                    source schema parent-style custom-tables diagnostics)))
    (cons (if (eq (cdr resolved) 'declaration)
              (egaf-css--normalize-property-value schema (car resolved))
            (egaf-css--copy-boundary-data (car resolved)))
          (cdr resolved))))

(defun egaf-css--fallback-value (schema parent-style)
  "Return the computed default for SCHEMA using PARENT-STYLE."
  (pcase-let ((`(,value . ,source)
               (egaf-css--property-default schema parent-style)))
    (cons value source)))

(defun egaf-css--resolve-property-candidates
    (schema candidates parent-style custom-tables subject resolver diagnostics)
  "Resolve SCHEMA from ordered CANDIDATES.
PARENT-STYLE and CUSTOM-TABLES supply inherited values.  SUBJECT and RESOLVER
handle explicit sources, and DIAGNOSTICS records variable failures."
  (let ((remaining candidates) winner resolved)
    (while (and remaining (null winner))
      (let* ((candidate (pop remaining))
             (raw (egaf-css--resolve-source
                   (egaf-css--candidate-value candidate)
                   (egaf-css-property-schema-id schema) subject resolver)))
        (cond ((and (egaf-css--wide-p raw) (eq (egaf-css--wide-kind raw) 'revert))
               (setq remaining (egaf-css--skip-reverted-origin
                                remaining candidate)))
              ((and (egaf-css--wide-p raw)
                    (eq (egaf-css--wide-kind raw) 'revert-layer))
               (setq remaining (egaf-css--skip-reverted-layer
                                remaining candidate)))
              (t
               (setq winner candidate
                     resolved
                     (egaf-css--compute-candidate-value
                      candidate schema raw parent-style custom-tables
                      diagnostics))))))
    (let* ((invalid (and winner (eq (car resolved) egaf-css--invalid)))
           (final (if (or (null winner) invalid)
                      (egaf-css--fallback-value schema parent-style)
                    resolved)))
      (list (car final) winner invalid (cdr final)))))

(defun egaf-css--property-provenance (winner invalid source)
  "Return provenance from WINNER, INVALID state, and fallback SOURCE."
  (if winner
      (egaf-css--candidate-provenance
       winner :valid (not invalid)
       :value-source source
       :fallback (and invalid source))
    (list :source source :origin (if (eq source 'initial) 'ua 'inherit))))

(defun egaf-css--compute-property-values
    (schemas table parent-style custom-tables subject resolver diagnostics
             provenance-p)
  "Compute SCHEMAS property values from TABLE and context.
PARENT-STYLE and CUSTOM-TABLES supply inherited values.  SUBJECT and RESOLVER
handle explicit sources.  DIAGNOSTICS records failures; PROVENANCE-P retains
facts."
  (let (values active specified winners provenance)
    (dolist (property (egaf-css--schema-set-order schemas))
      (let ((schema (gethash property (egaf-css--schema-set-table schemas))))
        (unless (egaf-css-property-schema-shorthand schema)
          (pcase-let ((`(,value ,winner ,invalid ,source)
                       (egaf-css--resolve-property-candidates
                        schema (gethash property table) parent-style
                        custom-tables
                        subject resolver diagnostics)))
            (setq values (plist-put values property value))
            (when (or (and winner (not invalid))
                      (and (egaf-css-property-schema-inherits schema)
                           (egaf-css--parent-property-active-p parent-style property)))
              (push property active))
            (when winner
              (push property specified)
              (unless invalid
                (setq winners (plist-put winners property winner))))
            (when provenance-p
              (setq provenance
                    (plist-put provenance property
                               (egaf-css--property-provenance
                                winner invalid source))))))))
    (list values (nreverse active) (nreverse specified) winners provenance)))

(defun egaf-css--validate-rule-declarations (schemas rule)
  "Validate canonical declarations in RULE against SCHEMAS."
  (unless (egaf-css--declaration-list-p (egaf-css-rule-declarations rule))
    (signal 'egaf-css-invalid-rule (list :declarations rule)))
  (cl-loop for (property _value) on (egaf-css-rule-declarations rule) by #'cddr
           do (egaf-css--validate-declaration-property schemas property)
           for schema = (egaf-css--schema-for schemas property)
           when (and schema (egaf-css-property-schema-shorthand schema))
           do (signal 'egaf-css-invalid-rule (list :shorthand-snapshot property))))

(defun egaf-css--validate-rule-snapshot (schemas rule)
  "Return RULE after validating it against SCHEMAS."
  (unless (egaf-css-rule-p rule)
    (signal 'egaf-css-invalid-rule (list :rule rule)))
  (egaf-css--validate-selector (egaf-css-rule-selector rule))
  (when (egaf-css-rule-scope rule)
    (egaf-css--validate-selector (egaf-css-rule-scope rule)))
  (egaf-css--validate-origin (egaf-css-rule-origin rule))
  (unless (natnump (egaf-css-rule-source-order rule))
    (signal 'egaf-css-invalid-rule (list :source-order rule)))
  (egaf-css--validate-rule-declarations schemas rule)
  rule)

(defun egaf-css--active-rules (schemas stylesheet rules)
  "Return active rules for SCHEMAS from STYLESHEET or RULES."
  (when (and stylesheet rules)
    (signal 'egaf-css-invalid-rule (list :stylesheet-and-rules)))
  (let ((active (cond (stylesheet
                       (egaf-css--stylesheet-check stylesheet)
                       (egaf-css--stylesheet-rules stylesheet))
                      (rules rules))))
    (when rules
      (mapc (lambda (rule) (egaf-css--validate-rule-snapshot schemas rule)) active))
    active))

(cl-defun egaf-css-compute-style
    (schemas subject &key stylesheet rules declarations parent-style
             adapter provenance value-resolver scopes)
  "Compute a deterministic style for SUBJECT using SCHEMAS.
STYLESHEET or RULES supplies validated rules.  DECLARATIONS are inline.
PARENT-STYLE may be another computed style or a values plist.  ADAPTER exposes
caller-owned subjects.  PROVENANCE retains winner facts.  VALUE-RESOLVER, when
non-nil, is the only function allowed to evaluate caller-owned value sources;
it receives VALUE, PROPERTY, and SUBJECT.  Mutable VALUE data is detached
from the declaration; functions retain their identity."
  (egaf-css--schema-set-check schemas)
  (let ((adapter (or adapter egaf-css-default-subject-adapter)))
    (unless (egaf-css-subject-adapter-p adapter)
      (signal 'wrong-type-argument (list 'egaf-css-subject-adapter-p adapter)))
    (let* ((rules (egaf-css--active-rules schemas stylesheet rules))
           (table (egaf-css--group-candidates
                   (egaf-css--collect-candidates
                    schemas subject adapter declarations rules scopes)))
           (diagnostics (list nil))
           (raw-facts (egaf-css--custom-raw-table
                       table parent-style subject value-resolver provenance))
           (custom (egaf-css--resolved-custom-properties
                    (car raw-facts) diagnostics)))
      (let ((custom-tables (egaf-css--custom-value-tables custom)))
        (pcase-let ((`(,values ,active ,specified ,winners ,property-facts)
                   (egaf-css--compute-property-values
                    schemas table parent-style custom-tables subject value-resolver
                    diagnostics provenance)))
          (egaf-css--make-computed-style
           :schemas schemas :values values :custom-properties custom
           :active-properties active
           :specified-properties specified
           :winners winners
           :provenance (and provenance
                            (append (cadr raw-facts) property-facts))
           :diagnostics (nreverse (car diagnostics))))))))

(cl-defun egaf-css-computed-style-copy-with-values
    (style values &key active-properties specified-properties)
  "Return STYLE copied with replacement VALUES and optional metadata.

This is a narrow immutable-style transformation for consumers that have
already proved selector/cascade facts unchanged and only need to propagate a
safe computed-value delta.  Omitted ACTIVE-PROPERTIES and
SPECIFIED-PROPERTIES retain STYLE's metadata; all mutable values are copied at
the public boundary."
  (unless (egaf-css-computed-style-p style)
    (signal 'wrong-type-argument (list 'egaf-css-computed-style-p style)))
  (let ((copy (copy-egaf-css-computed-style style)))
    (setf (egaf-css--computed-style-values copy)
          (egaf-css--copy-boundary-data values))
    (when active-properties
      (setf (egaf-css--computed-style-active-properties copy)
            (egaf-css--copy-boundary-data active-properties)))
    (when specified-properties
      (setf (egaf-css--computed-style-specified-properties copy)
            (egaf-css--copy-boundary-data specified-properties)))
    copy))

(defun egaf-css--computed-style-check (style)
  "Return STYLE or signal when it is not a computed style."
  (unless (egaf-css-computed-style-p style)
    (signal 'wrong-type-argument (list 'egaf-css-computed-style-p style)))
  style)

(defun egaf-css-computed-style-values (style)
  "Return a defensive values plist from computed STYLE."
  (egaf-css--computed-style-check style)
  (egaf-css--copy-boundary-data (egaf-css--computed-style-values style)))

(defun egaf-css-computed-style-custom-properties (style)
  "Return a defensive custom property plist from computed STYLE."
  (egaf-css--computed-style-check style)
  (egaf-css--copy-boundary-data
   (egaf-css--computed-style-custom-properties style)))

(defun egaf-css-computed-style-active-properties (style)
  "Return actively supplied property identifiers from computed STYLE."
  (egaf-css--computed-style-check style)
  (egaf-css--copy-boundary-data
   (egaf-css--computed-style-active-properties style)))

(defun egaf-css-computed-style-specified-properties (style)
  "Return property identifiers with cascade winners from computed STYLE."
  (egaf-css--computed-style-check style)
  (egaf-css--copy-boundary-data
   (egaf-css--computed-style-specified-properties style)))

(defun egaf-css-computed-style-precedence-winner (style properties)
  "Return the highest-precedence declared property in PROPERTIES for STYLE.
PROPERTIES may use canonical IDs or aliases from STYLE's schema set.  Nil is
returned when none has a cascade winner.  The comparison reuses EGAF-CSS's exact
cascade ordering and does not require public provenance materialization."
  (setq style (egaf-css--computed-style-check style))
  (let ((schemas (egaf-css--computed-style-schemas style))
        (winners (egaf-css--computed-style-winners style))
        winner-property winner)
    (dolist (property properties winner-property)
      (let* ((canonical
              (or (egaf-css-schema-set-canonical-id schemas property)
                  (signal 'egaf-css-invalid-declaration
                          (list :unknown-property property))))
             (candidate (plist-get winners canonical)))
        (when (and candidate
                   (or (null winner)
                       (egaf-css--candidate-higher-p candidate winner)))
          (setq winner-property canonical
                winner candidate))))))

(defun egaf-css-computed-style-provenance (style)
  "Return defensive winner provenance from computed STYLE."
  (egaf-css--computed-style-check style)
  (egaf-css--copy-boundary-data (egaf-css--computed-style-provenance style)))

(defun egaf-css-computed-style-diagnostics (style)
  "Return defensive diagnostics from computed STYLE."
  (egaf-css--computed-style-check style)
  (egaf-css--copy-boundary-data (egaf-css--computed-style-diagnostics style)))

(defun egaf-css-computed-style-value (style property &optional fallback)
  "Return PROPERTY from computed STYLE, or FALLBACK when absent."
  (setq style (egaf-css--computed-style-check style))
  (let* ((schemas (egaf-css--computed-style-schemas style))
         (canonical (or (egaf-css-schema-set-canonical-id schemas property)
                        property))
         (values (egaf-css--computed-style-values style)))
    (if (plist-member values canonical)
        (egaf-css--copy-boundary-data (plist-get values canonical))
      fallback)))

(defun egaf-css-computed-style-property-fact (style property)
  "Return one immutable computed fact for PROPERTY in STYLE, or nil."
  (setq style (egaf-css--computed-style-check style))
  (let* ((schemas (egaf-css--computed-style-schemas style))
         (canonical (egaf-css-schema-set-canonical-id schemas property))
         (schema (and canonical
                      (gethash canonical (egaf-css--schema-set-table schemas))))
         (values (egaf-css--computed-style-values style)))
    (when (and schema (plist-member values canonical))
      (egaf-css--make-computed-property-fact
       :property canonical
       :value (egaf-css--copy-boundary-data (plist-get values canonical))
       :owner (egaf-css-property-schema-owner schema)
       :impacts (egaf-css--copy-boundary-data
                 (egaf-css-property-schema-impacts schema))
       :projections (egaf-css--copy-boundary-data
                     (egaf-css-property-schema-projections schema))
       :provenance
       (egaf-css--copy-boundary-data
        (plist-get (egaf-css--computed-style-provenance style) canonical))
       :metadata (egaf-css--copy-boundary-data
                  (egaf-css-property-schema-metadata schema))))))

(defun egaf-css-computed-style-present-p (style property)
  "Return non-nil when PROPERTY is actively supplied in computed STYLE."
  (setq style (egaf-css--computed-style-check style))
  (memq (or (egaf-css-schema-set-canonical-id
             (egaf-css--computed-style-schemas style) property)
            property)
        (egaf-css--computed-style-active-properties style)))

(defun egaf-css-computed-style-specified-p (style property)
  "Return non-nil when PROPERTY has a cascade winner in computed STYLE."
  (setq style (egaf-css--computed-style-check style))
  (memq (or (egaf-css-schema-set-canonical-id
             (egaf-css--computed-style-schemas style) property)
            property)
        (egaf-css--computed-style-specified-properties style)))

(provide 'egaf-css-cascade)
;;; egaf-css-cascade.el ends here
