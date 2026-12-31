;;; egaf-node.el --- Universal declarative UI & vector AST for EGAF -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Universal, headless declarative UI element AST and S-exp constructors.
;; Covers the unified CSS-equivalent box model (`egaf-box' + `vstack',
;; `hstack', `zstack', `grid', `scroll', `portal' shorthands), rich inline
;; multi-span text flow (`egaf-rich-text'), single-run text (`egaf-text'),
;; `<svg viewBox>'-equivalent GPU vector graphics (`egaf-vector'), native
;; in-canvas editable text (`egaf-editable'), images, icons, shapes, spacers,
;; dividers, and `:draw' custom procedural GPU escape hatches.

;;; Code:

(require 'cl-lib)

(cl-defstruct (egaf-node (:constructor egaf--node-make) (:copier nil))
  "Immutable declarative UI element in an EGAF tree."
  type      ; box, grid, scroll, portal, provide, component, text, rich-text,
            ; editable, vector, image, icon, shape, spacer, divider
  key       ; optional stable reconciliation key
  id        ; optional semantic ID for focus, hit, anchor, or layout queries
  props     ; keyword plist of layout, style, transition, and event attributes
  children) ; flat list of child `egaf-node' structs (or vector/span specs)

(defun egaf--split-props-and-children (args)
  "Split leading `:KEY VAL' pairs in ARGS from trailing child arguments.
Returns `(PROPS . RAW-CHILDREN)'."
  (let ((props nil)
        (rest args))
    (while (and rest (keywordp (car rest)) (consp (cdr rest)))
      (setq props (cons (cadr rest) (cons (car rest) props))
            rest (cddr rest)))
    (cons (nreverse props) rest)))

(defun egaf--flatten-children (raw)
  "Flatten nested lists in RAW, dropping nil and coercing bare strings to text."
  (let ((out nil))
    (cl-labels
        ((walk (item)
           (cond
            ((null item) nil)
            ((egaf-node-p item) (push item out))
            ((stringp item)
             (push (egaf--node-make :type 'text
                                    :props (list :text item)
                                    :children nil)
                   out))
            ((listp item)
             (dolist (sub item) (walk sub)))
            (t nil))))
      (walk raw))
    (nreverse out)))

(defun egaf--infer-box-type (default-type props)
  "Infer effective container node type from DEFAULT-TYPE and PROPS."
  (cond
   ((eq (plist-get props :position) 'portal) 'portal)
   ((or (memq (plist-get props :overflow) '(scroll auto))
        (memq (plist-get props :overflow-x) '(scroll auto))
        (memq (plist-get props :overflow-y) '(scroll auto)))
    'scroll)
   ((or (eq (plist-get props :display) 'grid)
        (and (eq default-type 'box)
             (or (plist-member props :cols)
                 (plist-member props :columns)
                 (plist-member props :min-col-width))))
    'grid)
   (t default-type)))

(defun egaf--make-container (type base-props args)
  "Construct a container node of TYPE merging ARGS over BASE-PROPS."
  (let* ((split (egaf--split-props-and-children args))
         (user-props (car split))
         (props (if base-props (append user-props base-props) user-props))
         (eff-type (egaf--infer-box-type type props))
         (children (egaf--flatten-children (cdr split)))
         (key (or (plist-get props :key) (plist-get props :id)))
         (id (plist-get props :id)))
    (egaf--node-make :type eff-type :key key :id id :props props :children children)))

;;;; Universal Declarative Box & Layout Constructors

(defun egaf-box (&rest args)
  "Create a universal layout and paint container from ARGS.
Supports `:display' (`flex', `grid', `none'), `:direction' (`column', `row',
`row-reverse', `column-reverse', `z'), `:width', `:height', `:min-width',
`:max-width', `:min-height', `:max-height', `:aspect-ratio', `:margin',
`:padding', `:gap', `:row-gap', `:col-gap', `:flex', `:flex-shrink',
`:flex-basis', `:align', `:align-self', `:justify', `:wrap', `:cols',
`:col', `:row', `:col-span', `:row-span', `:overflow', `:overflow-x',
`:overflow-y', `:overscroll' (`contain', `none', `auto'), `:position'
\(`relative', `absolute', `sticky', `portal'),
`:top', `:right', `:bottom', `:left', `:z', `:clip', `:class', `:vars',
`:bg', `:gradient', `:border', `:border-width', `:border-top',
`:border-right', `:border-bottom', `:border-left', `:ring', `:radius'
\(uniform float or 4-corner `(TL TR BR BL)'), `:shadow' (preset or multi-layer
shadow list), `:transform' (`(:tx :ty :scale)'), `:opacity', `:transition',
`:hover', `:active', `:focus', `:focus-visible', `:disabled', `:selected',
`:checked', `:container', `:draw' (procedural GPU callback), `:keymap',
`:focusable', `:focus-trap', and Capture/Bubble pointer/wheel/drag handlers."
  (egaf--make-container 'box nil args))

(defun egaf-vstack (&rest args)
  "Create a vertical flex stack container (`:direction column') from ARGS."
  (egaf--make-container 'box '(:direction column) args))

(defun egaf-hstack (&rest args)
  "Create a horizontal flex stack container (`:direction row') from ARGS."
  (egaf--make-container 'box '(:direction row) args))

(defun egaf-zstack (&rest args)
  "Create a layered overlay stack (`:direction z') from ARGS."
  (egaf--make-container 'box '(:direction z) args))

(defun egaf-grid (&rest args)
  "Create a 2D track or responsive multi-column grid container from ARGS.
Accepts `:cols' as integer, track template list `(220 (:fr 2) (:fr 1) auto)',
or responsive `:min-col-width'; children accept `:col-span' and `:row-span'."
  (egaf--make-container 'grid nil args))

(defun egaf-scroll (&rest args)
  "Create a 2D GPU-clipped scrollable viewport container from ARGS."
  (egaf--make-container 'scroll nil args))

(defun egaf-portal (&rest args)
  "Create a top-level overlay portal escaping parent scroll and clip bounds.
Accepts `:anchor', `:x', `:y', `:placement', `:offset', `:flip', `:backdrop',
`:on-dismiss', `:focus-trap', and `:z' (default 120)."
  (egaf--make-container 'portal '(:z 120 :flip t) args))

(defun egaf--make-provide-node (context-plist children)
  "Internal constructor for a `provide' context/vars cascade node."
  (egaf--node-make :type 'provide
                   :props (list :context context-plist)
                   :children (egaf--flatten-children children)))

;;;; Typography & Rich Inline Flow Primitives

(defun egaf-text (content &rest props)
  "Create a native GPU text leaf node displaying CONTENT with style PROPS.
Supports `:size', `:font', `:weight', `:italic', `:underline', `:strike',
`:color', `:line-height', `:letter-spacing', `:transform-text' (`uppercase',
`lowercase'), `:align', `:valign', `:wrap', `:max-lines', `:ellipsis', and
`:selectable'."
  (let* ((raw (cond ((stringp content) content)
                    ((null content) "")
                    (t (format "%s" content))))
         (xf (plist-get props :transform-text))
         (str (pcase xf
                ('uppercase (upcase raw))
                ('lowercase (downcase raw))
                (_ raw)))
         (pl (append (list :text str) props)))
    (egaf--node-make :type 'text
                     :key (or (plist-get pl :key) (plist-get pl :id))
                     :id (plist-get pl :id)
                     :props pl
                     :children nil)))

(defun egaf--flatten-spans (raw)
  "Flatten nested span specs in RAW into normalized span plists or nodes."
  (let ((out nil))
    (cl-labels
        ((walk (item)
           (cond
            ((null item) nil)
            ((stringp item)
             (unless (string-empty-p item)
               (push (list :text item) out)))
            ((egaf-node-p item)
             (push item out))
            ((and (consp item) (keywordp (car item)))
             (push item out))
            ((listp item)
             (dolist (sub item) (walk sub))))))
      (walk raw))
    (nreverse out)))

(defun egaf-rich-text (&rest args)
  "Create a multi-span inline rich-text flow paragraph from ARGS.
Leading `:KEY VAL' pairs configure paragraph defaults (`:size', `:font',
`:color', `:line-height', `:align', `:gap', `:width', `:flex', `:class').
Trailing arguments are strings, span plists `(:text STR :weight bold :italic t
:font FAM :color COL :bg BG :border BD :padding (V H) :radius R :on-click FN)',
or inline `egaf-node' elements."
  (let* ((split (egaf--split-props-and-children args))
         (props (car split))
         (spans (egaf--flatten-spans (cdr split)))
         (key (or (plist-get props :key) (plist-get props :id))))
    (egaf--node-make :type 'rich-text
                     :key key
                     :id (plist-get props :id)
                     :props (plist-put (copy-sequence props) :spans spans)
                     :children nil)))

;;;; Native In-Canvas Editable Text Primitive

(defun egaf-editable (&rest props)
  "Create an in-canvas native GPU editable text input node with PROPS.
Supports `:bind' / `:model' (`egaf-ref' / `egaf-signal') or `:value' +
`:on-change', `:on-submit', `:multiline', `:placeholder', `:password',
`:read-only', `:disabled', `:width', `:height', `:padding', `:font',
`:size', `:color', `:caret-color', `:selection-bg', `:bg', `:border',
`:radius', `:class', `:hover', `:focus', `:tooltip', and `:transition'."
  (let ((pl (if (and (plist-member props :bind) (not (plist-member props :model)))
                (append (list :model (plist-get props :bind)) props)
              props)))
    (egaf--node-make :type 'editable
                     :key (or (plist-get pl :key) (plist-get pl :id))
                     :id (plist-get pl :id)
                     :props pl
                     :children nil)))

;;;; Declarative Vector (`<svg viewBox>') & Media Leaf Primitives

(defun egaf--flatten-vector-cmds (raw)
  "Flatten nested vector command lists in RAW (zero-copy when already flat)."
  (if (null raw)
      nil
    (let ((flat t)
          (cur raw))
      (while (and flat (consp cur))
        (let ((it (car cur)))
          (unless (and (consp it) (keywordp (car it)))
            (setq flat nil)))
        (setq cur (cdr cur)))
      (if (and flat (null cur))
          raw
        (let ((out nil))
          (cl-labels
              ((walk (item)
                 (cond
                  ((null item) nil)
                  ((and (consp item) (keywordp (car item)))
                   (push item out))
                  ((listp item)
                   (dolist (sub item) (walk sub))))))
            (walk raw))
          (nreverse out))))))

(defun egaf-vector (&rest args)
  "Create a GPU vector graphic node (pixel-exact or `<svg viewBox>').
Leading `:KEY VAL' props accept `:width', `:height', `:flex', `:view-box'
\(`nil' / `pixel' for exact 1:1 pixel space, or `(VW VH)' / `(VX VY VW VH)'),
`:render' `(lambda (w h) -> COMMANDS)', `:bg', `:border', `:radius', `:class',
`:tooltip', `:key', `:id', and pointer handlers.
Trailing items are vector command plists (`:line', `:curve', `:polyline',
`:arc', `:pie', `:circle', `:triangle', `:polygon', `:rect', `:text')."
  (let* ((split (egaf--split-props-and-children args))
         (props (car split))
         (cmds (egaf--flatten-vector-cmds (cdr split)))
         (key (or (plist-get props :key) (plist-get props :id)))
         (pl (copy-sequence props)))
    (when cmds
      (setq pl (plist-put pl :commands cmds)))
    (egaf--node-make :type 'vector
                     :key key
                     :id (plist-get props :id)
                     :props pl
                     :children nil)))

(defun egaf-image (file &rest props)
  "Create a GPU-textured rounded image leaf node for FILE with PROPS."
  (let ((pl (append (list :file file) props)))
    (egaf--node-make :type 'image
                     :key (or (plist-get pl :key) (plist-get pl :id))
                     :id (plist-get pl :id)
                     :props pl
                     :children nil)))

(defun egaf-icon (name &rest props)
  "Create a crisp SDF vector icon leaf node for built-in icon NAME."
  (let ((pl (append (list :name name) props)))
    (egaf--node-make :type 'icon
                     :key (or (plist-get pl :key) (plist-get pl :id))
                     :id (plist-get pl :id)
                     :props pl
                     :children nil)))

(defun egaf-shape (kind &rest props)
  "Create a single SDF vector shape leaf node of KIND with PROPS."
  (let ((pl (append (list :shape-kind kind) props)))
    (egaf--node-make :type 'shape
                     :key (or (plist-get pl :key) (plist-get pl :id))
                     :id (plist-get pl :id)
                     :props pl
                     :children nil)))

(defun egaf-spacer (&rest props)
  "Create a flexible spacer leaf node (defaults to `:flex 1.0') with PROPS."
  (let ((pl (if (or (plist-member props :flex)
                    (plist-member props :width)
                    (plist-member props :height))
                props
              (append '(:flex 1.0) props))))
    (egaf--node-make :type 'spacer
                     :key (or (plist-get pl :key) (plist-get pl :id))
                     :id (plist-get pl :id)
                     :props pl
                     :children nil)))

(defun egaf-divider (&rest props)
  "Create a crisp horizontal or vertical divider leaf node with PROPS."
  (egaf--node-make :type 'divider
                   :key (or (plist-get props :key) (plist-get props :id))
                   :id (plist-get props :id)
                   :props props
                   :children nil))

(provide 'egaf-node)
;;; egaf-node.el ends here
