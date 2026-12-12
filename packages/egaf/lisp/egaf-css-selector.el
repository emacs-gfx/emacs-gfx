;;; egaf-css-selector.el --- Full CSS selector parser, validator, matcher & specificity engine for EGAF -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Geekinney
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; This module parses, validates, matches, and scores CSS-like selectors over
;; either `egaf-css-subject' values or caller-owned values exposed through an
;; `egaf-css-subject-adapter'.  It has no dependency on buffers or rendering code.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)

(define-error 'egaf-css-error "EGAF-CSS error")
(define-error 'egaf-css-invalid-selector "Invalid EGAF-CSS selector" 'egaf-css-error)
(define-error 'egaf-css-invalid-subject-adapter
  "Invalid EGAF-CSS subject adapter" 'egaf-css-error)

(cl-defstruct (egaf-css-subject (:constructor egaf-css--make-subject))
  "Generic selector subject independent of a rendering consumer."
  type id classes attributes states parent children)

(cl-defstruct (egaf-css-subject-adapter
               (:constructor egaf-css--make-subject-adapter))
  "Functions exposing caller-owned subjects to the selector engine."
  type id classes attributes states parent children)

(cl-defstruct (egaf-css--selector-parser
               (:constructor egaf-css--make-selector-parser))
  input position length)

(defconst egaf-css--attribute-operators '("=" "~=" "|=" "^=" "$=" "*=")
  "Supported attribute selector operators.")

(defconst egaf-css--selector-delimiters
  '(?\s ?\t ?\n ?\r ?\f ?. ?# ?\[ ?\] ?: ?, ?> ?+ ?~ ?\( ?\) ?*
    ?= ?| ?^ ?$ ?' ?\" ?/ ?&)
  "Characters that terminate an unescaped selector identifier.")

(defconst egaf-css--structural-pseudos
  '("first-child" "last-child" "only-child" "empty" "root"
    "first-of-type" "last-of-type" "only-of-type")
  "Nonfunctional pseudo-classes whose matching reads tree structure.")

(defconst egaf-css--positional-pseudos
  '("nth-child" "nth-last-child" "nth-of-type" "nth-last-of-type")
  "Functional pseudo-classes whose matching reads sibling positions.")

(defvar egaf-css--selector-anchor nil
  "Dynamically bound subject anchoring a relative selector.")

(defvar egaf-css--scope-root nil
  "Dynamically bound root for the current EGAF-CSS scope.")

(defvar egaf-css--document-root nil
  "Dynamically bound document root for structural pseudo-class matching.")

(defun egaf-css--copy-boundary-data (value)
  "Return a detached copy of mutable caller boundary VALUE.
Function values retain identity so executable literals remain callable."
  (cond
   ((functionp value) value)
   ((hash-table-p value)
    (let ((copy (copy-hash-table value)))
      (clrhash copy)
      (maphash
       (lambda (key item)
         (puthash (egaf-css--copy-boundary-data key)
                  (egaf-css--copy-boundary-data item)
                  copy))
       value)
      copy))
   ((consp value)
    (cons (egaf-css--copy-boundary-data (car value))
          (egaf-css--copy-boundary-data (cdr value))))
   ((stringp value) (copy-sequence value))
   ((bool-vector-p value) (copy-sequence value))
   ((or (vectorp value) (recordp value))
    (let ((copy (copy-sequence value)))
      (dotimes (index (length copy))
        (aset copy index (egaf-css--copy-boundary-data (aref copy index))))
      copy))
   (t value)))

(defun egaf-css--adapter-callback-p (value)
  "Return non-nil when VALUE is a valid adapter callback."
  (functionp value))

(cl-defun egaf-css-subject-adapter-create
    (&key type id classes attributes states parent children)
  "Create a subject adapter from the supplied callbacks.
TYPE, ID, CLASSES, ATTRIBUTES, STATES, PARENT, and CHILDREN each accept one
caller-owned subject and return the named field."
  (let ((callbacks (list type id classes attributes states parent children)))
    (unless (cl-every #'egaf-css--adapter-callback-p callbacks)
      (signal 'egaf-css-invalid-subject-adapter callbacks)))
  (egaf-css--make-subject-adapter
   :type type :id id :classes classes :attributes attributes
   :states states :parent parent :children children))

(defconst egaf-css-default-subject-adapter
  (egaf-css--make-subject-adapter
   :type #'egaf-css-subject-type
   :id #'egaf-css-subject-id
   :classes #'egaf-css-subject-classes
   :attributes #'egaf-css-subject-attributes
   :states #'egaf-css-subject-states
   :parent #'egaf-css-subject-parent
   :children #'egaf-css-subject-children)
  "Adapter for built-in `egaf-css-subject' values.")

(cl-defun egaf-css-subject-create
    (&key type id classes attributes states parent children)
  "Create a generic subject.
TYPE and ID identify it.  CLASSES and STATES are token lists.  ATTRIBUTES is
an alist.  PARENT and CHILDREN establish its initial tree position."
  (when (and parent (not (egaf-css-subject-p parent)))
    (signal 'wrong-type-argument (list 'egaf-css-subject-p parent)))
  (let ((subject (egaf-css--make-subject
                  :type (egaf-css--copy-boundary-data type)
                  :id (egaf-css--copy-boundary-data id)
                  :classes (egaf-css--copy-boundary-data classes)
                  :attributes (egaf-css--copy-boundary-data attributes)
                  :states (egaf-css--copy-boundary-data states))))
    (egaf-css-subject-set-children subject children)
    (when parent
      (egaf-css-subject-set-children
       parent (append (egaf-css-subject-children parent) (list subject))))
    subject))

(defun egaf-css-subject-set-children (subject children)
  "Replace SUBJECT's CHILDREN and maintain their parent links."
  (unless (egaf-css-subject-p subject)
    (signal 'wrong-type-argument (list 'egaf-css-subject-p subject)))
  (unless (cl-every #'egaf-css-subject-p children)
    (signal 'wrong-type-argument (list 'egaf-css-subject-p children)))
  (dolist (old-child (egaf-css-subject-children subject))
    (when (eq (egaf-css-subject-parent old-child) subject)
      (setf (egaf-css-subject-parent old-child) nil)))
  (setf (egaf-css-subject-children subject) (copy-sequence children))
  (dolist (child children)
    (when-let* ((old-parent (egaf-css-subject-parent child)))
      (unless (eq old-parent subject)
        (setf (egaf-css-subject-children old-parent)
              (delq child (egaf-css-subject-children old-parent)))))
    (setf (egaf-css-subject-parent child) subject))
  subject)

(defun egaf-css--adapter-call (adapter field subject)
  "Call ADAPTER callback FIELD for SUBJECT."
  (funcall
   (pcase field
     ('type (egaf-css-subject-adapter-type adapter))
     ('id (egaf-css-subject-adapter-id adapter))
     ('classes (egaf-css-subject-adapter-classes adapter))
     ('attributes (egaf-css-subject-adapter-attributes adapter))
     ('states (egaf-css-subject-adapter-states adapter))
     ('parent (egaf-css-subject-adapter-parent adapter))
     ('children (egaf-css-subject-adapter-children adapter)))
   subject))

(defun egaf-css--subject-parent (subject adapter)
  "Return SUBJECT's parent through ADAPTER."
  (egaf-css--adapter-call adapter 'parent subject))

(defun egaf-css--subject-children (subject adapter)
  "Return SUBJECT's children through ADAPTER."
  (egaf-css--adapter-call adapter 'children subject))

(defun egaf-css--parser-end-p (parser)
  "Return non-nil when PARSER reached the input end."
  (>= (egaf-css--selector-parser-position parser)
      (egaf-css--selector-parser-length parser)))

(defun egaf-css--parser-peek (parser &optional offset)
  "Return PARSER character at optional OFFSET without consuming it."
  (let ((position (+ (egaf-css--selector-parser-position parser) (or offset 0))))
    (when (< position (egaf-css--selector-parser-length parser))
      (aref (egaf-css--selector-parser-input parser) position))))

(defun egaf-css--parser-take (parser)
  "Consume and return PARSER's current character."
  (prog1 (egaf-css--parser-peek parser)
    (cl-incf (egaf-css--selector-parser-position parser))))

(defun egaf-css--selector-space-p (character)
  "Return non-nil when CHARACTER is CSS whitespace."
  (memq character '(?\s ?\t ?\n ?\r ?\f)))

(defun egaf-css--parser-skip-comment (parser)
  "Skip one comment at PARSER and return non-nil when found."
  (when (and (eq (egaf-css--parser-peek parser) ?/)
             (eq (egaf-css--parser-peek parser 1) ?*))
    (cl-incf (egaf-css--selector-parser-position parser) 2)
    (let ((end (string-match "\\*/" (egaf-css--selector-parser-input parser)
                             (egaf-css--selector-parser-position parser))))
      (unless end
        (signal 'egaf-css-invalid-selector (list :unclosed-comment)))
      (setf (egaf-css--selector-parser-position parser) (+ end 2)))
    t))

(defun egaf-css--parser-skip-space (parser)
  "Skip whitespace and comments at PARSER and report actual whitespace."
  (let (space progress)
    (while
        (progn
          (setq progress nil)
          (while (egaf-css--selector-space-p (egaf-css--parser-peek parser))
            (setq progress t space t)
            (egaf-css--parser-take parser))
          (when (egaf-css--parser-skip-comment parser)
            (setq progress t))
          progress))
    space))

(defun egaf-css--parser-skip-comments (parser)
  "Skip consecutive comments at PARSER without implying a combinator."
  (while (egaf-css--parser-skip-comment parser)))

(defun egaf-css--identifier-character-p (character)
  "Return non-nil when CHARACTER may occur unescaped in an identifier."
  (and character (not (memq character egaf-css--selector-delimiters))))

(defun egaf-css--parser-read-escape (parser)
  "Read one escaped character from PARSER."
  (egaf-css--parser-take parser)
  (when (egaf-css--parser-end-p parser)
    (signal 'egaf-css-invalid-selector (list :trailing-escape)))
  (egaf-css--parser-take parser))

(defun egaf-css--parser-read-identifier (parser)
  "Read and return one identifier from PARSER."
  (let (characters)
    (while (or (egaf-css--identifier-character-p (egaf-css--parser-peek parser))
               (eq (egaf-css--parser-peek parser) ?\\))
      (push (if (eq (egaf-css--parser-peek parser) ?\\)
                (egaf-css--parser-read-escape parser)
              (egaf-css--parser-take parser))
            characters))
    (unless characters
      (signal 'egaf-css-invalid-selector
              (list :expected-identifier
                    (egaf-css--selector-parser-position parser))))
    (apply #'string (nreverse characters))))

(defun egaf-css--parser-expect (parser character)
  "Consume CHARACTER from PARSER or signal an invalid-selector error."
  (unless (eq (egaf-css--parser-peek parser) character)
    (signal 'egaf-css-invalid-selector
            (list :expected character
                  :position (egaf-css--selector-parser-position parser))))
  (egaf-css--parser-take parser))

(defun egaf-css--parser-read-string (parser)
  "Read one quoted string from PARSER."
  (let ((quote (egaf-css--parser-take parser)) characters done)
    (while (and (not done) (not (egaf-css--parser-end-p parser)))
      (let ((character (egaf-css--parser-take parser)))
        (cond ((eq character quote) (setq done t))
              ((eq character ?\\)
               (when (egaf-css--parser-end-p parser)
                 (signal 'egaf-css-invalid-selector (list :trailing-escape)))
               (push (egaf-css--parser-take parser) characters))
              (t (push character characters)))))
    (unless done
      (signal 'egaf-css-invalid-selector (list :unclosed-string)))
    (apply #'string (nreverse characters))))

(defun egaf-css--parser-read-attribute-value (parser)
  "Read one attribute value from PARSER."
  (if (memq (egaf-css--parser-peek parser) '(?' ?\"))
      (egaf-css--parser-read-string parser)
    (egaf-css--parser-read-identifier parser)))

(defun egaf-css--parser-attribute-operator (parser)
  "Read an optional attribute operator from PARSER."
  (let ((first (egaf-css--parser-peek parser))
        (second (egaf-css--parser-peek parser 1)))
    (cond ((eq first ?=) (egaf-css--parser-take parser) "=")
          ((and (memq first '(?~ ?| ?^ ?$ ?*)) (eq second ?=))
           (cl-incf (egaf-css--selector-parser-position parser) 2)
           (string first second)))))

(defun egaf-css--parser-read-attribute (parser)
  "Read one attribute selector from PARSER."
  (egaf-css--parser-expect parser ?\[)
  (egaf-css--parser-skip-space parser)
  (let ((name (egaf-css--parser-read-identifier parser)) operator value flag)
    (egaf-css--parser-skip-space parser)
    (setq operator (egaf-css--parser-attribute-operator parser))
    (when operator
      (egaf-css--parser-skip-space parser)
      (setq value (egaf-css--parser-read-attribute-value parser))
      (egaf-css--parser-skip-space parser)
      (when (and (egaf-css--identifier-character-p (egaf-css--parser-peek parser))
                 (not (eq (egaf-css--parser-peek parser) ?\])))
        (setq flag (downcase (egaf-css--parser-read-identifier parser)))
        (unless (member flag '("i" "s"))
          (signal 'egaf-css-invalid-selector (list :attribute-flag flag)))
        (egaf-css--parser-skip-space parser)))
    (egaf-css--parser-expect parser ?\])
    (if operator
        (list :attr name operator value flag)
      (list :attr name))))

(defun egaf-css--parser-read-raw-function (parser)
  "Read an unknown pseudo function argument from PARSER."
  (let ((start (egaf-css--selector-parser-position parser))
        (depth 1) quote escaped)
    (while (and (> depth 0) (not (egaf-css--parser-end-p parser)))
      (let ((character (egaf-css--parser-take parser)))
        (cond (escaped (setq escaped nil))
              ((eq character ?\\) (setq escaped t))
              (quote (when (eq character quote) (setq quote nil)))
              ((memq character '(?' ?\")) (setq quote character))
              ((eq character ?\() (cl-incf depth))
              ((eq character ?\)) (cl-decf depth)))))
    (unless (zerop depth)
      (signal 'egaf-css-invalid-selector (list :unclosed-pseudo)))
    (string-trim
     (substring (egaf-css--selector-parser-input parser) start
                (1- (egaf-css--selector-parser-position parser))))))

(defun egaf-css--nth-expression-normalize (expression)
  "Return normalized CSS AN+B EXPRESSION."
  (replace-regexp-in-string
   "[[:space:]]+" "" (downcase (string-trim expression))))

(defun egaf-css--nth-expression-valid-p (expression)
  "Return non-nil when EXPRESSION is a valid CSS AN+B expression."
  (when (stringp expression)
    (let ((expression (egaf-css--nth-expression-normalize expression)))
      (or (member expression '("odd" "even"))
          (string-match-p "\\`[+-]?[0-9]+\\'" expression)
          (string-match-p
           "\\`[+-]?[0-9]*n\\(?:[+-][0-9]+\\)?\\'" expression)))))

(defun egaf-css--nth-argument-split (argument)
  "Return `(FORMULA . FILTER)' split from nth ARGUMENT.
FILTER is a parsed selector after a top-level `of' keyword.  Parenthesized
selectors and quoted strings may contain the word without starting the split."
  (let ((length (length argument)) (index 0) (depth 0) quote escaped split)
    (while (< index length)
      (let ((character (aref argument index)))
        (cond
         (escaped (setq escaped nil))
         ((eq character ?\\) (setq escaped t))
         (quote (when (eq character quote) (setq quote nil)))
         ((memq character '(?' ?\")) (setq quote character))
         ((eq character ?\() (cl-incf depth))
         ((eq character ?\))
          (when (> depth 0) (cl-decf depth)))
         ((and (zerop depth)
               (<= (+ index 2) length)
               (string-equal (downcase (substring argument index (+ index 2)))
                             "of")
               (> index 0) (< (+ index 2) length)
               (egaf-css--selector-space-p (aref argument (1- index)))
               (egaf-css--selector-space-p (aref argument (+ index 2))))
          (when split
            (signal 'egaf-css-invalid-selector (list :multiple-nth-of)))
          (setq split index)
          (setq index (+ index 1)))))
      (cl-incf index))
    (if split
        (let ((formula (string-trim (substring argument 0 split)))
              (selector (string-trim (substring argument (+ split 2)))))
          (unless (and (not (string-empty-p formula))
                       (not (string-empty-p selector)))
            (signal 'egaf-css-invalid-selector (list :invalid-nth-of argument)))
          (cons formula (egaf-css-selector-parse selector)))
      (cons (string-trim argument) nil))))

(defun egaf-css--anchor-relative-selector (selector kind)
  "Anchor relative SELECTOR with leading combinator KIND."
  (if (memq (car-safe selector) '(:descendant :child :adjacent :sibling))
      (list (car selector)
            (egaf-css--anchor-relative-selector (nth 1 selector) kind)
            (nth 2 selector))
    (list kind '(:anchor) selector)))

(defun egaf-css--parser-read-relative-list (parser)
  "Read a relative selector list from PARSER through its closing parenthesis."
  (egaf-css--parser-skip-space parser)
  (let (selectors done)
    (while (not done)
      (let ((kind (or (egaf-css--combinator-kind (egaf-css--parser-peek parser))
                      :descendant)))
        (unless (eq kind :descendant)
          (egaf-css--parser-take parser)
          (egaf-css--parser-skip-space parser))
        (push (egaf-css--anchor-relative-selector
               (egaf-css--parser-read-complex parser ?\)) kind)
              selectors))
      (egaf-css--parser-skip-space parser)
      (cond ((eq (egaf-css--parser-peek parser) ?,)
             (egaf-css--parser-take parser)
             (egaf-css--parser-skip-space parser))
            ((eq (egaf-css--parser-peek parser) ?\))
             (egaf-css--parser-take parser)
             (setq done t))
            (t (signal 'egaf-css-invalid-selector (list :unterminated-relative)))))
    (nreverse selectors)))

(defun egaf-css--parser-read-pseudo (parser)
  "Read one pseudo-class selector from PARSER."
  (egaf-css--parser-expect parser ?:)
  (when (eq (egaf-css--parser-peek parser) ?:)
    (signal 'egaf-css-invalid-selector (list :pseudo-elements-unsupported)))
  (let ((name (downcase (egaf-css--parser-read-identifier parser))))
    (if (not (eq (egaf-css--parser-peek parser) ?\())
        (list :state name)
      (egaf-css--parser-take parser)
      (cond
       ((equal name "has")
        (cons :has (egaf-css--parser-read-relative-list parser)))
       ((member name '("is" "where" "not"))
          (let ((selectors (egaf-css--parser-read-selector-list parser ?\))))
            (cons (intern (concat ":" name))
                  (if (eq (car-safe selectors) :list)
                      (cdr selectors)
                    (list selectors)))))
       (t
        (let ((argument (egaf-css--parser-read-raw-function parser)))
          (if (member name egaf-css--positional-pseudos)
              (pcase-let ((`(,formula . ,filter)
                           (egaf-css--nth-argument-split argument)))
                (list :state
                      (append (list name formula)
                              (and filter (list filter)))))
            (list :state (list name argument)))))))))

(defun egaf-css--compound-item-p (character)
  "Return non-nil when CHARACTER can start a compound selector item."
  (memq character '(?# ?. ?\[ ?:)))

(defun egaf-css--parser-read-compound (parser)
  "Read one compound selector from PARSER."
  (let (items)
    (cond ((eq (egaf-css--parser-peek parser) ?&)
           (egaf-css--parser-take parser)
           (push '(:scope-root) items))
          ((eq (egaf-css--parser-peek parser) ?*)
           (egaf-css--parser-take parser)
           (push '(:universal) items))
          ((egaf-css--identifier-character-p (egaf-css--parser-peek parser))
           (push (list :type (egaf-css--parser-read-identifier parser)) items)))
    (egaf-css--parser-skip-comments parser)
    (while (egaf-css--compound-item-p (egaf-css--parser-peek parser))
      (pcase (egaf-css--parser-peek parser)
        (?# (egaf-css--parser-take parser)
            (push (list :id (egaf-css--parser-read-identifier parser)) items))
        (?. (egaf-css--parser-take parser)
            (push (list :class (egaf-css--parser-read-identifier parser)) items))
        (?\[ (push (egaf-css--parser-read-attribute parser) items))
        (?: (push (egaf-css--parser-read-pseudo parser) items)))
      (egaf-css--parser-skip-comments parser))
    (setq items (nreverse items))
    (cond ((null items)
           (signal 'egaf-css-invalid-selector
                   (list :expected-compound
                         (egaf-css--selector-parser-position parser))))
          ((null (cdr items)) (car items))
          (t (cons :and items)))))

(defun egaf-css--combinator-kind (character)
  "Return AST combinator kind for CHARACTER."
  (pcase character (?> :child) (?+ :adjacent) (?~ :sibling)))

(defun egaf-css--selector-list-end-p (parser terminator)
  "Return non-nil when PARSER is at a list boundary TERMINATOR."
  (or (egaf-css--parser-end-p parser)
      (eq (egaf-css--parser-peek parser) ?,)
      (and terminator (eq (egaf-css--parser-peek parser) terminator))))

(defun egaf-css--parser-read-complex (parser terminator)
  "Read one complex selector from PARSER up to TERMINATOR."
  (let ((left (egaf-css--parser-read-compound parser)) done)
    (while (not done)
      (let ((space (egaf-css--parser-skip-space parser)) kind)
        (cond ((egaf-css--selector-list-end-p parser terminator)
               (setq done t))
              ((setq kind (egaf-css--combinator-kind (egaf-css--parser-peek parser)))
               (egaf-css--parser-take parser)
               (egaf-css--parser-skip-space parser)
               (setq left (list kind left
                                (egaf-css--parser-read-compound parser))))
              (space
               (setq left (list :descendant left
                                (egaf-css--parser-read-compound parser))))
              (t
               (signal 'egaf-css-invalid-selector
                       (list :unexpected-character
                             (egaf-css--parser-peek parser)))))))
    left))

(defun egaf-css--parser-read-selector-list (parser &optional terminator)
  "Read a selector list from PARSER up to optional TERMINATOR."
  (egaf-css--parser-skip-space parser)
  (let (selectors done)
    (while (not done)
      (push (egaf-css--parser-read-complex parser terminator) selectors)
      (egaf-css--parser-skip-space parser)
      (cond ((eq (egaf-css--parser-peek parser) ?,)
             (egaf-css--parser-take parser)
             (egaf-css--parser-skip-space parser))
            ((and terminator (eq (egaf-css--parser-peek parser) terminator))
             (egaf-css--parser-take parser)
             (setq done t))
            ((and (null terminator) (egaf-css--parser-end-p parser))
             (setq done t))
            (t (signal 'egaf-css-invalid-selector (list :unterminated-list)))))
    (setq selectors (nreverse selectors))
    (if (null (cdr selectors)) (car selectors) (cons :list selectors))))

(defun egaf-css-selector-parse (selector)
  "Parse CSS-like SELECTOR text into a structured selector AST."
  (unless (and (stringp selector) (not (string-empty-p selector)))
    (signal 'egaf-css-invalid-selector (list selector)))
  (let ((parser (egaf-css--make-selector-parser
                 :input selector :position 0 :length (length selector))))
    (egaf-css--parser-read-selector-list parser)))

(defun egaf-css--selector-form-p (selector kind arity)
  "Return non-nil when SELECTOR is KIND with ARITY arguments."
  (and (consp selector) (eq (car selector) kind)
       (= (length (cdr selector)) arity)))

(defun egaf-css--selector-list-valid-p (selectors)
  "Return non-nil when SELECTORS is a nonempty valid selector list."
  (and selectors (cl-every #'egaf-css-selector-valid-p selectors)))

(defun egaf-css--attribute-selector-valid-p (selector)
  "Return non-nil when attribute SELECTOR is valid."
  (or (egaf-css--selector-form-p selector :attr 1)
      (and (egaf-css--selector-form-p selector :attr 4)
           (member (nth 2 selector) egaf-css--attribute-operators)
           (or (null (nth 4 selector))
               (member (nth 4 selector) '("i" "s"))))))

(defun egaf-css--state-valid-p (state)
  "Return non-nil when STATE is a valid pseudo-class payload."
  (cond
   ((stringp state) (not (string-empty-p state)))
   ((and (proper-list-p state) (stringp (car state))
         (stringp (cadr state)) (null (cdddr state)))
    (let ((name (car state))
          (argument (cadr state))
          (filter (caddr state)))
      (cond
       ((member name egaf-css--positional-pseudos)
        (and (egaf-css--nth-expression-valid-p argument)
             (or (null filter)
                 (and (member name '("nth-child" "nth-last-child"))
                      (egaf-css-selector-valid-p filter)))))
       ((member name '("lang" "dir"))
        (and (not (string-empty-p (string-trim argument))) (null filter)))
       (t (null filter)))))
   (t nil)))

(defun egaf-css-selector-valid-p (selector)
  "Return non-nil when structured SELECTOR is valid."
  (pcase (car-safe selector)
    ((or :type :id :class)
     (and (egaf-css--selector-form-p selector (car selector) 1)
          (nth 1 selector)))
    (:state
     (and (egaf-css--selector-form-p selector :state 1)
          (egaf-css--state-valid-p (nth 1 selector))) )
    (:attr (egaf-css--attribute-selector-valid-p selector))
    ((or :and :list :is :where :not :has)
     (egaf-css--selector-list-valid-p (cdr selector)))
    ((or :descendant :child :adjacent :sibling)
     (and (egaf-css--selector-form-p selector (car selector) 2)
          (egaf-css--selector-list-valid-p (cdr selector))))
    ((or :universal :anchor :scope-root) (null (cdr selector)))
    (_ nil)))

(defun egaf-css--validate-selector (selector)
  "Return SELECTOR or signal when it is invalid."
  (unless (egaf-css-selector-valid-p selector)
    (signal 'egaf-css-invalid-selector (list selector)))
  selector)

(defun egaf-css-selector-normalize (selector)
  "Return a validated defensive AST for string or structured SELECTOR."
  (let ((ast (if (stringp selector) (egaf-css-selector-parse selector) selector)))
    (egaf-css--copy-boundary-data (egaf-css--validate-selector ast))))

(defun egaf-css--selector-subject-local-p (selector scope-root-stable-p)
  "Return whether SELECTOR is local with SCOPE-ROOT-STABLE-P context."
  (pcase (car selector)
    ((or :universal :type :id :class :attr) t)
    (:scope-root (and scope-root-stable-p t))
    (:state
     (let ((state (nth 1 selector)))
       (not (if (consp state)
                (member (car state) egaf-css--positional-pseudos)
              (or (member state egaf-css--structural-pseudos)
                  (and (equal state "scope") (not scope-root-stable-p)))))))
    ((or :and :list :is :where :not)
     (cl-every (lambda (branch)
                 (egaf-css--selector-subject-local-p branch scope-root-stable-p))
               (cdr selector)))
    (_ nil)))

(defun egaf-css-selector-subject-local-p (selector &optional scope-root-stable-p)
  "Return non-nil when SELECTOR depends only on the matched subject.
Subject-local selectors inspect type, id, classes, attributes, states and
local logical combinations.  Ancestor, child and sibling relationships
return nil.  Invalid selectors signal `egaf-css-invalid-selector'.
With SCOPE-ROOT-STABLE-P, also allow `&' and `:scope': the caller must prove
that the matched subject's relationship to the same scope root is unchanged.
This does not establish rule membership, cascade or inheritance stability."
  (egaf-css--selector-subject-local-p
   (egaf-css-selector-normalize selector) scope-root-stable-p))

(defun egaf-css--subject-attribute-cell (subject adapter name)
  "Return SUBJECT attribute NAME through ADAPTER."
  (assoc name (egaf-css--adapter-call adapter 'attributes subject)))

(defun egaf-css--subject-previous-siblings (subject adapter)
  "Return SUBJECT's preceding siblings through ADAPTER."
  (when-let* ((parent (egaf-css--subject-parent subject adapter)))
    (let ((siblings (egaf-css--subject-children parent adapter)) result)
      (while (and siblings (not (eq (car siblings) subject)))
        (push (pop siblings) result))
      (nreverse result))))

(defun egaf-css--subject-siblings (subject adapter)
  "Return SUBJECT's ordered siblings through ADAPTER, or nil without a parent."
  (when-let* ((parent (egaf-css--subject-parent subject adapter)))
    (egaf-css--subject-children parent adapter)))

(defun egaf-css--attribute-token-member-p (needle value insensitive)
  "Return whether NEEDLE occurs in whitespace-separated VALUE.
Compare without case when INSENSITIVE is non-nil."
  (let ((tokens (split-string (format "%s" value) "[ \t\n\r\f]+" t)))
    (cl-some (lambda (token)
               (if insensitive
                   (string-equal (downcase needle) (downcase token))
                 (string-equal needle token)))
             tokens)))

(defun egaf-css--attribute-string-match-p (operator expected actual insensitive)
  "Match EXPECTED against ACTUAL with OPERATOR and case mode INSENSITIVE."
  (let ((expected (format "%s" expected)) (actual (format "%s" actual)))
    (when insensitive
      (setq expected (downcase expected) actual (downcase actual)))
    (cond ((equal operator "=") (string-equal actual expected))
          ((equal operator "~=")
           (egaf-css--attribute-token-member-p expected actual insensitive))
          ((equal operator "|=")
           (or (string-equal actual expected)
               (string-prefix-p (concat expected "-") actual)))
          ((equal operator "^=") (string-prefix-p expected actual))
          ((equal operator "$=") (string-suffix-p expected actual))
          ((equal operator "*=")
           (string-match-p (regexp-quote expected) actual)))))

(defun egaf-css--selector-match-attribute (selector subject adapter)
  "Return whether attribute SELECTOR matches SUBJECT through ADAPTER."
  (let ((cell (egaf-css--subject-attribute-cell subject adapter (nth 1 selector))))
    (and cell
         (or (= (length selector) 2)
             (egaf-css--attribute-string-match-p
              (nth 2 selector) (nth 3 selector) (cdr cell)
              (equal (nth 4 selector) "i"))))))

(defun egaf-css--selector-match-descendant (selector subject adapter)
  "Return whether descendant SELECTOR matches SUBJECT through ADAPTER."
  (and (egaf-css-selector-match-p (nth 2 selector) subject adapter)
       (cl-loop for parent = (egaf-css--subject-parent subject adapter)
                then (egaf-css--subject-parent parent adapter)
                while parent
                thereis (egaf-css-selector-match-p
                         (nth 1 selector) parent adapter))))

(defun egaf-css--selector-match-adjacent (selector subject adapter)
  "Return whether adjacent SELECTOR matches SUBJECT through ADAPTER."
  (let ((siblings (egaf-css--subject-previous-siblings subject adapter)))
    (and siblings
         (egaf-css-selector-match-p (nth 1 selector) (car (last siblings)) adapter)
         (egaf-css-selector-match-p (nth 2 selector) subject adapter))))

(defun egaf-css--selector-match-sibling (selector subject adapter)
  "Return whether sibling SELECTOR matches SUBJECT through ADAPTER."
  (and (egaf-css-selector-match-p (nth 2 selector) subject adapter)
       (cl-some (lambda (sibling)
                  (egaf-css-selector-match-p (nth 1 selector) sibling adapter))
                (egaf-css--subject-previous-siblings subject adapter))))

(defun egaf-css--subject-descendants (subject adapter)
  "Return all descendants of SUBJECT through ADAPTER."
  (cl-loop for child in (egaf-css--subject-children subject adapter)
           append (cons child (egaf-css--subject-descendants child adapter))))

(defun egaf-css--subject-following-siblings (subject adapter)
  "Return siblings following SUBJECT through ADAPTER."
  (when-let* ((parent (egaf-css--subject-parent subject adapter)))
    (let ((siblings (egaf-css--subject-children parent adapter)))
      (while (and siblings (not (eq (pop siblings) subject))))
      siblings)))

(defun egaf-css--relative-candidates (subject adapter)
  "Return possible relative-selector targets from SUBJECT through ADAPTER."
  (append
   (egaf-css--subject-descendants subject adapter)
   (cl-loop for sibling in (egaf-css--subject-following-siblings subject adapter)
            append (cons sibling (egaf-css--subject-descendants sibling adapter)))))

(defun egaf-css--selector-match-has (selectors subject adapter)
  "Return whether SUBJECT has a relative target matching SELECTORS."
  (let ((egaf-css--selector-anchor subject))
    (cl-some (lambda (candidate)
               (cl-some (lambda (selector)
                          (egaf-css-selector-match-p selector candidate adapter))
                        selectors))
             (egaf-css--relative-candidates subject adapter))))

(defun egaf-css--structural-state-p (name subject adapter)
  "Return whether structural pseudo NAME matches SUBJECT."
  (let* ((children (egaf-css--subject-siblings subject adapter))
         (position (and children (cl-position subject children :test #'eq)))
         (type (egaf-css--adapter-call adapter 'type subject))
         (same (and children
                    (cl-remove-if-not
                     (lambda (candidate)
                       (equal type (egaf-css--adapter-call adapter 'type candidate)))
                     children)))
         (type-position (and same (cl-position subject same :test #'eq))))
    (pcase name
      ("first-child" (and position (= position 0)))
      ("last-child" (and position (= position (1- (length children)))))
      ("only-child" (and position (= (length children) 1)))
      ("empty" (null (egaf-css--adapter-call adapter 'children subject)))
      ("root" (if egaf-css--document-root
                    (eq subject egaf-css--document-root)
                  (null (egaf-css--subject-parent subject adapter))))
      ("first-of-type" (and type-position (= type-position 0)))
      ("last-of-type" (and type-position (= type-position (1- (length same)))))
      ("only-of-type" (and type-position (= (length same) 1)))
      (_ nil))))

(defun egaf-css--nth-expression-matches-p (expression position)
  "Return whether one-based POSITION matches CSS AN+B EXPRESSION."
  (let* ((expression (egaf-css--nth-expression-normalize expression))
         (expression (pcase expression
                       ("odd" "2n+1") ("even" "2n") (_ expression)))
         (n-position (string-match "\\`\\([+-]?[0-9]*\\)n\\([+-][0-9]+\\)?\\'" expression)))
    (if n-position
        (let* ((a-text (match-string 1 expression))
               (a (cond ((or (null a-text) (string-empty-p a-text)) 1)
                        ((equal a-text "+") 1)
                        ((equal a-text "-") -1)
                        (t (string-to-number a-text))))
               (b (string-to-number (or (match-string 2 expression) "0"))))
          (if (zerop a) (= position b)
            (and (if (> a 0) (>= position b) (<= position b))
                 (= (% (- position b) a) 0))))
      (= position (string-to-number expression)))))

(defun egaf-css--nth-siblings (subject adapter filter)
  "Return siblings eligible for nth matching of SUBJECT through FILTER.
When FILTER is nil, every sibling participates."
  (let ((siblings (egaf-css--subject-siblings subject adapter)))
    (and siblings
         (if filter
             (cl-remove-if-not
              (lambda (candidate)
                (egaf-css-selector-match-p filter candidate adapter))
              siblings)
           siblings))))

(defun egaf-css--functional-structural-state-p
    (name argument subject adapter &optional filter)
  "Match functional structural NAME with ARGUMENT against SUBJECT."
  (let* ((children (egaf-css--nth-siblings subject adapter filter))
         (position (and children (cl-position subject children :test #'eq))))
    (pcase name
      ((or "nth-child" "nth-last-child")
       (and position
            (egaf-css--nth-expression-matches-p
             argument (if (equal name "nth-child")
                          (1+ position) (- (length children) position)))))
      ((or "nth-of-type" "nth-last-of-type")
       (let* ((type (egaf-css--adapter-call adapter 'type subject))
              (same (cl-remove-if-not
                     (lambda (candidate)
                       (equal type (egaf-css--adapter-call adapter 'type candidate)))
                     children))
              (index (cl-position subject same :test #'eq)))
         (and index
              (egaf-css--nth-expression-matches-p
               argument (if (equal name "nth-of-type")
                            (1+ index) (- (length same) index))))))
      (_ nil))))

(defun egaf-css--metadata-value (name subject adapter)
  "Return nearest inherited metadata attribute NAME for SUBJECT.
Metadata lookup follows parent links because language and writing direction are
inherited properties of a tree, unlike ordinary attribute selectors."
  (cl-loop for current = subject then (egaf-css--subject-parent current adapter)
           while current
           for value = (cdr (assoc name
                                   (egaf-css--adapter-call adapter 'attributes current)))
           when value return value))

(defun egaf-css--functional-metadata-state-p (name argument subject adapter)
  "Match metadata pseudo NAME with ARGUMENT against SUBJECT."
  (let ((value (egaf-css--metadata-value name subject adapter)))
    (and (stringp value)
         (or (equal (downcase value) (downcase argument))
             (and (equal name "lang")
                  (string-prefix-p (concat (downcase argument) "-")
                                   (downcase value)))))))

(defun egaf-css--selector-match-valid (selector subject adapter)
  "Match validated SELECTOR against SUBJECT through ADAPTER."
  (pcase (car selector)
    (:universal t)
    (:anchor (eq subject egaf-css--selector-anchor))
    (:scope-root (eq subject egaf-css--scope-root))
    (:type (equal (nth 1 selector) (egaf-css--adapter-call adapter 'type subject)))
    (:id (equal (nth 1 selector) (egaf-css--adapter-call adapter 'id subject)))
    (:class (member (nth 1 selector)
                    (egaf-css--adapter-call adapter 'classes subject)))
    (:state
     (let ((state (nth 1 selector)))
       (cond
        ((member state egaf-css--structural-pseudos)
         (egaf-css--structural-state-p state subject adapter))
        ((equal state "scope")
         (and egaf-css--scope-root (eq subject egaf-css--scope-root)))
        ((and (consp state) (member (car state) egaf-css--positional-pseudos))
         (egaf-css--functional-structural-state-p
          (car state) (cadr state) subject adapter (caddr state)))
        ((and (consp state) (member (car state) '("lang" "dir")))
         (egaf-css--functional-metadata-state-p
          (car state) (cadr state) subject adapter))
        (t (member state (egaf-css--adapter-call adapter 'states subject))))))
    (:attr (egaf-css--selector-match-attribute selector subject adapter))
    (:and (cl-every (lambda (item)
                      (egaf-css-selector-match-p item subject adapter))
                    (cdr selector)))
    ((or :list :is :where)
     (cl-some (lambda (item)
                (egaf-css-selector-match-p item subject adapter))
              (cdr selector)))
    (:not (not (cl-some (lambda (item)
                          (egaf-css-selector-match-p item subject adapter))
                        (cdr selector))))
    (:has (egaf-css--selector-match-has (cdr selector) subject adapter))
    (:descendant (egaf-css--selector-match-descendant selector subject adapter))
    (:child (and (egaf-css-selector-match-p (nth 2 selector) subject adapter)
                 (when-let* ((parent (egaf-css--subject-parent subject adapter)))
                   (egaf-css-selector-match-p (nth 1 selector) parent adapter))))
    (:adjacent (egaf-css--selector-match-adjacent selector subject adapter))
    (:sibling (egaf-css--selector-match-sibling selector subject adapter))))

(defun egaf-css-selector-match-p
    (selector subject &optional adapter)
  "Return non-nil when SELECTOR matches SUBJECT through optional ADAPTER."
  (let ((adapter (or adapter egaf-css-default-subject-adapter))
        (selector (if (stringp selector)
                      (egaf-css-selector-parse selector)
                    selector)))
    (unless (egaf-css-subject-adapter-p adapter)
      (signal 'wrong-type-argument (list 'egaf-css-subject-adapter-p adapter)))
    (egaf-css--validate-selector selector)
    (egaf-css--selector-match-valid selector subject adapter)))

(defun egaf-css--specificity-add (left right)
  "Add specificity triples LEFT and RIGHT."
  (cl-mapcar #'+ left right))

(defun egaf-css--specificity-greater-p (left right)
  "Return non-nil when specificity LEFT is greater than RIGHT."
  (catch 'result
    (cl-mapc (lambda (a b)
               (cond ((> a b) (throw 'result t))
                     ((< a b) (throw 'result nil))))
             left right)
    nil))

(defun egaf-css--specificity-max (values)
  "Return the lexicographically greatest specificity in VALUES."
  (cl-reduce (lambda (left right)
               (if (egaf-css--specificity-greater-p left right) left right))
             values :initial-value '(0 0 0)))

(defun egaf-css--specificity-list-sum (selectors)
  "Return the combined specificity of SELECTORS."
  (cl-reduce #'egaf-css--specificity-add selectors
             :key #'egaf-css-selector-specificity
             :initial-value '(0 0 0)))

(defun egaf-css--state-specificity (state)
  "Return specificity of validated pseudo-class STATE payload."
  (if (and (consp state)
           (member (car state) '("nth-child" "nth-last-child"))
           (caddr state))
      (egaf-css--specificity-add '(0 1 0)
                              (egaf-css-selector-specificity (caddr state)))
    '(0 1 0)))

(defun egaf-css-selector-specificity (selector)
  "Return SELECTOR specificity as an (ID CLASS TYPE) list."
  (setq selector (if (stringp selector)
                     (egaf-css-selector-parse selector)
                   selector))
  (egaf-css--validate-selector selector)
  (pcase (car selector)
    (:id '(1 0 0))
    ((or :class :attr) '(0 1 0))
    (:state (egaf-css--state-specificity (nth 1 selector)))
    (:type '(0 0 1))
    ((or :universal :anchor :scope-root :where) '(0 0 0))
    (:and (egaf-css--specificity-list-sum (cdr selector)))
    ((or :list :is :not :has)
     (egaf-css--specificity-max
      (mapcar #'egaf-css-selector-specificity (cdr selector))))
    ((or :descendant :child :adjacent :sibling)
     (egaf-css--specificity-list-sum (cdr selector)))))

(defun egaf-css--selector-matched-specificity (selector subject adapter)
  "Return matched specificity for SELECTOR, SUBJECT, and ADAPTER, or nil."
  (when (egaf-css-selector-match-p selector subject adapter)
    (if (eq (car selector) :list)
        (egaf-css--specificity-max
         (cl-loop for item in (cdr selector)
                  when (egaf-css-selector-match-p item subject adapter)
                  collect (egaf-css-selector-specificity item)))
      (egaf-css-selector-specificity selector))))

(provide 'egaf-css-selector)
;;; egaf-css-selector.el ends here
