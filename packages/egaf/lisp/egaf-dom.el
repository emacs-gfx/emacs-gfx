;;; egaf-dom.el --- Spatial Text-Canvas Isomorphism & In-GUI Live Visual Editing -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; True visual text engine establishing a bidirectional spatial mapping between
;; Emacs's 4 C-kernel buffer primitives (`Buffer Text', `point', `region', and
;; standard Emacs `overlays') and live 60 FPS GPU glyph geometry (`egaf-scene'):
;;
;; 1. Pure 2D Spatial Buffer Projection:
;;    - Projects ONLY real UI text in 2D visual block/row reading order plus
;;      full unclipped virtual-scroll rows (zero fake ASCII banners or tags).
;;    - Maintains an ordered interval table `span-vec' where every visible span
;;      satisfies `(- end beg) == (length (aref run 2))' for O(log N) sub-pixel
;;      character-to-GPU lookup, invariant under virtual scrolling & selection.
;; 2. Zero-Adapter Visual Compositor (`pre-redisplay-functions' + `post-command-hook'):
;;    - Projects Emacs `point' as a GPU focus caret, active `region' (`C-SPC' or
;;      mouse text drag) as sub-pixel translucent selection capsules, and any
;;      Emacs `overlay' (`isearch', `lazy-highlight', `avy' lead badges,
;;      `symbol-overlay', `iedit', etc.) directly onto the 60 FPS GPU scene.
;;    - Auto-scrolls off-screen virtual rows into view (`< 1 ms') when `point'
;;      lands on them without rewriting buffer characters.
;; 3. In-GUI Live `C-x C-q' Visual Editing (`egaf-edit-mode'):
;;    - Never hides the 60 FPS GPU canvas.  `after-change-functions' streams
;;      live field & collection drafts to the GPU on every keystroke and native
;;      `C-/' (`undo'), committing on `C-c C-c' or rolling back on `C-c C-k'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'egfx)
(require 'egaf-signal)
(require 'egaf-node)
(require 'egaf-layout)
(require 'egaf-scene)
(require 'egaf-runtime)

(defvar isearch-mode)
(defvar isearch-mode-end-hook-quit)

(defcustom egaf-dom-enabled t
  "When non-nil, synchronize mounted EGAF canvases with their Spatial Buffer."
  :type 'boolean
  :group 'egaf)

(defcustom egaf-visual-caret 'auto
  "Visibility policy for the in-GUI GPU text cursor.
`auto' (default) drives EGAF's four-state interaction model (`navigation',
`text', `input', `dom-edit'): applications open in cursorless `navigation'
state so single-key `:shortcuts' and widget navigation own the keyboard;
clicking pure non-interactive text, dragging across any text, starting
mark/search (`C-SPC', `C-s'), or pressing `C-c v' (`egaf-dom-toggle-caret')
reveals the GPU cursor and locks motion/selection to the active pane (`ESC' /
`C-g' or clicking blank space/controls dismisses back to `navigation').
`window' displays the GPU cursor whenever the EGAF buffer's window is selected
and no in-canvas `egaf-editable' owns input focus.
`always' keeps the GPU cursor visible even in unfocused windows; nil hides it
outside active selections, search, and `egaf-edit-mode'."
  :type '(choice (const :tag "Four-state on-demand text cursor" auto)
                 (const :tag "Active window (always visible when focused)" window)
                 (const :tag "Always visible" always)
                 (const :tag "Hidden in browse mode" nil))
  :group 'egaf)

(defcustom egaf-dom-max-items 2000
  "Maximum items projected per virtualized collection into the Spatial Buffer."
  :type 'integer
  :group 'egaf)

(defcustom egaf-dom-sync-delay 0.03
  "Idle coalesce delay in seconds before background Spatial Buffer projection."
  :type 'number
  :group 'egaf)

(defvar egaf-dom-after-project-hook nil
  "Normal hook run in the EGAF app buffer after Spatial Buffer projection.")

(defvar egaf-dom-commit-hook nil
  "Abnormal hook run with `(APP DIFF-RESULTS)' after `egaf-dom-commit'.")

;;;; Host-Theme-Adaptive Semantic Faces & Column Alignment Tabstops

(defface egaf-dom-heading-face
  '((t :inherit bold))
  "Face for headings and hero titles in EGAF Spatial Buffers and `swiper'."
  :group 'egaf)

(defface egaf-dom-primary-face
  '((t :weight medium))
  "Face for primary item titles and navigation labels in Spatial Buffers."
  :group 'egaf)

(defface egaf-dom-secondary-face
  '((t :inherit font-lock-variable-name-face))
  "Face for secondary fields (e.g. artist, process owner) in Spatial Buffers."
  :group 'egaf)

(defface egaf-dom-muted-face
  '((t :inherit shadow))
  "Face for indices, album metadata, timestamps, and counts in Spatial Buffers."
  :group 'egaf)

(defface egaf-dom-badge-face
  '((((background dark)) :foreground "#fbbf24" :weight semi-bold)
    (((background light)) :foreground "#b45309" :weight semi-bold))
  "Face for quality/status micro-tags (`HQ', `VIP', `SVIP') in Spatial Buffers."
  :group 'egaf)

(defface egaf-dom-active-face
  '((((background dark)) :foreground "#38bdf8" :weight bold)
    (((background light)) :foreground "#0284c7" :weight bold))
  "Face for active navigation items or currently playing rows in Spatial Buffers."
  :group 'egaf)

(defconst egaf--dom-align-space-vec
  (let ((v (make-vector 96 nil)))
    (dotimes (c 96)
      (aset v c (concat " " (propertize " " 'display (list 'space :align-to c)))))
    v)
  "Pre-allocated propertized column-alignment separators for columns `0..95'.")

(defun egaf-dom-align-space (column)
  "Return a 2-space separator aligning display visually to COLUMN.
Preserves plain `\"  \"' in `buffer-substring-no-properties' while aligning
columns cleanly in `swiper', `consult-line', `occur', and Emacs windows."
  (if (and (integerp column) (>= column 0) (< column 96))
      (aref egaf--dom-align-space-vec column)
    (concat " " (propertize " " 'display (list 'space :align-to column)))))

;;;; Per-App Spatial DOM State

(cl-defstruct (egaf--dom-state (:constructor egaf--dom-state-make) (:copier nil))
  "Per-app Spatial Text-Buffer mapping, visual sync cache, and live edit state."
  timer
  (dirty nil)
  (syncing nil)
  content-sig
  ;; Hash tables: symbol -> descriptor plist
  (collections (make-hash-table :test #'equal))
  (scroll-to-col (make-hash-table :test #'equal))
  (fields (make-hash-table :test #'equal))
  ;; Sorted vector of `[0:beg 1:end 2:kind 3:target 4:col-id 5:item-id 6:aux]'
  ;;   kind = `live'    -> target is `run' vector from `egaf-scene'
  ;;   kind = `virtual' -> target is `(:scroll-id SID :index IDX :y Y :item-h H)'
  (span-vec [])
  (live-span-vec [])
  (col-cache (make-hash-table :test #'equal))
  (cache-hit-cols (make-hash-table :test #'equal))
  ;; `(COL-ID . ITEM-ID) -> line-beg-pos' and `COL-ID -> vector of (BEG . END)'
  (item-pos (make-hash-table :test #'equal))
  (col-lines (make-hash-table :test #'equal))
  (col-bounds (make-hash-table :test #'equal))
  ;; `FIELD-ID -> (BEG . END)' in read-only buffer
  (field-bounds (make-hash-table :test #'equal))
  ;; Remembered external selection state `COL-ID -> SELECTED-ID'
  (last-sel (make-hash-table :test #'equal))
  ;; Visual compositor short-circuit signature & four-state pane-locked caret
  (caret-visible nil)
  (pane-lock nil)
  (pre-isearch-state nil)
  (last-point 1)
  visual-sig
  (scene-flush-seen -1)
  ;; Reactive signals read by widgets/apps during `egaf-edit-mode'
  draft-items-ref   ; `egaf-ref' holding alist `(COL-ID . ITEMS-LIST)'
  draft-fields-ref  ; `egaf-ref' holding alist `(FIELD-ID . STRING)'
  (editing nil)
  (applying-draft nil)
  ;; Edit-session tracking markers:
  ;;   `edit-fields' = list of `(:id FID :beg M-BEG :end M-END :orig STR :desc DESC)'
  ;;   `edit-cols'   = list of `(:id CID :beg M-BEG :end M-END :orig-map HT :line-map HT :order LIST :desc DESC)'
  edit-fields
  edit-cols)

(defun egaf--dom-ensure-state (app)
  "Return or initialize `egaf--dom-state' on APP."
  (or (egaf-app-dom app)
      (let ((st (egaf--dom-state-make
                 :draft-items-ref (egaf-ref nil)
                 :draft-fields-ref (egaf-ref nil))))
        (setf (egaf-app-dom app) st)
        st)))

(defun egaf--dom-target-window (buf)
  "Return the primary live window displaying BUF (preferring active/targeted)."
  (when (buffer-live-p buf)
    (let ((sw (selected-window))
          (app (buffer-local-value 'egaf--buffer-app buf)))
      (cond
       ((and (window-live-p sw) (eq (window-buffer sw) buf))
        sw)
       ((and (minibuffer-window-active-p sw)
             (let ((mw (minibuffer-selected-window)))
               (and (window-live-p mw) (eq (window-buffer mw) buf) mw))))
       ((let ((aw (and (egaf-app-p app) (egaf-app-window app))))
          (and (window-live-p aw) (eq (window-buffer aw) buf) aw)))
       (t
        (get-buffer-window buf t))))))

(defun egaf--dom-minibuffer-targeting-p (buf)
  "Return non-nil while an active minibuffer session targets BUF.
Remains non-nil inside `with-ivy-window' and `minibuffer-exit-hook'
\(`minibuffer-depth' > 0) so line-indexed minibuffer tools (`swiper',
`consult-line') never suffer mid-session line-number shifts."
  (and (buffer-live-p buf)
       (> (minibuffer-depth) 0)
       (active-minibuffer-window)
       (let ((mw (minibuffer-selected-window)))
         (and (window-live-p mw)
              (eq (window-buffer mw) buf)))))

(defun egaf--dom-window-active-p (buf)
  "Return non-nil when BUF is in `selected-window' or minibuffer target window."
  (when (buffer-live-p buf)
    (let ((sw (selected-window)))
      (or (and (window-live-p sw) (eq (window-buffer sw) buf))
          (egaf--dom-minibuffer-targeting-p buf)))))

(defun egaf--dom-effective-point (buf &optional win)
  "Return authoritative `window-point' for BUF (using WIN when live on BUF)."
  (if (not (buffer-live-p buf))
      1
    (let ((w (if (and win (window-live-p win) (eq (window-buffer win) buf))
                 win
               (egaf--dom-target-window buf))))
      (if w
          (window-point w)
        (with-current-buffer buf (point))))))

(defun egaf--dom-set-point (buf pos)
  "Synchronize both buffer `point' and all `window-point' markers of BUF to POS."
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (let ((clamped (max (point-min) (min (point-max) pos))))
        (goto-char clamped)
        (dolist (w (get-buffer-window-list buf nil t))
          (set-window-point w clamped))
        clamped))))

;;;; Live Draft Readers (Reactive in Edit Mode, Zero-Track Fast Path at Rest)

(defun egaf-dom-draft-items (app collection fallback-items)
  "Return live `C-x C-q' draft items for COLLECTION on APP, or FALLBACK-ITEMS."
  (if (not (egaf-app-p app))
      fallback-items
    (let* ((st (egaf--dom-ensure-state app))
           (drafts (egaf-value (egaf--dom-state-draft-items-ref st)))
           (cell (and drafts (egaf--dom-state-editing st)
                      (assoc collection drafts))))
      (if cell (cdr cell) fallback-items))))

(defun egaf-dom-draft-field (app field fallback-value)
  "Return live `C-x C-q' draft string for FIELD on APP, or FALLBACK-VALUE."
  (if (not (egaf-app-p app))
      fallback-value
    (let* ((st (egaf--dom-ensure-state app))
           (drafts (egaf-value (egaf--dom-state-draft-fields-ref st)))
           (cell (and drafts (egaf--dom-state-editing st)
                      (assoc field drafts))))
      (if cell (cdr cell) fallback-value))))

;;;; Declarative Zero-Layout Semantic Descriptor Helper

(defun egaf-dom-node (&rest props)
  "Construct a zero-layout semantic descriptor node for `egaf-dom'.
PROPS describes a `:role' (`collection', `field', or `banner') without
occupying any visual layout space or emitting GPU primitives."
  (egaf-box :key (or (plist-get props :key)
                     (when-let* ((c (plist-get props :collection)))
                       (format "dom-col:%s" c))
                     (when-let* ((f (plist-get props :field)))
                       (format "dom-fld:%s" f))
                     "dom-node")
            :width 0.0 :height 0.0
            :flex-shrink 0.0
            :pointer-events 'none
            :dom-zero-layout t
            :dom props))

;;;; Semantic Descriptor Extraction from Concrete Node Tree

(defvar egaf--dom-default-row-cache (make-hash-table :test #'eq :weakness 'key)
  "Weak cache `ITEM -> ((COL-KEYS . FORMATTED-STR) ...)' for default rows.")

(defun egaf--dom-extract-live-spans (svec)
  "Return compact vector containing strictly the `live' GPU spans in SVEC."
  (let ((acc nil)
        (n (length svec)))
    (dotimes (i n)
      (let ((sp (aref svec i)))
        (when (eq (aref sp 2) 'live)
          (push sp acc))))
    (vconcat (nreverse acc))))

(defun egaf--dom-set-spans (st svec)
  "Install sorted SVEC and its compact `live-span-vec' projection onto ST."
  (setf (egaf--dom-state-span-vec st) svec
        (egaf--dom-state-live-span-vec st) (egaf--dom-extract-live-spans svec)))

(defun egaf--dom-columns-pure-keys (columns)
  "Return deterministic `(KEY . FORMAT-SPEC)' signature when COLUMNS is pure."
  (when (and (consp columns)
             (cl-every (lambda (c)
                         (let ((fmt (plist-get c :format)))
                           (or (null fmt) (stringp fmt) (symbolp fmt))))
                       columns))
    (mapcar (lambda (c) (cons (plist-get c :key) (plist-get c :format)))
            columns)))

(defun egaf--dom-clean-line-str (s)
  "Trim S and collapse CR/LF without regex overhead on clean single-line strings."
  (let* ((len (length s))
         (b 0)
         (e len))
    (while (and (< b e) (<= (aref s b) 32))
      (setq b (1+ b)))
    (while (and (> e b) (<= (aref s (1- e)) 32))
      (setq e (1- e)))
    (if (= b e)
        ""
      (let ((sub (if (and (= b 0) (= e len)) s (substring s b e))))
        (if (or (string-search "\n" sub) (string-search "\r" sub))
            (replace-regexp-in-string "[\r\n]+" " " sub)
          sub)))))

(defun egaf--dom-compile-col-specs (columns)
  "Pre-extract `(KEY . FORMAT)' pairs from COLUMNS to avoid per-row plist scans."
  (mapcar (lambda (col)
            (cons (plist-get col :key) (plist-get col :format)))
          columns))

(defun egaf--dom-format-compiled-cols (item idx col-specs)
  "Fast single-pass formatter for plist ITEM at IDX using compiled COL-SPECS."
  (let ((head nil)
        (tail-parts nil))
    (dolist (spec col-specs)
      (let* ((k (car spec))
             (fmt (cdr spec))
             (raw (and k (plist-get item k)))
             (num-clean nil)
             (s (cond ((functionp fmt) (funcall fmt raw item))
                      ((stringp fmt)
                       (setq num-clean (numberp raw))
                       (format fmt (or raw 0.0)))
                      ((null raw) nil)
                      ((stringp raw) raw)
                      ((numberp raw)
                       (setq num-clean t)
                       (number-to-string raw))
                      (t (format "%s" raw)))))
        (when (and (stringp s) (> (length s) 0))
          (let ((clean (if num-clean s (egaf--dom-clean-line-str s))))
            (when (> (length clean) 0)
              (if (null head)
                  (setq head clean)
                (push clean tail-parts)))))))
    (cond
     ((and head tail-parts)
      (let* ((hlen (length head))
             (full (concat head "  " (mapconcat #'identity (nreverse tail-parts) "  "))))
        (put-text-property 0 hlen 'face 'egaf-dom-primary-face full)
        (put-text-property (+ hlen 2) (length full) 'face 'egaf-dom-muted-face full)
        full))
     (head
      (propertize head 'face 'egaf-dom-primary-face))
     (t
      (propertize (format "Item %d" (1+ idx)) 'face 'egaf-dom-primary-face)))))

(defun egaf--dom-default-format-item-uncached (item idx &optional columns col-specs)
  "Compute uncached formatted Spatial Buffer line for ITEM at IDX."
  (cond
   ((stringp item)
    (propertize (if (or (string-search "\n" item) (string-search "\r" item))
                    (replace-regexp-in-string "[\r\n]+" " " item)
                  item)
                'face 'egaf-dom-primary-face))
   ((and (or col-specs (consp columns)) (consp item))
    (egaf--dom-format-compiled-cols
     item idx (or col-specs (egaf--dom-compile-col-specs columns))))
   ((and (consp item) (keywordp (car item)))
    (let ((nm (or (plist-get item :name)
                  (plist-get item :title)
                  (plist-get item :label)
                  (plist-get item :text)
                  (plist-get item :content))))
      (if nm
          (let ((s (if (stringp nm) nm (format "%s" nm))))
            (propertize (if (or (string-search "\n" s) (string-search "\r" s))
                            (replace-regexp-in-string "[\r\n]+" " " s)
                          s)
                        'face 'egaf-dom-primary-face))
        (format "%S" item))))
   (t (format "%s" item))))

(defun egaf--dom-default-format-item (item idx &optional columns pre-pure-keys col-specs)
  "Format domain ITEM at IDX into a single propertized, aligned text line."
  (if (not (consp item))
      (egaf--dom-default-format-item-uncached item idx columns col-specs)
    (let ((pure-keys (cond
                      ((not (eq pre-pure-keys 'egaf--uncomputed))
                       (or pre-pure-keys
                           (if (consp columns)
                               (egaf--dom-columns-pure-keys columns)
                             'egaf--no-cols)))
                      ((consp columns)
                       (egaf--dom-columns-pure-keys columns))
                      (t 'egaf--no-cols))))
      (if (null pure-keys)
          (egaf--dom-default-format-item-uncached item idx columns col-specs)
        (let* ((existing (gethash item egaf--dom-default-row-cache))
               (hit (assoc pure-keys existing)))
          (if hit
              (cdr hit)
            (let ((res (egaf--dom-default-format-item-uncached item idx columns col-specs)))
              (puthash item
                       (cons (cons pure-keys res)
                             (if (>= (length existing) 3)
                                 (list (car existing))
                               existing))
                       egaf--dom-default-row-cache)
              res)))))))

(defun egaf--dom-extract-descriptors (node st)
  "Extract `collections' and `fields' descriptors on ST from concrete NODE."
  (when (egaf-node-p node)
    (let ((props (egaf-node-props node)))
      (unless (plist-get props :dom-ignore)
        (when-let* ((dom (plist-get props :dom)))
          (pcase (plist-get dom :role)
            ('collection
             (when-let* ((cid (plist-get dom :collection)))
               (unless (gethash cid (egaf--dom-state-collections st))
                 (let* ((raw-items (plist-get dom :items))
                        (ivec (cond ((vectorp raw-items) raw-items)
                                    ((listp raw-items) (vconcat raw-items))
                                    (t [])))
                        (cols (plist-get dom :columns))
                        (col-specs (and (consp cols)
                                        (egaf--dom-compile-col-specs cols)))
                        (pure-keys (and (consp cols)
                                        (egaf--dom-columns-pure-keys cols)))
                        (custom-fmt (plist-get dom :format-item))
                        (fmt-sig
                         (cond
                          (custom-fmt (cons 'custom custom-fmt))
                          ((null cols) '(default))
                          (pure-keys (cons 'default pure-keys))
                          (t nil)))
                        (get-id (or (plist-get dom :get-id)
                                    (lambda (it i)
                                      (or (and (consp it) (plist-get it :id)) i))))
                        (fmt-fn (or custom-fmt
                                    (let ((pk (or pure-keys
                                                  (and (null cols) 'egaf--no-cols)))
                                          (cs col-specs))
                                      (lambda (it i)
                                        (if pk
                                            (egaf--dom-default-format-item it i cols pk cs)
                                          (egaf--dom-default-format-item-uncached it i cols cs))))))
                        (sid (plist-get dom :scroll-id))
                        (desc (append (list :id cid
                                            :item-vec ivec
                                            :eff-get-id get-id
                                            :eff-format fmt-fn
                                            :fmt-sig fmt-sig
                                            :zero-layout (plist-get props :dom-zero-layout))
                                      dom)))
                   (puthash cid desc (egaf--dom-state-collections st))
                   (when sid
                     (puthash sid cid (egaf--dom-state-scroll-to-col st)))))))
            ('field
             (when-let* ((fid (plist-get dom :field)))
               (let* ((existing (gethash fid (egaf--dom-state-fields st)))
                      (zero-p (plist-get props :dom-zero-layout)))
                 ;; Prefer visible widget-attached `:dom' over zero-layout fallback
                 (when (or (null existing) (not zero-p))
                   (puthash fid
                            (append (list :id fid :zero-layout zero-p) dom)
                            (egaf--dom-state-fields st))))))))
        (dolist (ch (egaf-node-children node))
          (egaf--dom-extract-descriptors ch st))))))

;;;; 2D Spatial LBox -> Pure Buffer Text & `span-vec' Builder

(defun egaf--dom-lbox-activate-fn (app lb)
  "Return synthetic activate closure if LB is clickable or an `editable' box."
  (let* ((node (egaf-lbox-node lb))
         (props (egaf-node-props node))
         (cb (plist-get props :on-click)))
    (cond
     ((and (functionp cb) (not (plist-get props :disabled)))
      (let ((id (egaf-lbox-id lb))
            (key (egaf-lbox-key lb))
            (data (plist-get props :data))
            (rect (list (or (egaf-lbox-abs-x lb) 0.0)
                        (or (egaf-lbox-abs-y lb) 0.0)
                        (or (egaf-lbox-w lb) 0.0)
                        (or (egaf-lbox-h lb) 0.0))))
        (lambda ()
          (let ((egaf--current-app app))
            (egaf-batch
              (if (eql (cdr (func-arity cb)) 0)
                  (funcall cb)
                (funcall cb (list :app app :type 'activate
                                  :id id :key key :data data :rect rect))))))))
     ((and (eq (egaf-node-type node) 'editable)
           (not (plist-get props :disabled)))
      (let ((eid (or (egaf-lbox-id lb) (egaf-lbox-key lb))))
        (when eid
          (lambda ()
            (let ((egaf--current-app app))
              (egaf-focus app eid)))))))))

(defun egaf--dom-collect-subtree-runs (app lb lbox-runs inh-act out-cell
                                           &optional inh-ditem)
  "Collect `(RUN ACT-FN FIELD-ID LB DITEM)' leaves inside LB in tree order."
  (when (egaf-lbox-p lb)
    (let* ((node (egaf-lbox-node lb))
           (props (egaf-node-props node)))
      (unless (or (plist-get props :dom-ignore)
                  (plist-get props :dom-zero-layout))
        (let* ((act (or (egaf--dom-lbox-activate-fn app lb) inh-act))
               (ditem (or (plist-get props :dom-item) inh-ditem))
               (dom (plist-get props :dom))
               (fid (and (eq (plist-get dom :role) 'field)
                         (plist-get dom :field)))
               (runs (gethash lb lbox-runs)))
          (when runs
            (dolist (r runs)
              (push (list r act fid lb ditem) (car out-cell))))
          (dolist (ch (egaf-lbox-children lb))
            (egaf--dom-collect-subtree-runs
             app ch lbox-runs act out-cell ditem)))))))

(defun egaf--dom-child-multiline-p (lb)
  "Return non-nil when child LB stacks multiple vertical lines internally."
  (let ((chs (and (egaf-lbox-p lb) (egaf-lbox-children lb))))
    (and (consp chs)
         (cdr chs)
         (let ((ys (delq nil (mapcar #'egaf-lbox-abs-y chs))))
           (and (cdr ys)
                (> (- (apply #'max ys) (apply #'min ys)) 16.0))))))

(defun egaf--dom-inline-row-p (lb)
  "Return non-nil when container LB represents a single horizontal visual row."
  (let* ((node (egaf-lbox-node lb))
         (type (egaf-node-type node))
         (props (egaf-node-props node))
         (dir (or (plist-get props :direction) 'column))
         (h (float (or (egaf-lbox-h lb) 0.0)))
         (chs (egaf-lbox-children lb)))
    (and (not (eq type 'scroll))
         (not (plist-get props :dom-pane))
         (<= h 88.0)
         (not (cl-some (lambda (c)
                         (let ((cn (egaf-lbox-node c)))
                           (or (eq (egaf-node-type cn) 'scroll)
                               (plist-get (egaf-node-props cn) :dom-pane)
                               (plist-get (egaf-node-props cn) :dom-item)
                               (egaf--dom-child-multiline-p c))))
                       chs))
         (or (memq dir '(row row-reverse))
             (and (eq type 'grid)
                  (consp chs)
                  (let ((ys (delq nil (mapcar #'egaf-lbox-abs-y chs))))
                    (or (null (cdr ys))
                        (< (- (apply #'max ys) (apply #'min ys)) 20.0))))))))

(defun egaf--dom-wrap-sep (raw-text prev-ln next-ln search-pos)
  "Return separator (`\"\"', `\" \"', or `\"\\n\"') between wrapped lines."
  (if (not (stringp raw-text))
      " "
    (let ((idx (string-search prev-ln raw-text search-pos)))
      (if (null idx)
          ""
        (let ((after (+ idx (length prev-ln))))
          (cond
           ((>= after (length raw-text)) "")
           ((eq (aref raw-text after) ?\n) "\n")
           ((memq (aref raw-text after) '(?\s ?\t))
            (if (and (< (1+ after) (length raw-text))
                     (string-prefix-p next-ln (substring raw-text (1+ after))))
                " "
              " "))
           (t "")))))))

(defun egaf--dom-ensure-bol ()
  "Ensure `(point)' is at beginning of a fresh line (when buffer non-empty)."
  (unless (or (bobp) (eq (char-before) ?\n))
    (insert "\n")))

(defun egaf--dom-lbox-ident (lb)
  "Return stable identity key or ID for layout box LB."
  (and (egaf-lbox-p lb)
       (or (egaf-lbox-key lb) (egaf-lbox-id lb))))

(defun egaf--dom-infer-run-face (app run &optional lb ci)
  "Infer host-theme-adaptive Emacs face from GPU RUN typography and LB."
  (let* ((txt (or (aref run 2) ""))
         (sz (float (or (aref run 12) 13.0)))
         (font (aref run 13))
         (wt (aref run 14))
         (tbox (or lb (aref run 0)))
         (tprops (and (egaf-lbox-p tbox)
                      (egaf-node-props (egaf-lbox-node tbox))))
         (fg (and tprops (stringp (plist-get tprops :color))
                  (downcase (plist-get tprops :color))))
         (accent (and (egaf-app-p app)
                      (stringp (plist-get (egaf-app-style app) :accent))
                      (downcase (plist-get (egaf-app-style app) :accent))))
         (num-p (string-match-p
                 "\\`[0-9]+\\(?:\\.[0-9]+%?\\|:[0-9][0-9]\\)?\\'" txt)))
    (cond
     ;; Micro-tag pills (`HQ', `VIP', `SVIP', `无损', `Hi-Res')
     ((and (<= (length txt) 8)
           (<= sz 10.8)
           (not num-p))
      'egaf-dom-badge-face)
     ;; Active / accent-highlighted item
     ((and fg accent (string-prefix-p accent fg) (memq wt '(bold semibold medium)))
      'egaf-dom-active-face)
     ;; Section headings & hero titles
     ((or (>= sz 15.5)
          (and (>= sz 14.0) (memq wt '(bold semibold))))
      'egaf-dom-heading-face)
     ;; Tabular indices, counters, durations
     ((or (equal font "tabular") num-p)
      'egaf-dom-muted-face)
     ;; Secondary / caption text
     ((<= sz 11.8)
      (if (and (integerp ci) (> ci 0))
          'egaf-dom-secondary-face
        'egaf-dom-muted-face))
     (t
      'egaf-dom-primary-face))))

(defun egaf--dom-row-sep (prev-lb cur-lb row-x0 row-w)
  "Return `\"  \"' or aligned `(egaf-dom-align-space COL)' between row cells."
  (let ((px (and (egaf-lbox-p prev-lb) (egaf-lbox-abs-x prev-lb)))
        (pw (and (egaf-lbox-p prev-lb) (egaf-lbox-w prev-lb)))
        (py (and (egaf-lbox-p prev-lb) (egaf-lbox-abs-y prev-lb)))
        (cx (and (egaf-lbox-p cur-lb) (egaf-lbox-abs-x cur-lb)))
        (cy (and (egaf-lbox-p cur-lb) (egaf-lbox-abs-y cur-lb))))
    (if (not (and (numberp px) (numberp cx) (numberp row-x0)))
        "  "
      (let ((pend (+ px (or pw 0.0)))
            (dy (abs (- (or cy 0.0) (or py 0.0)))))
        ;; Stacked line inside the same multi-line cell or tightly adjacent badge
        (if (or (and (> dy 8.0) (<= (abs (- cx px)) 36.0))
                (< (- cx pend) 26.0))
            "  "
          (let* ((eff-w (max 200.0 (float (or row-w 760.0))))
                 (rel (max 0.0 (- cx row-x0)))
                 (col (if (<= eff-w 260.0)
                          ;; Narrow rail (e.g. 204px sidebar label -> right badge)
                          (min 30 (max 18 (round (* 26.0 (/ rel eff-w)))))
                        (min 88 (max 8 (+ 6 (round (* 82.0 (/ rel eff-w)))))))))
            (egaf-dom-align-space col)))))))

(defun egaf--dom-entries-fit-formatted-p (entries plain-str)
  "Return non-nil if primary text runs in ENTRIES match PLAIN-STR in order."
  (let ((off 0)
        (hits 0)
        (total 0))
    (dolist (entry entries)
      (let ((txt (aref (nth 0 entry) 2)))
        (when (and (stringp txt) (> (length txt) 0))
          (setq total (1+ total))
          (when-let* ((pos (string-search txt plain-str off)))
            (setq hits (1+ hits)
                  off (+ pos (length txt)))))))
    (or (= total 0) (>= (* hits 2) total))))

(defun egaf--dom-emit-item-line (app st col-id rid idx obj act-fn
                                     live-entries fallback-str)
  "Emit one collection row line into current buffer and record spans in ST.
Uses FALLBACK-STR when compatible so mounted and virtual rows share 100%
identical rich propertized column alignment while binding LIVE-ENTRIES runs."
  (egaf--dom-ensure-bol)
  (let* ((line-beg (point))
         (spans-added nil)
         (plain-fb (and (consp live-entries)
                        (stringp fallback-str)
                        (not (string-empty-p fallback-str))
                        (substring-no-properties fallback-str))))
    (cond
     ;; 1. Unified formatted row + mounted GPU run binding!
     ((and plain-fb
           (consp live-entries)
           (egaf--dom-entries-fit-formatted-p live-entries plain-fb))
      (insert fallback-str)
      (let ((off 0))
        (dolist (entry live-entries)
          (let* ((run (nth 0 entry))
                 (cact (or (nth 1 entry) act-fn))
                 (cfid (nth 2 entry))
                 (clb (nth 3 entry))
                 (txt (aref run 2))
                 (pos (and (stringp txt) (> (length txt) 0)
                           (string-search txt plain-fb off))))
            (when pos
              (let ((cbeg (+ line-beg pos))
                    (cend (+ line-beg pos (length txt))))
                (setq off (+ pos (length txt)))
                (when (and (functionp cact)
                           (not (eq act-fn 'egaf--row-act)))
                  (put-text-property cbeg cend 'egaf-on-activate cact))
                (when cfid
                  (put-text-property cbeg cend 'egaf-field cfid)
                  (puthash cfid (cons cbeg cend) (egaf--dom-state-field-bounds st)))
                (push (vector cbeg cend 'live run col-id rid cfid
                              (egaf--dom-lbox-ident (or clb (aref run 0))))
                      spans-added)))))))
     ;; 2. Direct live GPU runs with inferred faces & coordinate column tabstops
     ((consp live-entries)
      (let* ((first-lb (or (nth 3 (car live-entries))
                           (aref (nth 0 (car live-entries)) 0)))
             (row-x0 (and (egaf-lbox-p first-lb) (egaf-lbox-abs-x first-lb)))
             (row-w (and (egaf-app-p app) (- (egaf-app-width app) (or row-x0 0.0))))
             (prev-lb nil))
        (cl-loop for entry in live-entries
                 for ci from 0
                 for run = (nth 0 entry)
                 for cact = (or (nth 1 entry) act-fn)
                 for cfid = (nth 2 entry)
                 for clb = (or (nth 3 entry) (aref run 0))
                 for txt = (aref run 2)
                 do
                 (when (> ci 0)
                   (insert (egaf--dom-row-sep prev-lb clb row-x0 row-w)))
                 (let ((cbeg (point))
                       (fc (egaf--dom-infer-run-face app run clb ci)))
                   (insert (if fc (propertize txt 'face fc) txt))
                   (let ((cend (point)))
                     (when (and (functionp cact)
                                (not (eq act-fn 'egaf--row-act)))
                       (put-text-property cbeg cend 'egaf-on-activate cact))
                     (when cfid
                       (put-text-property cbeg cend 'egaf-field cfid)
                       (puthash cfid (cons cbeg cend) (egaf--dom-state-field-bounds st)))
                     (push (vector cbeg cend 'live run col-id rid cfid
                                   (egaf--dom-lbox-ident clb))
                           spans-added)))
                 (setq prev-lb clb))))
     ;; 3. Off-screen virtual row formatted string
     (t
      (insert (or fallback-str ""))))
    (let ((line-end (point)))
      (when (> line-end line-beg)
        (add-text-properties
         line-beg line-end
         (list 'egaf-collection col-id
               'egaf-item-id rid
               'egaf-item-index idx
               'egaf-object obj))
        (when (functionp act-fn)
          (put-text-property line-beg line-end 'egaf-on-activate act-fn))
        (puthash (cons col-id rid) line-beg (egaf--dom-state-item-pos st)))
      (insert "\n")
      (cons (cons line-beg line-end) (nreverse spans-added)))))

(defun egaf--dom-items-same-refs-p (a b)
  "Return non-nil if A and B are `eq' or equal-length vectors of `eq' items."
  (or (eq a b)
      (and (vectorp a)
           (vectorp b)
           (= (length a) (length b))
           (let ((n (length a))
                 (i 0)
                 (ok t))
             (while (and ok (< i n))
               (unless (eq (aref a i) (aref b i))
                 (setq ok nil))
               (setq i (1+ i)))
             ok))))

(defun egaf--dom-collect-mounted-rows (slb vcontent total item-h)
  "Map logical row index `0..TOTAL-1' -> visible mounted row `egaf-lbox' in SLB."
  (let ((ht (make-hash-table :test #'eql)))
    (when vcontent
      (let ((sy (float (or (egaf-lbox-scroll-y slb) 0.0)))
            (vh (float (or (egaf-lbox-h slb) 0.0))))
        (dolist (rlb (egaf-lbox-children vcontent))
          (when-let* ((slot (egaf-lbox-virtual-idx rlb)))
            (let* ((real-i (if (> total 0) (mod slot total) slot))
                   (prev (gethash real-i ht))
                   (ry (or (egaf-lbox-y rlb) 0.0))
                   (vis-p (and (< ry (+ sy vh)) (> (+ ry item-h) sy))))
              (when (or (null prev) vis-p)
                (puthash real-i rlb ht)))))))
    ht))

(defun egaf--dom-project-virtual-scroll (app st slb lbox-runs inh-col-id)
  "Project virtual scroll SLB (off-screen rows + mounted GPU slice)."
  (let* ((vr (egaf-lbox-virtual-range slb))
         (vfirst (plist-get vr :first))
         (vlast (plist-get vr :last))
         (total (min egaf-dom-max-items (or (plist-get vr :total) 0)))
         (item-h (float (or (plist-get vr :item-h) 36.0)))
         (pt (float (or (plist-get vr :pad-top) 0.0)))
         (vvec (plist-get vr :vvec))
         (snode (egaf-lbox-node slb))
         (sprops (egaf-node-props snode))
         (raw-items (or (plist-get sprops :virtual-items) vvec))
         (scroll-id (or (plist-get sprops :scroll-id)
                        (egaf-node-key snode)
                        (egaf-lbox-id slb)
                        (egaf-lbox-key slb)))
         (col-id (or inh-col-id
                     (gethash scroll-id (egaf--dom-state-scroll-to-col st))
                     scroll-id))
         (desc (gethash col-id (egaf--dom-state-collections st)))
         (fmt-sig (or (plist-get desc :fmt-sig)
                      (and (null desc) '(raw-default))))
         (get-id (or (plist-get desc :eff-get-id)
                     (lambda (it i) (or (and (consp it) (plist-get it :id)) i))))
         (fmt-fn (or (plist-get desc :eff-format)
                     (lambda (it i) (egaf--dom-default-format-item it i nil))))
         (col-act (or (plist-get desc :on-activate)
                      (plist-get desc :on-select)))
         (vcontent (car (egaf-lbox-children slb)))
         (mounted-ht (egaf--dom-collect-mounted-rows slb vcontent total item-h))
         (prev-blk (and fmt-sig (> total 0)
                        (gethash col-id (egaf--dom-state-col-cache st))))
         (blk-hit (and prev-blk
                       (= total (plist-get prev-blk :total))
                       (equal fmt-sig (plist-get prev-blk :fmt-sig))
                       (egaf--dom-items-same-refs-p
                        raw-items (plist-get prev-blk :raw-items))))
         (row-bounds (make-vector total nil))
         (out-spans nil))
    (egaf--dom-ensure-bol)
    (let ((col-beg (point)))
      (if blk-hit
          ;; Fast O(1) collection block reuse: single C `insert' + live slice bind!
          (let* ((delta (- col-beg (plist-get prev-blk :col-beg)))
                 (prev-bounds (plist-get prev-blk :row-bounds))
                 (prev-rids (plist-get prev-blk :rids))
                 (prev-vspans (and (= delta 0)
                                   (= item-h (or (plist-get prev-blk :item-h) -1.0))
                                   (= pt (or (plist-get prev-blk :pt) -1.0))
                                   (plist-get prev-blk :vspans)))
                 (item-pos-ht (egaf--dom-state-item-pos st))
                 (any-mounted-cact nil))
            (insert (plist-get prev-blk :text))
            (dotimes (i total)
              (let* ((pb (aref prev-bounds i))
                     (lbeg (+ (car pb) delta))
                     (lend (+ (cdr pb) delta))
                     (rid (aref prev-rids i))
                     (rlb (gethash i mounted-ht)))
                (aset row-bounds i (if (= delta 0) pb (cons lbeg lend)))
                (when (> lend lbeg)
                  (puthash (cons col-id rid) lbeg item-pos-ht))
                (if (null rlb)
                    (when (> lend lbeg)
                      (push (or (and prev-vspans (aref prev-vspans i))
                                (vector lbeg lend 'virtual
                                        (list :scroll-id scroll-id
                                              :index i
                                              :y (+ pt (* (float i) item-h))
                                              :item-h item-h)
                                        col-id rid nil))
                            out-spans))
                  (let* ((row-act (if (functionp col-act)
                                      'egaf--row-act
                                    (egaf--dom-lbox-activate-fn app rlb)))
                         (cell (list nil))
                         (line-str (buffer-substring-no-properties lbeg lend))
                         (off 0)
                         (matched nil))
                    (when (functionp row-act)
                      (setq any-mounted-cact t)
                      (put-text-property lbeg lend 'egaf-on-activate row-act))
                    (dolist (ch (egaf-lbox-children rlb))
                      (egaf--dom-collect-subtree-runs
                       app ch lbox-runs row-act cell))
                    (dolist (entry (nreverse (car cell)))
                      (let* ((run (nth 0 entry))
                             (cact (nth 1 entry))
                             (cfid (nth 2 entry))
                             (clb (nth 3 entry))
                             (rtxt (aref run 2))
                             (pos (and (stringp rtxt) (> (length rtxt) 0)
                                       (string-search rtxt line-str off))))
                        (when pos
                          (let ((cbeg (+ lbeg pos))
                                (cend (+ lbeg pos (length rtxt))))
                            (setq matched t
                                  off (+ pos (length rtxt)))
                            (when (and (functionp cact)
                                       (not (eq row-act 'egaf--row-act)))
                              (setq any-mounted-cact t)
                              (put-text-property cbeg cend 'egaf-on-activate cact))
                            (when cfid
                              (put-text-property cbeg cend 'egaf-field cfid)
                              (puthash cfid (cons cbeg cend)
                                       (egaf--dom-state-field-bounds st)))
                            (push (vector cbeg cend 'live run col-id rid cfid
                                          (egaf--dom-lbox-ident (or clb (aref run 0))))
                                  out-spans)))))
                    (unless matched
                      (when (> lend lbeg)
                        (push (vector lbeg lend 'virtual
                                      (list :scroll-id scroll-id
                                            :index i
                                            :y (+ pt (* (float i) item-h))
                                            :item-h item-h)
                                      col-id rid nil)
                              out-spans)))))))
            (puthash col-id (if any-mounted-cact (cons vfirst vlast) 'uniform)
                     (egaf--dom-state-cache-hit-cols st)))
        (let ((rids-vec (make-vector total nil))
              (vspans-vec (make-vector total nil))
              (item-pos-ht (egaf--dom-state-item-pos st))
              (off-chunks nil)
              (off-cursor 0))
          (cl-flet ((flush-off-chunks ()
                      (when off-chunks
                        (insert (apply #'concat (nreverse off-chunks)))
                        (setq off-chunks nil))))
            (dotimes (i total)
              (let* ((obj (and (< i (length vvec)) (aref vvec i)))
                     (rid (funcall get-id obj i))
                     (rlb (gethash i mounted-ht)))
                (aset rids-vec i rid)
                (if (null rlb)
                    ;; Batched off-screen row emission: builds 1 contiguous string
                    ;; per off-screen run instead of 2*N per-row buffer inserts!
                    (let* ((lbeg (if off-chunks off-cursor (setq off-cursor (point))))
                           (raw-s (or (funcall fmt-fn obj i) ""))
                           (slen (length raw-s))
                           (lend (+ lbeg slen))
                           (bpair (cons lbeg lend))
                           (vsp (when (> slen 0)
                                  (let ((s (copy-sequence raw-s)))
                                    (add-text-properties
                                     0 slen
                                     (list 'egaf-collection col-id
                                           'egaf-item-id rid
                                           'egaf-item-index i
                                           'egaf-object obj)
                                     s)
                                    (push s off-chunks))
                                  (puthash (cons col-id rid) lbeg item-pos-ht)
                                  (vector lbeg lend 'virtual
                                          (list :scroll-id scroll-id
                                                :index i
                                                :y (+ pt (* (float i) item-h))
                                                :item-h item-h)
                                          col-id rid nil))))
                      (push "\n" off-chunks)
                      (setq off-cursor (1+ lend))
                      (aset row-bounds i bpair)
                      (aset vspans-vec i vsp)
                      (when vsp
                        (push vsp out-spans)))
                  (flush-off-chunks)
                  (let* ((row-act-sentinel
                          (if (functionp col-act)
                              'egaf--row-act
                            (egaf--dom-lbox-activate-fn app rlb)))
                         (live-cell (list nil)))
                    (dolist (ch (egaf-lbox-children rlb))
                      (egaf--dom-collect-subtree-runs
                       app ch lbox-runs row-act-sentinel live-cell))
                    (let* ((entries (nreverse (car live-cell)))
                           (fstr (funcall fmt-fn obj i))
                           (res (egaf--dom-emit-item-line
                                 app st col-id rid i obj row-act-sentinel entries fstr))
                           (bpair (car res))
                           (lspans (cdr res))
                           (vsp (when (> (cdr bpair) (car bpair))
                                  (vector (car bpair) (cdr bpair) 'virtual
                                          (list :scroll-id scroll-id
                                                :index i
                                                :y (+ pt (* (float i) item-h))
                                                :item-h item-h)
                                          col-id rid nil))))
                      (aset row-bounds i bpair)
                      (aset vspans-vec i vsp)
                      (if lspans
                          (dolist (sp lspans) (push sp out-spans))
                        (when vsp
                          (push vsp out-spans))))))))
            (flush-off-chunks))
          (when (and fmt-sig (> total 0))
            (let ((blk-txt (buffer-substring col-beg (point))))
              ;; Strip transient mounted cell `egaf-on-activate' closures from cached template
              (remove-list-of-text-properties 0 (length blk-txt) '(egaf-on-activate) blk-txt)
              (puthash col-id
                       (list :raw-items raw-items
                             :total total
                             :fmt-sig fmt-sig
                             :col-beg col-beg
                             :item-h item-h
                             :pt pt
                             :text blk-txt
                             :row-bounds (copy-sequence row-bounds)
                             :rids rids-vec
                             :vspans vspans-vec)
                       (egaf--dom-state-col-cache st))))))
      (let ((col-end (point)))
        (puthash col-id row-bounds (egaf--dom-state-col-lines st))
        (puthash col-id (cons col-beg col-end) (egaf--dom-state-col-bounds st))))
    (nreverse out-spans)))

(defun egaf--dom-resolve-lbox-pane (lb inh-pane)
  "Resolve semantic pane identifier for LB inheriting INH-PANE."
  (let* ((node (egaf-lbox-node lb))
         (type (egaf-node-type node))
         (props (egaf-node-props node))
         (explicit (plist-get props :dom-pane))
         (lkey (egaf-lbox-key lb)))
    (cond
     ((and explicit (not (eq explicit t))) explicit)
     ((eq explicit t)
      (or (egaf-lbox-id lb) lkey inh-pane))
     ((and (stringp lkey) (string-suffix-p ":layer" lkey))
      lkey)
     ((eq type 'scroll)
      (or (plist-get props :scroll-id)
          (egaf-node-key node)
          (egaf-lbox-id lb)
          lkey
          inh-pane))
     (t (or inh-pane 'egaf-root-pane)))))

(defun egaf--dom-walk-lbox (app st lb lbox-runs spans-cell inh-col inh-act seen-fields
                                &optional inh-pane)
  "Recursively emit Spatial Buffer text and live/virtual spans for LB."
  (when (egaf-lbox-p lb)
    (let* ((node (egaf-lbox-node lb))
           (type (egaf-node-type node))
           (props (egaf-node-props node)))
      (unless (or (plist-get props :dom-ignore)
                  (plist-get props :dom-zero-layout))
        (let* ((dom (plist-get props :dom))
               (dom-role (plist-get dom :role))
               (col-id (or (and (eq dom-role 'collection) (plist-get dom :collection))
                           (plist-get (plist-get props :dom-item) :collection)
                           inh-col))
               (pane-id (egaf--dom-resolve-lbox-pane lb inh-pane))
               (fid (and (eq dom-role 'field) (plist-get dom :field)))
               (act (or (egaf--dom-lbox-activate-fn app lb) inh-act))
               (ditem (plist-get props :dom-item)))
          (when fid
            (puthash fid t seen-fields))
          (cond
           ;; 1. Virtualized scroll container (`egaf-ui-data-table', `egaf-ui-virtual-list')
           ((and (eq type 'scroll) (egaf-lbox-virtual-range lb))
            (egaf--dom-ensure-bol)
            (let ((pbeg (point)))
              (dolist (sp (egaf--dom-project-virtual-scroll app st lb lbox-runs col-id))
                (push sp (car spans-cell)))
              (when (> (point) pbeg)
                (put-text-property pbeg (point) 'egaf-pane pane-id))))

           ;; 2. Explicit `:dom-item' row/card (non-virtual list row, lyric line, comment, reorder row)
           (ditem
            (let* ((icid (or (plist-get ditem :collection) col-id))
                   (rid (plist-get ditem :item-id))
                   (idx (or (plist-get ditem :index) 0))
                   (obj (plist-get ditem :object))
                   (iact (or (when-let* ((fn (plist-get ditem :on-activate)))
                               (when (functionp fn)
                                 (lambda ()
                                   (let ((egaf--current-app app))
                                     (funcall fn obj rid idx)))))
                             act))
                   (live-cell (list nil)))
              (egaf--dom-collect-subtree-runs app lb lbox-runs iact live-cell)
              (let ((entries (nreverse (car live-cell))))
                (when entries
                  (egaf--dom-ensure-bol)
                  (let* ((pbeg (point))
                         (res (egaf--dom-emit-item-line
                               app st icid rid idx obj iact entries nil))
                         (bpair (car res)))
                    (when (> (point) pbeg)
                      (put-text-property pbeg (point) 'egaf-pane pane-id))
                    (when bpair
                      (let ((prev (gethash icid (egaf--dom-state-col-bounds st))))
                        (puthash icid
                                 (cons (if prev (min (car prev) (car bpair)) (car bpair))
                                       (point))
                                 (egaf--dom-state-col-bounds st))))
                    (dolist (sp (cdr res))
                      (push sp (car spans-cell))))))))

           ;; 3. Leaf `text' or `editable' node with recorded GPU runs
           ((memq type '(text editable))
            (when-let* ((runs (gethash lb lbox-runs)))
              (egaf--dom-ensure-bol)
              (let ((raw-txt (plist-get props :text))
                    (f-beg (point))
                    (search-off 0)
                    (prev-ln nil))
                (dolist (r runs)
                  (let ((ln (aref r 2))
                        (fc (egaf--dom-infer-run-face app r lb 0)))
                    (when prev-ln
                      (let ((sep (egaf--dom-wrap-sep raw-txt prev-ln ln search-off)))
                        (insert sep)
                        (when-let* ((found (and (stringp raw-txt)
                                                (string-search prev-ln raw-txt search-off))))
                          (setq search-off (+ found (length prev-ln))))))
                    (let ((rbeg (point)))
                      (insert (if fc (propertize ln 'face fc) ln))
                      (let ((rend (point)))
                        (when act
                          (put-text-property rbeg rend 'egaf-on-activate act))
                        (when (egaf-lbox-id lb)
                          (put-text-property rbeg rend 'egaf-id (egaf-lbox-id lb)))
                        (when fid
                          (put-text-property rbeg rend 'egaf-field fid))
                        (push (vector rbeg rend 'live r col-id nil fid
                                      (egaf--dom-lbox-ident lb))
                              (car spans-cell))))
                    (setq prev-ln ln)))
                (when fid
                  (puthash fid (cons f-beg (point)) (egaf--dom-state-field-bounds st)))
                (insert "\n")
                (when (> (point) f-beg)
                  (put-text-property f-beg (point) 'egaf-pane pane-id)))))

           ;; 4. Single-line horizontal row strip (toolbar, segmented tabs, table header, player bar)
           ((egaf--dom-inline-row-p lb)
            (let ((live-cell (list nil)))
              (egaf--dom-collect-subtree-runs app lb lbox-runs act live-cell)
              (let ((entries (nreverse (car live-cell))))
                (when entries
                  (egaf--dom-ensure-bol)
                  (let* ((pbeg (point))
                         (first-lb (or (nth 3 (car entries))
                                       (aref (nth 0 (car entries)) 0)))
                         (row-x0 (or (egaf-lbox-abs-x lb)
                                     (and (egaf-lbox-p first-lb)
                                          (egaf-lbox-abs-x first-lb))))
                         (row-w (egaf-lbox-w lb))
                         (prev-lb nil))
                    (cl-loop for entry in entries
                             for ci from 0
                             for run = (nth 0 entry)
                             for cact = (nth 1 entry)
                             for cfid = (nth 2 entry)
                             for clb = (or (nth 3 entry) (aref run 0))
                             for cditem = (nth 4 entry)
                             for txt = (aref run 2)
                             do
                             (when (> ci 0)
                               (insert (egaf--dom-row-sep prev-lb clb row-x0 row-w)))
                             (let ((cbeg (point))
                                   (fc (egaf--dom-infer-run-face app run clb ci)))
                               (insert (if fc (propertize txt 'face fc) txt))
                               (let ((cend (point)))
                                 (when cact
                                   (put-text-property cbeg cend 'egaf-on-activate cact))
                                 (when (and clb (egaf-lbox-id clb))
                                   (put-text-property cbeg cend 'egaf-id (egaf-lbox-id clb)))
                                 (when cditem
                                   (add-text-properties
                                    cbeg cend
                                    (list 'egaf-collection (plist-get cditem :collection)
                                          'egaf-item-id (plist-get cditem :item-id)
                                          'egaf-item-index (or (plist-get cditem :index) 0)
                                          'egaf-object (plist-get cditem :object))))
                                 (when cfid
                                   (puthash cfid t seen-fields)
                                   (put-text-property cbeg cend 'egaf-field cfid)
                                   (puthash cfid (cons cbeg cend)
                                            (egaf--dom-state-field-bounds st)))
                                 (push (vector cbeg cend 'live run
                                               (or (plist-get cditem :collection) col-id)
                                               (plist-get cditem :item-id)
                                               cfid
                                               (egaf--dom-lbox-ident clb))
                                       (car spans-cell))))
                             (setq prev-lb clb))
                    (insert "\n")
                    (when (> (point) pbeg)
                      (put-text-property pbeg (point) 'egaf-pane pane-id)))))))

           ;; 5. Multi-row / multi-column block container: walk portals first at root, else in order
           (t
            (let* ((chs (egaf-lbox-children lb))
                   (dir (or (plist-get props :direction) 'column))
                   (portals (cl-remove-if-not
                             (lambda (c)
                               (and (stringp (egaf-lbox-key c))
                                    (string-suffix-p ":layer" (egaf-lbox-key c))))
                             chs))
                   (non-portals (if portals
                                    (cl-remove-if (lambda (c) (memq c portals)) chs)
                                  chs))
                   (multi-col-p (and (>= (length non-portals) 2)
                                     (or (memq dir '(row row-reverse))
                                         (eq type 'grid))))
                   (ordered (if portals
                                (append (reverse portals) non-portals)
                              chs)))
              (cl-loop for ch in ordered
                       for ci from 0
                       for ch-pane = (if (and multi-col-p (not (memq ch portals)))
                                         (or (egaf-lbox-id ch)
                                             (egaf-lbox-key ch)
                                             (format "%s:col:%d" pane-id ci))
                                       pane-id)
                       do
                       (egaf--dom-walk-lbox app st ch lbox-runs spans-cell
                                            col-id act seen-fields ch-pane))))))))))

;;;; Logical Content Signature (Invariant Under Scroll & Selection Ticks!)

(defun egaf--dom-tree-content-digest (node acc)
  "Collect logical visible text/collection tokens from concrete NODE into ACC.
Ignores `:dom-ignore' subtrees, selection highlight props, and virtual scroll
offsets so clocks, hover, and scrolling cause zero buffer rewrites."
  (when (egaf-node-p node)
    (let ((type (egaf-node-type node))
          (props (egaf-node-props node)))
      (unless (plist-get props :dom-ignore)
        (when-let* ((dom (plist-get props :dom)))
          (pcase (plist-get dom :role)
            ('collection
             (let ((items (plist-get dom :items)))
               (push (list 'col (plist-get dom :collection)
                           (length items) items)
                     (car acc))))
            ('field
             (push (list 'fld (plist-get dom :field)
                         (plist-get dom :label) (plist-get dom :value))
                   (car acc)))))
        (cond
         ((eq type 'text)
          (let ((tstr (plist-get props :text)))
            (when (and (stringp tstr) (not (string-empty-p tstr)))
              (push tstr (car acc)))))
         ((eq type 'editable)
          (let* ((v (plist-get props :value))
                 (ph (plist-get props :placeholder))
                 (s (if (and (stringp v) (not (string-empty-p v))) v ph)))
            (when (and (stringp s) (not (string-empty-p s)))
              (push s (car acc)))))
         ((and (eq type 'scroll) (plist-member props :virtual-items))
          ;; Skip duplicate vector token when enclosing `:dom' already pushed `'col'
          (unless (eq (plist-get (plist-get props :dom) :role) 'collection)
            (let ((vi (plist-get props :virtual-items)))
              (push (list 'vitems (plist-get props :scroll-id) (length vi) vi)
                    (car acc)))))
         (t
          (dolist (ch (egaf-node-children node))
            (egaf--dom-tree-content-digest ch acc))))))))

;;;; In-Place Span Rebinding (Zero-Rewrite Scroll, Resize & Selection Sync)

(defun egaf--dom-ordered-nonvirtual-runs (app lbox-runs)
  "Collect non-virtual GPU `run' vectors in exact `egaf--dom-walk-lbox' order."
  (let ((acc nil))
    (cl-labels
        ((walk (lb)
           (when (egaf-lbox-p lb)
             (let* ((node (egaf-lbox-node lb))
                    (type (egaf-node-type node))
                    (props (egaf-node-props node)))
               (unless (or (plist-get props :dom-ignore)
                           (plist-get props :dom-zero-layout)
                           (and (eq type 'scroll) (egaf-lbox-virtual-range lb)))
                 (cond
                  ((or (plist-get props :dom-item)
                       (egaf--dom-inline-row-p lb))
                   (let ((cell (list nil)))
                     (egaf--dom-collect-subtree-runs app lb lbox-runs nil cell)
                     (dolist (entry (nreverse (car cell)))
                       (push (nth 0 entry) acc))))
                  ((memq type '(text editable))
                   (dolist (r (gethash lb lbox-runs))
                     (push r acc)))
                  (t
                   (let* ((chs (egaf-lbox-children lb))
                          (portals (cl-remove-if-not
                                    (lambda (c)
                                      (and (stringp (egaf-lbox-key c))
                                           (string-suffix-p ":layer" (egaf-lbox-key c))))
                                    chs))
                          (ordered (if portals
                                       (append (reverse portals)
                                               (cl-remove-if
                                                (lambda (c) (memq c portals))
                                                chs))
                                     chs)))
                     (dolist (ch ordered)
                       (walk ch))))))))))
      (walk (egaf-app-lbox app)))
    (vconcat (nreverse acc))))

(defun egaf--dom-rebind-virtual-and-live-runs (app st)
  "Update `span-vec' GPU `run' pointers in ST without modifying buffer text."
  (let* ((lbox (egaf-app-lbox app))
         (scene (egaf-app-scene app))
         (lbox-runs (and scene (egaf--scene-lbox-runs scene)))
         (buf (egaf-app-buffer app)))
    (when (and lbox lbox-runs (buffer-live-p buf))
      (with-current-buffer buf
        ;; Walk virtual scroll containers and update their `col-lines' spans
        (let ((new-spans nil)
              (handled-ranges nil))
          (cl-labels
              ((walk-vscrolls (lb)
                 (when (egaf-lbox-p lb)
                   (let* ((node (egaf-lbox-node lb))
                          (props (egaf-node-props node)))
                     (if (and (eq (egaf-node-type node) 'scroll)
                              (egaf-lbox-virtual-range lb))
                         (let* ((vr (egaf-lbox-virtual-range lb))
                                (item-h (float (or (plist-get vr :item-h) 36.0)))
                                (pt (float (or (plist-get vr :pad-top) 0.0)))
                                (vvec (plist-get vr :vvec))
                                (sid (or (plist-get props :scroll-id)
                                         (egaf-node-key node)
                                         (egaf-lbox-id lb)
                                         (egaf-lbox-key lb)))
                                (cid (or (gethash sid (egaf--dom-state-scroll-to-col st))
                                         sid))
                                (desc (gethash cid (egaf--dom-state-collections st)))
                                (get-id (or (plist-get desc :eff-get-id)
                                            (lambda (it i)
                                              (or (and (consp it) (plist-get it :id)) i))))
                                (rbounds (gethash cid (egaf--dom-state-col-lines st)))
                                (cbounds (gethash cid (egaf--dom-state-col-bounds st)))
                                (vcontent (car (egaf-lbox-children lb)))
                                (mounted-ht (egaf--dom-collect-mounted-rows
                                             lb vcontent (length vvec) item-h)))
                           (when (and rbounds cbounds)
                             (push cbounds handled-ranges)
                             (dotimes (i (length rbounds))
                               (let ((bp (aref rbounds i)))
                                 (when (and bp
                                            (> (cdr bp) (car bp))
                                            (>= (car bp) (point-min))
                                            (<= (cdr bp) (point-max)))
                                   (let* ((lbeg (car bp))
                                          (lend (cdr bp))
                                          (obj (and (< i (length vvec)) (aref vvec i)))
                                          (rid (funcall get-id obj i))
                                          (rlb (gethash i mounted-ht)))
                                     (if (null rlb)
                                         (push (vector lbeg lend 'virtual
                                                       (list :scroll-id sid
                                                             :index i
                                                             :y (+ pt (* (float i) item-h))
                                                             :item-h item-h)
                                                       cid rid nil nil)
                                               new-spans)
                                       (let ((cell (list nil))
                                             (line-str (buffer-substring-no-properties lbeg lend))
                                             (off 0)
                                             (matched nil))
                                         (egaf--dom-collect-subtree-runs
                                          app rlb lbox-runs nil cell)
                                         (dolist (entry (nreverse (car cell)))
                                           (let* ((run (nth 0 entry))
                                                  (clb (nth 3 entry))
                                                  (rtxt (aref run 2))
                                                  (pos (string-search rtxt line-str off)))
                                             (when pos
                                               (setq matched t
                                                     off (+ pos (length rtxt)))
                                               (push (vector (+ lbeg pos)
                                                             (+ lbeg pos (length rtxt))
                                                             'live run cid rid nil
                                                             (egaf--dom-lbox-ident
                                                              (or clb (aref run 0))))
                                                     new-spans))))
                                         (unless matched
                                           (push (vector lbeg lend 'virtual
                                                         (list :scroll-id sid
                                                               :index i
                                                               :y (+ pt (* (float i) item-h))
                                                               :item-h item-h)
                                                         cid rid nil nil)
                                                 new-spans))))))))))
                       (dolist (ch (egaf-lbox-children lb))
                         (walk-vscrolls ch)))))))
            (walk-vscrolls lbox))
          ;; Rebind non-virtual spans against exact `egaf--dom-walk-lbox'-ordered runs
          (let* ((ord-runs (egaf--dom-ordered-nonvirtual-runs app lbox-runs))
                 (run-cursor 0)
                 (nruns (length ord-runs)))
            (cl-loop for sp across (egaf--dom-state-span-vec st) do
                     (let ((sbeg (aref sp 0))
                           (send (aref sp 1)))
                       (unless (cl-some (lambda (rng)
                                          (and (>= sbeg (car rng)) (<= send (cdr rng))))
                                        handled-ranges)
                         (if (eq (aref sp 2) 'live)
                             (let* ((stxt (and (<= send (point-max))
                                               (buffer-substring-no-properties sbeg send)))
                                    (sident (and (> (length sp) 7) (aref sp 7)))
                                    (found-run nil)
                                    (k run-cursor))
                               ;; Pass 1: match both `lbox-ident' and text
                               (when (and stxt sident)
                                 (while (and (< k nruns) (null found-run))
                                   (let ((cand (aref ord-runs k)))
                                     (when (and (equal (egaf--dom-lbox-ident (aref cand 0))
                                                       sident)
                                                (equal (aref cand 2) stxt))
                                       (setq found-run cand
                                             run-cursor (1+ k))))
                                   (setq k (1+ k))))
                               ;; Pass 2: bounded walk-order text match fallback
                               (unless found-run
                                 (setq k run-cursor)
                                 (let ((lim (min nruns (+ run-cursor 8))))
                                   (while (and stxt (< k lim) (null found-run))
                                     (let ((cand (aref ord-runs k)))
                                       (when (equal (aref cand 2) stxt)
                                         (setq found-run cand
                                               run-cursor (1+ k))))
                                     (setq k (1+ k)))))
                               (let ((eff-run (or found-run
                                                  (and (gethash (aref (aref sp 3) 0)
                                                                lbox-runs)
                                                       (aref sp 3)))))
                                 (if eff-run
                                     (push (vector sbeg send 'live eff-run
                                                   (aref sp 4) (aref sp 5) (aref sp 6)
                                                   (if found-run
                                                       (egaf--dom-lbox-ident (aref found-run 0))
                                                     sident))
                                           new-spans)
                                   (push (vector sbeg send 'unmounted nil
                                                 (aref sp 4) (aref sp 5) (aref sp 6) sident)
                                         new-spans))))
                           (push sp new-spans))))))
          (let ((sorted (sort new-spans (lambda (a b) (< (aref a 0) (aref b 0))))))
            (egaf--dom-set-spans st (vconcat sorted))))))))

(defun egaf--dom-mark-active-p ()
  "Return non-nil when `mark-active' is set (including 0-length `C-SPC' anchor)."
  (and mark-active
       (mark t)
       (or transient-mark-mode noninteractive)))

(defun egaf--dom-sync-external-selection (app st)
  "Move `(point)' silently when an external Elisp call changed `:selected-id'."
  (let ((buf (egaf-app-buffer app)))
    (when (and (buffer-live-p buf)
               (not (egaf--dom-state-editing st))
               (not isearch-mode)
               (not (egaf--dom-minibuffer-targeting-p buf)))
      (with-current-buffer buf
        (unless (egaf--dom-mark-active-p)
          (let* ((pt (egaf--dom-effective-point buf))
                 (p0 (min (max (point-min) pt) (max (point-min) (1- (point-max)))))
                 (cur-cid (or (get-text-property p0 'egaf-collection)
                              (save-excursion
                                (goto-char p0)
                                (get-text-property (line-beginning-position)
                                                   'egaf-collection)))))
            (maphash
             (lambda (cid desc)
               (let* ((sel-id (plist-get desc :selected-id))
                      (prev-val (gethash cid (egaf--dom-state-last-sel st) 'egaf--unset)))
                 (when (and (not (null sel-id))
                            (or (eq prev-val 'egaf--unset)
                                (not (equal sel-id prev-val))))
                   (puthash cid sel-id (egaf--dom-state-last-sel st))
                   ;; Only move point when not actively browsing a DIFFERENT collection
                   ;; (prevents background `queue' track auto-advance from yanking cursor
                   ;; out of `liked' / `playlist-tracks' when the queue drawer is open!).
                   (when (or (null cur-cid) (equal cur-cid cid))
                     (when-let* ((pos (gethash (cons cid sel-id)
                                               (egaf--dom-state-item-pos st))))
                       (when (<= pos (point-max))
                         (egaf--dom-set-point buf pos)
                         (setf (egaf--dom-state-last-point st) pos)))))))
             (egaf--dom-state-collections st))))))))

;;;; Main Spatial Buffer Projection

(defun egaf--dom-copy-props-range (rich-str beg-idx end-idx)
  "Copy text properties from RICH-STR `[BEG-IDX, END-IDX)' onto current buffer."
  (when (< beg-idx end-idx)
    (set-text-properties (1+ beg-idx) (1+ end-idx) nil)
    (let ((pos beg-idx))
      (while (< pos end-idx)
        (let ((props (text-properties-at pos rich-str))
              (next (next-property-change pos rich-str end-idx)))
          (when props
            (set-text-properties (1+ pos) (1+ next) props))
          (setq pos next))))))

(defun egaf--dom-sync-props-range (rich-str beg-idx end-idx st)
  "Sync text properties on `[BEG-IDX, END-IDX)', skipping cached virtual blocks."
  (when (< beg-idx end-idx)
    (let ((hit-cols (and st (egaf--dom-state-cache-hit-cols st)))
          (col-bounds (and st (egaf--dom-state-col-bounds st)))
          (col-lines (and st (egaf--dom-state-col-lines st))))
      (if (or (null hit-cols) (= (hash-table-count hit-cols) 0) (null col-bounds))
          (egaf--dom-copy-props-range rich-str beg-idx end-idx)
        ;; Build sorted 0-indexed `[skip-beg . skip-end)' intervals directly from
        ;; `col-bounds' in O(collections) so we never scan across 2,000 rows or
        ;; un-propped trailing newlines on large propertized strings.
        (let ((skips nil))
          (maphash
           (lambda (cid slice)
             (when-let* ((cb (gethash cid col-bounds)))
               (let ((c0 (max beg-idx (1- (car cb))))
                     (c1 (min end-idx (1- (cdr cb)))))
                 (when (< c0 c1)
                   (if (not (consp slice))
                       (push (cons c0 c1) skips)
                     (let* ((rbounds (and col-lines (gethash cid col-lines)))
                            (vf (max 0 (car slice)))
                            (vl (and (vectorp rbounds)
                                     (min (length rbounds) (cdr slice))))
                            (b0 (and vl (< vf vl) (aref rbounds vf)))
                            (b1 (and vl (< vf vl) (aref rbounds (1- vl)))))
                       (if (and b0 b1)
                           (let ((m0 (max c0 (1- (car b0))))
                                 (m1 (min c1 (cdr b1))))
                             (when (< c0 m0) (push (cons c0 m0) skips))
                             (when (< m1 c1) (push (cons m1 c1) skips)))
                         (push (cons c0 c1) skips))))))))
           hit-cols)
          (if (null skips)
              (egaf--dom-copy-props-range rich-str beg-idx end-idx)
            (setq skips (sort skips (lambda (a b) (< (car a) (car b)))))
            (let ((cur beg-idx))
              (dolist (sk skips)
                (let ((s0 (car sk))
                      (s1 (cdr sk)))
                  (when (< cur s0)
                    (egaf--dom-copy-props-range rich-str cur s0))
                  (when (> s1 cur)
                    (setq cur s1))))
              (when (< cur end-idx)
                (egaf--dom-copy-props-range rich-str cur end-idx)))))))))

(defun egaf--dom-find-line-by-head (head-str preferred-line)
  "Find position of line starting with HEAD-STR (preferring PREFERRED-LINE)."
  (when (and (stringp head-str) (not (string-empty-p head-str)))
    (save-excursion
      (goto-char (point-min))
      (when (> preferred-line 1)
        (forward-line (1- preferred-line)))
      (let ((pref-txt (string-trim
                       (buffer-substring-no-properties
                        (line-beginning-position) (line-end-position)))))
        (if (string-prefix-p head-str pref-txt)
            (line-beginning-position)
          (goto-char (point-min))
          (let ((found nil))
            (while (and (not (eobp)) (null found))
              (let ((lt (string-trim
                         (buffer-substring-no-properties
                          (line-beginning-position) (line-end-position)))))
                (when (string-prefix-p head-str lt)
                  (setq found (line-beginning-position))))
              (forward-line 1))
            found))))))

(defun egaf--dom-line-diff-bounds (old-plain new-plain pre)
  "Return `(LPRE . LSUF)' for line-aligned surgical diff without multibyte `aref'.
Uses C `compare-strings' forward fast path for localized 1..12 line ticks,
falling back to C `split-string' vector line comparison in O(lines)."
  (let* ((old-len (length old-plain))
         (new-len (length new-plain))
         (lpre (let ((nl nil)
                     (off 0)
                     (lim (min pre old-len new-len)))
                 (while (let ((p (string-search "\n" old-plain off)))
                          (and p (< p lim)
                               (setq nl (1+ p)
                                     off (1+ p)))))
                 (or nl 0)))
         ;; Fast path: advance up to 12 line breaks from `pre' in both strings
         ;; and verify the entire remaining suffix in one C `compare-strings'!
         (fast-lsuf
          (let ((p1 pre)
                (p2 pre)
                (steps 0)
                (hit nil))
            (while (and (< steps 12) (null hit))
              (setq steps (1+ steps))
              (let ((e1 (string-search "\n" old-plain p1))
                    (e2 (string-search "\n" new-plain p2)))
                (if (not (and e1 e2))
                    (setq steps 99)
                  (let ((rem1 (- old-len (1+ e1)))
                        (rem2 (- new-len (1+ e2))))
                    (cond
                     ((/= rem1 rem2)
                      ;; Line count shifted: fall back to general line-vector diff
                      (setq steps 99))
                     ((eq (compare-strings old-plain (1+ e1) old-len
                                           new-plain (1+ e2) new-len)
                          t)
                      (setq hit rem1))
                     (t
                      (let ((c2 (compare-strings old-plain (1+ e1) old-len
                                                 new-plain (1+ e2) new-len)))
                        (let ((off (1- (abs c2))))
                          (setq p1 (+ (1+ e1) off)
                                p2 (+ (1+ e2) off))))))))))
            hit)))
    (if fast-lsuf
        (cons lpre (min fast-lsuf (- (min old-len new-len) lpre)))
      ;; O(1) tail probe: our caller only uses surgical patch when
      ;; `(+ lpre lsuf) > (/ (min old-len new-len) 2)'.  If even the final
      ;; `tail-chk' chars differ, `lsuf < tail-chk <= need', so skip splitting!
      (let* ((min-len (min old-len new-len))
             (need (- (/ min-len 2) lpre))
             (tail-chk (min 64 (max 0 need))))
        (if (and (> tail-chk 0)
                 (not (eq (compare-strings old-plain (- old-len tail-chk) old-len
                                           new-plain (- new-len tail-chk) new-len)
                          t)))
            (cons lpre 0)
          ;; General fallback (line insertion/deletion): C `split-string' + vector scan
          (let* ((ov (vconcat (split-string old-plain "\n")))
                 (nv (vconcat (split-string new-plain "\n")))
                 (no (length ov))
                 (nn (length nv))
                 (p 0)
                 (p-lim (min no nn))
                 (lpre2 0))
            (while (and (< p p-lim)
                        (string= (aref ov p) (aref nv p)))
              (setq lpre2 (+ lpre2 (length (aref ov p)) (if (< (1+ p) no) 1 0))
                    p (1+ p)))
            (let ((s 0)
                  (s-lim (- p-lim p))
                  (lsuf2 0))
              (while (and (< s s-lim)
                          (string= (aref ov (- no 1 s)) (aref nv (- nn 1 s))))
                (let ((ln (aref ov (- no 1 s))))
                  (setq lsuf2 (+ lsuf2 (length ln) (if (> s 0) 1 0))
                        s (1+ s))))
              (cons (min lpre2 old-len new-len)
                    (min lsuf2 (- (min old-len new-len) lpre2))))))))))

(defun egaf--dom-project (app)
  "Synchronize APP's concrete tree & GPU scene runs into its Spatial Buffer."
  (if (and (egaf-app-p app)
           (egaf-app-headless app)
           (null egaf--active-peer)
           (egaf-app-peers app))
      (egaf--call-with-peer-view
       app (car (egaf-app-peers app))
       (lambda () (egaf--dom-project app)))
    (when (and egaf-dom-enabled
               (egaf-live-p app)
               (or (not (egaf-app-headless app)) (egaf--app-has-views-p app))
               (not (egaf-app-inline app))
               (egaf-app-lbox app)
               (egaf-app-concrete-tree app))
    (let* ((t-dom0 (and egaf--bench-sink (not egaf--bench-in-dom) (float-time)))
           (egaf--bench-in-dom t)
           (st (egaf--dom-ensure-state app))
           (buf (egaf-app-buffer app)))
      (when egaf--bench-sink
        (aset egaf--bench-sink 17 (1+ (aref egaf--bench-sink 17))))
      (unwind-protect
      (when (and (buffer-live-p buf)
                 (not (egaf--dom-state-syncing st)))
        (setf (egaf--dom-state-dirty st) nil)
        (when (timerp (egaf--dom-state-timer st))
          (ignore-errors (cancel-timer (egaf--dom-state-timer st)))
          (setf (egaf--dom-state-timer st) nil))
        (cond
         ;; 1. Never rewrite buffer during live `C-x C-q' editing (preserves `undo'!)
         ((egaf--dom-state-editing st)
          (egaf--dom-rebind-edit-runs app st)
          (egaf-dom--sync-visuals app t))
         ;; 2. Freeze line numbers while an active minibuffer (`swiper',
         ;;    `consult-line') targets BUF so sticky-hero collapse or clock
         ;;    ticks never shift candidate line numbers mid-search; still
         ;;    rebind virtual/live GPU runs immediately on the same frame!
         ((and (egaf--dom-state-content-sig st)
               (egaf--dom-minibuffer-targeting-p buf))
          (setf (egaf--dom-state-dirty st) t)
          (clrhash (egaf--dom-state-collections st))
          (clrhash (egaf--dom-state-scroll-to-col st))
          (clrhash (egaf--dom-state-fields st))
          (egaf--dom-extract-descriptors (egaf-app-concrete-tree app) st)
          (egaf--dom-rebind-virtual-and-live-runs app st)
          (egaf-dom--sync-visuals app t)
          (unless (timerp (egaf--dom-state-timer st))
            (setf (egaf--dom-state-timer st)
                  (run-at-time
                   (max 0.02 egaf-dom-sync-delay) nil
                   (lambda ()
                     (when (egaf-live-p app)
                       (setf (egaf--dom-state-timer st) nil)
                       (when (egaf--dom-state-dirty st)
                         (egaf--dom-project app))))))))
         (t
          (setf (egaf--dom-state-syncing st) t)
          (unwind-protect
              (progn
                (clrhash (egaf--dom-state-collections st))
                (clrhash (egaf--dom-state-scroll-to-col st))
                (clrhash (egaf--dom-state-fields st))
                (egaf--dom-extract-descriptors (egaf-app-concrete-tree app) st)
                (let ((dig-acc (list nil)))
                  (egaf--dom-tree-content-digest (egaf-app-concrete-tree app) dig-acc)
                  (let ((sig (nreverse (car dig-acc))))
                    (if (and (egaf--dom-state-content-sig st)
                             (equal sig (egaf--dom-state-content-sig st)))
                        ;; Fast zero-rewrite path: text unchanged!
                        (progn
                          (egaf--dom-rebind-virtual-and-live-runs app st)
                          (egaf--dom-sync-external-selection app st)
                          (egaf-dom--sync-visuals app nil))
                      ;; Build clean 2D Spatial Buffer snapshot in scratch buffer first
                      (when egaf--bench-sink
                        (aset egaf--bench-sink 18 (1+ (aref egaf--bench-sink 18))))
                      (setf (egaf--dom-state-content-sig st) sig)
                      (let ((lbox-runs (egaf--scene-lbox-runs (egaf-app-scene app)))
                            (spans-cell (list nil))
                            (seen-fields (make-hash-table :test #'equal))
                            (new-rich nil))
                        (clrhash (egaf--dom-state-item-pos st))
                        (clrhash (egaf--dom-state-col-lines st))
                        (clrhash (egaf--dom-state-col-bounds st))
                        (clrhash (egaf--dom-state-field-bounds st))
                        (clrhash (egaf--dom-state-cache-hit-cols st))
                        (with-temp-buffer
                          (let ((inhibit-modification-hooks t)
                                (buffer-undo-list t))
                            (egaf--dom-walk-lbox app st (egaf-app-lbox app)
                                                 lbox-runs spans-cell nil nil seen-fields)
                            (maphash
                             (lambda (fid fdesc)
                               (when (and (not (gethash fid seen-fields))
                                          (plist-get fdesc :editable))
                                 (egaf--dom-ensure-bol)
                                 (let* ((lbl (or (plist-get fdesc :label)
                                                 (substring (symbol-name fid) 1)))
                                        (val (format "%s" (or (plist-get fdesc :value) "")))
                                        (lbeg (point)))
                                   (insert lbl ": ")
                                   (put-text-property lbeg (point) 'egaf-field-label fid)
                                   (let ((vbeg (point)))
                                     (insert val)
                                     (put-text-property vbeg (point) 'egaf-field fid)
                                     (puthash fid (cons vbeg (point))
                                              (egaf--dom-state-field-bounds st)))
                                   (insert "\n"))))
                             (egaf--dom-state-fields st))
                            (setq new-rich (buffer-string))))
                        (let* ((rev-spans (nreverse (car spans-cell)))
                               (already-sorted
                                (let ((cur rev-spans)
                                      (prev -1)
                                      (ok t))
                                  (while (and cur ok)
                                    (let ((b (aref (car cur) 0)))
                                      (if (< b prev)
                                          (setq ok nil)
                                        (setq prev b cur (cdr cur)))))
                                  ok))
                               (svec (vconcat
                                      (if already-sorted
                                          rev-spans
                                        (sort rev-spans
                                              (lambda (a b) (< (aref a 0) (aref b 0)))))))
                               (new-plain (substring-no-properties new-rich)))
                          (egaf--dom-set-spans st svec)
                          (with-current-buffer buf
                            (egaf--dom-install-buffer-hooks buf)
                            (unless (bound-and-true-p egaf-dom-view-mode)
                              (setq-local cursor-type nil
                                          cursor-in-non-selected-windows nil))
                            (let* ((old-plain (buffer-substring-no-properties
                                               (point-min) (point-max)))
                                   (old-len (length old-plain))
                                   (new-len (length new-plain))
                                   (was-empty (= old-len 0))
                                   (old-pt (min (max 1 (egaf--dom-effective-point buf))
                                                (1+ old-len)))
                                   (was-mark (egaf--dom-mark-active-p))
                                   (old-mark (and (mark t) (marker-position (mark-marker))))
                                   (probe-p0 (min old-pt (max 1 old-len)))
                                   (probe-p (if (and (> probe-p0 1)
                                                     (eq (char-after probe-p0) ?\n))
                                                (1- probe-p0)
                                              probe-p0))
                                   (old-col (and (> old-len 0)
                                                 (get-text-property probe-p 'egaf-collection)))
                                   (old-id (and (> old-len 0)
                                                (get-text-property probe-p 'egaf-item-id)))
                                   (cmp (compare-strings old-plain 0 old-len
                                                         new-plain 0 new-len))
                                   (pre (if (eq cmp t) old-len (1- (abs cmp))))
                                   (lbounds (unless (or was-empty (eq cmp t))
                                              (egaf--dom-line-diff-bounds
                                               old-plain new-plain pre)))
                                   (lpre (if lbounds (car lbounds) 0))
                                   (lsuf (if lbounds (cdr lbounds) 0))
                                   (inhibit-read-only t)
                                   (inhibit-modification-hooks t)
                                   (buffer-undo-list t))
                              ;; Record current collection selections
                              (clrhash (egaf--dom-state-last-sel st))
                              (let ((sel-restore-pos nil))
                                (maphash
                                 (lambda (cid desc)
                                   (let ((sid (plist-get desc :selected-id)))
                                     (when sid
                                       (puthash cid sid (egaf--dom-state-last-sel st))
                                       (unless sel-restore-pos
                                         (setq sel-restore-pos
                                               (gethash (cons cid sid)
                                                        (egaf--dom-state-item-pos st)))))))
                                 (egaf--dom-state-collections st))
                                (cond
                                 ;; 1. Identical characters: refresh props only (0 marker drift!)
                                 ((eq cmp t)
                                  (egaf--dom-sync-props-range new-rich 0 new-len st)
                                  (egaf--dom-set-point buf old-pt)
                                  (when old-mark
                                    (set-marker (mark-marker)
                                                (max 1 (min (point-max) old-mark)) buf))
                                  (when was-mark
                                    (setq deactivate-mark nil
                                          mark-active t)))
                                 ;; 2. Localized tick (`01:25 -> 01:26`, badge, CPU%): surgical line diff!
                                 ((and (not was-empty)
                                       (> (+ lpre lsuf) (/ (min old-len new-len) 2)))
                                  (let* ((old-col-off (save-excursion
                                                        (goto-char old-pt)
                                                        (current-column)))
                                         (delta (- new-len old-len))
                                         (edit-end-old (- (1+ old-len) lsuf))
                                         (edit-end-new (- (1+ new-len) lsuf))
                                         (adj-pos
                                          (lambda (p)
                                            (cond ((<= p (1+ lpre)) p)
                                                  ((>= p edit-end-old) (+ p delta))
                                                  (t (min edit-end-new p)))))
                                         (raw-next-pt (funcall adj-pos old-pt))
                                         (next-mk (and old-mark (funcall adj-pos old-mark))))
                                    (goto-char (1+ lpre))
                                    (delete-region (1+ lpre) edit-end-old)
                                    (insert (substring new-rich lpre (- new-len lsuf)))
                                    (egaf--dom-sync-props-range new-rich 0 lpre st)
                                    (egaf--dom-sync-props-range new-rich (- new-len lsuf) new-len st)
                                    (let* ((sem-pos (and (not was-mark)
                                                         old-col old-id
                                                         (gethash (cons old-col old-id)
                                                                  (egaf--dom-state-item-pos st))))
                                           (pchk (min (max (point-min) raw-next-pt)
                                                      (max (point-min) (1- (point-max)))))
                                           (pchk2 (if (and (> pchk (point-min))
                                                           (eq (char-after pchk) ?\n))
                                                      (1- pchk)
                                                    pchk))
                                           (next-pt
                                            (if (and sem-pos
                                                     (not (and (equal (get-text-property pchk2 'egaf-collection)
                                                                      old-col)
                                                               (equal (get-text-property pchk2 'egaf-item-id)
                                                                      old-id))))
                                                (save-excursion
                                                  (goto-char sem-pos)
                                                  (move-to-column old-col-off)
                                                  (point))
                                              raw-next-pt)))
                                      (egaf--dom-set-point buf next-pt))
                                    (when next-mk
                                      (set-marker (mark-marker)
                                                  (max 1 (min (point-max) next-mk)) buf))
                                    (when was-mark
                                      (setq deactivate-mark nil
                                            mark-active t))))
                                 ;; 3. Major view switch or initial mount
                                 (t
                                  (let ((old-line (if (> old-len 0)
                                                      (line-number-at-pos old-pt t)
                                                    1))
                                        (old-col-off (if (> old-len 0)
                                                         (save-excursion
                                                           (goto-char old-pt)
                                                           (current-column))
                                                       0))
                                        (old-line-head
                                         (when (> old-len 0)
                                           (save-excursion
                                             (goto-char old-pt)
                                             (let ((lt (string-trim
                                                        (buffer-substring-no-properties
                                                         (line-beginning-position)
                                                         (line-end-position)))))
                                               (car (split-string lt "  ")))))))
                                    (erase-buffer)
                                    (insert new-rich)
                                    (let ((target-pt
                                           (cond
                                            (was-empty
                                             (or sel-restore-pos (point-min)))
                                            ((and old-col old-id
                                                  (gethash (cons old-col old-id)
                                                           (egaf--dom-state-item-pos st)))
                                             (save-excursion
                                               (goto-char (gethash (cons old-col old-id)
                                                                   (egaf--dom-state-item-pos st)))
                                               (move-to-column old-col-off)
                                               (point)))
                                            ((let ((lpos (egaf--dom-find-line-by-head
                                                          old-line-head old-line)))
                                               (when lpos
                                                 (save-excursion
                                                   (goto-char lpos)
                                                   (move-to-column old-col-off)
                                                   (point)))))
                                            (t
                                             (save-excursion
                                               (goto-char (point-min))
                                               (when (> old-line 1)
                                                 (forward-line (1- old-line)))
                                               (move-to-column old-col-off)
                                               (point))))))
                                      (egaf--dom-set-point buf target-pt))))))
                              (set-buffer-modified-p nil)
                              (setq-local buffer-read-only t
                                          buffer-undo-list t)
                              (egaf--ensure-stealth-overlay)
                              (setf (egaf--dom-state-last-point st)
                                    (egaf--dom-effective-point buf))
                              (run-hooks 'egaf-dom-after-project-hook))))
                        (egaf-dom--sync-visuals app t))))))
            (setf (egaf--dom-state-syncing st) nil)))))
        (when t-dom0
          (aset egaf--bench-sink 5
                (+ (aref egaf--bench-sink 5) (* 1000.0 (- (float-time) t-dom0))))))))))

;;;; O(log N) Span Lookup & Virtual Auto-Scroll Reveal

(defun egaf--dom-find-span-index (span-vec pos)
  "Binary-search SPAN-VEC for span covering or immediately preceding POS."
  (let ((n (length span-vec)))
    (when (> n 0)
      (let ((lo 0)
            (hi (1- n))
            (ans nil))
        (while (<= lo hi)
          (let* ((mid (/ (+ lo hi) 2))
                 (sp (aref span-vec mid))
                 (sbeg (aref sp 0))
                 (send (aref sp 1)))
            (cond
             ((< pos sbeg)
              (setq hi (1- mid)))
             ((> pos send)
              (setq ans mid
                    lo (1+ mid)))
             (t
              ;; `sbeg <= pos <= send': prefer `[sbeg, send)' containing `pos'
              ;; when two spans touch, or the span ending at `pos' at EOL.
              (if (and (= pos send)
                       (< (1+ mid) n)
                       (= (aref (aref span-vec (1+ mid)) 0) pos))
                  (setq ans (1+ mid)
                        lo (+ mid 2))
                (setq ans mid
                      hi -1))))))
        (or ans 0)))))

(defun egaf--dom-pos-to-caret-rect (span-vec pos)
  "Project buffer char POS to `(GID RX RY RW RH SZ AT-END-P CLIP)' via SPAN-VEC."
  (let* ((n (length span-vec))
         (eff-pos (if (and (>= pos (point-max))
                           (> (point-max) (point-min))
                           (eq (char-before (point-max)) ?\n))
                      (1- (point-max))
                    (max (point-min) (min (point-max) pos)))))
    (when-let* ((idx (egaf--dom-find-span-index span-vec eff-pos))
                (sp0 (aref span-vec idx)))
      (let* ((bounds (save-excursion
                       (goto-char eff-pos)
                       (cons (line-beginning-position) (line-end-position))))
             (bol (car bounds))
             (eol (cdr bounds))
             (sp1 (and (< (1+ idx) n) (aref span-vec (1+ idx))))
             (in-gap-p (and sp1
                            (eq (aref sp0 2) 'live)
                            (eq (aref sp1 2) 'live)
                            (>= (aref sp0 1) bol)
                            (<= (aref sp1 0) eol)
                            (< (aref sp0 1) eff-pos)
                            (< eff-pos (aref sp1 0)))))
        (if in-gap-p
            (let* ((s0-end (aref sp0 1))
                   (s1-beg (aref sp1 0))
                   (len0 (- s0-end (aref sp0 0)))
                   (frac (/ (float (- eff-pos s0-end))
                            (float (max 1 (- s1-beg s0-end))))))
              (pcase-let ((`(,g0 ,x0 ,y0 ,rw0 ,rh0 ,sz0 ,cl0)
                           (egaf--scene-run-slice-rect
                            (aref sp0 3) len0 (1+ len0) t))
                          (`(,g1 ,x1 ,y1 ,_rw1 ,_rh1 ,_sz1 ,_cl1)
                           (egaf--scene-run-slice-rect
                            (aref sp1 3) 0 1 t)))
                (let ((rx (if (and (eql g0 g1)
                                   (<= (abs (- y1 y0)) 10.0)
                                   (> x1 x0))
                              (+ x0 (* (- x1 x0) frac))
                            (+ x0 (* (float (- eff-pos s0-end))
                                     0.42 (or sz0 12.0))))))
                  (list g0 rx y0 rw0 rh0 sz0 nil cl0))))
          (let ((sp (cond
                     ;; `sp0' belongs to an earlier line: snap forward to first
                     ;; span on `[bol, eol]' so cursor stays on current line.
                     ((and (< (aref sp0 1) bol)
                           sp1
                           (<= (aref sp1 0) eol))
                      sp1)
                     ((and (> eff-pos (aref sp0 1))
                           sp1
                           (<= (aref sp1 0) eol))
                      sp1)
                     (t sp0))))
            (when (and (eq (aref sp 2) 'live)
                       (>= (aref sp 1) bol)
                       (<= (aref sp 0) eol))
              (let* ((sbeg (aref sp 0))
                     (send (aref sp 1))
                     (len (- send sbeg))
                     (run (aref sp 3))
                     (col (max 0 (min len (- eff-pos sbeg))))
                     (at-end-p (>= col len)))
                (pcase-let ((`(,gid ,rx ,ry ,rw ,rh ,sz ,clip)
                             (egaf--scene-run-slice-rect run col (1+ col) t)))
                  (list gid rx ry rw rh sz at-end-p clip))))))))))

(defun egaf--dom-coalesce-row-rects (rects)
  "Coalesce horizontal RECTS `(GID X Y W H CLIP)' on the same visual row."
  (let ((out nil))
    (dolist (r rects)
      (if (null out)
          (push r out)
        (pcase-let ((`(,g1 ,x1 ,y1 ,w1 ,h1 ,c1) (car out))
                    (`(,g2 ,x2 ,y2 ,w2 ,h2 ,c2) r))
          (let ((cy1 (+ y1 (* 0.5 h1)))
                (cy2 (+ y2 (* 0.5 h2))))
            (if (and (eql g1 g2)
                     (equal c1 c2)
                     (<= (abs (- cy1 cy2)) 6.0)
                     (>= x2 (- x1 2.0)))
                (let* ((nx (min x1 x2))
                       (ny (min y1 y2))
                       (nr (max (+ x1 w1) (+ x2 w2)))
                       (nb (max (+ y1 h1) (+ y2 h2))))
                  (setcar out (list g1 nx ny (- nr nx) (- nb ny) c1)))
              (push r out))))))
    (nreverse out)))

(defun egaf--dom-range-to-rects (span-vec rbeg rend &optional coalesce)
  "Project buffer char range `[RBEG, REND)' into list of `(GID X Y W H CLIP)'."
  (let ((n (length span-vec))
        (out nil))
    (when (and (> n 0) (< rbeg rend))
      (let ((idx (or (egaf--dom-find-span-index span-vec rbeg) 0)))
        (while (and (< idx n) (< (aref (aref span-vec idx) 0) rend))
          (let* ((sp (aref span-vec idx))
                 (sbeg (aref sp 0))
                 (send (aref sp 1)))
            (when (and (eq (aref sp 2) 'live)
                       (< sbeg rend)
                       (> send rbeg))
              (let* ((run (aref sp 3))
                     (c0 (max 0 (- rbeg sbeg)))
                     (c1 (min (- send sbeg) (- rend sbeg))))
                (when (> c1 c0)
                  (pcase-let ((`(,gid ,rx ,ry ,rw ,rh ,_sz ,clip)
                               (egaf--scene-run-slice-rect run c0 c1 nil)))
                    (push (list gid rx ry rw rh clip) out))))))
          (setq idx (1+ idx)))))
    (let ((res (nreverse out)))
      (if coalesce
          (egaf--dom-coalesce-row-rects res)
        res))))

(defun egaf--dom-find-enclosing-scroll (root-lbox target-lbox)
  "Return `(SCROLL-ID . LBOX)' when TARGET-LBOX lies inside a `scroll' box."
  (cl-labels
      ((walk (lb cur-sc)
         (if (eq lb target-lbox)
             cur-sc
           (let* ((node (egaf-lbox-node lb))
                  (props (egaf-node-props node))
                  (next-sc (if (eq (egaf-node-type node) 'scroll)
                               (cons (or (plist-get props :scroll-id)
                                         (egaf-node-key node)
                                         (egaf-lbox-id lb)
                                         (egaf-lbox-key lb))
                                     lb)
                             cur-sc)))
             (cl-loop for ch in (egaf-lbox-children lb)
                      for found = (walk ch next-sc)
                      when found return found)))))
    (and root-lbox target-lbox (walk root-lbox nil))))

(defun egaf--dom-ensure-point-visible-on-gpu (app st pos)
  "Auto-scroll virtual or regular GPU scroll container when POS is off-screen."
  (let ((svec (egaf--dom-state-span-vec st)))
    (when-let* ((idx (egaf--dom-find-span-index svec pos))
                (sp (aref svec idx)))
      (pcase (aref sp 2)
        ('virtual
         (let* ((vt (aref sp 3))
                (sid (plist-get vt :scroll-id))
                (vidx (plist-get vt :index))
                (ty (float (or (plist-get vt :y) 0.0)))
                (ih (float (or (plist-get vt :item-h) 36.0)))
                (slb (egaf--find-scroll-lbox (egaf-app-lbox app) sid))
                (vh (if slb (egaf-lbox-h slb) 360.0))
                (cur-sy (cdr (egaf-scroll-offset app sid))))
           (if (and slb (integerp vidx) (egaf--scroll-ring-period slb))
               (egaf-scroll-into-view app sid vidx ih nil)
             (let ((next-sy (cond
                             ((< ty cur-sy) (max 0.0 (- ty ih)))
                             ((> (+ ty ih) (+ cur-sy vh))
                              (max 0.0 (- (+ ty (* 2.0 ih)) vh)))
                             (t (max 0.0 (- ty (* 0.35 vh)))))))
               (egaf-scroll-to app sid next-sy nil)))
           (egaf--dom-rebind-virtual-and-live-runs app st)
           t))
        ('live
         (egaf--sync-scroll-coords app)
         (let* ((run (aref sp 3))
                (lb (aref run 0))
                (cr (egaf-lbox-clip-rect lb)))
           (when cr
             (let* ((ay (or (egaf-lbox-abs-y lb) 0.0))
                    (lh (or (egaf-lbox-h lb) 24.0))
                    (ctop (nth 1 cr))
                    (cbot (+ ctop (nth 3 cr))))
               (when (or (< ay (+ ctop 4.0)) (> (+ ay lh) (- cbot 4.0)))
                 (when-let* ((sc-pair (egaf--dom-find-enclosing-scroll
                                       (egaf-app-lbox app) lb))
                             (sid (car sc-pair)))
                   (let* ((cur-sy (cdr (egaf-scroll-offset app sid)))
                          (next-sy (cond
                                    ((< ay (+ ctop 4.0))
                                     (max 0.0 (- cur-sy (- ctop ay) 20.0)))
                                    ((> (+ ay lh) (- cbot 4.0))
                                     (+ cur-sy (- (+ ay lh) cbot) 20.0))
                                    (t cur-sy))))
                     (when (> (abs (- next-sy cur-sy)) 0.5)
                       (egaf-scroll-to app sid next-sy nil)
                       (egaf--sync-scroll-coords app)
                       (egaf--dom-rebind-virtual-and-live-runs app st)
                       t))))))))))))

;;;; Generic Emacs Overlay Extractor (`isearch', `lazy-highlight', `avy', etc.)

(defun egaf--dom-face-hex (face attr)
  "Resolve Emacs FACE ATTR (`:background' / `:foreground') to `#RRGGBB'."
  (let ((f (cond ((consp face)
                  (if (keywordp (car face))
                      (plist-get face attr)
                    (car face)))
                 ((symbolp face) face)
                 (t nil))))
    (cond
     ((and (stringp f) (string-prefix-p "#" f)) f)
     ((and (symbolp f) f (facep f))
      (let ((c (face-attribute f attr nil t)))
        (when (and (stringp c)
                   (not (member c '("unspecified" "unspecified-bg" "unspecified-fg"))))
          (if (string-prefix-p "#" c)
              c
            (when-let* ((rgb (color-values c)))
              (format "#%02x%02x%02x"
                      (/ (nth 0 rgb) 256)
                      (/ (nth 1 rgb) 256)
                      (/ (nth 2 rgb) 256)))))))
     (t nil))))

(defun egaf--dom-face-in-p (face targets)
  "Return non-nil if FACE (symbol or face list) matches any symbol in TARGETS."
  (cond
   ((symbolp face) (memq face targets))
   ((and (consp face) (not (keywordp (car face))))
    (cl-some (lambda (f) (and (symbolp f) (memq f targets))) face))
   (t nil)))

(defun egaf--dom-has-user-overlays-p (ol)
  "Return non-nil when `overlay-lists' pair OL has any non-stealth overlay."
  (or (cl-some (lambda (ov) (not (overlay-get ov 'egaf-stealth))) (car ol))
      (cl-some (lambda (ov) (not (overlay-get ov 'egaf-stealth))) (cdr ol))))

(defun egaf--dom-overlay-priority-num (ov)
  "Return comparable numeric priority for overlay OV."
  (let ((p (overlay-get ov 'priority)))
    (cond ((numberp p) p)
          ((and (consp p) (numberp (car p))) (car p))
          ((and (consp p) (numberp (cdr p))) (* 0.001 (cdr p)))
          (t 0))))

(defun egaf--dom-collect-buffer-overlays (buf span-vec &optional eff-pt)
  "Scan Emacs overlays in BUF; return `(SIGNATURE HIGHLIGHTS . BADGES)'."
  (with-current-buffer buf
    (let ((ol (overlay-lists)))
      (if (not (egaf--dom-has-user-overlays-p ol))
          (cons nil (cons nil nil))
        (let ((pt (or eff-pt (point)))
              (ovs (cl-remove-if (lambda (ov) (overlay-get ov 'egaf-stealth))
                                 (overlays-in (point-min) (point-max))))
              (sig-acc nil)
              (highlights nil)
              (badges nil))
      (when ovs
        (setq ovs (sort ovs
                        (lambda (a b)
                          (< (egaf--dom-overlay-priority-num a)
                             (egaf--dom-overlay-priority-num b)))))
        (dolist (ov ovs)
          (let ((obeg (overlay-start ov))
                (oend (overlay-end ov))
                (disp (overlay-get ov 'display))
                (bstr (overlay-get ov 'before-string))
                (astr (overlay-get ov 'after-string))
                (face (overlay-get ov 'face))
                (cat (overlay-get ov 'category)))
            (when (and obeg oend)
              ;; 1. Replacement / Lead Badge Overlays (`avy' `'display' / `'before-string')
              (let ((raw-badge (cond ((stringp disp) disp)
                                     ((stringp bstr) bstr)
                                     ((stringp astr) astr)
                                     (t nil))))
                (when (and raw-badge (not (string-empty-p raw-badge)))
                  (let* ((orig (and (< obeg oend)
                                    (<= oend (point-max))
                                    (buffer-substring-no-properties obeg oend)))
                         (lead (if (and (stringp disp)
                                        orig
                                        (> (length disp) (length orig))
                                        (string-suffix-p orig disp))
                                   (substring disp 0 (- (length disp) (length orig)))
                                 raw-badge))
                         (clean (substring-no-properties (string-trim lead)))
                         (bface (or (get-text-property 0 'face raw-badge) face))
                         (bg (or (egaf--dom-face-hex bface :background)
                                 (and (eq cat 'avy) "#e11d48")
                                 "#e11d48"))
                         (fg (or (egaf--dom-face-hex bface :foreground)
                                 "#ffffff")))
                    (unless (string-empty-p clean)
                      (push (list 'bdg obeg clean bg) sig-acc)
                      (when-let* ((crect (egaf--dom-pos-to-caret-rect
                                          span-vec (min (point-max) obeg))))
                        (pcase-let ((`(,gid ,rx ,ry ,_rw ,rh ,_sz ,_endp ,clip) crect))
                          (push (list gid rx ry rh clean bg fg clip) badges)))))))
              ;; 2. Face Highlight Overlays (`swiper', `isearch', `lazy-highlight', etc.)
              (when (and face (< obeg oend) (not (stringp disp)))
                (let* ((match-faces '(isearch
                                      lazy-highlight
                                      isearch-lazy-highlight-face
                                      match
                                      consult-highlight-match
                                      swiper-match-face-1
                                      swiper-match-face-2
                                      swiper-match-face-3
                                      swiper-match-face-4
                                      swiper-background-match-face-1
                                      swiper-background-match-face-2
                                      swiper-background-match-face-3
                                      swiper-background-match-face-4))
                       (line-ov-p
                        (or (egaf--dom-face-in-p
                             face '(swiper-line-face hl-line consult-preview-line
                                                     ivy-current-match))
                            (and (not (egaf--dom-face-in-p face match-faces))
                                 (save-excursion
                                   (goto-char (min (point-max) obeg))
                                   (and (bolp)
                                        (> (line-end-position) obeg)
                                        (>= oend (line-end-position)))))))
                       (kind
                        (cond
                         (line-ov-p 'line)
                         ((or (egaf--dom-face-in-p
                               face '(isearch swiper-match-face-2
                                              swiper-background-match-face-2
                                              consult-highlight-match))
                              (and (<= obeg pt) (<= pt oend)
                                   (egaf--dom-face-in-p face match-faces)))
                          'active)
                         ((egaf--dom-face-in-p face match-faces)
                          'lazy)
                         (t
                          (when-let* ((bg (egaf--dom-face-hex face :background)))
                            (egaf-color-alpha bg 0.28))))))
                  (when kind
                    (push (list 'hl obeg oend kind) sig-acc)
                    ;; Skip redundant `'line' box when the widget row itself
                    ;; already renders a full-row selection highlight (`sel-bg')!
                    (let* ((p0 (min (max (point-min) obeg)
                                    (max (point-min) (1- (point-max)))))
                           (lcid (and (eq kind 'line)
                                      (get-text-property p0 'egaf-collection)))
                           (lrid (and lcid
                                      (get-text-property p0 'egaf-item-id)))
                           (app (and lcid (egaf-buffer-app buf)))
                           (st (and app (egaf-app-dom app)))
                           (already-sel
                            (and st lcid lrid
                                 (let ((desc (gethash lcid (egaf--dom-state-collections st))))
                                   (and desc (equal lrid (plist-get desc :selected-id)))))))
                      (unless already-sel
                        (dolist (r (egaf--dom-range-to-rects
                                    span-vec obeg oend (eq kind 'line)))
                          (pcase-let ((`(,gid ,rx ,ry ,rw ,rh ,clip) r))
                            (push (list gid rx ry rw rh kind nil clip)
                                  highlights))))))))))))
      (cons sig-acc (cons (nreverse highlights) (nreverse badges))))))))

(defun egaf--dom-pos-actionable-p (st pos)
  "Return non-nil if buffer POS carries an explicit or collection-level action."
  (and (>= pos (point-min))
       (< pos (point-max))
       (or (functionp (get-text-property pos 'egaf-on-activate))
           (when-let* ((cid (get-text-property pos 'egaf-collection))
                       (desc (and st (gethash cid (egaf--dom-state-collections st)))))
             (or (functionp (plist-get desc :on-activate))
                 (functionp (plist-get desc :on-select)))))))

(defun egaf--dom-region-active-p (&optional eff-pt)
  "Return non-nil when a non-empty selection region exists in current buffer."
  (and (egaf--dom-mark-active-p)
       (/= (or eff-pt (point)) (mark t))))

(defun egaf--dom-caret-shown-p (app st buf &optional eff-pt)
  "Return non-nil when the GPU text cursor should be rendered on APP."
  (let ((ed-focused (and (fboundp 'egaf--focused-editable-entry)
                         (egaf--focused-editable-entry app))))
    (and (not ed-focused)
         (or (egaf--dom-state-editing st)
             (egaf--dom-mark-active-p)
             (egaf--dom-region-active-p eff-pt)
             isearch-mode
             (egaf--dom-minibuffer-targeting-p buf)
             (eq egaf-visual-caret 'always)
             (and (eq egaf-visual-caret 'window)
                  (egaf--dom-window-active-p buf))
             (and (eq egaf-visual-caret 'auto)
                  (egaf--dom-state-caret-visible st))))))

(defun egaf--dom-text-state-p (app)
  "Return non-nil when APP is in read-only `text' cursor state."
  (when-let* ((st (and egaf-dom-enabled (egaf-app-p app) (egaf-app-dom app)))
              (buf (egaf-app-buffer app)))
    (and (buffer-live-p buf)
         (not (egaf--dom-state-editing st))
         (not (and (fboundp 'egaf--focused-editable-entry)
                   (egaf--focused-editable-entry app)))
         (with-current-buffer buf
           (or (egaf--dom-state-caret-visible st)
               (egaf--dom-mark-active-p))))))

(defun egaf-interaction-state (&optional app-or-name)
  "Return active interaction state symbol for APP-OR-NAME.
Returns one of four mutually exclusive states:
  `dom-edit'   - live `C-x C-q' Spatial Buffer editing (`egaf-edit-mode');
  `input'      - in-canvas `egaf-editable' widget owns keyboard focus;
  `text'       - read-only GPU text cursor active and locked to its pane;
  `navigation' - cursorless navigation mode (100% app shortcuts)."
  (let ((app (cond ((egaf-app-p app-or-name) app-or-name)
                   ((null app-or-name) (egaf-buffer-app))
                   (t (egaf-app-find app-or-name)))))
    (cond
     ((null app) 'navigation)
     ((let ((st (egaf-app-dom app)))
        (and st (egaf--dom-state-editing st)))
      'dom-edit)
     ((and (fboundp 'egaf--focused-editable-entry)
           (egaf--focused-editable-entry app))
      'input)
     ((egaf--dom-text-state-p app)
      'text)
     (t 'navigation))))

(defun egaf-dom-pane-at (&optional pos buffer)
  "Return semantic pane identifier (`'egaf-pane') at POS in BUFFER, or nil."
  (with-current-buffer (or buffer (current-buffer))
    (when-let* ((app (egaf-buffer-app)))
      (egaf-dom-ensure-synced app))
    (when (> (point-max) (point-min))
      (let* ((raw (or pos (point)))
             (p (max (point-min) (min (1- (point-max)) raw))))
        (or (get-text-property p 'egaf-pane)
            (and (> p (point-min))
                 (eq (char-after p) ?\n)
                 (get-text-property (1- p) 'egaf-pane))
            (save-excursion
              (goto-char p)
              (get-text-property (line-beginning-position) 'egaf-pane)))))))

(defun egaf--dom-pane-segment (buf pane-id &optional hint-pos)
  "Return contiguous `(PANE-MIN . PANE-MAX)' in BUF for PANE-ID, or nil.
PANE-MAX excludes the trailing newline separating PANE-ID from the next pane
so cursor motion wraps lines within PANE-ID without crossing into neighbors."
  (when (and pane-id (buffer-live-p buf))
    (with-current-buffer buf
      (when (> (point-max) (point-min))
        (let* ((pmax-buf (point-max))
               (pmin-buf (point-min))
               (h0 (max pmin-buf (min (1- pmax-buf) (or hint-pos (point)))))
               (seed
                (cond
                 ((equal (get-text-property h0 'egaf-pane) pane-id) h0)
                 ((and (> h0 pmin-buf)
                       (equal (get-text-property (1- h0) 'egaf-pane) pane-id))
                  (1- h0))
                 (t
                  (let ((scan pmin-buf)
                        (hit nil))
                    (while (and (< scan pmax-buf) (null hit))
                      (if (equal (get-text-property scan 'egaf-pane) pane-id)
                          (setq hit scan)
                        (setq scan (next-single-property-change
                                    scan 'egaf-pane nil pmax-buf))))
                    hit)))))
          (when seed
            (let ((rbeg seed)
                  (rend (next-single-property-change
                         seed 'egaf-pane nil pmax-buf)))
              (while (and (> rbeg pmin-buf)
                          (equal (get-text-property (1- rbeg) 'egaf-pane) pane-id))
                (setq rbeg (previous-single-property-change
                            rbeg 'egaf-pane nil pmin-buf)))
              (let ((eff-end (if (and (> rend rbeg)
                                      (eq (char-before rend) ?\n))
                                 (1- rend)
                               rend)))
                (cons rbeg (max rbeg eff-end))))))))))

(defun egaf--dom-clamp-pos-to-pane (buf st pos &optional prev-pos vertical-p)
  "Clamp POS into ST's locked `pane-lock' segment in BUF.
When VERTICAL-P is non-nil, preserves PREV-POS's horizontal column on the
top/bottom line of the locked pane instead of snapping to BOL/EOL."
  (let ((pid (and st (egaf--dom-state-pane-lock st))))
    (if (null pid)
        pos
      (if-let* ((seg (egaf--dom-pane-segment buf pid (or prev-pos pos))))
          (let ((pmin (car seg))
                (pmax (cdr seg)))
            (cond
             ((< pos pmin)
              (if (and vertical-p prev-pos)
                  (let ((col (save-excursion
                               (goto-char (max (point-min) (min (point-max) prev-pos)))
                               (current-column))))
                    (save-excursion
                      (goto-char pmin)
                      (move-to-column col)
                      (min pmax (point))))
                pmin))
             ((> pos pmax)
              (if (and vertical-p prev-pos)
                  (let ((col (save-excursion
                               (goto-char (max (point-min) (min (point-max) prev-pos)))
                               (current-column))))
                    (save-excursion
                      (goto-char pmax)
                      (beginning-of-line)
                      (move-to-column col)
                      (max pmin (min pmax (point)))))
                pmax))
             (t pos)))
        ;; Locked pane vanished after a view switch: re-lock to POS's pane.
        (setf (egaf--dom-state-pane-lock st) (egaf-dom-pane-at pos buf))
        pos))))

(defun egaf--dom-enter-text-state (app &optional pos pane-id)
  "Enter read-only `text' state on APP at POS, locking PANE-ID."
  (when (and egaf-dom-enabled (egaf-live-p app) (not (egaf-app-inline app)))
    (egaf-dom-ensure-synced app)
    (let ((buf (egaf-app-buffer app))
          (st (egaf--dom-ensure-state app)))
      (when (and (buffer-live-p buf) (not (egaf--dom-state-editing st)))
        (when (and (fboundp 'egaf--focused-editable-entry)
                   (egaf--focused-editable-entry app))
          (egaf-focus app nil))
        (with-current-buffer buf
          (when pos
            (egaf--dom-set-point buf pos))
          (let* ((eff (egaf--dom-effective-point buf))
                 (pid (or pane-id (egaf-dom-pane-at eff buf))))
            (setf (egaf--dom-state-last-point st) eff
                  (egaf--dom-state-caret-visible st) t
                  (egaf--dom-state-pane-lock st) pid)
            (egaf--dom-ensure-point-visible-on-gpu app st eff)
            (egaf--sync-emulation-keymaps app)
            (egaf-dom--sync-visuals app t)
            eff))))))

(defun egaf--dom-exit-text-state (app)
  "Exit read-only `text' state on APP back to cursorless `navigation' state."
  (when-let* ((st (and (egaf-app-p app) (egaf-app-dom app)))
              (buf (egaf-app-buffer app)))
    (when (and (buffer-live-p buf) (not (egaf--dom-state-editing st)))
      (with-current-buffer buf
        (let ((was-text (or (egaf--dom-state-caret-visible st)
                            (egaf--dom-state-pane-lock st)
                            (egaf--dom-mark-active-p))))
          (when (egaf--dom-mark-active-p)
            (deactivate-mark))
          (setf (egaf--dom-state-caret-visible st) nil
                (egaf--dom-state-pane-lock st) nil)
          (when was-text
            (egaf--sync-emulation-keymaps app)
            (egaf-dom--sync-visuals app t))
          was-text)))))

(defun egaf--dom-pick-visible-text-pos (app st buf)
  "Pick initial visible character position in BUF for `C-c v' (`text' state)."
  (with-current-buffer buf
    (egaf--sync-scroll-coords app)
    (let* ((pt (egaf--dom-effective-point buf))
           (svec (egaf--dom-state-span-vec st))
           (n (length svec))
           (idx (and (> n 0) (egaf--dom-find-span-index svec pt)))
           (cur-sp (and idx (aref svec idx)))
           (cur-live-vis
            (and cur-sp
                 (eq (aref cur-sp 2) 'live)
                 (egaf--scene-run-screen-rect (aref cur-sp 3)))))
      (cond
       ;; 1. User already moved `point' onto a currently visible text run.
       ((and cur-live-vis (> pt (point-min)))
        pt)
       ;; 2. `point' sits inside a scrolled pane whose row is currently off-screen:
       ;;    snap to the first currently visible `'live' run in that same pane!
       ((and (> pt (point-min))
             (let* ((pid (egaf-dom-pane-at pt buf))
                    (seg (and pid (egaf--dom-pane-segment buf pid pt))))
               (when seg
                 (let ((k (or (egaf--dom-find-span-index svec (car seg)) 0))
                       (hit nil))
                   (while (and (< k n) (null hit)
                               (<= (aref (aref svec k) 0) (cdr seg)))
                     (let ((sp (aref svec k)))
                       (when (and (>= (aref sp 0) (car seg))
                                  (eq (aref sp 2) 'live)
                                  (egaf--scene-run-screen-rect (aref sp 3)))
                         (setq hit (aref sp 0))))
                     (setq k (1+ k)))
                   hit)))))
       ;; 3. At initial `(point-min)': prefer the widest main content pane
       ;;    (skipping narrow `<= 260px' sidebars and `<= 56px' chrome bars),
       ;;    preferring pure non-control prose inside that pane when present.
       (t
        (let ((best-prose nil)
              (best-prose-w -1.0)
              (best-main nil)
              (best-main-w -1.0)
              (best-any nil))
          (dotimes (i n)
            (let* ((sp (aref svec i))
                   (sbeg (aref sp 0))
                   (run (and (eq (aref sp 2) 'live) (aref sp 3)))
                   (sr (and run (egaf--scene-run-screen-rect run))))
              (when sr
                (unless best-any (setq best-any sbeg))
                (let* ((lb (aref run 0))
                       (sc (egaf--dom-find-enclosing-scroll (egaf-app-lbox app) lb))
                       (box (or (cdr sc) lb))
                       (bw (float (or (egaf-lbox-w box) 0.0)))
                       (bh (float (or (egaf-lbox-h box) 0.0)))
                       (ry (nth 1 sr))
                       (main-p (and (> bw 260.0)
                                    (or (cdr sc)
                                        (> bh 56.0)
                                        (> ry 52.0))))
                       (prose-p (not (egaf--dom-pos-actionable-p st sbeg))))
                  (when (and main-p prose-p (> bw best-prose-w))
                    (setq best-prose sbeg
                          best-prose-w bw))
                  (when (and main-p (> bw best-main-w))
                    (setq best-main sbeg
                          best-main-w bw))))))
          (or best-prose best-main best-any (point-min))))))))

(defun egaf-dom-toggle-caret (&optional app-or-name)
  "Toggle read-only `text' cursor state in the active pane (`C-c v')."
  (interactive)
  (let* ((buf (egaf-dom-ensure-synced app-or-name))
         (app (and buf (egaf-buffer-app buf))))
    (unless (and app (buffer-live-p buf))
      (user-error "Current buffer does not host a live EGAF application"))
    (if (egaf--dom-text-state-p app)
        (progn
          (egaf--dom-exit-text-state app)
          nil)
      (let* ((st (egaf--dom-ensure-state app))
             (pos (egaf--dom-pick-visible-text-pos app st buf)))
        (egaf--dom-enter-text-state app pos)))))

(defun egaf-dom--sync-visuals (app &optional force win)
  "Project `point', `region', `overlays', and edit pill onto APP's GPU view."
  (if (and (egaf-app-p app)
           (egaf-app-headless app)
           (null egaf--active-peer)
           (egaf-app-peers app))
      (egaf--call-with-peer-view
       app (car (egaf-app-peers app))
       (lambda () (egaf-dom--sync-visuals app force win)))
    (when (and egaf-dom-enabled
               (egaf-live-p app)
               (or (not (egaf-app-headless app)) (egaf--app-has-views-p app)))
    (let* ((t-dom0 (and egaf--bench-sink (not egaf--bench-in-dom) (float-time)))
           (egaf--bench-in-dom t)
           (st (egaf-app-dom app))
           (buf (egaf-app-buffer app))
           (cv (egaf-app-canvas app))
           (scene (egaf-app-scene app)))
      (unwind-protect
      (when (and st (buffer-live-p buf) cv (egfx-live-p cv) scene)
        (with-current-buffer buf
          (let* ((pt (egaf--dom-effective-point buf win))
                 (mark-p (egaf--dom-mark-active-p))
                 (mk (and mark-p (mark t)))
                 (reg-p (and mark-p (/= pt mk)))
                 (rbeg (and reg-p (min pt mk)))
                 (rend (and reg-p (max pt mk)))
                 (edit-p (egaf--dom-state-editing st))
                 (show-caret (egaf--dom-caret-shown-p app st buf pt))
                 (svec (egaf--dom-state-span-vec st))
                 (ov-pack (egaf--dom-collect-buffer-overlays buf svec pt))
                 (ov-sig (car ov-pack))
                 (fcount (egaf--scene-flush-count scene))
                 (vsig (list pt mark-p rbeg rend edit-p show-caret ov-sig
                             (if (or show-caret mark-p reg-p ov-sig edit-p) fcount 0))))
            (when (or force (not (equal vsig (egaf--dom-state-visual-sig st))))
              (setf (egaf--dom-state-visual-sig st) vsig
                    (egaf--dom-state-scene-flush-seen st) fcount)
              (if (not (or show-caret reg-p (cadr ov-pack) (cddr ov-pack) edit-p))
                  (egaf--scene-clear-visual-text scene cv)
                (let ((sel-rects (when reg-p
                                   (egaf--dom-range-to-rects svec rbeg rend t)))
                      (caret-spec
                       (when show-caret
                         (when-let* ((cr (egaf--dom-pos-to-caret-rect svec pt)))
                           (pcase-let ((`(,gid ,rx ,ry ,rw ,rh ,sz ,at-end-p ,clip) cr))
                             (list gid rx ry rw rh sz edit-p at-end-p mark-p clip)))))
                      (pill-text
                       (when edit-p
                         (let ((flds (egaf-untracked
                                      (egaf-value (egaf--dom-state-draft-fields-ref st)))))
                           (if (consp flds)
                               (format "EDIT MODE (%d field%s)  ·  C-c C-c Commit  ·  C-c C-k Cancel"
                                       (length flds) (if (= (length flds) 1) "" "s"))
                             "EDIT MODE  ·  C-c C-c Commit  ·  C-c C-k Cancel")))))
                  (egaf--scene-sync-visual-text
                   scene cv
                   (list :selections sel-rects
                         :highlights (cadr ov-pack)
                         :badges (cddr ov-pack)
                         :caret caret-spec
                         :edit-pill pill-text)
                   (egaf-app-style app)
                   (egaf-app-width app)
                   (egaf-app-height app))))))))
        (when t-dom0
          (aset egaf--bench-sink 5
                (+ (aref egaf--bench-sink 5) (* 1000.0 (- (float-time) t-dom0))))))))))

(defun egaf-dom--sync-point-selection-to-app (app st &optional eff-pt)
  "Sync buffer `point' and `region' back to collection `:on-select'."
  (when (and (not (egaf--dom-state-editing st))
             (not (egaf--dom-state-syncing st)))
    (let* ((pt (or eff-pt (egaf--dom-effective-point (egaf-app-buffer app))))
           (raw-p (min (max (point-min) pt) (max (point-min) (1- (point-max)))))
           (bol (save-excursion (goto-char raw-p) (line-beginning-position)))
           (pos (cond
                 ((get-text-property raw-p 'egaf-collection) raw-p)
                 ((and (> raw-p bol)
                       (get-text-property (1- raw-p) 'egaf-collection))
                  (1- raw-p))
                 ((get-text-property bol 'egaf-collection) bol)
                 (t raw-p)))
           (cid (get-text-property pos 'egaf-collection))
           (rid (get-text-property pos 'egaf-item-id))
           (idx (get-text-property pos 'egaf-item-index))
           (obj (get-text-property pos 'egaf-object))
           (desc (and cid (gethash cid (egaf--dom-state-collections st)))))
      (when (and desc (not (null rid)))
        (let ((prev (gethash cid (egaf--dom-state-last-sel st)))
              (on-sel (plist-get desc :on-select)))
          (unless (equal prev rid)
            (puthash cid rid (egaf--dom-state-last-sel st))
            (when (functionp on-sel)
              (let ((egaf--current-app app))
                (funcall on-sel obj rid (or idx 0)))))))
      ;; Multi-row region -> collection `:on-select-multi' when spanning >= 2 items
      (when-let* ((on-multi (and desc (plist-get desc :on-select-multi))))
        (when (egaf--dom-region-active-p pt)
          (let* ((mk (mark t))
                 (rbeg (min pt mk))
                 (rend (max pt mk))
                 (ids nil)
                 (seen (make-hash-table :test #'equal)))
            (save-excursion
              (goto-char rbeg)
              (beginning-of-line)
              (while (< (point) rend)
                (when (equal (get-text-property (point) 'egaf-collection) cid)
                  (let ((id (get-text-property (point) 'egaf-item-id)))
                    (when (and id (not (gethash id seen)))
                      (puthash id t seen)
                      (push id ids))))
                (forward-line 1)))
            (setq ids (nreverse ids))
            (when (>= (length ids) 2)
              (let ((egaf--current-app app))
                (funcall on-multi ids)))))))))

(defun egaf--dom-vertical-command-p (cmd)
  "Return non-nil when CMD is a vertical line/page motion command."
  (memq cmd '(next-line previous-line
              egaf-dom-next-line egaf-dom-prev-line
              egaf-dom-scroll-up egaf-dom-scroll-down
              scroll-up-command scroll-down-command)))

(defun egaf-dom--post-command ()
  "Buffer-local `post-command-hook' driving caret, pane lock & GPU visuals."
  (when-let* ((app (egaf-buffer-app))
              (st (egaf-app-dom app)))
    (when (and egaf-dom-enabled (egaf-live-p app))
      (when (and cursor-type (not (bound-and-true-p egaf-dom-view-mode)))
        (setq-local cursor-type nil
                    cursor-in-non-selected-windows nil))
      (let* ((buf (egaf-app-buffer app))
             (prev-pt (egaf--dom-state-last-point st))
             (was-text (egaf--dom-text-state-p app))
             (pt0 (egaf--dom-effective-point buf))
             (mark-now (egaf--dom-mark-active-p))
             (vert-p (egaf--dom-vertical-command-p this-command)))
        ;; Auto-enter `text' state when mark/shift-selection starts in `navigation'.
        (when (and mark-now
                   (not (egaf--dom-state-editing st))
                   (not (egaf--dom-state-caret-visible st)))
          (let ((anchor (or (mark t) prev-pt pt0)))
            (setf (egaf--dom-state-caret-visible st) t
                  (egaf--dom-state-pane-lock st)
                  (or (egaf--dom-state-pane-lock st)
                      (egaf-dom-pane-at anchor buf)))))
        ;; Enforce pane boundary lock during active `text' state (except live search).
        (when (and (egaf--dom-state-caret-visible st)
                   (egaf--dom-state-pane-lock st)
                   (not (egaf--dom-state-editing st))
                   (not isearch-mode)
                   (not (egaf--dom-minibuffer-targeting-p buf)))
          (let ((clamped (egaf--dom-clamp-pos-to-pane
                          buf st pt0 prev-pt vert-p)))
            (unless (= clamped pt0)
              (let ((keep-mark mark-active))
                (egaf--dom-set-point buf clamped)
                (when keep-mark
                  (setq deactivate-mark nil
                        mark-active t))
                (setq pt0 clamped))))
          (when (and mark-now (mark t))
            (let* ((mk (mark t))
                   (cmk (egaf--dom-clamp-pos-to-pane buf st mk prev-pt nil)))
              (unless (= cmk mk)
                (set-marker (mark-marker) cmk buf)))))
        (let ((moved (/= pt0 prev-pt)))
          ;; 1. Commit authoritative `point' motion BEFORE any pending projection
          ;;    so external `:selected-id' never yanks `point' back, and
          ;;    post-minibuffer projection preserves `(old-col . old-id)'.
          (when moved
            (goto-char (max (point-min) (min (point-max) pt0)))
            (setf (egaf--dom-state-last-point st) pt0)
            (egaf--dom-ensure-point-visible-on-gpu app st pt0)
            (unless (egaf--dom-mark-active-p)
              (egaf-dom--sync-point-selection-to-app app st pt0)))
          (when (and (egaf--dom-state-dirty st)
                     (or moved
                         noninteractive
                         (<= egaf-dom-sync-delay 0.0)
                         (null (egaf--dom-state-content-sig st))
                         (egaf--dom-state-editing st)
                         (egaf--dom-text-state-p app)
                         isearch-mode
                         (egaf--dom-minibuffer-targeting-p buf)))
            (egaf--dom-project app)
            (when moved
              (let ((pt1 (egaf--dom-effective-point buf)))
                (setf (egaf--dom-state-last-point st) pt1)
                (egaf--dom-ensure-point-visible-on-gpu app st pt1)
                (unless (egaf--dom-mark-active-p)
                  (egaf-dom--sync-point-selection-to-app app st pt1))))))
        (unless (eq was-text (egaf--dom-text-state-p app))
          (egaf--sync-emulation-keymaps app))
        (egaf-dom--sync-visuals app nil)))))

(defun egaf-dom--pre-redisplay (&optional win)
  "Buffer-local `pre-redisplay-functions' syncing `window-point' & overlays to GPU.
Fires even while minibuffer commands (`swiper', `consult-line', `goto-line')
move `(window-point WIN)' without running buffer-local `post-command-hook'."
  (when-let* ((app (egaf-buffer-app))
              (st (egaf-app-dom app)))
    (when (and egaf-dom-enabled (egaf-live-p app))
      (when (and (not (egaf-app-headless app))
                 (egaf-app-canvas app)
                 (not (bound-and-true-p egaf-dom-view-mode)))
        (when cursor-type
          (setq-local cursor-type nil
                      cursor-in-non-selected-windows nil))
        (egaf--ensure-stealth-overlay))
      (let* ((buf (egaf-app-buffer app))
             (tw (egaf--dom-target-window buf)))
        (when (or (null win) (null tw) (eq win tw))
          (let ((pt (egaf--dom-effective-point buf win)))
            (when (and (not (egaf--dom-state-editing st))
                       (not (egaf--dom-state-syncing st))
                       (/= pt (egaf--dom-state-last-point st)))
              (goto-char (max (point-min) (min (point-max) pt)))
              (setf (egaf--dom-state-last-point st) pt)
              (egaf--dom-ensure-point-visible-on-gpu app st pt)
              (unless (egaf--dom-mark-active-p)
                (egaf-dom--sync-point-selection-to-app app st pt)))
            (egaf-dom--sync-visuals app nil win)))))))

(defun egaf--dom-notify-view-switch (app)
  "Rebind Spatial Buffer glyph runs and GPU visuals after active window switch."
  (when (and egaf-dom-enabled (egaf-live-p app))
    (when-let* ((st (egaf-app-dom app)))
      (setf (egaf--dom-state-content-sig st) nil
            (egaf--dom-state-visual-sig st) nil)
      (egaf--dom-notify-flush app))))

(defun egaf-dom--on-isearch-start ()
  "Snapshot pre-search `text' cursor state on `isearch-mode-hook'."
  (when-let* ((app (egaf-buffer-app))
              (st (egaf-app-dom app)))
    (setf (egaf--dom-state-pre-isearch-state st)
          (cons (egaf--dom-state-caret-visible st)
                (egaf--dom-state-pane-lock st)))))

(defun egaf-dom--on-isearch-end ()
  "Enter pane-locked `text' state on `isearch' match, or restore on quit."
  (when-let* ((app (egaf-buffer-app))
              (st (egaf-app-dom app))
              (buf (egaf-app-buffer app)))
    (unless (egaf--dom-state-editing st)
      (if (bound-and-true-p isearch-mode-end-hook-quit)
          (let ((saved (egaf--dom-state-pre-isearch-state st)))
            (setf (egaf--dom-state-caret-visible st) (car-safe saved)
                  (egaf--dom-state-pane-lock st) (cdr-safe saved))
            (egaf--sync-emulation-keymaps app)
            (egaf-dom--sync-visuals app t))
        (egaf--dom-enter-text-state app (egaf--dom-effective-point buf))))))

(defun egaf--dom-install-buffer-hooks (buf)
  "Install `egaf-dom' command, redisplay, and `isearch' hooks in BUF."
  (with-current-buffer buf
    (add-hook 'post-command-hook #'egaf-dom--post-command nil t)
    (add-hook 'pre-redisplay-functions #'egaf-dom--pre-redisplay nil t)
    (add-hook 'isearch-mode-hook #'egaf-dom--on-isearch-start nil t)
    (add-hook 'isearch-mode-end-hook #'egaf-dom--on-isearch-end nil t)))

;;;; Runtime Flush Notification, Mouse Text Hit-Test & Drag-to-Select

(defun egaf--dom-notify-flush (app)
  "Notify `egaf-dom' that APP finished a layout/scene flush."
  (when (and egaf-dom-enabled
             (egaf-live-p app)
             (or (not (egaf-app-headless app)) (egaf--app-has-views-p app))
             (not (egaf-app-inline app)))
    (let ((st (egaf--dom-ensure-state app)))
      (setf (egaf--dom-state-dirty st) t)
      (cond
       ;; 1. Live `C-x C-q' edit mode: rebind span coords immediately on same frame!
       ((egaf--dom-state-editing st)
        (setf (egaf--dom-state-dirty st) nil)
        (egaf--dom-rebind-edit-runs app st)
        (egaf-dom--sync-visuals app t))
       ;; 2. Immediate projection when synchronous (batch/tests), `delay <= 0',
       ;;    initial mount, or active search/caret/selection needs live coords!
       ((or noninteractive
            (<= egaf-dom-sync-delay 0.0)
            (null (egaf--dom-state-content-sig st))
            isearch-mode
            (egaf--dom-minibuffer-targeting-p (egaf-app-buffer app))
            (egaf--dom-state-caret-visible st)
            (with-current-buffer (egaf-app-buffer app) (region-active-p)))
        (egaf--dom-project app))
       ;; 3. Debounce rapid animation/pan/zoom flushes (`0.000 ms' mid-gesture!)
       (t
        (let ((tm (egaf--dom-state-timer st)))
          (if (timerp tm)
              (timer-set-time tm (time-add (current-time) egaf-dom-sync-delay))
            (setf (egaf--dom-state-timer st)
                  (run-at-time
                   egaf-dom-sync-delay nil
                   (lambda ()
                     (when (egaf-live-p app)
                       (setf (egaf--dom-state-timer st) nil)
                       (egaf--dom-project app))))))))))))

(defun egaf--dom-reset-visuals (app)
  "Clear cached visual-text signature on APP before attaching a new canvas."
  (when-let* ((st (and (egaf-app-p app) (egaf-app-dom app))))
    (setf (egaf--dom-state-visual-sig st) nil
          (egaf--dom-state-scene-flush-seen st) -1)))

(defun egaf--dom-cleanup (app)
  "Dispose timers and edit mode hooks on APP unmount."
  (when-let* ((st (and (egaf-app-p app) (egaf-app-dom app))))
    (when (timerp (egaf--dom-state-timer st))
      (ignore-errors (cancel-timer (egaf--dom-state-timer st)))
      (setf (egaf--dom-state-timer st) nil))
    (when-let* ((buf (egaf-app-buffer app)))
      (when (buffer-live-p buf)
        (with-current-buffer buf
          (remove-hook 'post-command-hook #'egaf-dom--post-command t)
          (remove-hook 'pre-redisplay-functions #'egaf-dom--pre-redisplay t)
          (remove-hook 'isearch-mode-hook #'egaf-dom--on-isearch-start t)
          (remove-hook 'isearch-mode-end-hook #'egaf-dom--on-isearch-end t)
          (remove-hook 'after-change-functions #'egaf-dom--after-change t))))))

(defun egaf--dom-xy-to-pos (app screen-x screen-y &optional max-dist pane-bounds
                                pure-text-only no-sync skip-char-offset)
  "Map GPU `(SCREEN-X, SCREEN-Y)' to Spatial Buffer character position in APP.
When PANE-BOUNDS `(PMIN . PMAX)' is given, restricts candidate spans to that
pane segment so drag selection never bleeds across sidebars or toolbars.
When PURE-TEXT-ONLY is non-nil, skips actionable `egaf-on-activate' spans.
When NO-SYNC is non-nil, queries existing live spans without forcing DOM sync.
When SKIP-CHAR-OFFSET is non-nil, returns span start without binary-searching
per-character glyph widths."
  (when (and egaf-dom-enabled (egaf-live-p app) (not (egaf-app-inline app)))
    (let ((t-dom0 (and egaf--bench-sink (not egaf--bench-in-dom) (float-time)))
          (egaf--bench-in-dom t))
      (when egaf--bench-sink
        (aset egaf--bench-sink 19 (1+ (aref egaf--bench-sink 19))))
      (unwind-protect
          (progn
    (unless no-sync
      (egaf-dom-ensure-synced app))
    (egaf--sync-scroll-coords app)
    (when-let* ((st (egaf-app-dom app))
                (buf (egaf-app-buffer app))
                (svec (if pane-bounds
                          (egaf--dom-state-span-vec st)
                        (egaf--dom-state-live-span-vec st))))
      (with-current-buffer buf
        (let* ((n (length svec))
               (pmin (and pane-bounds (car pane-bounds)))
               (pmax (and pane-bounds (cdr pane-bounds)))
               (start (if pmin (or (egaf--dom-find-span-index svec pmin) 0) 0))
               (limit (float (or max-dist 0.0)))
               (x-limit (if pane-bounds (* limit 8.0) (* limit 2.5)))
               (best-sp nil)
               (best-score 1e12)
               (i start))
          (while (and (< i n)
                      (or (null pmax)
                          (<= (aref (aref svec i) 0) pmax)))
            (let* ((sp (aref svec i))
                   (sbeg (aref sp 0))
                   (send (aref sp 1))
                   (run (and (eq (aref sp 2) 'live) (aref sp 3))))
              (when (and run
                         (or (null pmin) (>= send pmin))
                         (or (not pure-text-only)
                             (not (egaf--dom-pos-actionable-p st sbeg))))
                (when-let* ((sr (egaf--scene-run-screen-rect run)))
                  (let* ((rx (nth 0 sr))
                         (ry (nth 1 sr))
                         (rw (nth 2 sr))
                         (rh (nth 3 sr))
                         (dx (cond ((< screen-x rx) (- rx screen-x))
                                   ((> screen-x (+ rx rw)) (- screen-x (+ rx rw)))
                                   (t 0.0)))
                         (dy (cond ((< screen-y ry) (- ry screen-y))
                                   ((> screen-y (+ ry rh)) (- screen-y (+ ry rh)))
                                   (t 0.0))))
                    ;; `span-vec' lists topmost portals before background panes:
                    ;; keep the first exact hit so drawers/modals win over occluded text.
                    (if (and (= dx 0.0) (= dy 0.0))
                        (when (> best-score 0.0)
                          (setq best-sp sp
                                best-score -1.0))
                      (when (and (> best-score 0.0)
                                 (<= dy limit)
                                 (<= dx x-limit))
                        (let ((score (+ (* dy 4.0) dx)))
                          (when (< score best-score)
                            (setq best-score score
                                  best-sp sp)))))))))
            (setq i (1+ i)))
          (when best-sp
            (let* ((run (aref best-sp 3))
                   (off (if skip-char-offset
                            0
                          (egaf--scene-run-x-to-char run screen-x)))
                   (raw (+ (aref best-sp 0) off)))
              (max (or pmin (aref best-sp 0))
                   (min (or pmax (aref best-sp 1))
                        (min (aref best-sp 1) raw)))))))))
        (when t-dom0
          (aset egaf--bench-sink 5
                (+ (aref egaf--bench-sink 5) (* 1000.0 (- (float-time) t-dom0)))))))))

(defun egaf--dom-place-point-at-xy (app screen-x screen-y reveal-caret)
  "Place `(point)' at `(SCREEN-X, SCREEN-Y)' following four-state rules.
When REVEAL-CARET is non-nil (non-control hit), enters pane-locked `text' state
only on real non-interactive text glyphs, and exits `text' state on blank areas.
When REVEAL-CARET is nil (control click), exits `text' state while silently
tracking `(point)' on the clicked control/row."
  (when (and egaf-dom-enabled (egaf-live-p app) (not (egaf-app-inline app)))
    (let ((buf (egaf-app-buffer app)))
      (when (buffer-live-p buf)
        (with-current-buffer buf
          (when-let* ((st (egaf-app-dom app)))
            (cond
             ;; 1. Live `C-x C-q' visual edit mode (`dom-edit'): move point directly.
             ((egaf--dom-state-editing st)
              (when-let* ((pos (egaf--dom-xy-to-pos app screen-x screen-y 14.0)))
                (deactivate-mark)
                (egaf--dom-set-point buf pos)
                (setf (egaf--dom-state-last-point st) pos
                      (egaf--dom-state-caret-visible st) t)
                (egaf-dom--sync-visuals app nil)
                pos))
             ;; 2. Non-control click: hit pure text -> enter `text' state; blank -> exit.
             (reveal-caret
              (if (and (egaf--scene-xy-to-run-char
                        (egaf-app-scene app) screen-x screen-y 4.0)
                       (let ((pos (egaf--dom-xy-to-pos app screen-x screen-y 4.0 nil t)))
                         (when pos
                           (deactivate-mark)
                           (egaf--dom-enter-text-state app pos)
                           t)))
                  (egaf--dom-effective-point buf)
                (egaf--dom-exit-text-state app)
                nil))
             ;; 3. Interactive control/row click: exit `text' state, track point silently
             ;;    against live visible spans without blocking on a pending DOM rebuild.
             (t
              (egaf--dom-exit-text-state app)
              (when (and (egaf--dom-state-content-sig st)
                         (not (egaf--dom-state-dirty st)))
                (when-let* ((pos (egaf--dom-xy-to-pos
                                  app screen-x screen-y 18.0 nil nil t t)))
                  (egaf--dom-set-point buf pos)
                  (setf (egaf--dom-state-last-point st) pos)
                  pos))))))))))

(defun egaf--dom-drag-select-to-xy (app anchor-pos screen-x screen-y)
  "Extend active buffer `region' from ANCHOR-POS to `(SCREEN-X, SCREEN-Y)'.
Locks selection strictly to ANCHOR-POS's pane and auto-scrolls that pane when
dragging past its top or bottom viewport edge."
  (when (and egaf-dom-enabled (egaf-live-p app) (integerp anchor-pos))
    (let ((buf (egaf-app-buffer app)))
      (when (buffer-live-p buf)
        (with-current-buffer buf
          (when-let* ((st (egaf-app-dom app)))
            (let* ((was-text (egaf--dom-text-state-p app))
                   (pid (or (and (equal (egaf-dom-pane-at anchor-pos buf)
                                        (egaf--dom-state-pane-lock st))
                                 (egaf--dom-state-pane-lock st))
                            (egaf-dom-pane-at anchor-pos buf)))
                   (slb (and pid (egaf--find-scroll-lbox (egaf-app-lbox app) pid))))
              (setf (egaf--dom-state-pane-lock st) pid)
              ;; Auto-scroll the locked pane when dragging past its viewport top/bottom.
              (when slb
                (let* ((sy0 (or (egaf-lbox-abs-y slb) 0.0))
                       (sy1 (+ sy0 (or (egaf-lbox-h slb) 0.0)))
                       (cur-sy (cdr (egaf-scroll-offset app pid)))
                       (delta (cond
                               ((< screen-y (+ sy0 6.0))
                                (- (min 28.0 (+ 8.0 (- (+ sy0 6.0) screen-y)))))
                               ((> screen-y (- sy1 6.0))
                                (min 28.0 (+ 8.0 (- screen-y (- sy1 6.0)))))
                               (t 0.0))))
                  (when (/= delta 0.0)
                    (let ((next-sy (max 0.0 (+ cur-sy delta))))
                      (when (> (abs (- next-sy cur-sy)) 0.5)
                        (egaf-scroll-to app pid next-sy nil)
                        (egaf--sync-scroll-coords app)
                        (egaf--dom-rebind-virtual-and-live-runs app st))))))
              (let* ((seg (and pid (egaf--dom-pane-segment buf pid anchor-pos)))
                     (pos (egaf--dom-xy-to-pos app screen-x screen-y
                                               (if seg 4000.0 42.0) seg)))
                (when pos
                  (unless (and (egaf--dom-mark-active-p) (= (mark t) anchor-pos))
                    (push-mark anchor-pos t t))
                  (egaf--dom-set-point buf pos)
                  (setq deactivate-mark nil
                        mark-active t)
                  (setf (egaf--dom-state-last-point st) pos
                        (egaf--dom-state-caret-visible st) t)
                  (unless was-text
                    (egaf--sync-emulation-keymaps app))
                  (egaf-dom--sync-point-selection-to-app app st pos)
                  (egaf-dom--sync-visuals app nil)
                  pos)))))))))

(defun egaf--dom-dismiss-visuals (app)
  "Dismiss active selection first, then exit `text' caret state on `ESC' / `C-g'."
  (when-let* ((st (and (egaf-app-p app) (egaf-app-dom app)))
              (buf (egaf-app-buffer app)))
    (when (and (buffer-live-p buf) (not (egaf--dom-state-editing st)))
      (with-current-buffer buf
        (cond
         ;; 1. Region/mark active: cancel selection first while keeping `text' caret!
         ((egaf--dom-mark-active-p)
          (deactivate-mark)
          (unless (egaf--dom-state-caret-visible st)
            (egaf--sync-emulation-keymaps app))
          (egaf-dom--sync-visuals app t)
          t)
         ;; 2. No active selection: hide `text' caret and return to `navigation' state.
         ((and (egaf--dom-state-caret-visible st)
               (not (bound-and-true-p egaf-dom-view-mode)))
          (egaf--dom-exit-text-state app)
          t)
         ;; 3. Explicit raw DOM text view active: return cleanly to GPU GUI view!
         ((bound-and-true-p egaf-dom-view-mode)
          (egaf-dom-view-mode -1)
          t)
         (t nil))))))

;;;; Table / Widget Keymap Cooperation Helpers

(defun egaf--dom-resolve-action-pos (pos &optional st)
  "Resolve nearest actionable character position on POS's line.
Prefers explicit `'egaf-on-activate' cell actions first, falling back to
collection-level row actions on `[BOL, EOL)'."
  (let* ((eff-st (or st (when-let* ((a (egaf-buffer-app))) (egaf-app-dom a))))
         (p (max (point-min) (min (point-max) pos)))
         (bounds (save-excursion
                   (goto-char p)
                   (cons (line-beginning-position) (line-end-position))))
         (bol (car bounds))
         (eol (cdr bounds)))
    (or
     (cond
      ((and (< p eol)
            (functionp (get-text-property p 'egaf-on-activate)))
       p)
      ((and (> p bol)
            (< (1- p) (point-max))
            (functionp (get-text-property (1- p) 'egaf-on-activate)))
       (1- p))
      (t
       (let ((max-d (max (- p bol) (- eol p)))
             (d 1)
             (found nil))
         (while (and (<= d max-d) (null found))
           (let ((r (+ p d))
                 (l (- p d)))
             (cond
              ((and (< r eol)
                    (functionp (get-text-property r 'egaf-on-activate)))
               (setq found r))
              ((and (>= l bol) (< l eol)
                    (functionp (get-text-property l 'egaf-on-activate)))
               (setq found l))))
           (setq d (1+ d)))
         found)))
     (cond
      ((and (< p eol) (egaf--dom-pos-actionable-p eff-st p)) p)
      ((and (< bol eol) (egaf--dom-pos-actionable-p eff-st bol)) bol)
      (t nil)))))

(defun egaf-dom-has-action-at-point-p ()
  "Return non-nil if current `window-point' line carries an `'egaf-on-activate'."
  (when-let* ((app (and egaf-dom-enabled (egaf-buffer-app)))
              (buf (egaf-app-buffer app)))
    (when (and (egaf-live-p app)
               (or (not (egaf-app-headless app)) (egaf--app-has-views-p app)))
      (egaf-dom-ensure-synced app)
      (with-current-buffer buf
        (not (null (egaf--dom-resolve-action-pos
                    (egaf--dom-effective-point buf))))))))

(defun egaf-dom-point-on-other-action-p (collection-or-scroll-id)
  "Return non-nil if `window-point' targets action outside COLLECTION-OR-SCROLL-ID."
  (when-let* ((app (and egaf-dom-enabled (egaf-buffer-app)))
              (buf (egaf-app-buffer app)))
    (egaf-dom-ensure-synced app)
    (with-current-buffer buf
      (when-let* ((apos (egaf--dom-resolve-action-pos
                         (egaf--dom-effective-point buf))))
        (not (equal (get-text-property apos 'egaf-collection)
                    collection-or-scroll-id))))))

(defun egaf-dom-should-delegate-motion-p (collection-id step cur-idx nrows)
  "Return non-nil when `egaf-ui-data-table' should delegate vertical motion.
Delegates when:
  1. `mark-active' is non-nil (including 0-length `C-SPC' anchor!),
  2. Visual caret is shown and `window-point' sits outside COLLECTION-ID
     (except when an unselected table is still at initial `(point-min)'), or
  3. Visual caret is shown at table boundary (`CUR-IDX == 0' with `STEP == -1',
     or `CUR-IDX == NROWS - 1' with `STEP == 1') so cursor moves smoothly out."
  (when-let* ((app (and egaf-dom-enabled (egaf-buffer-app)))
              (st (egaf-app-dom app))
              (buf (egaf-app-buffer app)))
    (with-current-buffer buf
      (let ((pt (egaf--dom-effective-point buf)))
        (or (egaf--dom-mark-active-p)
            (and (egaf--dom-caret-shown-p app st buf pt)
                 (not (equal (egaf-app-focused-id app) collection-id))
                 (or (not (null cur-idx)) (> pt (point-min)))
                 (let* ((pos (min (max (point-min) pt)
                                  (max (point-min) (1- (point-max)))))
                        (cur-col (or (get-text-property pos 'egaf-collection)
                                     (and (> pos (line-beginning-position))
                                          (get-text-property (1- pos) 'egaf-collection)))))
                   (or (not (equal cur-col collection-id))
                       (and (= step -1) (numberp cur-idx) (<= cur-idx 0))
                       (and (= step 1) (numberp cur-idx) (>= cur-idx (1- nrows)))))))))))

(defun egaf-dom-step-line (delta)
  "Move `(point)' and `window-point' by DELTA lines in active state."
  (when-let* ((app (egaf-buffer-app))
              (buf (egaf-app-buffer app)))
    (egaf-dom-ensure-synced app)
    (with-current-buffer buf
      (let* ((st (egaf-app-dom app))
             (pt0 (egaf--dom-effective-point buf)))
        (goto-char pt0)
        (let ((was-mark mark-active)
              (col (current-column))
              (wrapped nil))
          (when (and (= (abs delta) 1)
                     st
                     (egaf-untracked (egaf-get app :scroll-wrap nil))
                     (not was-mark)
                     (not (egaf--dom-state-caret-visible st))
                     (not (egaf--dom-state-editing st)))
            (let* ((raw-p (min (max (point-min) pt0)
                               (max (point-min) (1- (point-max)))))
                   (bol (save-excursion (goto-char raw-p) (line-beginning-position)))
                   (pos (cond ((get-text-property raw-p 'egaf-collection) raw-p)
                              ((and (> raw-p bol)
                                    (get-text-property (1- raw-p) 'egaf-collection))
                               (1- raw-p))
                              ((get-text-property bol 'egaf-collection) bol)
                              (t raw-p)))
                   (cid (get-text-property pos 'egaf-collection))
                   (cidx (get-text-property pos 'egaf-item-index))
                   (desc (and cid (gethash cid (egaf--dom-state-collections st))))
                   (bounds (and cid (gethash cid (egaf--dom-state-col-bounds st))))
                   (cnt (and desc (length (plist-get desc :items)))))
              (cond
               ((and bounds (numberp cidx) (numberp cnt) (> cnt 1)
                     (= delta 1) (>= cidx (1- cnt)))
                (goto-char (car bounds))
                (setq wrapped t))
               ((and bounds (numberp cidx) (numberp cnt) (> cnt 1)
                     (= delta -1) (<= cidx 0))
                (goto-char (max (car bounds) (1- (cdr bounds))))
                (beginning-of-line)
                (setq wrapped t)))))
          (unless wrapped
            (forward-line delta))
          (move-to-column col)
          (let ((target (if (and st (egaf--dom-state-caret-visible st)
                                 (egaf--dom-state-pane-lock st))
                            (egaf--dom-clamp-pos-to-pane buf st (point) pt0 t)
                          (point))))
            (egaf--dom-set-point buf target))
          (when was-mark
            (setq deactivate-mark nil
                  mark-active t))
          (let ((this-command 'egaf-dom-next-line))
            (egaf-dom--post-command)))))))

(defvar-local egaf--dom-recenter-step 0
  "Cycle counter (`0' center, `1' top, `2' bottom) for `egaf-dom-recenter'.")

(defun egaf--dom-primary-visible-col-pos (st)
  "Return start buffer pos of primary selectable visible collection in ST."
  (let ((best-sel nil)
        (best-any nil))
    (maphash
     (lambda (cid desc)
       (unless (plist-get desc :zero-layout)
         (when-let* ((b (gethash cid (egaf--dom-state-col-bounds st)))
                     (p (car b)))
           (if (functionp (plist-get desc :on-select))
               (when (or (null best-sel) (< p best-sel))
                 (setq best-sel p))
             (when (or (null best-any) (< p best-any))
               (setq best-any p))))))
     (egaf--dom-state-collections st))
    (or best-sel best-any)))

(defun egaf--dom-page-lines (app buf)
  "Estimate visible page line count for GPU scroll container at cursor in BUF."
  (let* ((st (egaf-app-dom app))
         (svec (and st (egaf--dom-state-span-vec st)))
         (pt (egaf--dom-effective-point buf))
         (idx (and svec (egaf--dom-find-span-index svec pt)))
         (sp (and idx (aref svec idx))))
    (or (when sp
          (pcase (aref sp 2)
            ('virtual
             (let* ((vt (aref sp 3))
                    (sid (plist-get vt :scroll-id))
                    (ih (max 16.0 (float (or (plist-get vt :item-h) 36.0))))
                    (slb (egaf--find-scroll-lbox (egaf-app-lbox app) sid))
                    (vh (and slb (egaf-lbox-h slb))))
               (when (and (numberp vh) (> vh 0.0))
                 (max 5 (round (/ vh ih))))))
            ('live
             (let* ((run (aref sp 3))
                    (lb (aref run 0))
                    (sc (egaf--dom-find-enclosing-scroll (egaf-app-lbox app) lb))
                    (slb (cdr sc))
                    (vh (and slb (egaf-lbox-h slb)))
                    ( vr (and slb (egaf-lbox-virtual-range slb)))
                    (ih (max 18.0 (float (or (plist-get vr :item-h)
                                             (egaf-lbox-h lb)
                                             28.0)))))
               (when (and (numberp vh) (> vh 0.0))
                 (max 5 (round (/ vh ih))))))))
        10)))

(defun egaf-dom-next-line (&optional arg)
  "Move cursor down ARG lines in Spatial Buffer (`j')."
  (interactive "^p")
  (when-let* ((app (egaf-buffer-app))
              (buf (egaf-app-buffer app)))
    (egaf-dom-ensure-synced app)
    (let* ((n (or arg 1))
           (st (egaf-app-dom app))
           (pt (egaf--dom-effective-point buf))
           (col-pos (and (= n 1)
                         st
                         (not (egaf--dom-mark-active-p))
                         (not (egaf--dom-state-caret-visible st))
                         (null (egaf-dom-collection-at pt buf))
                         (egaf--dom-primary-visible-col-pos st))))
      (if col-pos
          (with-current-buffer buf
            (egaf--dom-set-point buf col-pos)
            (egaf-dom--post-command))
        (egaf-dom-step-line n)))))

(defun egaf-dom-prev-line (&optional arg)
  "Move cursor up ARG lines in Spatial Buffer (`k')."
  (interactive "^p")
  (egaf-dom-step-line (- (or arg 1))))

(defun egaf-dom-scroll-up (&optional arg)
  "Scroll GPU viewport and cursor forward by ARG lines or one page (`C-v')."
  (interactive "^P")
  (when-let* ((app (egaf-buffer-app))
              (buf (egaf-app-buffer app)))
    (egaf-dom-ensure-synced app)
    (let ((lines (if arg
                     (prefix-numeric-value arg)
                   (egaf--dom-page-lines app buf))))
      (egaf-dom-step-line lines))))

(defun egaf-dom-scroll-down (&optional arg)
  "Scroll GPU viewport and cursor backward by ARG lines or one page (`M-v')."
  (interactive "^P")
  (when-let* ((app (egaf-buffer-app))
              (buf (egaf-app-buffer app)))
    (egaf-dom-ensure-synced app)
    (let ((lines (if arg
                     (prefix-numeric-value arg)
                   (egaf--dom-page-lines app buf))))
      (egaf-dom-step-line (- lines)))))

(defun egaf-dom-recenter (&optional arg)
  "Recenter enclosing GPU scroll viewport around cursor (`C-l')."
  (interactive "P")
  (when-let* ((app (egaf-buffer-app))
              (buf (egaf-app-buffer app))
              (st (and (egaf-dom-ensure-synced app) (egaf-app-dom app))))
    (with-current-buffer buf
      (setq egaf--dom-recenter-step
            (cond (arg 0)
                  ((eq last-command this-command)
                   (mod (1+ egaf--dom-recenter-step) 3))
                  (t 0)))
      (let* ((slot (cond ((numberp arg) (if (>= arg 0) 'top 'bottom))
                         ((= egaf--dom-recenter-step 1) 'top)
                         ((= egaf--dom-recenter-step 2) 'bottom)
                         (t 'center)))
             (svec (egaf--dom-state-span-vec st))
             (pt (egaf--dom-effective-point buf))
             (idx (egaf--dom-find-span-index svec pt))
             (sp (and idx (aref svec idx))))
        (when sp
          (pcase (aref sp 2)
            ('virtual
             (let* ((vt (aref sp 3))
                    (sid (plist-get vt :scroll-id))
                    (ty (float (or (plist-get vt :y) 0.0)))
                    (ih (float (or (plist-get vt :item-h) 36.0)))
                    (slb (egaf--find-scroll-lbox (egaf-app-lbox app) sid))
                    (vh (if slb (egaf-lbox-h slb) 360.0))
                    (next-sy (pcase slot
                               ('top (max 0.0 (- ty 8.0)))
                               ('bottom (max 0.0 (- (+ ty ih 8.0) vh)))
                               (_ (max 0.0 (- (+ ty (* 0.5 ih)) (* 0.5 vh)))))))
               (egaf-scroll-to app sid next-sy nil)))
            ('live
             (egaf--sync-scroll-coords app)
             (let* ((run (aref sp 3))
                    (lb (aref run 0))
                    (sc (egaf--dom-find-enclosing-scroll (egaf-app-lbox app) lb))
                    (sid (car sc))
                    (slb (cdr sc)))
               (when (and sid slb)
                 (let* ((cur-sy (cdr (egaf-scroll-offset app sid)))
                        (ay (or (egaf-lbox-abs-y lb) 0.0))
                        (lh (or (egaf-lbox-h lb) 24.0))
                        (stop (or (egaf-lbox-abs-y slb) 0.0))
                        (vh (or (egaf-lbox-h slb) 360.0))
                        (content-y (+ cur-sy (- ay stop)))
                        (next-sy (pcase slot
                                   ('top (max 0.0 (- content-y 8.0)))
                                   ('bottom (max 0.0 (- (+ content-y lh 8.0) vh)))
                                   (_ (max 0.0 (- (+ content-y (* 0.5 lh))
                                                  (* 0.5 vh)))))))
                   (egaf-scroll-to app sid next-sy nil)))))))
        (egaf--sync-scroll-coords app)
        (egaf--dom-rebind-virtual-and-live-runs app st)
        (egaf-dom--sync-visuals app t)))))

(defun egaf--dom-action-token-at (pos)
  "Return identity token for interactive element or field at POS, or nil."
  (when (and (>= pos (point-min)) (< pos (point-max)))
    (let ((act (get-text-property pos 'egaf-on-activate))
          (cid (get-text-property pos 'egaf-collection))
          (rid (get-text-property pos 'egaf-item-id))
          (fld (get-text-property pos 'egaf-field)))
      (cond
       ((and cid (not (null rid))) (cons 'row (cons cid rid)))
       (act (cons 'act act))
       (fld (cons 'fld fld))
       (t nil)))))

(defun egaf-dom-next-action (&optional backward)
  "Jump `(point)' to next interactive control, field, or row (`TAB')."
  (interactive)
  (when-let* ((app (egaf-buffer-app))
              (buf (egaf-app-buffer app)))
    (egaf-dom-ensure-synced app)
    (with-current-buffer buf
      (let* ((start (min (max (point-min) (egaf--dom-effective-point buf))
                         (max (point-min) (1- (point-max)))))
             (cur-tok (egaf--dom-action-token-at start))
             (pmax (point-max))
             (pmin (point-min))
             (found nil))
        (if (not backward)
            (let ((p (if cur-tok (1+ start) (1+ start)))
                  (wrapped nil))
              ;; Skip remainder of current token first
              (while (and (< p pmax) cur-tok
                          (equal (egaf--dom-action-token-at p) cur-tok))
                (setq p (next-property-change p nil pmax)))
              (while (and (null found) (or (< p pmax) (not wrapped)))
                (if (>= p pmax)
                    (setq p pmin wrapped t)
                  (let ((tok (egaf--dom-action-token-at p)))
                    (if (and tok (not (and wrapped (>= p start))))
                        (setq found p)
                      (if (and wrapped (>= p start))
                          (setq p pmax)
                        (setq p (next-property-change p nil pmax))))))))
          (let ((p start)
                (wrapped nil))
            (while (and (> p pmin) cur-tok
                        (equal (egaf--dom-action-token-at (1- p)) cur-tok))
              (setq p (previous-property-change p nil pmin)))
            (while (and (null found) (or (> p pmin) (not wrapped)))
              (if (<= p pmin)
                  (setq p pmax wrapped t)
                (let* ((prev (previous-property-change p nil pmin))
                       (probe (1- p))
                       (tok (egaf--dom-action-token-at probe)))
                  (if tok
                      (let ((head prev))
                        (while (and (> head pmin)
                                    (equal (egaf--dom-action-token-at (1- head))
                                           tok))
                          (setq head (previous-property-change head nil pmin)))
                        (setq found head))
                    (if (and wrapped (<= prev start))
                        (setq p pmin)
                      (setq p prev))))))))
        (when found
          (egaf--dom-set-point buf found)
          (when-let* ((st (egaf-app-dom app)))
            (when (egaf--dom-state-caret-visible st)
              (setf (egaf--dom-state-pane-lock st)
                    (egaf-dom-pane-at found buf))))
          (egaf-dom--post-command)
          found)))))

(defun egaf-dom-prev-action ()
  "Jump `(point)' to previous interactive control, field, or row (`S-TAB')."
  (interactive)
  (egaf-dom-next-action t))

;;;; Public Inspection, Activation & Smart Substring/Object Clipboard

(defun egaf-dom-ensure-synced (&optional app-or-name)
  "Synchronously flush any pending Spatial Buffer projection for APP-OR-NAME."
  (let ((app (cond ((egaf-app-p app-or-name) app-or-name)
                   ((null app-or-name) (egaf-buffer-app))
                   (t (egaf-app-find app-or-name)))))
    (when (and app (egaf-live-p app) (not (egaf-app-inline app)))
      (when (egaf-app-root-dirty app)
        (egaf--flush-app app))
      (let ((st (egaf--dom-ensure-state app)))
        (when (or (egaf--dom-state-dirty st)
                  (null (egaf--dom-state-content-sig st)))
          (egaf--dom-project app)))
      (egaf-app-buffer app))))

(defun egaf-dom-object-at (&optional pos buffer)
  "Return the domain object plist at POS (default `(point)') in BUFFER."
  (with-current-buffer (or buffer (current-buffer))
    (when-let* ((app (egaf-buffer-app)))
      (egaf-dom-ensure-synced app))
    (let ((p (or pos (point))))
      (when (and (>= p (point-min)) (<= p (point-max)))
        (or (and (< p (point-max)) (get-text-property p 'egaf-object))
            (save-excursion
              (goto-char p)
              (let ((bol (line-beginning-position)))
                (and (< bol (point-max))
                     (get-text-property bol 'egaf-object)))))))))

(defun egaf-dom-collection-at (&optional pos buffer)
  "Return the semantic collection symbol at POS (default `(point)') in BUFFER."
  (with-current-buffer (or buffer (current-buffer))
    (when-let* ((app (egaf-buffer-app)))
      (egaf-dom-ensure-synced app))
    (let ((p (or pos (point))))
      (when (and (>= p (point-min)) (<= p (point-max)))
        (or (and (< p (point-max)) (get-text-property p 'egaf-collection))
            (save-excursion
              (goto-char p)
              (let ((bol (line-beginning-position)))
                (and (< bol (point-max))
                     (get-text-property bol 'egaf-collection)))))))))

(defun egaf-dom-items (&optional collection app-or-name)
  "Return list of domain items in COLLECTION (or primary list) on APP-OR-NAME."
  (let* ((buf (egaf-dom-ensure-synced app-or-name))
         (app (and buf (egaf-buffer-app buf)))
         (st (and app (egaf-app-dom app)))
         (cid (or collection
                  (let ((first nil))
                    (when st
                      (maphash (lambda (k _v) (unless first (setq first k)))
                               (egaf--dom-state-collections st)))
                    first)))
         (desc (and st cid (gethash cid (egaf--dom-state-collections st)))))
    (when desc
      (append (plist-get desc :item-vec) nil))))

(defun egaf-dom-goto-collection (collection &optional app-or-name)
  "Move `(point)' to first row of COLLECTION in APP-OR-NAME's Spatial Buffer."
  (interactive
   (let* ((app (egaf-buffer-app))
          ( _ (and app (egaf-dom-ensure-synced app)))
          (st (and app (egaf-app-dom app)))
          (names nil))
     (when st
       (maphash (lambda (k _v) (push (format "%s" k) names))
                (egaf--dom-state-collections st)))
     (list (intern (completing-read "Collection: " (sort names #'string<) nil t)))))
  (let* ((buf (egaf-dom-ensure-synced app-or-name))
         (app (and buf (egaf-buffer-app buf)))
         (st (and app (egaf-app-dom app)))
         (edit-ec (and st (egaf--dom-state-editing st)
                       (cl-find collection (egaf--dom-state-edit-cols st)
                                :key (lambda (e) (plist-get e :id)))))
         (target-pos (or (and edit-ec (marker-position (plist-get edit-ec :beg)))
                         (car (and st (gethash collection
                                               (egaf--dom-state-col-bounds st)))))))
    (when (and buf target-pos)
      (with-current-buffer buf
        (egaf--dom-set-point buf target-pos)
        (when (and st (egaf--dom-state-caret-visible st))
          (setf (egaf--dom-state-pane-lock st)
                (egaf-dom-pane-at target-pos buf)))
        (egaf-dom--post-command)
        (point)))))

(defun egaf-dom-activate-at-point ()
  "Invoke the UI control or collection row action at `window-point' (`RET')."
  (interactive)
  (when-let* ((app (egaf-buffer-app))
              (buf (egaf-app-buffer app)))
    (egaf-dom-ensure-synced app)
    (with-current-buffer buf
      (let* ((st (egaf-app-dom app))
             (pt (egaf--dom-effective-point buf)))
        (egaf--dom-set-point buf pt)
        (when st
          (egaf-dom--sync-point-selection-to-app app st pt))
        (if-let* ((apos (egaf--dom-resolve-action-pos pt st)))
            (let ((fn (get-text-property apos 'egaf-on-activate)))
              (cond
               ((functionp fn)
                (funcall fn)
                t)
               ((when-let* ((cid (get-text-property apos 'egaf-collection))
                            (desc (and st (gethash cid (egaf--dom-state-collections st))))
                            (col-act (or (plist-get desc :on-activate)
                                         (plist-get desc :on-select))))
                  (let ((egaf--current-app app))
                    (funcall col-act
                             (get-text-property apos 'egaf-object)
                             (get-text-property apos 'egaf-item-id)
                             (or (get-text-property apos 'egaf-item-index) 0)))
                  t))
               (t
                (egaf-activate-focused app))))
          (egaf-activate-focused app))))))

(defun egaf-dom-copy (&optional beg end)
  "Copy selected text substring or domain item(s) to `kill-ring' (`M-w').
Intra-line selection copies the exact selected phrase; full-line / multi-line
or point copy preserves `'egaf-object' text properties for `egaf-dom-yank'."
  (interactive
   (if (use-region-p)
       (list (region-beginning) (region-end))
     (list nil nil)))
  (when-let* ((app (egaf-buffer-app)))
    (egaf-dom-ensure-synced app))
  (let* ((has-reg (and beg end (< beg end)))
         (copied
          (if has-reg
              (let ((same-line (= (line-number-at-pos beg)
                                  (line-number-at-pos (max beg (1- end)))))
                    (bol (save-excursion (goto-char beg) (line-beginning-position)))
                    (eol (save-excursion (goto-char beg) (line-end-position))))
                (if (and same-line (or (> beg bol) (< end eol)))
                    ;; Substring selection inside a single line (e.g. a lyric phrase!)
                    (buffer-substring-no-properties beg end)
                  ;; Full-row or multi-row selection: preserve `'egaf-object'!
                  (egaf--dom-clean-copy-region beg end)))
            (save-excursion
              (let ((bol (line-beginning-position))
                    (eol (line-end-position)))
                (egaf--dom-clean-copy-region bol eol))))))
    (when (use-region-p)
      (deactivate-mark)
      (when-let* ((app (egaf-buffer-app)))
        (egaf-dom--sync-visuals app t)))
    (unless (string-empty-p copied)
      (kill-new copied)
      (message "Copied: %s"
               (truncate-string-to-width
                (replace-regexp-in-string "\n" " / " copied) 64 nil nil "…")))
    copied))

(defun egaf--dom-clean-copy-region (beg end)
  "Copy `[BEG, END)' keeping clean `'egaf-object' & `'egaf-item-id' props."
  (let ((raw (buffer-substring beg end)))
    (let ((out (substring-no-properties raw))
          (pos 0)
          (len (length raw)))
      (while (< pos len)
        (let ((next (next-single-property-change pos 'egaf-object raw len))
              (obj (get-text-property pos 'egaf-object raw))
              (iid (get-text-property pos 'egaf-item-id raw))
              (cid (get-text-property pos 'egaf-collection raw)))
          (when obj
            (add-text-properties pos next
                                 (list 'egaf-object obj
                                       'egaf-item-id iid
                                       'egaf-collection cid)
                                 out))
          (setq pos next)))
      (string-trim-right out "\n"))))

;;;; Collection Line Diff Engine (Property-Preserving + Strip-Resilient!)

(defun egaf--dom-build-orig-maps (desc)
  "Return `(ORIG-MAP LINE-MAP ORIG-ORDER)' for collection descriptor DESC."
  (let* ((ivec (plist-get desc :item-vec))
         (get-id (plist-get desc :eff-get-id))
         (fmt-fn (plist-get desc :eff-format))
         (orig-map (make-hash-table :test #'equal))
         (line-map (make-hash-table :test #'equal))
         (order nil))
    (dotimes (i (length ivec))
      (let* ((obj (aref ivec i))
             (rid (funcall get-id obj i))
             (lstr (string-trim (or (funcall fmt-fn obj i) ""))))
        (puthash rid (list :id rid :index i :object obj :text lstr) orig-map)
        (puthash lstr (nconc (gethash lstr line-map) (list rid)) line-map)
        (push rid order)))
    (list orig-map line-map (nreverse order))))

(defun egaf--dom-diff-collection-region (beg end orig-map line-map orig-order desc)
  "Reconcile edited buffer lines in `[BEG, END)' against ORIG-MAP and LINE-MAP.
Recovers domain objects even when external Unix pipe filters (`M-|') stripped
Emacs text properties, with zero ugly inline ID tags in the buffer."
  (let ((claimed (make-hash-table :test #'equal))
        (items nil)
        (inserted nil)
        (renamed nil))
    (save-excursion
      (goto-char beg)
      (while (< (point) end)
        (let* ((bol (point))
               (eol (min end (line-end-position)))
               (raw-line (buffer-substring-no-properties bol eol))
               (trimmed (string-trim raw-line)))
          (unless (string-empty-p trimmed)
            (let* ((prop-obj (get-text-property bol 'egaf-object))
                   (prop-id (get-text-property bol 'egaf-item-id))
                   (plus-p (string-prefix-p "+ " trimmed))
                   ;; Recover ID from exact formatted line match when props stripped
                   (rec-id
                    (cond
                     (plus-p nil)
                     ((and (not (null prop-id))
                           (gethash prop-id orig-map)
                           (not (gethash prop-id claimed)))
                      prop-id)
                     (t
                      (or (cl-find-if (lambda (cid) (not (gethash cid claimed)))
                                      (gethash trimmed line-map))
                          ;; Secondary recovery: match rendered buffer line stored at edit entry
                          (let ((edit-lmap (plist-get desc :edit-rendered-map)))
                            (and (hash-table-p edit-lmap)
                                 (cl-find-if (lambda (cid) (not (gethash cid claimed)))
                                             (gethash trimmed edit-lmap)))))))))
              (cond
               ;; 1. Existing item from this collection
               (rec-id
                (puthash rec-id t claimed)
                (let* ((orig-rec (gethash rec-id orig-map))
                       (orig-obj (plist-get orig-rec :object))
                       (orig-txt (or (let ((rmap (plist-get desc :edit-id-to-line)))
                                       (and (hash-table-p rmap) (gethash rec-id rmap)))
                                     (plist-get orig-rec :text)))
                       (text-changed (and orig-txt (not (equal trimmed orig-txt))))
                       (sp (list :kind :existing
                                 :id rec-id
                                 :object orig-obj
                                 :text trimmed
                                 :changed text-changed)))
                  (when text-changed
                    (push (list :id rec-id :object orig-obj
                                :old-text orig-txt :text trimmed)
                          renamed))
                  (push sp items)))
               ;; 2. Yanked rich object from another view/collection (`M-w' -> `C-y')
               ((and prop-obj (not plus-p))
                (let ((sp (list :kind :inserted-object
                                :id prop-id
                                :object prop-obj
                                :text trimmed)))
                  (push sp items)
                  (push sp inserted)))
               ;; 3. Brand-new plain text line (`+ New Song' or typed row)
               (t
                (let* ((clean-new (string-trim
                                   (if plus-p (substring trimmed 2) trimmed)))
                       (sp (list :kind :inserted-text
                                 :text clean-new)))
                  (unless (string-empty-p clean-new)
                    (push sp items)
                    (push sp inserted))))))))
        (forward-line 1)))
    (setq items (nreverse items)
          inserted (nreverse inserted)
          renamed (nreverse renamed))
    (let* ((kept-order (cl-loop for sp in items
                                when (eq (plist-get sp :kind) :existing)
                                collect (plist-get sp :id)))
           (deleted nil)
           (orig-kept nil))
      (dolist (oid orig-order)
        (if (gethash oid claimed)
            (push oid orig-kept)
          (push (gethash oid orig-map) deleted)))
      (setq deleted (nreverse deleted)
            orig-kept (nreverse orig-kept))
      (let ((reordered (not (equal kept-order orig-kept))))
        (list :collection (plist-get desc :id)
              :changed (or (consp deleted) (consp inserted)
                           (consp renamed) reordered)
              :items items
              :kept-ids kept-order
              :deleted deleted
              :inserted inserted
              :renamed renamed
              :reordered reordered)))))

(defun egaf--dom-validate-collection-permissions (desc diff)
  "Signal `user-error' if DIFF violates `:editable' capabilities on DESC."
  (let ((ed (plist-get desc :editable))
        (cid (plist-get desc :id)))
    (unless ed
      (user-error "Collection `%s' is read-only" cid))
    (when (consp ed)
      (when (and (plist-get diff :deleted)
                 (plist-member ed :delete)
                 (not (plist-get ed :delete)))
        (user-error "Collection `%s' does not allow deleting items" cid))
      (when (and (plist-get diff :inserted)
                 (plist-member ed :insert)
                 (not (plist-get ed :insert)))
        (user-error "Collection `%s' does not allow inserting items" cid))
      (when (and (plist-get diff :reordered)
                 (plist-member ed :reorder)
                 (not (plist-get ed :reorder)))
        (user-error "Collection `%s' does not allow reordering items" cid))
      (when (and (plist-get diff :renamed)
                 (plist-member ed :rename)
                 (not (plist-get ed :rename)))
        (user-error "Collection `%s' does not allow renaming items in place" cid)))))

(defun egaf--dom-preview-items-from-diff (diff)
  "Construct live 60 FPS GPU preview item list from DIFF during `C-x C-q'."
  (let ((out nil)
        (n 0))
    (dolist (sp (plist-get diff :items))
      (pcase (plist-get sp :kind)
        (:existing
         (let ((obj (plist-get sp :object)))
           (if (and (plist-get sp :changed) (consp obj) (keywordp (car obj)))
               (let ((cp (copy-sequence obj))
                     (nt (plist-get sp :text)))
                 (cond ((plist-member cp :name) (setq cp (plist-put cp :name nt)))
                       ((plist-member cp :title) (setq cp (plist-put cp :title nt)))
                       ((plist-member cp :label) (setq cp (plist-put cp :label nt))))
                 (push cp out))
             (push obj out))))
        (:inserted-object
         (push (plist-get sp :object) out))
        (:inserted-text
         (setq n (1+ n))
         (let ((txt (plist-get sp :text)))
           (push (list :id (intern (format "egaf-draft-%d" n))
                       :name txt :title txt :label txt)
                 out)))))
    (nreverse out)))

;;;; Read-Only `text' State Emulation Keymap & In-GUI `C-x C-q' Edit Mode

(defvar egaf--dom-text-keymap
  (let ((km (make-sparse-keymap)))
    ;; Suppress app single-key printable `:shortcuts' (`1..8', `SPC', `n', `p',
    ;; `c', `t', `g', `/', `[', `]', `=') while the read-only text cursor is on
    ;; screen so 100% of keys behave like a native Emacs read-only text buffer.
    (cl-loop for ch from 33 to 126 do
             (define-key km (vector ch) #'ignore))
    (cl-loop for ch from ?0 to ?9 do
             (define-key km (vector ch) #'digit-argument))
    (define-key km "-" #'negative-argument)
    ;; Character, word, line & intra-pane boundary motion (with Shift-selection).
    (dolist (k '("<left>" "C-b" "S-<left>" "C-S-b"))
      (define-key km (kbd k) #'backward-char))
    (dolist (k '("<right>" "C-f" "S-<right>" "C-S-f"))
      (define-key km (kbd k) #'forward-char))
    (dolist (k '("<up>" "C-p" "S-<up>" "C-S-p"))
      (define-key km (kbd k) #'previous-line))
    (dolist (k '("<down>" "C-n" "S-<down>" "C-S-n"))
      (define-key km (kbd k) #'next-line))
    (dolist (k '("M-b" "M-<left>" "M-S-b" "M-S-<left>"))
      (define-key km (kbd k) #'backward-word))
    (dolist (k '("M-f" "M-<right>" "M-S-f" "M-S-<right>"))
      (define-key km (kbd k) #'forward-word))
    (dolist (k '("C-a" "<home>" "S-<home>" "C-S-a"))
      (define-key km (kbd k) #'move-beginning-of-line))
    (dolist (k '("C-e" "<end>" "S-<end>" "C-S-e"))
      (define-key km (kbd k) #'move-end-of-line))
    (dolist (k '("M-<" "C-<home>" "M-S-<" "C-S-<home>"))
      (define-key km (kbd k)
                  (lambda ()
                    (interactive "^")
                    (when-let* ((app (egaf-buffer-app))
                                (st (egaf-app-dom app))
                                (buf (egaf-app-buffer app)))
                      (let* ((pid (egaf--dom-state-pane-lock st))
                             (seg (and pid (egaf--dom-pane-segment buf pid (point))))
                             (target (if seg (car seg) (point-min)))
                             (keep-mark mark-active))
                        (egaf--dom-set-point buf target)
                        (when keep-mark
                          (setq deactivate-mark nil mark-active t)))))))
    (dolist (k '("M->" "C-<end>" "M-S->" "C-S-<end>"))
      (define-key km (kbd k)
                  (lambda ()
                    (interactive "^")
                    (when-let* ((app (egaf-buffer-app))
                                (st (egaf-app-dom app))
                                (buf (egaf-app-buffer app)))
                      (let* ((pid (egaf--dom-state-pane-lock st))
                             (seg (and pid (egaf--dom-pane-segment buf pid (point))))
                             (target (if seg (cdr seg) (point-max)))
                             (keep-mark mark-active))
                        (egaf--dom-set-point buf target)
                        (when keep-mark
                          (setq deactivate-mark nil mark-active t)))))))
    ;; Viewport paging, recentering, selection & clipboard within locked pane.
    (dolist (k '("C-v" "<next>" "SPC"))
      (define-key km (kbd k) #'egaf-dom-scroll-up))
    (dolist (k '("M-v" "<prior>" "S-SPC" "DEL" "<backspace>"))
      (define-key km (kbd k) #'egaf-dom-scroll-down))
    (define-key km (kbd "C-l") #'egaf-dom-recenter)
    (define-key km (kbd "C-SPC") #'set-mark-command)
    (define-key km (kbd "C-@") #'set-mark-command)
    (define-key km (kbd "C-x C-x") #'exchange-point-and-mark)
    (dolist (k '("C-x h" "s-a"))
      (define-key km (kbd k)
                  (lambda ()
                    (interactive)
                    (when-let* ((app (egaf-buffer-app))
                                (st (egaf-app-dom app))
                                (buf (egaf-app-buffer app)))
                      (let* ((pid (or (egaf--dom-state-pane-lock st)
                                      (egaf-dom-pane-at (point) buf)))
                             (seg (and pid (egaf--dom-pane-segment buf pid (point))))
                             (pbeg (if seg (car seg) (point-min)))
                             (pend (if seg (cdr seg) (point-max))))
                        (push-mark pend t t)
                        (egaf--dom-set-point buf pbeg)
                        (setq deactivate-mark nil
                              mark-active t))))))
    (dolist (k '("M-w" "s-c"))
      (define-key km (kbd k) #'egaf-dom-copy))
    (dolist (k '("RET" "<return>"))
      (define-key km (kbd k) #'egaf-dom-activate-at-point))
    (define-key km (kbd "C-c v") #'egaf-dom-toggle-caret)
    (define-key km (kbd "C-x C-q") #'egaf-dom-toggle-edit)
    (dolist (k '("<escape>" "q"))
      (define-key km (kbd k)
                  (lambda ()
                    (interactive)
                    (when egaf--buffer-app
                      (egaf-dismiss-or-escape egaf--buffer-app)))))
    (define-key km (kbd "C-g")
                (lambda ()
                  (interactive)
                  (unless (and egaf--buffer-app
                               (egaf-dismiss-or-escape egaf--buffer-app))
                    (keyboard-quit))))
    km)
  "Emulation keymap active exclusively while EGAF is in read-only `text' state.")

(defvar egaf-edit-mode-map
  (let ((km (make-sparse-keymap)))
    ;; Bind printable ASCII and `self-insert-command' above `special-mode' and
    ;; app `:shortcuts' so live `C-x C-q' buffer typing never triggers shortcuts.
    (cl-loop for ch from 32 to 126 do
             (define-key km (vector ch) #'self-insert-command))
    (define-key km [remap self-insert-command] #'self-insert-command)
    (define-key km (kbd "DEL") #'delete-backward-char)
    (define-key km (kbd "<backspace>") #'delete-backward-char)
    (define-key km (kbd "RET") #'newline)
    (define-key km (kbd "<return>") #'newline)
    (define-key km (kbd "C-y") #'yank)
    (define-key km (kbd "M-w") #'kill-ring-save)
    (define-key km (kbd "C-c C-c") #'egaf-dom-commit)
    (define-key km (kbd "C-c C-k") #'egaf-dom-abort)
    (define-key km (kbd "C-x C-q") #'egaf-dom-commit)
    km)
  "Keymap active during in-GUI live `C-x C-q' visual editing.")

(define-minor-mode egaf-edit-mode
  "In-GUI live visual editing mode for EGAF Spatial Buffers (`C-x C-q').
Keeps the 60 FPS GPU interface 100% visible while streaming buffer edits, line
deletions, reordering, yanks, and `C-/' undo directly onto the GPU scene."
  :lighter " EGAF-Edit"
  :interactive nil
  :keymap egaf-edit-mode-map
  (when-let* ((app (egaf-buffer-app)))
    (egaf--sync-emulation-keymaps app)))

(defun egaf--dom-rebind-edit-runs (app st)
  "Rebind spans to fresh GPU `text-runs' in `C-x C-q' without `erase-buffer'."
  (let* ((scene (egaf-app-scene app))
         (lbox-runs (and scene (egaf--scene-lbox-runs scene)))
         (all-runs (and scene (egaf--scene-text-runs scene)))
         (buf (egaf-app-buffer app)))
    (when (and scene lbox-runs all-runs (buffer-live-p buf))
      (with-current-buffer buf
        (let ((spans nil))
          ;; 1. Editable fields bound to live widgets
          (dolist (ef (egaf--dom-state-edit-fields st))
            (let* ((fid (plist-get ef :id))
                   (mb (marker-position (plist-get ef :beg)))
                   (me (marker-position (plist-get ef :end)))
                   (ftxt (and mb me (<= mb me) (<= me (point-max))
                              (buffer-substring-no-properties mb me))))
              (when (and ftxt (> (length ftxt) 0))
                (let ((found nil)
                      (k 0)
                      (nr (length all-runs)))
                  (while (and (< k nr) (null found))
                    (let ((r (aref all-runs k)))
                      (when (equal (aref r 2) ftxt)
                        (setq found r)))
                    (setq k (1+ k)))
                  (when found
                    (push (vector mb me 'live found nil nil fid) spans))))))
          ;; 2. All buffer lines matching current GPU runs (including live-edited table rows!)
          (let ((run-cursor 0)
                (nruns (length all-runs)))
            (save-excursion
              (goto-char (point-min))
              (while (< (point) (point-max))
                (let* ((bol (point))
                       (eol (line-end-position))
                       (lstr (buffer-substring-no-properties bol eol))
                       (cid (get-text-property bol 'egaf-collection))
                       (rid (get-text-property bol 'egaf-item-id))
                       (off 0))
                  (while (and (< run-cursor nruns) (< off (length lstr)))
                    (let* ((r (aref all-runs run-cursor))
                           (rtxt (aref r 2))
                           (pos (and (> (length rtxt) 0)
                                     (string-search rtxt lstr off))))
                      (if pos
                          (progn
                            (push (vector (+ bol pos) (+ bol pos (length rtxt))
                                          'live r cid rid nil)
                                  spans)
                            (setq off (+ pos (length rtxt))
                                  run-cursor (1+ run-cursor)))
                        ;; Try small lookahead in `all-runs' before advancing line
                        (let ((la (1+ run-cursor))
                              (hit nil))
                          (while (and (< la (min nruns (+ run-cursor 8))) (null hit))
                            (let* ((r2 (aref all-runs la))
                                   (t2 (aref r2 2))
                                   (p2 (and (> (length t2) 0)
                                            (string-search t2 lstr off))))
                              (when p2
                                (setq hit (cons la p2))))
                            (setq la (1+ la)))
                          (if hit
                              (let* ((idx2 (car hit))
                                     (p2 (cdr hit))
                                     (r2 (aref all-runs idx2))
                                     (t2 (aref r2 2)))
                                (push (vector (+ bol p2) (+ bol p2 (length t2))
                                              'live r2 cid rid nil)
                                      spans)
                                (setq off (+ p2 (length t2))
                                      run-cursor (1+ idx2)))
                            (setq off (length lstr))))))))
                (forward-line 1))))
          ;; Deduplicate & sort spans
          (egaf--dom-set-spans
           st (vconcat (sort spans (lambda (a b) (< (aref a 0) (aref b 0)))))))))))

(defun egaf-dom--after-change (&optional _beg _end _old-len)
  "Stream buffer edits in `egaf-edit-mode' directly onto the 60 FPS GPU view."
  (when-let* ((app (egaf-buffer-app))
              (st (egaf-app-dom app)))
    (when (and (egaf--dom-state-editing st)
               (not (egaf--dom-state-applying-draft st)))
      (setf (egaf--dom-state-applying-draft st) t)
      (unwind-protect
          (let ((next-fields nil)
                (next-cols nil))
            ;; 1. Live field drafts
            (dolist (ef (egaf--dom-state-edit-fields st))
              (let* ((fid (plist-get ef :id))
                     (mb (marker-position (plist-get ef :beg)))
                     (me (marker-position (plist-get ef :end))))
                (when (and mb me (<= mb me) (<= me (point-max)))
                  (let ((cur (replace-regexp-in-string
                              "[\r\n]+" " "
                              (buffer-substring-no-properties mb me))))
                    (unless (equal cur (plist-get ef :orig))
                      (push (cons fid cur) next-fields))))))
            ;; 2. Live collection row drafts
            (dolist (ec (egaf--dom-state-edit-cols st))
              (let* ((cid (plist-get ec :id))
                     (mb (marker-position (plist-get ec :beg)))
                     (me (marker-position (plist-get ec :end))))
                (when (and mb me (<= mb me) (<= me (point-max)))
                  (let ((diff (egaf--dom-diff-collection-region
                               mb me
                               (plist-get ec :orig-map)
                               (plist-get ec :line-map)
                               (plist-get ec :order)
                               (plist-get ec :desc))))
                    (when (plist-get diff :changed)
                      (push (cons cid (egaf--dom-preview-items-from-diff diff))
                            next-cols))))))
            (egaf-batch
              (setf (egaf-value (egaf--dom-state-draft-fields-ref st))
                    (nreverse next-fields))
              (setf (egaf-value (egaf--dom-state-draft-items-ref st))
                    (nreverse next-cols)))
            (egaf--schedule-app-flush app))
        (setf (egaf--dom-state-applying-draft st) nil)))))

(defun egaf--dom-teardown-edit-markers (st buf)
  "Cleanly release edit session markers and hooks on ST in BUF."
  (dolist (ef (egaf--dom-state-edit-fields st))
    (when (markerp (plist-get ef :beg)) (set-marker (plist-get ef :beg) nil))
    (when (markerp (plist-get ef :end)) (set-marker (plist-get ef :end) nil)))
  (dolist (ec (egaf--dom-state-edit-cols st))
    (when (markerp (plist-get ec :beg)) (set-marker (plist-get ec :beg) nil))
    (when (markerp (plist-get ec :end)) (set-marker (plist-get ec :end) nil)))
  (setf (egaf--dom-state-edit-fields st) nil
        (egaf--dom-state-edit-cols st) nil
        (egaf--dom-state-editing st) nil
        (egaf--dom-state-caret-visible st) nil
        (egaf--dom-state-pane-lock st) nil)
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (remove-hook 'after-change-functions #'egaf-dom--after-change t)
      (when egaf-edit-mode (egaf-edit-mode -1))
      (setq-local buffer-read-only t
                  buffer-undo-list t))))

(defun egaf-dom-edit (&optional app-or-name)
  "Enter in-GUI live visual edit mode (`C-x C-q') keeping GPU view visible."
  (interactive)
  (let* ((buf (egaf-dom-ensure-synced app-or-name))
         (app (and buf (egaf-buffer-app buf)))
         (st (and app (egaf-app-dom app))))
    (unless (and app st (buffer-live-p buf))
      (user-error "Current buffer does not host a live EGAF application"))
    (unless (egaf--dom-state-editing st)
      (with-current-buffer buf
        (let ((editable-flds nil)
              (editable-cols nil)
              (inhibit-read-only t)
              (inhibit-modification-hooks t))
          ;; Lock entire buffer read-only by text property first, strip
          ;; alignment `'display' tabstops for natural plain-space editing,
          ;; then unlock strictly the editable fields and collections!
          (remove-list-of-text-properties (point-min) (point-max) '(display))
          (put-text-property (point-min) (point-max) 'read-only t)
          ;; 1. Unlock editable fields
          (maphash
           (lambda (fid fdesc)
             (when (plist-get fdesc :editable)
               (when-let* ((bounds (gethash fid (egaf--dom-state-field-bounds st))))
                 (let* ((fb (car bounds))
                        (fe (cdr bounds))
                        (orig (buffer-substring-no-properties fb fe))
                        ;; `mb' stays before insertions at `fb'; `me' advances after insertions at `fe'!
                        (mb (copy-marker fb nil))
                        (me (copy-marker fe t)))
                   (remove-list-of-text-properties fb fe '(read-only))
                   (when (> fb (point-min))
                     (put-text-property (1- fb) fb 'rear-nonsticky '(read-only)))
                   (push (list :id fid :beg mb :end me :orig orig :desc fdesc)
                         editable-flds)))))
           (egaf--dom-state-fields st))
          ;; 2. Unlock editable visible collections
          (maphash
           (lambda (cid cdesc)
             (when (plist-get cdesc :editable)
               (when-let* ((cbounds (gethash cid (egaf--dom-state-col-bounds st))))
                 (pcase-let* ((cb (car cbounds))
                              (ce (cdr cbounds))
                              (`(,orig-map ,line-map ,orig-order)
                               (egaf--dom-build-orig-maps cdesc))
                              (rendered-map (make-hash-table :test #'equal))
                              (id-to-line (make-hash-table :test #'equal))
                              (mb (copy-marker cb nil))
                              (me (copy-marker ce t)))
                   ;; Index the exact rendered buffer lines so stripped props (`M-|') recover 100%!
                   (save-excursion
                     (goto-char cb)
                     (while (< (point) ce)
                       (let* ((bol (point))
                              (eol (min ce (line-end-position)))
                              (ltxt (string-trim (buffer-substring-no-properties bol eol)))
                              (rid (get-text-property bol 'egaf-item-id)))
                         (when (and (not (null rid)) (not (string-empty-p ltxt)))
                           (puthash rid ltxt id-to-line)
                           (puthash ltxt (nconc (gethash ltxt rendered-map) (list rid))
                                    rendered-map)))
                       (forward-line 1)))
                   (remove-list-of-text-properties cb ce '(read-only))
                   (when (> cb (point-min))
                     (put-text-property (1- cb) cb 'rear-nonsticky '(read-only)))
                   (push (list :id cid :beg mb :end me
                               :orig-map orig-map
                               :line-map line-map
                               :order orig-order
                               :desc (append (list :edit-rendered-map rendered-map
                                                   :edit-id-to-line id-to-line)
                                             cdesc))
                         editable-cols)))))
           (egaf--dom-state-collections st))
          (when (and (null editable-flds) (null editable-cols))
            (remove-list-of-text-properties (point-min) (point-max) '(read-only))
            (user-error "Current view has no editable fields or collections"))
          (setf (egaf--dom-state-edit-fields st) (nreverse editable-flds)
                (egaf--dom-state-edit-cols st) (nreverse editable-cols)
                (egaf--dom-state-editing st) t
                (egaf--dom-state-caret-visible st) t
                (egaf-value (egaf--dom-state-draft-fields-ref st)) nil
                (egaf-value (egaf--dom-state-draft-items-ref st)) nil)
          (setq-local buffer-read-only nil
                      buffer-undo-list nil)
          (set-buffer-modified-p nil)
          (when (get-text-property (min (point) (max 1 (1- (point-max)))) 'read-only)
            (when-let* ((first-pos
                         (or (and (car (egaf--dom-state-edit-fields st))
                                  (marker-position
                                   (plist-get (car (egaf--dom-state-edit-fields st)) :beg)))
                             (and (car (egaf--dom-state-edit-cols st))
                                  (marker-position
                                   (plist-get (car (egaf--dom-state-edit-cols st)) :beg))))))
              (goto-char first-pos)))
          (egaf-edit-mode 1)
          (add-hook 'after-change-functions #'egaf-dom--after-change nil t)
          (egaf-dom--sync-visuals app t)
          (message "In-GUI Edit Mode active — edit directly, C-/ undo, C-c C-c commit, C-c C-k cancel"))))
    buf))

(defun egaf-dom-toggle-edit ()
  "Toggle in-GUI live visual editing (`C-x C-q'; commits if already editing)."
  (interactive)
  (if (bound-and-true-p egaf-edit-mode)
      (egaf-dom-commit)
    (egaf-dom-edit)))

(defun egaf-dom-commit ()
  "Validate and commit live `C-x C-q' field & collection edits (`C-c C-c')."
  (interactive)
  (let* ((app (egaf-buffer-app))
         (st (and app (egaf-app-dom app)))
         (buf (and app (egaf-app-buffer app))))
    (unless (and app st (egaf--dom-state-editing st) (buffer-live-p buf))
      (user-error "Not in EGAF Edit Mode"))
    (with-current-buffer buf
      (let ((field-commits nil)
            (col-commits nil)
            (results nil))
        ;; 1. Collect & validate all field changes first
        (dolist (ef (egaf--dom-state-edit-fields st))
          (let* ((mb (marker-position (plist-get ef :beg)))
                 (me (marker-position (plist-get ef :end)))
                 (cur (and mb me (replace-regexp-in-string
                                  "[\r\n]+" " "
                                  (buffer-substring-no-properties mb me))))
                 (orig (plist-get ef :orig))
                 (desc (plist-get ef :desc))
                 (cb (plist-get desc :on-commit)))
            (when (and cur (not (equal cur orig)) (functionp cb))
              (push (list :field (plist-get ef :id)
                          :old orig :new cur :cb cb)
                    field-commits))))
        ;; 2. Collect & validate all collection changes before mutating state
        (dolist (ec (egaf--dom-state-edit-cols st))
          (let* ((mb (marker-position (plist-get ec :beg)))
                 (me (marker-position (plist-get ec :end)))
                 (desc (plist-get ec :desc))
                 (diff (egaf--dom-diff-collection-region
                        mb me
                        (plist-get ec :orig-map)
                        (plist-get ec :line-map)
                        (plist-get ec :order)
                        desc)))
            (when (plist-get diff :changed)
              (egaf--dom-validate-collection-permissions desc diff)
              (push (cons desc diff) col-commits))))
        ;; 3. Exit edit mode, clear drafts & apply `:on-commit' atomically in ONE batch!
        (egaf--dom-teardown-edit-markers st buf)
        (setf (egaf--dom-state-content-sig st) nil)
        (let ((inhibit-read-only t)
              (inhibit-modification-hooks t))
          (remove-list-of-text-properties
           (point-min) (point-max) '(read-only front-sticky rear-nonsticky)))
        (let ((rollback-fn (lambda () (when (egaf-live-p app) (egaf-refresh app)))))
          (egaf-batch
            (setf (egaf-value (egaf--dom-state-draft-fields-ref st)) nil
                  (egaf-value (egaf--dom-state-draft-items-ref st)) nil)
            (dolist (fc (nreverse field-commits))
              (let ((egaf--current-app app))
                (funcall (plist-get fc :cb) (plist-get fc :new) rollback-fn))
              (push (list :kind 'field
                          :field (plist-get fc :field)
                          :value (plist-get fc :new))
                    results))
            (dolist (cc (nreverse col-commits))
              (let* ((desc (car cc))
                     (diff (cdr cc))
                     (cb (plist-get desc :on-commit)))
                (when (functionp cb)
                  (let ((egaf--current-app app))
                    (funcall cb diff rollback-fn)))
                (push diff results)))))
        (setf (egaf--dom-state-content-sig st) nil)
        (egaf--flush-app app)
        (egaf--dom-project app)
        (when results
          (run-hook-with-args 'egaf-dom-commit-hook app (nreverse results)))
        (message "Committed %d change%s"
                 (length results) (if (= (length results) 1) "" "s"))
        results))))

(defun egaf-dom-abort ()
  "Discard live `C-x C-q' drafts and restore original GPU state (`C-c C-k')."
  (interactive)
  (let* ((app (egaf-buffer-app))
         (st (and app (egaf-app-dom app)))
         (buf (and app (egaf-app-buffer app))))
    (when (and app st (egaf--dom-state-editing st) (buffer-live-p buf))
      (egaf--dom-teardown-edit-markers st buf)
      (setf (egaf--dom-state-content-sig st) nil)
      (egaf-batch
        (setf (egaf-value (egaf--dom-state-draft-fields-ref st)) nil
              (egaf-value (egaf--dom-state-draft-items-ref st)) nil))
      (setf (egaf--dom-state-content-sig st) nil)
      (egaf--flush-app app)
      (egaf--dom-project app)
      (message "Edit cancelled"))))

;;;; Programmatic Pure-Elisp Buffer Edit & Cross-View Yank

(defun egaf-dom-apply-edit (app-or-name edit-fn &optional collection)
  "Apply pure Emacs text transformation EDIT-FN to APP-OR-NAME (or COLLECTION).
When COLLECTION symbol is supplied, transforms COLLECTION's items inside an
isolated work buffer (supporting both foreground tables and background
`egaf-dom-node' collections such as `queue' or `my-playlists') and reconciles
the resulting diff via `:on-commit'.  When COLLECTION is nil, runs EDIT-FN in
live `egaf-dom-edit' on APP-OR-NAME's Spatial Buffer and commits."
  (let* ((buf (egaf-dom-ensure-synced app-or-name))
         (app (and buf (egaf-buffer-app buf)))
         (st (and app (egaf-app-dom app))))
    (unless (and app st (buffer-live-p buf))
      (user-error "Cannot resolve live EGAF application `%S'" app-or-name))
    (if (null collection)
        (with-current-buffer buf
          (egaf-dom-edit app)
          (condition-case err
              (progn
                (save-excursion
                  (goto-char (point-min))
                  (funcall edit-fn))
                (egaf-dom-commit))
            (error
             (ignore-errors (egaf-dom-abort))
             (signal (car err) (cdr err)))))
      (let ((desc (gethash collection (egaf--dom-state-collections st))))
        (unless desc
          (user-error "Unknown collection `%s' on `%s'"
                      collection (egaf-app-name app)))
        (unless (plist-get desc :editable)
          (user-error "Collection `%s' is read-only" collection))
        (pcase-let* ((`(,orig-map ,line-map ,orig-order)
                      (egaf--dom-build-orig-maps desc))
                     (ivec (plist-get desc :item-vec))
                     (get-id (plist-get desc :eff-get-id))
                     (fmt-fn (plist-get desc :eff-format))
                     (diff
                      (with-temp-buffer
                        (dotimes (i (length ivec))
                          (let* ((obj (aref ivec i))
                                 (rid (funcall get-id obj i))
                                 (lstr (or (funcall fmt-fn obj i) ""))
                                 (bol (point)))
                            (insert lstr)
                            (add-text-properties bol (point)
                                                 (list 'egaf-collection collection
                                                       'egaf-item-id rid
                                                       'egaf-item-index i
                                                       'egaf-object obj))
                            (insert "\n")))
                        (goto-char (point-min))
                        (funcall edit-fn)
                        (egaf--dom-diff-collection-region
                         (point-min) (point-max)
                         orig-map line-map orig-order desc))))
          (when (plist-get diff :changed)
            (egaf--dom-validate-collection-permissions desc diff)
            (when-let* ((cb (plist-get desc :on-commit)))
              (let ((egaf--current-app app)
                    (rb (lambda () (when (egaf-live-p app) (egaf-refresh app)))))
                (funcall cb diff rb)))
            (setf (egaf--dom-state-content-sig st) nil)
            (egaf--flush-app app)
            (egaf--dom-project app)
            (run-hook-with-args 'egaf-dom-commit-hook app (list diff)))
          diff)))))

(defun egaf-dom-yank (&optional collection)
  "Yank killed domain object(s) or text lines into COLLECTION (`C-y').
Inside `egaf-edit-mode', delegates directly to Emacs's native `yank' so the
60 FPS GPU view updates live; in read-only mode, appends yanked items into
COLLECTION (defaulting to collection at `(point)' or the editable list)."
  (interactive)
  (if (bound-and-true-p egaf-edit-mode)
      (call-interactively #'yank)
    (let* ((app (egaf-buffer-app))
           ( _ (and app (egaf-dom-ensure-synced app)))
           (st (and app (egaf-app-dom app))))
      (unless (and app st)
        (user-error "Current buffer does not host a live EGAF application"))
      (let* ((target-col
              (or collection
                  (let ((c (egaf-dom-collection-at)))
                    (and c (plist-get (gethash c (egaf--dom-state-collections st))
                                      :editable)
                         c))
                  (let ((found nil))
                    (maphash (lambda (cid desc)
                               (when (and (null found)
                                          (plist-get desc :editable)
                                          (not (plist-get desc :zero-layout)))
                                 (setq found cid)))
                             (egaf--dom-state-collections st))
                    found)
                  (let ((found nil))
                    (maphash (lambda (cid desc)
                               (when (and (null found) (plist-get desc :editable))
                                 (setq found cid)))
                             (egaf--dom-state-collections st))
                    found)))
             (killed (current-kill 0 t)))
        (unless target-col
          (user-error "No editable collection available for yank"))
        (unless (and (stringp killed) (not (string-empty-p (string-trim killed))))
          (user-error "Kill ring is empty"))
        (egaf-dom-apply-edit
         app
         (lambda ()
           (goto-char (point-max))
           (unless (or (bobp) (eq (char-before) ?\n))
             (insert "\n"))
           (dolist (ln (split-string killed "\n" t))
             (if (get-text-property 0 'egaf-object ln)
                 ;; Strip `egaf-item-id' from foreign collection so reconciler
                 ;; classifies cross-view yank as `:inserted-object'!
                 (let ((cp (copy-sequence ln)))
                   (remove-list-of-text-properties 0 (length cp) '(egaf-item-id) cp)
                   (insert cp "\n"))
               (let ((tr (string-trim ln)))
                 (unless (string-empty-p tr)
                   (insert (if (string-prefix-p "+ " tr) tr (concat "+ " tr))
                           "\n"))))))
         target-col)))))

;;;; Explicit Opt-In Spatial DOM Text Buffer View (`egaf-dom-toggle-view')

(defun egaf--dom-set-canvases-visible (app visible-p)
  "Set native GPU canvas visibility on APP and all split-window peers."
  (when (egaf-app-p app)
    (let ((vis (not (null visible-p))))
      (when-let* ((cv (egaf-app-canvas app)))
        (when (egfx-live-p cv)
          (ignore-errors (egfx-configure cv :visible vis))))
      (dolist (peer (egaf-app-peers app))
        (when-let* ((pcv (egaf--peer-view-canvas peer)))
          (when (egfx-live-p pcv)
            (ignore-errors (egfx-configure pcv :visible vis))))))))

(define-minor-mode egaf-dom-view-mode
  "Explicitly view the underlying Spatial DOM text buffer instead of the GPU UI.
Spatial DOM text stays 100% invisible behind the GPU canvas by default and is
only exposed when the user explicitly toggles this mode via
`egaf-dom-toggle-view' (`ESC' or `q' returns to the GPU GUI)."
  :lighter " EGAF-DOM"
  :interactive nil
  (let ((app (egaf-buffer-app)))
    (if egaf-dom-view-mode
        (if (not (and app (egaf-live-p app) (not (egaf-app-inline app))))
            (setq-local egaf-dom-view-mode nil)
          (egaf-dom-ensure-synced app)
          (when-let* ((bg (plist-get (egaf-app-style app) :bg)))
            (egaf--sync-buffer-bg app bg))
          (egaf--dom-set-canvases-visible app nil))
      (when (and app (not (egaf-app-inline app)))
        (when-let* ((bg (plist-get (egaf-app-style app) :bg)))
          (egaf--sync-buffer-bg app bg))
        (when (egaf-live-p app)
          (egaf--dom-set-canvases-visible app t)
          (egaf-refresh app))))))

(defun egaf-dom-toggle-view (&optional app-or-name)
  "Explicitly toggle between the 60 FPS GPU GUI and underlying DOM text buffer."
  (interactive)
  (let* ((app (if app-or-name
                  (egaf-app-find app-or-name)
                (egaf-buffer-app)))
         (buf (and app (egaf-app-buffer app))))
    (unless (and app (egaf-live-p app) (buffer-live-p buf)
                 (not (egaf-app-inline app)))
      (user-error "No live window-hosted EGAF application in current buffer"))
    (with-current-buffer buf
      (egaf-dom-view-mode (if egaf-dom-view-mode -1 1))
      (when (called-interactively-p 'interactive)
        (message (if egaf-dom-view-mode
                     "EGAF DOM text view active — press q / ESC or M-x egaf-dom-toggle-view to return to GUI"
                   "Returned to EGAF GPU GUI view")))
      egaf-dom-view-mode)))

(provide 'egaf-dom)
;;; egaf-dom.el ends here
