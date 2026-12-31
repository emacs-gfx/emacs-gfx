;;; egaf-css.el --- EGAF CSS rules, GUI property schema & node tree cascade -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Complete ECSS integration for EGAF's 2D pixel-exact GPU engine:
;; - Rule & `.ecss' file readers (`egaf-css-validate-rules', `egaf-css-read-rules',
;;   `egaf-css-file-read')
;; - Complete 2D GUI property schema (`egaf-css-gui-schemas') covering Flex,
;;   2D Track Grid, typography, 4-corner border-radius, multi-layer shadows,
;;   gradients, GPU transforms, rings, transitions, and `--*' custom properties
;; - Declarative stylesheet builder (`egaf-stylesheet') and direct `egaf-node'
;;   tree cascade (`egaf-css-cascade-tree').

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'elisp-mode)
(require 'egaf-node)
(require 'egaf-css-selector)
(require 'egaf-css-cascade)



(defvar read-eval)

(defun egaf-css-validate-rules (rules)
  "Validate ordered static RULES and return them without evaluating values.
RULES is a proper list of (SELECTOR PROPERTY VALUE ...) rules.  SELECTOR is
an EGAF-CSS selector string; PROPERTY is a non-nil symbol.  Empty lists and
empty declarations are allowed.  Property names and values are validated
later against the consumer's schema.  No input is mutated."
  (unless (proper-list-p rules)
    (user-error "EGAF-CSS rules must be a proper list"))
  (dolist (rule rules)
    (unless (and (consp rule) (proper-list-p rule) (stringp (car rule))
                 (zerop (% (length (cdr rule)) 2)))
      (user-error "Invalid EGAF-CSS rule: %S" rule))
    (egaf-css-selector-parse (car rule))
    (cl-loop for (property _value) on (cdr rule) by #'cddr
             unless (and property (symbolp property))
             do (user-error "EGAF-CSS property must be a non-nil symbol: %S" property)))
  rules)

(defun egaf-css-read-rules (source)
  "Read exactly one inert rule list from string SOURCE.
Comments and whitespace are allowed around the list.  Empty input,
wrappers, trailing expressions and malformed rules are rejected.  This
never evaluates Lisp or calls declaration values.  Property semantics are
validated by the consumer's schema after reading."
  (with-temp-buffer
    (set-syntax-table emacs-lisp-mode-syntax-table)
    (insert source)
    (goto-char (point-min))
    (let* ((read-eval nil)
           (form (read (current-buffer))))
      (forward-comment (point-max))
      (unless (eobp)
        (user-error "EGAF-CSS source must contain one rule list"))
      (egaf-css-validate-rules form))))

(defun egaf-css-file-read (file)
  "Read FILE as one inert rule list through `egaf-css-read-rules'.
FILE must be readable.  Return the rules in source order; no outer quote
or styles wrapper is accepted.  No declaration value is evaluated."
  (unless (file-readable-p file)
    (user-error "EGAF-CSS file is not readable: %s" file))
  (with-temp-buffer
    (insert-file-contents file)
    (egaf-css-read-rules (buffer-string))))


;;;; Built-in 2D Pixel GUI Property Schema & Stylesheet Helpers

