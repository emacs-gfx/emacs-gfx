;;; evoke-core.el --- Unified data model, 5 registries, Embark bridge & frecency -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Core domain model and orthogonal registries for `evoke':
;; - `evoke-item': compact candidate record shared across Hub, Domain,
;;   `completing-read', and `evoke-act' frontdoors.
;; - Five declarative registries:
;;   1. Sources    (`evoke-register-source'    / `evoke-define-source')
;;   2. Previewers (`evoke-register-previewer' / `evoke-define-previewer')
;;   3. Actions    (`evoke-register-actions'   / `evoke-define-actions')
;;      with optional live `embark-*-map' keymap bridging
;;   4. Exporters  (`evoke-register-exporter'  / `evoke-define-exporter')
;;   5. Profiles   (`evoke-register-profile'   / `evoke-define-profile')
;; - Decayed frecency tracker (memory + optional SQLite WAL) and per-profile
;;   query history.

;;; Code:

(require 'cl-lib)
(require 'subr-x)

(declare-function sqlite-available-p "sqlite.c" ())
(declare-function sqlite-open "sqlite.c" (&optional file))
(declare-function sqlite-execute "sqlite.c" (db query &optional values))
(declare-function sqlite-select "sqlite.c" (db query &optional values return-type))

(defgroup evoke nil
  "GPU-accelerated floating search, preview, completion, and action hub for Emacs."
  :group 'convenience
  :prefix "evoke-")

(defcustom evoke-default-palette 'emacs
  "Default EGAF color palette used by Evoke (`emacs', `dark', or `light')."
  :type '(choice (const :tag "Sync with Emacs Theme" emacs)
                 (const :tag "Dark" dark)
                 (const :tag "Light" light))
  :group 'evoke)

(defcustom evoke-placement 'top-center
  "Default floating placement of the Evoke `child-frame'.
`top-center' positions Evoke cleanly near the upper fifth of the window
like Spotlight/Raycast; `center' centers vertically."
  :type '(choice (const :tag "Top-center (Spotlight style)" top-center)
                 (const :tag "Centered" center))
  :group 'evoke)

(defcustom evoke-default-width 840
  "Preferred pixel width of Evoke in two-pane rich layout."
  :type 'integer
  :group 'evoke)

(defcustom evoke-default-height 530
  "Preferred pixel height of Evoke in two-pane rich layout."
  :type 'integer
  :group 'evoke)

(defcustom evoke-compact-width 560
  "Preferred pixel width of Evoke in single-pane compact layout."
  :type 'integer
  :group 'evoke)

(defcustom evoke-compact-height 390
  "Preferred pixel height of Evoke in single-pane compact layout."
  :type 'integer
  :group 'evoke)

(defcustom evoke-preview-debounce 0.06
  "Trailing debounce in seconds before loading rich preview content."
  :type 'number
  :group 'evoke)

(defcustom evoke-frecency-file
  (expand-file-name "evoke-frecency.sqlite" user-emacs-directory)
  "SQLite file storing Evoke frecency records, or nil for memory-only."
  :type '(choice (const :tag "Memory only" nil)
                 (file :tag "SQLite database path"))
  :group 'evoke)

(defcustom evoke-default-sources
  '(buffers project-files recentf bookmarks org kill-ring ripgrep commands git)
  "Ordered list of built-in source symbols shown by `M-x evoke'."
  :type '(repeat symbol)
  :group 'evoke)

(defcustom evoke-embark-bridge t
  "When non-nil and `embark' is loaded, merge `embark-*-map' into `:more' actions."
  :type 'boolean
  :group 'evoke)

(defcustom evoke-completing-read-exclude-commands
  '(read-passwd)
  "Commands that bypass `evoke-completing-read-mode' and use standard minibuffer."
  :type '(repeat symbol)
  :group 'evoke)

(defcustom evoke-completing-read-max-depth 4
  "Maximum nested `evoke-completing-read' depth before falling back to minibuffer."
  :type 'integer
  :group 'evoke)

;;;; Unified Candidate Record (`evoke-item')

(cl-defstruct (evoke-item (:constructor evoke-item-create))
  "Candidate item rendered, previewed, and acted upon by Evoke."
  id
  title
  subtitle
  category
  source
  group
  value
  match-text
  icon
  badge
  badge-color
  match-spans
  (score 0.0)
  meta)

(defun evoke-item-match-string (item)
  "Return cached searchable string for `evoke-item' ITEM."
  (or (evoke-item-match-text item)
      (let* ((ttl (or (evoke-item-title item) ""))
             (sub (or (evoke-item-subtitle item) ""))
             (txt (if (string-empty-p sub) ttl (concat ttl " " sub))))
        (setf (evoke-item-match-text item) txt)
        txt)))

;;;; Protocol Structs & Registries

(cl-defstruct (evoke--source-def (:constructor evoke--source-def-make))
  name
  title
  category
  narrow-key
  icon
  (priority 50)
  enabled-p
  items
  async
  (debounce 0.08)
  (min-query 0)
  (match-mode 'emacs)
  (default-limit 8)
  actions
  export)

(cl-defstruct (evoke--previewer-def (:constructor evoke--previewer-def-make))
  category
  (debounce nil)
  fast
  rich)

(cl-defstruct (evoke--action-def (:constructor evoke--action-def-make))
  id
  label
  key
  fn
  (after 'close)
  danger
  batch-p)

(cl-defstruct (evoke--action-set (:constructor evoke--action-set-make))
  category
  primary
  quick
  more
  embark-map)

(cl-defstruct (evoke--profile-def (:constructor evoke--profile-def-make))
  name
  title
  sources
  (initial-scope 'all)
  (layout 'rich)
  placement
  width
  height
  placeholder)

(defvar evoke--source-registry (make-hash-table :test #'eq)
  "Registry mapping source symbol -> `evoke--source-def'.")

(defvar evoke--source-order nil
  "Registration order of source symbols for deterministic tie-breaking.")

(defvar evoke--previewer-registry (make-hash-table :test #'eq)
  "Registry mapping category symbol -> `evoke--previewer-def'.")

(defvar evoke--action-registry (make-hash-table :test #'eq)
  "Registry mapping category symbol -> `evoke--action-set'.")

(defvar evoke--exporter-registry (make-hash-table :test #'eq)
  "Registry mapping category symbol -> exporter function.")

(defvar evoke--profile-registry (make-hash-table :test #'eq)
  "Registry mapping profile symbol -> `evoke--profile-def'.")

(defvar evoke--history-table (make-hash-table :test #'eq)
  "Per-profile query history table mapping profile symbol -> list of strings.")

(defconst evoke--history-limit 50
  "Maximum number of remembered queries per Evoke profile.")

(defun evoke--normalize-action (spec &optional fallback-id)
  "Normalize action SPEC into an `evoke--action-def'."
  (cond
   ((evoke--action-def-p spec) spec)
   ((and (consp spec) (stringp (car spec)))
    (let* ((label (car spec))
           (pl (cdr spec))
           (id (or (plist-get pl :id)
                   fallback-id
                   (intern (downcase (replace-regexp-in-string
                                      "[^a-zA-Z0-9]+" "-" label))))))
      (evoke--action-def-make
       :id id
       :label label
       :key (plist-get pl :key)
       :fn (plist-get pl :fn)
       :after (or (plist-get pl :after) 'close)
       :danger (plist-get pl :danger)
       :batch-p (plist-get pl :batch))))
   (t nil)))

(eval-and-compile
  (defun evoke--expand-action-spec (form)
    "Macro-expand declarative action FORM into a `list' expression."
    (if (and (consp form) (stringp (car form)))
        `(list ,@form)
      form))

  (defun evoke--expand-action-list (form)
    "Macro-expand list of declarative action FORMs into nested `list' calls."
    (if (and (consp form) (consp (car form)) (stringp (caar form)))
        `(list ,@(mapcar #'evoke--expand-action-spec form))
      form)))

;;;; 1. Source Registry

(cl-defun evoke-register-source
    (name &key title category narrow-key icon (priority 50)
          enabled-p items async (debounce 0.08) (min-query 0)
          (match-mode 'emacs) (default-limit 8) actions export)
  "Register or replace Evoke source NAME."
  (unless (symbolp name)
    (user-error "Source name must be a symbol: %S" name))
  (let ((def (evoke--source-def-make
              :name name
              :title (or title (capitalize (symbol-name name)))
              :category (or category name)
              :narrow-key narrow-key
              :icon icon
              :priority priority
              :enabled-p enabled-p
              :items items
              :async async
              :debounce debounce
              :min-query min-query
              :match-mode match-mode
              :default-limit default-limit
              :actions (delq nil (mapcar #'evoke--normalize-action actions))
              :export export)))
    (unless (gethash name evoke--source-registry)
      (setq evoke--source-order (append evoke--source-order (list name))))
    (puthash name def evoke--source-registry)
    name))

(defmacro evoke-define-source (name &rest spec)
  "Declaratively register Evoke source NAME with keyword SPEC."
  (declare (indent 1))
  (let ((expanded nil)
        (tail spec))
    (while tail
      (let ((k (car tail))
            (v (cadr tail)))
        (push k expanded)
        (push (if (eq k :actions) (evoke--expand-action-list v) v) expanded)
        (setq tail (cddr tail))))
    `(evoke-register-source ',name ,@(nreverse expanded))))

(defun evoke-source-get (name)
  "Return registered source descriptor for NAME, or nil."
  (gethash name evoke--source-registry))

(defun evoke-sources (&optional names)
  "Return ordered list of registered source descriptors.
When NAMES is non-nil, resolve that explicit list in order; otherwise
return all registered sources sorted by `:priority'."
  (let ((defs
         (if names
             (delq nil (mapcar #'evoke-source-get names))
           (delq nil (mapcar #'evoke-source-get evoke--source-order)))))
    (if names
        defs
      (cl-stable-sort (copy-sequence defs) #'<
                      :key #'evoke--source-def-priority))))

;;;; 2. Previewer Registry

(cl-defun evoke-register-previewer (category &key debounce fast rich)
  "Register or replace Evoke previewer for CATEGORY."
  (puthash category
           (evoke--previewer-def-make
            :category category
            :debounce debounce
            :fast fast
            :rich rich)
           evoke--previewer-registry)
  category)

(defmacro evoke-define-previewer (category &rest spec)
  "Declaratively register Evoke previewer for CATEGORY with keyword SPEC."
  (declare (indent 1))
  `(evoke-register-previewer ',category ,@spec))

(defun evoke-previewer-get (category)
  "Return previewer descriptor for CATEGORY, falling back to `default'."
  (or (gethash category evoke--previewer-registry)
      (gethash 'default evoke--previewer-registry)))

(defun evoke-has-rich-previewer-p (category)
  "Return non-nil when CATEGORY has a dedicated registered previewer."
  (let ((pdef (and category (gethash category evoke--previewer-registry))))
    (and pdef (functionp (evoke--previewer-def-rich pdef)))))

;;;; 3. Action Registry & Embark Bridge

(cl-defun evoke-register-actions (category &key primary quick more embark-map)
  "Register or replace Evoke action set for CATEGORY."
  (puthash category
           (evoke--action-set-make
            :category category
            :primary (evoke--normalize-action primary 'primary)
            :quick (delq nil (mapcar #'evoke--normalize-action quick))
            :more (delq nil (mapcar #'evoke--normalize-action more))
            :embark-map embark-map)
           evoke--action-registry)
  category)

(defmacro evoke-define-actions (category &rest spec)
  "Declaratively register Evoke actions for CATEGORY with keyword SPEC."
  (declare (indent 1))
  (let ((expanded nil)
        (tail spec))
    (while tail
      (let ((k (car tail))
            (v (cadr tail)))
        (push k expanded)
        (push (pcase k
                (:primary (evoke--expand-action-spec v))
                ((or :quick :more) (evoke--expand-action-list v))
                (_ v))
              expanded)
        (setq tail (cddr tail))))
    `(evoke-register-actions ',category ,@(nreverse expanded))))

(defun evoke--bridge-embark-actions (category embark-map-sym used-keys)
  "Harvest single-key actions from Embark keymap for CATEGORY avoiding USED-KEYS."
  (when evoke-embark-bridge
    (let* ((map-sym (or embark-map-sym
                        (when (boundp 'embark-keymap-alist)
                          (let ((ent (assq category (symbol-value 'embark-keymap-alist))))
                            (if (consp (cdr ent)) (cadr ent) (cdr ent))))))
           (km (and (symbolp map-sym) (boundp map-sym) (symbol-value map-sym)))
           (out nil))
      (when (keymapp km)
        (map-keymap
         (lambda (ev def)
           (when (and (< (length out) 12)
                      (characterp ev) (>= ev 33) (<= ev 126)
                      (symbolp def) (commandp def)
                      (not (string-prefix-p "embark-" (symbol-name def))))
             (let ((kstr (char-to-string ev)))
               (unless (member kstr used-keys)
                 (push kstr used-keys)
                 (let ((cmd def))
                   (push (evoke--action-def-make
                          :id (intern (format "embark-%s" (symbol-name cmd)))
                          :label (capitalize
                                  (replace-regexp-in-string "-" " " (symbol-name cmd)))
                          :key kstr
                          :fn (lambda (it)
                                (let ((target (or (and (stringp (evoke-item-value it))
                                                       (evoke-item-value it))
                                                  (evoke-item-title it))))
                                  (condition-case nil
                                      (funcall cmd target)
                                    (wrong-number-of-arguments
                                     (call-interactively cmd)))))
                          :after 'close)
                         out))))))
         km))
      (nreverse out))))

(defun evoke-actions-for (item)
  "Return resolved plist `(:primary A :quick LIST :more LIST :all LIST)' for ITEM."
  (let* ((cat (and (evoke-item-p item) (evoke-item-category item)))
         (src-sym (and (evoke-item-p item) (evoke-item-source item)))
         (src-def (and src-sym (evoke-source-get src-sym)))
         (aset (or (and cat (gethash cat evoke--action-registry))
                   (gethash 'default evoke--action-registry)))
         (prim (and aset (evoke--action-set-primary aset)))
         (quick (copy-sequence (and aset (evoke--action-set-quick aset))))
         (more (copy-sequence (and aset (evoke--action-set-more aset))))
         (extra (and src-def (evoke--source-def-actions src-def))))
    (when extra
      (setq more (append extra more)))
    (let* ((base (delq nil (append (list prim) quick more)))
           (used-keys (delq nil (mapcar #'evoke--action-def-key base)))
           (embark-acts (and cat
                             (evoke--bridge-embark-actions
                              cat (and aset (evoke--action-set-embark-map aset))
                              used-keys))))
      (when embark-acts
        (setq more (append more embark-acts)))
      (list :primary prim
            :quick quick
            :more more
            :all (delq nil (append (list prim) quick more))))))

;;;; 4. Exporter Registry

(defun evoke-register-exporter (category fn)
  "Register exporter function FN `(lambda (items query scope) ...)' for CATEGORY."
  (puthash category fn evoke--exporter-registry)
  category)

(defmacro evoke-define-exporter (category fn)
  "Declaratively register exporter FN for CATEGORY."
  (declare (indent 1))
  `(evoke-register-exporter ',category ,fn))

(defun evoke-exporter-for (category &optional source-name)
  "Return exporter function for SOURCE-NAME or CATEGORY, falling back to `default'."
  (or (and source-name
           (when-let* ((sdef (evoke-source-get source-name)))
             (evoke--source-def-export sdef)))
      (and category (gethash category evoke--exporter-registry))
      (gethash 'default evoke--exporter-registry)))

;;;; 5. Profile Registry & Per-Profile Query History

(cl-defun evoke-register-profile
    (name &key title sources (initial-scope 'all) (layout 'rich)
          placement width height placeholder)
  "Register or replace declarative Evoke workspace profile NAME."
  (unless (symbolp name)
    (user-error "Profile name must be a symbol: %S" name))
  (puthash name
           (evoke--profile-def-make
            :name name
            :title title
            :sources sources
            :initial-scope initial-scope
            :layout layout
            :placement placement
            :width width
            :height height
            :placeholder placeholder)
           evoke--profile-registry)
  name)

(defmacro evoke-define-profile (name &rest spec)
  "Declaratively register Evoke workspace profile NAME with keyword SPEC."
  (declare (indent 1))
  `(evoke-register-profile ',name ,@spec))

(defun evoke-profile-get (name)
  "Return registered profile descriptor for NAME, or nil."
  (gethash name evoke--profile-registry))

(defun evoke-history-push (profile query)
  "Record non-empty QUERY into PROFILE's ring history."
  (let ((q (string-trim (or query ""))))
    (unless (string-empty-p q)
      (let* ((key (or profile 'evoke))
             (cur (delete q (copy-sequence (gethash key evoke--history-table))))
             (next (cons q cur)))
        (when (> (length next) evoke--history-limit)
          (setq next (cl-subseq next 0 evoke--history-limit)))
        (puthash key next evoke--history-table)
        next))))

(defun evoke-history-get (profile)
  "Return list of recent queries recorded for PROFILE (most recent first)."
  (gethash (or profile 'evoke) evoke--history-table))

;;;; Decayed Frecency Store (Memory + Optional Emacs 29 SQLite)

(defvar evoke--frecency-mem (make-hash-table :test #'equal)
  "In-memory frecency map `(CATEGORY . KEY) -> (COUNT . LAST-TIME)'.")

(defvar evoke--frecency-db nil
  "Cached SQLite handle for `evoke-frecency-file', or `unavailable'.")

(defconst evoke--frecency-half-life (* 7.0 86400.0)
  "Seven-day half-life in seconds for frecency decay.")

(defun evoke--frecency-ensure-db ()
  "Open or return SQLite frecency DB handle when available and configured."
  (cond
   ((or noninteractive (null evoke-frecency-file)) nil)
   ((eq evoke--frecency-db 'unavailable) nil)
   (evoke--frecency-db evoke--frecency-db)
   ((and (fboundp 'sqlite-available-p) (sqlite-available-p))
    (condition-case nil
        (let* ((dir (file-name-directory evoke-frecency-file))
               (_ (when (and dir (not (file-directory-p dir)))
                    (make-directory dir t)))
               (db (sqlite-open evoke-frecency-file)))
          (sqlite-execute db "PRAGMA journal_mode=WAL;")
          (sqlite-execute
           db
           "CREATE TABLE IF NOT EXISTS frecency (
              category TEXT NOT NULL,
              item_key TEXT NOT NULL,
              count REAL NOT NULL,
              last_ts REAL NOT NULL,
              PRIMARY KEY (category, item_key)
            );")
          (dolist (row (sqlite-select
                        db "SELECT category, item_key, count, last_ts FROM frecency"))
            (puthash (cons (intern (nth 0 row)) (nth 1 row))
                     (cons (float (nth 2 row)) (float (nth 3 row)))
                     evoke--frecency-mem))
          (setq evoke--frecency-db db)
          db)
      (error
       (setq evoke--frecency-db 'unavailable)
       nil)))
   (t
    (setq evoke--frecency-db 'unavailable)
    nil)))

(defun evoke-record-visit (category key)
  "Record an interactive visit for `(CATEGORY . KEY)' in frecency storage."
  (when (and category (stringp key) (not (string-empty-p key)))
    (let* ((now (float-time))
           (k (cons category key))
           (prev (gethash k evoke--frecency-mem))
           (decayed (if prev
                        (* (car prev)
                           (expt 0.5 (/ (max 0.0 (- now (cdr prev)))
                                        evoke--frecency-half-life)))
                      0.0))
           (next-count (+ decayed 1.0)))
      (puthash k (cons next-count now) evoke--frecency-mem)
      (when-let* ((db (evoke--frecency-ensure-db)))
        (ignore-errors
          (sqlite-execute
           db
           "INSERT INTO frecency (category, item_key, count, last_ts)
            VALUES (?, ?, ?, ?)
            ON CONFLICT(category, item_key)
            DO UPDATE SET count=excluded.count, last_ts=excluded.last_ts;"
           (list (symbol-name category) key next-count now)))))))

(defun evoke-frecency-score (category key)
  "Return current decayed frecency score (>= 0.0) for `(CATEGORY . KEY)'."
  (evoke--frecency-ensure-db)
  (let ((rec (and category key (gethash (cons category key) evoke--frecency-mem))))
    (if (null rec)
        0.0
      (let ((age (max 0.0 (- (float-time) (cdr rec)))))
        (* (car rec) (expt 0.5 (/ age evoke--frecency-half-life)))))))

(provide 'evoke-core)
;;; evoke-core.el ends here