(defconst egaf-css--gui-property-specs
  '(;; Layout & Flex / 2D Track Grid
    (egaf/display          (:display)                         nil     nil (layout))
    (egaf/direction        (:direction :flex-direction)       nil     nil (layout))
    (egaf/width            (:width)                           nil     nil (layout))
    (egaf/height           (:height)                          nil     nil (layout))
    (egaf/min-width        (:min-width)                       nil     nil (layout))
    (egaf/max-width        (:max-width)                       nil     nil (layout))
    (egaf/min-height       (:min-height)                      nil     nil (layout))
    (egaf/max-height       (:max-height)                      nil     nil (layout))
    (egaf/aspect-ratio     (:aspect-ratio)                    nil     nil (layout))
    (egaf/padding          (:padding)                         nil     nil (layout))
    (egaf/padding-top      (:padding-top)                     nil     nil (layout))
    (egaf/padding-right    (:padding-right)                   nil     nil (layout))
    (egaf/padding-bottom   (:padding-bottom)                  nil     nil (layout))
    (egaf/padding-left     (:padding-left)                    nil     nil (layout))
    (egaf/margin           (:margin)                          nil     nil (layout))
    (egaf/margin-top       (:margin-top)                      nil     nil (layout))
    (egaf/margin-right     (:margin-right)                    nil     nil (layout))
    (egaf/margin-bottom    (:margin-bottom)                   nil     nil (layout))
    (egaf/margin-left      (:margin-left)                     nil     nil (layout))
    (egaf/gap              (:gap)                             nil     nil (layout))
    (egaf/row-gap          (:row-gap)                         nil     nil (layout))
    (egaf/col-gap          (:col-gap :column-gap)             nil     nil (layout))
    (egaf/flex             (:flex)                            nil     nil (layout))
    (egaf/flex-shrink      (:flex-shrink)                     nil     nil (layout))
    (egaf/flex-basis       (:flex-basis)                      nil     nil (layout))
    (egaf/no-stretch       (:no-stretch)                      nil     nil (layout))
    (egaf/align            (:align :align-items)              nil     nil (layout))
    (egaf/align-self       (:align-self)                      nil     nil (layout))
    (egaf/justify          (:justify :justify-content)        nil     nil (layout))
    (egaf/wrap             (:wrap :flex-wrap)                 nil     nil (layout))
    (egaf/cols             (:cols :columns :grid-template-columns) nil nil (layout))
    (egaf/min-col-width    (:min-col-width)                   nil     nil (layout))
    (egaf/col              (:col :grid-column)                nil     nil (layout))
    (egaf/row              (:row :grid-row)                   nil     nil (layout))
    (egaf/col-span         (:col-span)                        nil     nil (layout))
    (egaf/row-span         (:row-span)                        nil     nil (layout))
    (egaf/position         (:position)                        nil     nil (layout))
    (egaf/top              (:top)                             nil     nil (layout))
    (egaf/right            (:right)                           nil     nil (layout))
    (egaf/bottom           (:bottom)                          nil     nil (layout))
    (egaf/left             (:left)                            nil     nil (layout))
    (egaf/z                (:z :z-index)                      nil     nil (paint))
    (egaf/overflow         (:overflow)                        nil     nil (layout))
    (egaf/overflow-x       (:overflow-x)                      nil     nil (layout))
    (egaf/overflow-y       (:overflow-y)                      nil     nil (layout))
    (egaf/overscroll       (:overscroll :overscroll-behavior) nil     nil (layout))
    (egaf/clip             (:clip)                            nil     nil (paint))
    ;; Box Paint, Gradients, 4-Corner Radius, Shadows, Transforms & Motion
    (egaf/bg               (:bg :background-color :background) nil    nil (paint))
    (egaf/gradient         (:gradient :background-gradient)   nil     nil (paint))
    (egaf/border           (:border)                          nil     nil (paint))
    (egaf/border-width     (:border-width)                    nil     nil (paint))
    (egaf/border-top       (:border-top)                      nil     nil (paint))
    (egaf/border-right     (:border-right)                    nil     nil (paint))
    (egaf/border-bottom    (:border-bottom)                   nil     nil (paint))
    (egaf/border-left      (:border-left)                     nil     nil (paint))
    (egaf/radius           (:radius :border-radius)           nil     nil (paint))
    (egaf/ring             (:ring :outline)                   nil     nil (paint))
    (egaf/shadow           (:shadow :box-shadow)              nil     nil (paint))
    (egaf/transform        (:transform)                       nil     nil (paint))
    (egaf/opacity          (:opacity)                         nil     nil (paint))
    (egaf/cursor           (:cursor :pointer)                 nil     nil (paint))
    (egaf/transition       (:transition)                      nil     nil (paint))
    ;; Inherited & Local Typography
    (egaf/color            (:color)                           nil     t   (paint))
    (egaf/font             (:font :font-family)               nil     t   (layout))
    (egaf/size             (:size :font-size)                 nil     t   (layout))
    (egaf/weight           (:weight :font-weight)             nil     t   (layout))
    (egaf/italic           (:italic :font-style)              nil     t   (layout))
    (egaf/underline        (:underline)                       nil     nil (paint))
    (egaf/strike           (:strike)                          nil     nil (paint))
    (egaf/line-height      (:line-height)                     nil     t   (layout))
    (egaf/letter-spacing   (:letter-spacing)                  nil     t   (layout))
    (egaf/transform-text   (:transform-text :text-transform)  nil     t   (layout))
    (egaf/ellipsis         (:ellipsis)                        nil     nil (layout))
    (egaf/max-lines        (:max-lines)                       nil     nil (layout)))
  "Compact specification table for `egaf-css-gui-schemas'.")

(defconst egaf-css--canonical-to-prop
  (let ((ht (make-hash-table :test #'eq)))
    (dolist (spec egaf-css--gui-property-specs)
      (puthash (nth 0 spec) (car (nth 1 spec)) ht))
    ht)
  "Map canonical `egaf/*' schema ID back to primary EGAF node prop keyword.")

(defconst egaf-css-gui-package
  (egaf-css-schema-package-create
   'egaf
   (mapcar (lambda (spec)
             (list :id (nth 0 spec)
                   :aliases (nth 1 spec)
                   :initial (nth 2 spec)
                   :inherits (nth 3 spec)
                   :impacts (nth 4 spec)))
           egaf-css--gui-property-specs))
  "Default EGAF 2D pixel GUI property schema package.")

(defvar egaf-css-gui-schemas
  (egaf-css-schema-set-compose egaf-css-gui-package)
  "Active composed EGAF CSS schema set.")

(defun egaf-css-register-schema-package (package)
  "Compose custom `egaf-css-schema-package' PACKAGE into `egaf-css-gui-schemas'."
  (setq egaf-css-gui-schemas
        (egaf-css-schema-set-compose egaf-css-gui-package package)))

(defun egaf-css--normalize-custom-prop (sym)
  "Normalize SYM (`:--foo', `--foo', or `:foo' for vars) to `--foo' symbol."
  (cond
   ((not (symbolp sym)) sym)
   ((string-prefix-p "--" (symbol-name sym)) sym)
   ((string-prefix-p ":--" (symbol-name sym))
    (intern (substring (symbol-name sym) 1)))
   (t sym)))

(defun egaf-css--normalize-rule-val (val)
  "Normalize inert `(var --foo ...)' or `(egaf-css-var --foo ...)' in VAL."
  (cond
   ((and (consp val) (memq (car val) '(var egaf-css-var)))
    (let* ((raw-name (cadr val))
           (nm (if (and (consp raw-name) (eq (car raw-name) 'quote))
                   (cadr raw-name)
                 raw-name))
           (csym (egaf-css--normalize-custom-prop
                  (if (keywordp nm)
                      (intern (concat "--" (substring (symbol-name nm) 1)))
                    nm)))
           (has-fb (cddr val))
           (fb (and has-fb (egaf-css--normalize-rule-val (nth 2 val)))))
      (if has-fb
          (egaf-css-var csym fb)
        (egaf-css-var csym))))
   ((and (consp val) (eq (car val) 'important))
    (egaf-css-important (egaf-css--normalize-rule-val (cadr val))))
   (t val)))

(defun egaf-css--normalize-decls (decls)
  "Normalize custom-property keys and `var' references in declaration list DECLS."
  (let ((out nil)
        (p decls))
    (while p
      (let ((k (egaf-css--normalize-custom-prop (car p)))
            (v (egaf-css--normalize-rule-val (cadr p))))
        (setq out (cons v (cons k out))))
      (setq p (cddr p)))
    (nreverse out)))

(defun egaf-stylesheet (&rest rules)
  "Compile RULES `(SELECTOR PROP VAL ...)' into an `egaf-css-stylesheet'.
Accepts either individual rule arguments or a single list of rules.
Inside rule declarations, both `(var --name fallback)' and
`(egaf-css-var \\='--name fallback)' are supported."
  (let* ((flat (if (and (= (length rules) 1)
                        (consp (car rules))
                        (consp (caar rules)))
                   (car rules)
                 rules))
         (sheet (egaf-css-stylesheet-create)))
    (dolist (rule flat)
      (when (and (consp rule) (stringp (car rule)))
        (egaf-css-stylesheet-add-rule
         sheet egaf-css-gui-schemas (car rule)
         (egaf-css--normalize-decls (cdr rule)))))
    sheet))

(defun egaf-css--node-classes (props)
  "Extract string class list from node PROPS `:class'."
  (let ((c (plist-get props :class)))
    (cond
     ((null c) nil)
     ((symbolp c) (list (symbol-name c)))
     ((stringp c) (split-string c "[ \t]+" t))
     ((listp c)
      (cl-loop for item in c
               when item
               collect (if (symbolp item) (symbol-name item) (format "%s" item)))))))

(defun egaf-css--node-states (props)
  "Extract active CSS pseudo-state strings from node PROPS."
  (let ((st nil))
    (when (plist-get props :disabled) (push "disabled" st))
    (when (plist-get props :selected) (push "selected" st))
    (when (plist-get props :checked)  (push "checked" st))
    (when (plist-get props :active-state) (push "active" st))
    (when (plist-get props :focused-state) (push "focus" st))
    (when (plist-get props :hovered-state) (push "hover" st))
    st))

(defun egaf-css--ast-has-state-p (ast state-name)
  "Return non-nil when normalized selector AST references `(:state STATE-NAME)'."
  (and (consp ast)
       (if (eq (car ast) :state)
           (equal (cadr ast) state-name)
         (cl-some (lambda (sub) (egaf-css--ast-has-state-p sub state-name))
                  (cdr ast)))))

(defun egaf-css--sheet-has-pseudo-p (sheet pseudo-name)
  "Return non-nil when SHEET has any rule targeting `:PSEUDO-NAME'."
  (cl-some (lambda (rule)
             (egaf-css--ast-has-state-p (egaf-css-rule-selector rule) pseudo-name))
           (egaf-css-stylesheet-rules sheet)))

(defun egaf-css--extract-inline-decls (props)
  "Extract schema-recognized & `--*' custom property declarations from PROPS."
  (let ((decls nil)
        (p props))
    (while p
      (let* ((raw-k (car p))
             (k (egaf-css--normalize-custom-prop raw-k))
             (v (egaf-css--normalize-rule-val (cadr p))))
        (when (and (symbolp k)
                   (or (string-prefix-p "--" (symbol-name k))
                       (and (not (null v))
                            (egaf-css-schema-set-canonical-id egaf-css-gui-schemas k))))
          (setq decls (cons v (cons k decls)))))
      (setq p (cddr p)))
    (nreverse decls)))

(defun egaf-css-cascade-tree (root stylesheet &optional custom-vars)
  "Cascade STYLESHEET (`egaf-css-stylesheet' or rule list) across `egaf-node' ROOT.
Optional CUSTOM-VARS is a plist of root `--*' custom properties.
Returns a new `egaf-node' tree with cascaded properties applied cleanly."
  (if (or (null root) (null stylesheet))
      root
    (let* ((sheet (if (egaf-css-stylesheet-p stylesheet)
                      stylesheet
                    (egaf-stylesheet stylesheet)))
           (has-hov (egaf-css--sheet-has-pseudo-p sheet "hover"))
           (has-act (egaf-css--sheet-has-pseudo-p sheet "active"))
           (has-foc (egaf-css--sheet-has-pseudo-p sheet "focus"))
           (norm-vars (and custom-vars (egaf-css--normalize-decls custom-vars)))
           (subj-to-node (make-hash-table :test #'eq)))
      (cl-labels
          ((build-subj (node parent-subj)
             (let* ((props (egaf-node-props node))
                    (id-raw (egaf-node-id node))
                    (id-str (and id-raw (if (symbolp id-raw) (symbol-name id-raw)
                                          (format "%s" id-raw))))
                    (subj (egaf-css-subject-create
                           :type (symbol-name (egaf-node-type node))
                           :id id-str
                           :classes (egaf-css--node-classes props)
                           :states (egaf-css--node-states props)
                           :parent parent-subj)))
               (puthash subj node subj-to-node)
               (when (memq (egaf-node-type node) '(box grid scroll portal))
                 (let ((ch-subjs (mapcar (lambda (ch) (build-subj ch subj))
                                         (egaf-node-children node))))
                   (when ch-subjs
                     (egaf-css-subject-set-children subj ch-subjs))))
               subj))
           (apply-subj (subj parent-computed is-root)
             (let* ((node (gethash subj subj-to-node))
                    (raw-props (egaf-node-props node))
                    (inline-decls (append (when (and is-root norm-vars) norm-vars)
                                          (egaf-css--extract-inline-decls raw-props)))
                    (computed (egaf-css-compute-style
                               egaf-css-gui-schemas subj
                               :stylesheet sheet
                               :declarations inline-decls
                               :parent-style parent-computed))
                    (active-ids (egaf-css-computed-style-active-properties computed))
                    (new-props (copy-sequence raw-props)))
               (dolist (cid active-ids)
                 (when-let* ((prop-kw (gethash cid egaf-css--canonical-to-prop)))
                   (let ((val (egaf-css-computed-style-value computed cid)))
                     (unless (null val)
                       (setq new-props (plist-put new-props prop-kw val))))))
               ;; Synthesize `:hover', `:active', `:focus' deltas for 60 FPS GPU scene
               (dolist (pair (list (and has-hov (cons "hover" :hover))
                                   (and has-act (cons "active" :active))
                                   (and has-foc (cons "focus" :focus))))
                 (when pair
                   (let* ((st-name (car pair))
                          (prop-target (cdr pair))
                          (orig-states (egaf-css-subject-states subj)))
                     (unless (member st-name orig-states)
                       (setf (egaf-css-subject-states subj) (cons st-name orig-states))
                       (let ((st-comp (unwind-protect
                                          (egaf-css-compute-style
                                           egaf-css-gui-schemas subj
                                           :stylesheet sheet
                                           :declarations inline-decls
                                           :parent-style parent-computed)
                                        (setf (egaf-css-subject-states subj) orig-states)))
                             (delta nil))
                         (dolist (cid (egaf-css-computed-style-active-properties st-comp))
                           (when-let* ((pkw (gethash cid egaf-css--canonical-to-prop)))
                             (let ((v-st (egaf-css-computed-style-value st-comp cid))
                                   (v-base (egaf-css-computed-style-value computed cid)))
                               (unless (or (null v-st) (equal v-st v-base))
                                 (setq delta (plist-put delta pkw v-st))))))
                         (when delta
                           (let ((existing (plist-get new-props prop-target)))
                             (setq new-props
                                   (plist-put new-props prop-target
                                              (append delta existing))))))))))
               (let ((ch-subjs (egaf-css-subject-children subj)))
                 (egaf--node-make
                  :type (if (eq (egaf-node-type node) 'box)
                            (egaf--infer-box-type 'box new-props)
                          (egaf-node-type node))
                  :key (egaf-node-key node)
                  :id (egaf-node-id node)
                  :props new-props
                  :children (if ch-subjs
                                (mapcar (lambda (cs) (apply-subj cs computed nil))
                                        ch-subjs)
                              (egaf-node-children node)))))))
        (let ((root-subj (build-subj root nil)))
          (apply-subj root-subj nil t))))))

(provide 'egaf-css)
;;; egaf-css.el ends here
