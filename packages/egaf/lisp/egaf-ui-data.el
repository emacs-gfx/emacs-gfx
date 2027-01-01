;;; egaf-ui-data.el --- Virtualized lists, tables, KV telemetry & GPU charts (`egaf-ui-*') -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; High-density data display and manipulation components for EGAF (`egaf-ui-*'):
;; - `egaf-ui-table': sticky-header keyboard-navigable table.
;; - `egaf-ui-virtual-list': elastic 10,000+ row virtual list with Text-DOM sync.
;; - `egaf-ui-reorder-list': mouse-draggable reorderable list with drop line.
;; - `egaf-ui-kv-list': aligned key-value telemetry rows.
;; - `egaf-ui-data-table': sortable, filterable, column-resizable, tree-capable
;;   virtualized desktop data table with multi-select batch actions.
;; - `egaf-ui-chart': component-isolated pixel-exact time-series & sparkline chart.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'egaf-signal)
(require 'egaf-style)
(require 'egaf-node)
(require 'egaf-component)
(require 'egaf-runtime)
(require 'egaf-ui-controls)

(declare-function egaf-dom-draft-items "egaf-dom" (app collection fallback-items))
(declare-function egaf-dom-has-action-at-point-p "egaf-dom" ())
(declare-function egaf-dom-point-on-other-action-p "egaf-dom" (collection-or-scroll-id))
(declare-function egaf-dom-should-delegate-motion-p "egaf-dom" (collection-id step cur-idx nrows))
(declare-function egaf-dom-step-line "egaf-dom" (delta))
(declare-function egaf-dom-activate-at-point "egaf-dom" ())

;;;; Sticky Table, Virtual List, Reorder List & KV Telemetry

(egaf-defcomponent egaf-ui-table (&key columns rows (height 300.0)
                                       selected-model on-select
                                       (scroll-id 'egaf-tbl) key id style)
  "Sticky-header data table with track COLUMNS and focus-scoped `j'/`k' keymap."
  (let* ((st (egaf-ui--st style))
         (local-sel (egaf-use-signal :sel 0))
         (sel-sig (if (and selected-model (egaf-signal-p selected-model))
                      selected-model
                    local-sel))
         (nrows (length rows))
         (sel (if (> nrows 0)
                  (min (1- nrows) (max 0 (or (egaf-sig-get sel-sig) 0)))
                0))
         (tracks (mapcar (lambda (c) (or (plist-get c :width) '(:fr 1))) columns))
         (move-sel (lambda (delta)
                     (when (> nrows 0)
                       (let ((nxt (min (1- nrows) (max 0 (+ (or (egaf-sig-peek sel-sig) 0) delta)))))
                         (egaf-sig-set sel-sig nxt)))))
         (activate-sel (lambda ()
                         (when (and (> nrows 0) (functionp on-select))
                           (funcall on-select (nth sel rows) sel))))
         (km (let ((m (make-sparse-keymap)))
               (define-key m (kbd "j")      (lambda () (interactive) (funcall move-sel 1)))
               (define-key m (kbd "<down>") (lambda () (interactive) (funcall move-sel 1)))
               (define-key m (kbd "k")      (lambda () (interactive) (funcall move-sel -1)))
               (define-key m (kbd "<up>")   (lambda () (interactive) (funcall move-sel -1)))
               (define-key m (kbd "RET")    (lambda () (interactive) (funcall activate-sel)))
               m))
         (dark-p (egaf-ui--tok st :dark))
         (sel-bg (if dark-p
                     (egaf-color-alpha "#ffffff" 0.075)
                   (egaf-color-alpha "#0f172a" 0.055)))
         (rad (float (or (egaf-ui--tok st :radius-card) 8.0)))
         (bw (float (or (egaf-ui--tok st :border-width) 1.0))))
    (egaf-scroll
     :key (or key id scroll-id) :id (or id 'egaf-table) :scroll-id scroll-id
     :width 'fill :height height :clip t
     :bg (egaf-ui--tok st :surface)
     :border (list bw (egaf-ui--tok st :border)) :radius rad
     :focusable t :keymap km
     (egaf-grid
      :key 'hdr :position 'sticky :top 0.0 :z 25
      :cols tracks :gap 10.0 :width 'fill :padding '(9 14)
      :bg (egaf-ui--tok st :surface)
      :border-bottom (list 1.0 (egaf-ui--tok st :border-subtle))
      (mapcar (lambda (col)
                (egaf-text (or (plist-get col :title) "")
                           :size 10.5 :weight 'bold
                           :align (or (plist-get col :align) 'left)
                           :color (egaf-ui--tok st :text-muted)))
              columns))
     (cl-loop
      for ridx from 0
      for row in rows
      for is-sel = (= ridx sel)
      collect
      (let ((idx ridx)
            (r-item row))
        (egaf-grid
         :key (format "row-%d" ridx)
         :cols tracks :gap 10.0 :width 'fill :padding '(8 14)
         :bg (if is-sel sel-bg
               (if (= (mod ridx 2) 1) (egaf-ui--tok st :bg-subtle) (egaf-ui--tok st :surface)))
         :border-bottom (list 1.0 (egaf-ui--tok st :border-subtle))
         :cursor 'hand
         :hover (unless is-sel (list :bg (egaf-ui--tok st :surface-hover)))
         :on-click (lambda (_ev)
                     (egaf-sig-set sel-sig idx)
                     (when (functionp on-select) (funcall on-select r-item idx)))
         (mapcar (lambda (col)
                   (let* ((ck (plist-get col :key))
                          (val (plist-get row ck))
                          (mono (plist-get col :mono)))
                     (egaf-text (if (stringp val) val (format "%s" (or val "")))
                                :size 12.0
                                :font (when mono (egaf-ui--tok st :font-mono))
                                :weight (if is-sel 'bold 'normal)
                                :align (or (plist-get col :align) 'left)
                                :color (if is-sel (egaf-ui--tok st :text)
                                         (egaf-ui--tok st :text-secondary)))))
                 columns)))))))

(cl-defun egaf-ui-virtual-list (app items &key (item-height 36.0)
                                    height (flex 1.0) (scroll-id 'vlist)
                                    (overscan 5) empty-node render-item
                                    dom-collection dom-title dom-id dom-format-item
                                    dom-editable on-select on-activate on-dom-commit
                                    key id style)
  "Create a layout-time elastic virtual list efficiently handling 10,000+ ITEMS."
  (let* ((eff-app (or app (egaf-use-app)))
         (st (egaf-ui--st style))
         (rad (float (or (egaf-ui--tok st :radius-card) 10.0)))
         (bw (float (or (egaf-ui--tok st :card-border-width) 1.0)))
         (col-id (or dom-collection id key scroll-id 'vlist))
         (get-id (lambda (it idx)
                   (cond ((functionp dom-id) (funcall dom-id it))
                         ((and dom-id (keywordp dom-id)) (or (plist-get it dom-id) idx))
                         ((and (listp it) (plist-get it :id)) (plist-get it :id))
                         (t idx))))
         (vis-items
          (if (and eff-app (fboundp 'egaf-dom-draft-items))
              (egaf-dom-draft-items eff-app col-id items)
            items))
         (dom-desc
          (list :role 'collection
                :collection col-id
                :title (or dom-title (format "%s" (or dom-collection id scroll-id)))
                :items items
                :get-id get-id
                :format-item dom-format-item
                :scroll-id scroll-id
                :item-height (float item-height)
                :editable dom-editable
                :on-select on-select
                :on-activate on-activate
                :on-commit on-dom-commit))
         (wrapped-render
          (when (functionp render-item)
            (lambda (it idx)
              (let ((node (funcall render-item it idx)))
                (when (and (egaf-node-p node)
                           (not (plist-get (egaf-node-props node) :dom-item)))
                  (setf (egaf-node-props node)
                        (plist-put (copy-sequence (egaf-node-props node))
                                   :dom-item
                                   (list :collection col-id
                                         :item-id (funcall get-id it idx)
                                         :index idx
                                         :object it
                                         :on-activate on-activate))))
                node)))))
    (egaf-scroll
     :key (or key scroll-id) :id id :scroll-id scroll-id
     :dom dom-desc
     :width 'fill
     :height (or height 'fill)
     :flex (if (numberp height) nil flex)
     :padding '(4 1) :show-scrollbar t
     :bg (egaf-ui--tok st :surface)
     :border (egaf-ui--tok st :border) :border-width bw :radius rad
     :virtual-items vis-items
     :item-height (float item-height)
     :overscan overscan
     :empty-node empty-node
     :render-item wrapped-render)))

(egaf-defcomponent egaf-ui-reorder-list (&key items (item-height 48.0) (gap 2.0)
                                              (live-preview t) locked-p
                                              render-item on-reorder
                                              dom-collection dom-title dom-id
                                              dom-format-item dom-editable
                                              dom-selected-id dom-scroll-id
                                              on-activate on-dom-commit
                                              key id style)
  "Mouse-draggable reorderable vertical list with live slot permutation."
  (let* ((app (egaf-use-app))
         (st (egaf-ui--st style))
         (col-id (or dom-collection id key 'reorder-list))
         (drag-sig (egaf-use-signal :drag nil))
         (drag (egaf-sig-get drag-sig))
         (from-idx (and (consp drag) (nth 0 drag)))
         (to-idx (and (consp drag) (nth 1 drag)))
         (row-h (float (max 16.0 item-height)))
         (step-h (+ row-h (float gap)))
         (accent (egaf-ui--tok st :accent))
         (get-id (lambda (it idx)
                   (cond ((functionp dom-id) (funcall dom-id it))
                         ((and dom-id (keywordp dom-id)) (or (plist-get it dom-id) idx))
                         ((and (listp it) (plist-get it :id)) (plist-get it :id))
                         (t idx))))
         (vis-items
          (if (and app (fboundp 'egaf-dom-draft-items))
              (egaf-dom-draft-items app col-id items)
            items))
         (n (length vis-items))
         (item-vec (vconcat vis-items))
         (locked-vec
          (let ((v (make-vector n nil)))
            (when (functionp locked-p)
              (dotimes (k n)
                (aset v k (not (null (funcall locked-p (aref item-vec k) k))))))
            v))
         (clamp-tgt
          (lambda (orig-i raw-tgt)
            (let ((clamped (max 0 (min (max 0 (1- n)) raw-tgt))))
              (if (or (<= n 1) (not (aref locked-vec clamped)))
                  clamped
                ;; Step back toward `orig-i' until hitting an unlocked slot.
                (let ((step (if (>= clamped orig-i) -1 1))
                      (cur clamped))
                  (while (and (/= cur orig-i)
                              (>= cur 0) (< cur n)
                              (aref locked-vec cur))
                    (setq cur (+ cur step)))
                  (if (and (>= cur 0) (< cur n) (not (aref locked-vec cur)))
                      cur
                    orig-i))))))
         (order-vec
          (let ((base (number-sequence 0 (max -1 (1- n)))))
            (if (and live-preview
                     (integerp from-idx) (integerp to-idx)
                     (>= from-idx 0) (< from-idx n)
                     (>= to-idx 0) (< to-idx n)
                     (/= from-idx to-idx)
                     (not (aref locked-vec from-idx)))
                (let* ((unlocked-pos nil)
                       (unlocked-vals nil)
                       (out (vconcat base)))
                  (dotimes (k n)
                    (unless (aref locked-vec k)
                      (push k unlocked-pos)
                      (push k unlocked-vals)))
                  (setq unlocked-pos (nreverse unlocked-pos)
                        unlocked-vals (nreverse unlocked-vals))
                  (let* ((u-from (cl-position from-idx unlocked-vals))
                         (u-to (cl-position to-idx unlocked-vals)))
                    (when (and u-from u-to (/= u-from u-to))
                      (let* ((without (append (seq-take unlocked-vals u-from)
                                              (nthcdr (1+ u-from) unlocked-vals)))
                             (permuted (append (seq-take without u-to)
                                               (list from-idx)
                                               (nthcdr u-to without))))
                        (cl-loop for pos in unlocked-pos
                                 for val in permuted
                                 do (aset out pos val)))))
                  out)
              (vconcat base)))))
    (egaf-vstack
     :key (or key id 'egaf-reorder-list) :id id
     :width 'fill :gap (float gap)
     :dom (list :role 'collection
                :collection col-id
                :title (or dom-title
                           (and dom-collection (symbol-name dom-collection))
                           "Reorder List")
                :items items
                :get-id get-id
                :format-item dom-format-item
                :selected-id dom-selected-id
                :scroll-id dom-scroll-id
                :item-height step-h
                :editable dom-editable
                :on-activate on-activate
                :on-commit on-dom-commit)
     (let ((rows-acc nil))
       (dotimes (disp-k n)
         (let* ((disp-idx disp-k)
                (orig-i (aref order-vec disp-idx))
                (item (aref item-vec orig-i))
                (is-locked (aref locked-vec orig-i))
                (rid (funcall get-id item orig-i))
                (is-src (and (integerp from-idx) (= orig-i from-idx)))
                (drop-above (and (not live-preview) from-idx to-idx (/= from-idx to-idx)
                                 (= orig-i to-idx) (< to-idx from-idx)))
                (drop-below (and (not live-preview) from-idx to-idx (/= from-idx to-idx)
                                 (= orig-i to-idx) (> to-idx from-idx))))
           (push
            (egaf-box
             :key (format "ro-item-%s" rid)
             :id (when (symbolp id) (intern (format "%s-row-%d" id disp-idx)))
             :dom-item (list :collection col-id
                             :item-id rid
                             :index disp-idx
                             :object item
                             :on-activate on-activate)
             :width 'fill :height row-h
             :z (when (and live-preview is-src) 12)
             :radius (when (and live-preview is-src) 5.0)
             :opacity (cond ((and (not live-preview) is-src) 0.52)
                            (is-src 0.97)
                            (t 1.0))
             :border (when (and live-preview is-src) (list 1.5 accent))
             :border-top (when drop-above (list 2.0 accent))
             :border-bottom (when drop-below (list 2.0 accent))
             :cursor (cond (is-locked 'default)
                           (is-src 'grabbing)
                           (t 'hand))
             :on-drag
             (unless is-locked
               (lambda (ev)
                 (pcase (plist-get ev :phase)
                   ('start
                    (egaf-sig-set drag-sig (list orig-i orig-i)))
                   ('move
                    (let* ((dy (float (or (plist-get ev :dy) 0.0)))
                           (tgt (funcall clamp-tgt orig-i (+ orig-i (round (/ dy step-h)))))
                           (cur (egaf-sig-peek drag-sig)))
                      (unless (and (consp cur) (= (nth 0 cur) orig-i) (= (nth 1 cur) tgt))
                        (egaf-sig-set drag-sig (list orig-i tgt)))))
                   ('end
                    (let* ((dy (float (or (plist-get ev :dy) 0.0)))
                           (tgt (funcall clamp-tgt orig-i (+ orig-i (round (/ dy step-h))))))
                      (egaf-sig-set drag-sig nil)
                      (when (and (/= tgt orig-i) (functionp on-reorder))
                        (funcall on-reorder orig-i tgt)))))))
             (when (functionp render-item)
               (funcall render-item item disp-idx is-src)))
            rows-acc)))
       (nreverse rows-acc)))))

(cl-defun egaf-ui-kv-list (pairs &key (row-height 24.0) (font-size 12.0)
                                 (tabular t) mono key id style)
  "Render aligned `((LABEL VALUE &optional COLOR) ...)' key-value rows."
  (let* ((st (egaf-ui--st style))
         (val-font (cond (mono (egaf-ui--tok st :font-mono))
                         (tabular (egaf-ui--num-font st))
                         (t nil))))
    (egaf-vstack
     :key key :id id :width 'fill :gap 1.0
     :dom (list :role 'kv
                :pairs (cl-loop for p in pairs
                                when p collect
                                (cons (nth 0 p)
                                      (if (consp (cdr p)) (nth 1 p) (cdr p)))))
     (cl-loop for idx from 0
              for p in pairs
              when p collect
              (let ((lbl (nth 0 p))
                    (val (if (consp (cdr p)) (nth 1 p) (cdr p)))
                    (col (and (consp (cdr p)) (nth 2 p))))
                (egaf-hstack
                 :key (format "kv-%d" idx) :width 'fill :height row-height
                 :align 'center :justify 'between :gap 10.0
                 (egaf-text (format "%s" (or lbl ""))
                            :size font-size :color (egaf-ui--tok st :text-muted)
                            :ellipsis t)
                 (egaf-text (format "%s" (or val "—"))
                            :size font-size
                            :font val-font
                            :weight 'medium
                            :color (or col (egaf-ui--tok st :text))
                            :align 'right :ellipsis t)))))))

;;;; Production Virtualized Sortable/Resizable/Tree Data Table (`egaf-ui-data-table')

(defun egaf-ui--dt-row-get (row col-key)
  "Read COL-KEY from ROW (plist, alist, or vector)."
  (cond
   ((functionp col-key) (funcall col-key row))
   ((and (consp row) (keywordp (car row))) (plist-get row col-key))
   ((consp row) (cdr (assq col-key row)))
   (t nil)))

(defun egaf-ui--dt-empty-val-p (v)
  "Return non-nil when cell value V represents missing/null data."
  (or (null v)
      (and (floatp v) (isnan v))
      (and (stringp v)
           (let ((s (string-trim v)))
             (or (string-empty-p s)
                 (equal s "-")
                 (equal s "--")
                 (equal s "—"))))))

(defun egaf-ui--dt-num-val (v)
  "Extract numeric value from V when V is a number or numeric/percent string."
  (cond
   ((numberp v) (if (and (floatp v) (isnan v)) nil v))
   ((stringp v)
    (let ((s (replace-regexp-in-string "," "" (string-trim v))))
      (when (string-match
             "\\`[+-]?\\(?:[0-9]+\\(?:\\.[0-9]*\\)?\\|\\.[0-9]+\\)%?\\'" s)
        (string-to-number s))))
   (t nil)))

(defun egaf-ui--dt-compare-dir (a b asc-p)
  "Strict weak ordering for cell values A and B under ASC-P.
Missing/nil values always sink to the bottom in both ascending and descending
modes, and numeric values (including formatted strings) sort numerically."
  (let ((ea (egaf-ui--dt-empty-val-p a))
        (eb (egaf-ui--dt-empty-val-p b)))
    (cond
     ((and ea eb) nil)
     (ea nil)
     (eb t)
     (t
      (let ((na (egaf-ui--dt-num-val a))
            (nb (egaf-ui--dt-num-val b)))
        (cond
         ((and (numberp na) (numberp nb))
          (if asc-p (< na nb) (> na nb)))
         ((numberp na) t)
         ((numberp nb) nil)
         (t
          (let ((sa (downcase (if (stringp a) a (format "%s" a))))
                (sb (downcase (if (stringp b) b (format "%s" b)))))
            (if asc-p
                (string-lessp sa sb)
              (string-lessp sb sa))))))))))

(defun egaf-ui--dt-compare (a b)
  "Compare table cell values A and B ascending (sinking nil/empty values)."
  (egaf-ui--dt-compare-dir a b t))

(defun egaf-ui--dt-row-matches-p (row needle keys)
  "Return non-nil when ROW matches case-folded substring NEEDLE across KEYS."
  (cl-some (lambda (k)
             (when-let* ((v (egaf-ui--dt-row-get row k)))
               (string-match-p
                needle
                (downcase (if (stringp v) v (format "%s" v))))))
           keys))

(defun egaf-ui--dt-build-tree (rows get-id parent-key collapsed-list)
  "Arrange ROWS into a flattened depth-annotated parent-child tree."
  (let ((by-id (make-hash-table :test #'equal))
        (kids-ht (make-hash-table :test #'equal))
        (visited (make-hash-table :test #'equal))
        (roots nil)
        (out nil)
        (idx 0))
    (dolist (r rows)
      (puthash (funcall get-id r idx) r by-id)
      (setq idx (1+ idx)))
    (setq idx 0)
    (dolist (r rows)
      (let* ((rid (funcall get-id r idx))
             (pid (egaf-ui--dt-row-get r parent-key)))
        (setq idx (1+ idx))
        (if (and pid (not (equal pid 0)) (not (equal pid rid)) (gethash pid by-id))
            (puthash pid (append (gethash pid kids-ht) (list r)) kids-ht)
          (push r roots))))
    (setq roots (nreverse roots))
    (cl-labels
        ((dfs (r depth)
           (let ((rid (funcall get-id r 0)))
             (unless (gethash rid visited)
               (puthash rid t visited)
               (let* ((kids (gethash rid kids-ht))
                      (collapsed (and collapsed-list (member rid collapsed-list) t)))
                 (push (append (list :depth depth
                                     :has-children (and kids t)
                                     :collapsed collapsed)
                               r)
                       out)
                 (when (and kids (not collapsed))
                   (dolist (k kids)
                     (dfs k (1+ depth)))))))))
      (dolist (r roots)
        (dfs r 0)))
    (nreverse out)))

(egaf-defcomponent egaf-ui-data-table (&key columns rows
                                            (row-id :id)
                                            selected-id bind (auto-select t)
                                            multi-select selected-ids
                                            on-selection-change batch-actions
                                            (key-nav t)
                                            filter filter-keys where pinned-p
                                            tree-parent
                                            sort-by (sort-asc nil)
                                            on-sort on-select on-activate
                                            on-row-hover
                                            on-context-menu on-toggle-expand
                                            on-scroll on-reach-end
                                            (row-height 28.0) (header-height 28.0)
                                            height (flex 1.0)
                                            bg header-bg row-bg (row-radius 0.0)
                                            (zebra t) (resizable t)
                                            empty-title empty-subtitle
                                            (scroll-id 'egaf-dt-scroll)
                                            (scroll-wrap 'inherit)
                                            dom-collection dom-title dom-editable
                                            dom-format-row on-dom-commit
                                            key id style)
  "Production virtualized, sortable, column-resizable, tree-capable data table."
  (let* ((app (egaf-use-app))
         (st (egaf-ui--st style))
         (eff-wrap (if (eq scroll-wrap 'inherit)
                       (or (egaf-use-context :scroll-wrap nil)
                           (and (egaf-app-p app) (egaf-get app :scroll-wrap nil)))
                     scroll-wrap))
         (vw (car (egaf-use-viewport)))
         (num-fnt (egaf-ui--num-font st))
         (col-id (or dom-collection id key scroll-id 'table))
         (vis-columns
          (or (cl-remove-if
               (lambda (c)
                 (let ((hb (plist-get c :hide-below)))
                   (and (numberp hb) (< vw (float hb)))))
               columns)
              (list (car columns))))
         (eff-bind (egaf-ui--resolve-bind bind))
         (local-sel (egaf-use-signal :sel nil))
         (local-multi (egaf-use-signal :multi-ids nil))
         (multi-anchor (egaf-use-memo :multi-anchor nil (lambda () (list nil))))
         (local-sort (egaf-use-signal :sort nil))
         (collapsed-sig (egaf-use-signal :collapsed nil))
         (col-widths-sig (egaf-use-signal :col-widths nil))
         (drag-base-cell (egaf-use-memo :drag-base nil (lambda () (list 0.0))))
         (col-overrides (egaf-sig-get col-widths-sig))
         (controlled-multi (functionp on-selection-change))
         (eff-multi-ids (when multi-select
                          (if controlled-multi selected-ids
                            (egaf-sig-get local-multi))))
         (controlled-sort (functionp on-sort))
         (ls (egaf-sig-get local-sort))
         (ls-valid (and (consp ls)
                        (equal (nth 0 ls) sort-by)
                        (equal (nth 1 ls) sort-asc)))
         (eff-sort-by (cond (controlled-sort sort-by)
                            (ls-valid (nth 2 ls))
                            (t sort-by)))
         (eff-sort-asc (cond (controlled-sort sort-asc)
                             (ls-valid (nth 3 ls))
                             (t sort-asc)))
         (filter-raw (cond
                      ((or (egaf-signal-p filter) (keywordp filter))
                       (egaf-ui--bind-read filter ""))
                      (t filter)))
         (filter-q (if (stringp filter-raw)
                       (downcase (string-trim filter-raw))
                     ""))
         (f-keys (or filter-keys
                     (delq nil (mapcar (lambda (c) (plist-get c :key)) columns))))
         (get-id (lambda (r idx)
                   (cond ((functionp row-id) (funcall row-id r))
                         ((keywordp row-id) (or (plist-get r row-id) idx))
                         (t idx))))
         (has-tree-col (cl-some (lambda (c) (plist-get c :tree)) vis-columns))
         (collapsed-ids (egaf-sig-get collapsed-sig))
         (toggle-expand-fn
          (cond
           ((functionp on-toggle-expand) on-toggle-expand)
           ((and tree-parent has-tree-col)
            (lambda (_row rid)
              (let ((cur (egaf-sig-peek collapsed-sig)))
                (egaf-sig-set collapsed-sig
                              (if (member rid cur)
                                  (remove rid cur)
                                (cons rid cur))))))
           (t nil)))
         (compute-rows-fn
          (lambda (src-rows)
            (let* ((pred (cond ((functionp filter-raw) filter-raw)
                               ((functionp where) where)
                               (t nil)))
                   (needle (and (not (string-empty-p filter-q))
                                (regexp-quote filter-q)))
                   (step1
                    (if (and (null pred) (null needle))
                        src-rows
                      (cl-remove-if-not
                       (lambda (r)
                         (and (or (null pred) (funcall pred r))
                              (or (null needle)
                                  (egaf-ui--dt-row-matches-p r needle f-keys))))
                       src-rows)))
                   (sort-slice
                    (lambda (slice)
                      (if (or controlled-sort (null eff-sort-by) (null (cdr slice)))
                          slice
                        (let* ((col (cl-find eff-sort-by columns
                                             :key (lambda (c) (or (plist-get c :sort-key)
                                                                  (plist-get c :key)))))
                               (ck (or (plist-get col :sort-value)
                                       (plist-get col :key)
                                       eff-sort-by))
                               (pairs (mapcar (lambda (r)
                                                (cons (egaf-ui--dt-row-get r ck) r))
                                              slice))
                               (all-num (cl-every (lambda (p) (numberp (car p))) pairs))
                               (sorted
                                (if all-num
                                    (sort pairs
                                          (if eff-sort-asc
                                              (lambda (a b) (< (car a) (car b)))
                                            (lambda (a b) (> (car a) (car b)))))
                                  (sort pairs
                                        (lambda (a b)
                                          (egaf-ui--dt-compare-dir
                                           (car a) (car b) eff-sort-asc))))))
                          (mapcar #'cdr sorted)))))
                   (step2
                    (if (functionp pinned-p)
                        (let (top-rows rest-rows)
                          (dolist (r step1)
                            (if (funcall pinned-p r)
                                (push r top-rows)
                              (push r rest-rows)))
                          (append (nreverse top-rows)
                                  (funcall sort-slice (nreverse rest-rows))))
                      (funcall sort-slice step1)))
                   (step3
                    (if (and tree-parent has-tree-col (string-empty-p filter-q))
                        (egaf-ui--dt-build-tree step2 get-id tree-parent collapsed-ids)
                      step2)))
              step3)))
         (base-rows
          (egaf-use-memo
           :base-rows
           (list rows where filter-raw filter-q controlled-sort
                 eff-sort-by eff-sort-asc pinned-p tree-parent has-tree-col collapsed-ids)
           (lambda () (funcall compute-rows-fn rows))))
         (base-row-vec (egaf-use-memo :base-row-vec (list base-rows)
                                      (lambda () (vconcat base-rows))))
         (live-src-rows
          (if (and app (fboundp 'egaf-dom-draft-items))
              (egaf-dom-draft-items app col-id rows)
            rows))
         (row-vec
          (if (eq live-src-rows rows)
              base-row-vec
            (vconcat (funcall compute-rows-fn live-src-rows))))
         (nrows (length row-vec))
         (id-to-idx
          (egaf-use-memo
           :id-to-idx
           (list row-vec row-id)
           (lambda ()
             (when (> nrows 24)
               (let ((ht (make-hash-table :test #'equal :size nrows)))
                 (dotimes (i nrows)
                   (let ((rid (funcall get-id (aref row-vec i) i)))
                     (unless (gethash rid ht)
                       (puthash rid i ht))))
                 ht)))))
         (find-row-idx
          (lambda (cid)
            (when cid
              (if (hash-table-p id-to-idx)
                  (gethash cid id-to-idx)
                (cl-loop for i from 0 below nrows
                         when (equal (funcall get-id (aref row-vec i) i) cid)
                         return i)))))
         (cur-sel-id (cond (eff-bind
                            (let ((v (egaf-sig-get eff-bind)))
                              (unless (eq v 'egaf--missing) v)))
                           ((not (null selected-id)) selected-id)
                           (t (egaf-sig-get local-sel))))
         (sel-idx (or (funcall find-row-idx cur-sel-id)
                      (and auto-select (> nrows 0) 0)))
         (eff-sel-id (and sel-idx (< sel-idx nrows)
                          (funcall get-id (aref row-vec sel-idx) sel-idx)))
         (multi-ht (when (and multi-select (consp eff-multi-ids))
                     (let ((ht (make-hash-table :test #'equal)))
                       (dolist (mid eff-multi-ids) (puthash mid t ht))
                       ht)))
         (all-checked-p (and multi-select (> nrows 0) multi-ht
                             (= (cl-loop for i from 0 below nrows
                                         count (gethash (funcall get-id (aref row-vec i) i)
                                                        multi-ht))
                                nrows)))
         (commit-multi
          (lambda (next-ids)
            (unless controlled-multi
              (egaf-sig-set local-multi next-ids))
            (when (functionp on-selection-change)
              (let ((ht (make-hash-table :test #'equal))
                    (sel-rows nil))
                (dolist (mid next-ids) (puthash mid t ht))
                (dotimes (i nrows)
                  (let* ((r (aref row-vec i))
                         (rid (funcall get-id r i)))
                    (when (gethash rid ht)
                      (push r sel-rows))))
                (funcall on-selection-change next-ids (nreverse sel-rows))))))
         (toggle-all-multi
          (lambda (_ev)
            (if all-checked-p
                (funcall commit-multi nil)
              (let ((ids nil))
                (dotimes (i nrows)
                  (push (funcall get-id (aref row-vec i) i) ids))
                (funcall commit-multi (nreverse ids))))))
         (toggle-row-multi
          (lambda (rid ridx ev)
            (let* ((cur (if controlled-multi selected-ids (egaf-sig-peek local-multi)))
                   (shift-p (memq 'shift (plist-get ev :modifiers)))
                   (anc (car multi-anchor)))
              (if (and shift-p (integerp anc) (>= anc 0) (< anc nrows))
                  (let* ((lo (min anc ridx))
                         (hi (max anc ridx))
                         (next (copy-sequence cur)))
                    (cl-loop for i from lo to hi
                             for mid = (funcall get-id (aref row-vec i) i)
                             unless (member mid next)
                             do (push mid next))
                    (setcar multi-anchor ridx)
                    (funcall commit-multi (nreverse next)))
                (setcar multi-anchor ridx)
                (funcall commit-multi
                         (if (member rid cur)
                             (cl-remove rid cur :test #'equal)
                           (append cur (list rid))))))))
         (base-tracks
          (mapcar (lambda (c)
                    (let* ((ck (plist-get c :key))
                           (ov (plist-get col-overrides ck))
                           (w (or ov (plist-get c :width) '(:minmax 96.0 (:fr 1)))))
                      (if (equal w '(:fr 1))
                          (list :minmax (float (or (plist-get c :min-width) 96.0)) '(:fr 1))
                        w)))
                  vis-columns))
         (tracks (if multi-select (cons 32.0 base-tracks) base-tracks))
         (live-sel-idx
          (lambda ()
            (let ((cid (cond (eff-bind
                              (let ((v (egaf-sig-peek eff-bind)))
                                (unless (eq v 'egaf--missing) v)))
                             ((not (null selected-id)) selected-id)
                             (t (egaf-sig-peek local-sel)))))
              (or (funcall find-row-idx cid)
                  sel-idx))))
         (select-index
          (lambda (next-idx)
            (when (> nrows 0)
              (let* ((clamped (min (1- nrows) (max 0 next-idx)))
                     (r (aref row-vec clamped))
                     (rid (funcall get-id r clamped)))
                (egaf-sig-set local-sel rid)
                (egaf-ui--bind-write eff-bind nil rid)
                (when (functionp on-select)
                  (funcall on-select r rid clamped))
                (when (and app (egaf-live-p app))
                  (egaf-scroll-into-view app scroll-id clamped row-height))))))
         (step-index
          (lambda (delta)
            (let ((cur (funcall live-sel-idx)))
              (funcall select-index
                       (cond
                        ((and eff-wrap cur (> nrows 0) (= (abs delta) 1))
                         (mod (+ cur delta nrows) nrows))
                        (cur (+ cur delta))
                        ((>= delta 0) 0)
                        (t (max 0 (1- nrows))))))))
         (activate-cur
          (lambda ()
            (let ((cur (funcall live-sel-idx)))
              (when (and cur (>= cur 0) (< cur nrows))
                (let* ((r (aref row-vec cur))
                       (rid (funcall get-id r cur)))
                  (if (functionp on-activate)
                      (funcall on-activate r rid cur)
                    (when (functionp on-select)
                      (funcall on-select r rid cur))))))))
         (km (when key-nav
               (let ((m (make-sparse-keymap))
                     (dom-p (bound-and-true-p egaf-dom-enabled)))
                 (dolist (k (if dom-p '("j") '("j" "<down>" "C-n")))
                   (define-key
                    m (kbd k)
                    (lambda ()
                      (interactive)
                      (if (and (fboundp 'egaf-dom-should-delegate-motion-p)
                               (egaf-dom-should-delegate-motion-p
                                col-id 1 (funcall live-sel-idx) nrows)
                               (fboundp 'egaf-dom-step-line))
                          (egaf-dom-step-line 1)
                        (funcall step-index 1)))))
                 (dolist (k (if dom-p '("k") '("k" "<up>" "C-p")))
                   (define-key
                    m (kbd k)
                    (lambda ()
                      (interactive)
                      (if (and (fboundp 'egaf-dom-should-delegate-motion-p)
                               (egaf-dom-should-delegate-motion-p
                                col-id -1 (funcall live-sel-idx) nrows)
                               (fboundp 'egaf-dom-step-line))
                          (egaf-dom-step-line -1)
                        (funcall step-index -1)))))
                 (unless dom-p
                   (dolist (k '("<next>" "C-v"))
                     (define-key m (kbd k)
                                 (lambda () (interactive) (funcall step-index 10))))
                   (dolist (k '("<prior>" "M-v"))
                     (define-key m (kbd k)
                                 (lambda () (interactive) (funcall step-index -10)))))
                 (dolist (k (if dom-p '("g") '("g" "<home>")))
                   (define-key m (kbd k)
                               (lambda ()
                                 (interactive)
                                 (if mark-active
                                     (let ((was mark-active))
                                       (beginning-of-line)
                                       (setq deactivate-mark nil mark-active was))
                                   (funcall select-index 0)))))
                 (dolist (k (if dom-p '("G") '("G" "<end>")))
                   (define-key m (kbd k)
                               (lambda ()
                                 (interactive)
                                 (if mark-active
                                     (let ((was mark-active))
                                       (end-of-line)
                                       (setq deactivate-mark nil mark-active was))
                                   (funcall select-index (max 0 (1- nrows)))))))
                 (when (functionp toggle-expand-fn)
                   (define-key m (kbd "SPC")
                               (lambda () (interactive)
                                 (let ((cur (funcall live-sel-idx)))
                                   (when (and cur (>= cur 0) (< cur nrows))
                                     (let* ((r (aref row-vec cur))
                                            (rid (funcall get-id r cur)))
                                       (funcall toggle-expand-fn r rid)))))))
                 (dolist (k '("RET" "<return>"))
                   (define-key
                    m (kbd k)
                    (lambda ()
                      (interactive)
                      (if (and (fboundp 'egaf-dom-has-action-at-point-p)
                               (egaf-dom-has-action-at-point-p)
                               (fboundp 'egaf-dom-activate-at-point))
                          (egaf-dom-activate-at-point)
                        (funcall activate-cur)))))
                 m)))
         (dark-p (egaf-ui--tok st :dark))
         (table-bg (if (eq bg 'transparent) nil (or bg (egaf-ui--tok st :bg))))
         (hdr-bg (if (eq header-bg 'transparent) nil (or header-bg (egaf-ui--tok st :surface))))
         (rrad (float (or row-radius 0.0)))
         (sel-bg (if dark-p
                     (egaf-color-alpha "#ffffff" 0.075)
                   (egaf-color-alpha "#0f172a" 0.055)))
         (zebra-bg (egaf-color-alpha (egaf-ui--tok st :text) (if dark-p 0.022 0.018)))
         (hov-bg (egaf-color-alpha (egaf-ui--tok st :text) (if dark-p 0.05 0.036))))
    (egaf-vstack
     :key (or key id 'egaf-data-table) :id (or id 'egaf-data-table)
     :width 'fill :height (or height 'fill)
     :flex (if (numberp height) nil flex)
     :bg table-bg
     :focusable t :keymap km
     :dom (list :role 'collection
                :collection col-id
                :title (or dom-title
                           (and dom-collection (symbol-name dom-collection))
                           (and id (format "%s" id))
                           "Table")
                :items (if (bound-and-true-p egaf-edit-mode)
                           base-row-vec
                         row-vec)
                :columns columns
                :get-id get-id
                :format-item dom-format-row
                :selected-id eff-sel-id
                :selected-ids eff-multi-ids
                :scroll-id scroll-id
                :item-height (float row-height)
                :editable dom-editable
                :on-select (lambda (row rid ridx)
                             (egaf-sig-set local-sel rid)
                             (egaf-ui--bind-write eff-bind nil rid)
                             (when (functionp on-select)
                               (funcall on-select row rid ridx)))
                :on-select-multi (when multi-select commit-multi)
                :on-activate on-activate
                :on-commit on-dom-commit)
     (when (and multi-select (consp eff-multi-ids) batch-actions)
       (let ((sel-rows (cl-loop for i from 0 below nrows
                                for r = (aref row-vec i)
                                when (and multi-ht (gethash (funcall get-id r i) multi-ht))
                                collect r))
             (clear-fn (lambda () (funcall commit-multi nil))))
         (egaf-box :key 'dt-batch-bar
                   :id (when (and id (symbolp id)) (intern (format "%s-batch-bar" id)))
                   :width 'fill :flex-shrink 0.0
                   :padding '(6 10)
                   :bg (or (egaf-ui--tok st :surface-2)
                           (egaf-color-alpha (egaf-ui--tok st :text) (if dark-p 0.07 0.045)))
                   :border-bottom (list 1.0 (egaf-ui--tok st :border-subtle))
           (if (functionp batch-actions)
               (funcall batch-actions sel-rows eff-multi-ids clear-fn)
             batch-actions))))
     (egaf-grid
      :key 'dt-hdr :cols tracks :gap 0.0
      :width 'fill :height header-height :padding '(0 10)
      :bg hdr-bg
      :border-bottom (list 1.0 (egaf-ui--tok st :border-subtle))
      (append
       (when multi-select
         (list
          (egaf-box
           :key 'dth-multi
           :id (when (and id (symbolp id)) (intern (format "%s-select-all" id)))
           :width 'fill :height header-height
           :align 'center :justify 'center :cursor 'hand
           :on-click toggle-all-multi
           (egaf-box :width 15.0 :height 15.0 :radius 4.0
                     :align 'center :justify 'center
                     :bg (when all-checked-p (egaf-ui--tok st :accent))
                     :border (if all-checked-p (egaf-ui--tok st :accent)
                               (egaf-ui--tok st :border-strong))
                     :border-width 1.4
             (when all-checked-p
               (egaf-icon 'check :size 10.0 :color "#ffffff"))))))
       (cl-loop
        for cidx from 0
        for col in vis-columns
        for ck = (plist-get col :key)
        for sk = (or (plist-get col :sort-key) ck)
        for title = (or (plist-get col :title) "")
        for align = (or (plist-get col :align) 'left)
        for sortable = (if (plist-member col :sortable) (plist-get col :sortable) t)
        for active-sort = (and sortable eff-sort-by (equal sk eff-sort-by))
        for raw-w = (or (plist-get col-overrides ck) (plist-get col :width))
        for can-resize = (and resizable
                              (numberp raw-w)
                              (< cidx (1- (length vis-columns))))
        for min-cw = (float (or (plist-get col :min-width) 54.0))
        collect
        (let ((this-ck ck)
              (this-sk sk)
              (this-sortable sortable)
              (this-active active-sort)
              (this-align align)
              (this-w (and (numberp raw-w) (float raw-w)))
              (this-min min-cw))
          (egaf-zstack
           :key (format "dth-%s" ck) :width 'fill :height header-height :overflow 'hidden
           (egaf-hstack
            :id (or (plist-get col :header-id)
                    (and id (symbolp id) (symbolp this-sk)
                         (intern (format "%s-sort-%s" id this-sk))))
            :width 'fill :height header-height :padding '(0 6) :gap 4.0
            :align 'center :overflow 'hidden
            :justify (pcase align ('right 'end) ('center 'center) (_ 'start))
            :cursor (if this-sortable 'hand 'default)
            :hover (when this-sortable
                     (list :bg (egaf-color-alpha (egaf-ui--tok st :text) 0.04)))
            :on-click (when this-sortable
                        (lambda (_ev)
                          (when (and app (egaf-live-p app) scroll-id)
                            (egaf-scroll-to app scroll-id 0.0))
                          (let* ((first-asc (not (eq this-align 'right)))
                                 (second-asc (not first-asc)))
                            (cond
                             (controlled-sort
                              (funcall on-sort this-sk
                                       (if this-active (not eff-sort-asc) first-asc)))
                             ;; 3-state cycle on initially-unsorted tables (`sort-by` nil):
                             ;; 1st click -> natural primary direction (desc for numeric/right, asc for text);
                             ;; 2nd click -> opposite direction;
                             ;; 3rd click -> restore user's original custom row order!
                             ((and this-active (null sort-by) (eq eff-sort-asc second-asc))
                              (egaf-sig-set local-sort nil))
                             (t
                              (egaf-sig-set local-sort
                                            (list sort-by sort-asc this-sk
                                                  (if this-active
                                                      (not eff-sort-asc)
                                                    first-asc))))))))
            (when (and this-active (eq align 'right))
              (egaf-text (if eff-sort-asc "▲" "▼")
                         :size 8.5 :color (egaf-ui--tok st :accent) :ellipsis nil))
            (egaf-text title
                       :size 11.0
                       :weight (if this-active 'bold 'medium)
                       :color (if this-active
                                  (egaf-ui--tok st :text)
                                (egaf-ui--tok st :text-muted))
                       :align align :ellipsis t)
            (when (and this-active (not (eq align 'right)))
              (egaf-text (if eff-sort-asc "▲" "▼")
                         :size 8.5 :color (egaf-ui--tok st :accent) :ellipsis nil))
            (when-let* ((hsuf (plist-get col :header-suffix)))
              (if (functionp hsuf) (funcall hsuf st) hsuf)))
           (when can-resize
             (egaf-box
              :key (format "dth-rsz-%s" this-ck)
              :position 'absolute :right 0.0 :top 4.0
              :width 6.0 :height (- header-height 8.0)
              :cursor 'ew-resize
              :border-right (list 1.0 (egaf-ui--tok st :border-subtle))
              :hover (list :bg (egaf-color-alpha (egaf-ui--tok st :accent) 0.35))
              :on-drag
              (lambda (ev)
                (egaf-stop-propagation ev)
                (when (eq (plist-get ev :phase) 'start)
                  (setcar drag-base-cell
                          (float (or (plist-get (egaf-sig-peek col-widths-sig) this-ck)
                                     this-w))))
                (let* ((dx (float (or (plist-get ev :dx) 0.0)))
                       (nw (max this-min (+ (car drag-base-cell) dx)))
                       (cur-pl (copy-sequence (egaf-sig-peek col-widths-sig))))
                  (egaf-sig-set col-widths-sig
                                (plist-put cur-pl this-ck nw)))))))))))
     (egaf-scroll
      :key (format "%s-body" (or key scroll-id))
      :id scroll-id :scroll-id scroll-id
      :scroll-wrap eff-wrap
      :width 'fill :height 'fill :flex 1.0
      :show-scrollbar t
      :on-scroll on-scroll
      :on-reach-end on-reach-end
      :bg table-bg
      :virtual-items row-vec
      :item-height (float row-height)
      :overscan 1
      :empty-node (egaf-ui-empty-state (or empty-title "No matching items")
                                       :subtitle empty-subtitle
                                       :icon 'search :style st)
      :render-item
      (lambda (row ridx)
        (let* ((rid (funcall get-id row ridx))
               (is-checked (and multi-select multi-ht (gethash rid multi-ht)))
               (is-sel (or is-checked (equal rid eff-sel-id)))
               (custom-bg (cond ((functionp row-bg) (funcall row-bg row is-sel ridx st))
                                ((stringp row-bg) row-bg)
                                (t nil)))
               (hover-takes-ev
                (and (functionp on-row-hover)
                     (let ((max-a (cdr (func-arity on-row-hover))))
                       (or (eq max-a 'many) (and (numberp max-a) (>= max-a 5))))))
               (rbg (cond (custom-bg custom-bg)
                          (is-sel sel-bg)
                          ((and zebra (= (mod ridx 2) 1)) zebra-bg)
                          (t nil))))
          (egaf-grid
           :key (format "dtr-%s" rid)
           :id (when (and id (symbolp id))
                 (intern (format "%s-row-%d" id ridx)))
           :dom-item (list :collection col-id
                           :item-id rid
                           :index ridx
                           :object row
                           :on-activate on-activate)
           :cols tracks :gap 0.0
           :width 'fill :height row-height :padding '(0 10)
           :radius rrad
           :bg rbg
           :border-left (when (and is-sel (<= rrad 0.0))
                          (list 2.0 (egaf-ui--tok st :accent)))
           :cursor 'hand
           :hover (unless is-sel (list :bg hov-bg))
           :on-hover (when (functionp on-row-hover)
                       (lambda (ev)
                         (let ((ent-p (eq (plist-get ev :type) 'hover-enter)))
                           (if hover-takes-ev
                               (funcall on-row-hover row rid ridx ent-p ev)
                             (funcall on-row-hover row rid ridx ent-p)))))
           :on-pointer-move (when hover-takes-ev
                              (lambda (ev)
                                (when (plist-get ev :modifiers)
                                  (funcall on-row-hover row rid ridx t ev))))
           :on-click (lambda (ev)
                       (if multi-select
                           (funcall toggle-row-multi rid ridx ev)
                         (egaf-sig-set local-sel rid)
                         (egaf-ui--bind-write eff-bind nil rid)
                         (when (functionp on-select)
                           (funcall on-select row rid ridx))))
           :on-double-click (when (functionp on-activate)
                              (lambda (_ev)
                                (funcall on-activate row rid ridx)))
           :on-context-menu (when (functionp on-context-menu)
                              (lambda (ev)
                                (egaf-sig-set local-sel rid)
                                (egaf-ui--bind-write eff-bind nil rid)
                                (when (functionp on-select)
                                  (funcall on-select row rid ridx))
                                (funcall on-context-menu ev row rid ridx)))
           (append
            (when multi-select
              (list
               (egaf-box
                :key (format "dtr-chk-%s" rid)
                :id (when (and id (symbolp id)) (intern (format "%s-chk-%d" id ridx)))
                :width 'fill :height row-height
                :align 'center :justify 'center :cursor 'hand
                :on-click (lambda (ev)
                            (egaf-stop-propagation ev)
                            (funcall toggle-row-multi rid ridx ev))
                (egaf-box :width 15.0 :height 15.0 :radius 4.0
                          :align 'center :justify 'center
                          :bg (when is-checked (egaf-ui--tok st :accent))
                          :border (if is-checked (egaf-ui--tok st :accent)
                                    (egaf-ui--tok st :border-strong))
                          :border-width 1.4
                  (when is-checked
                    (egaf-icon 'check :size 10.0 :color "#ffffff"))))))
            (mapcar
             (lambda (col)
               (let* ((ck (plist-get col :key))
                      (raw-v (egaf-ui--dt-row-get row ck))
                      (render-cell (plist-get col :render))
                      (fmt-fn (plist-get col :format))
                      (col-fn (plist-get col :color))
                      (align (or (plist-get col :align) 'left))
                      (mono (plist-get col :mono))
                      (tab (if (plist-member col :tabular)
                               (plist-get col :tabular)
                             (eq align 'right)))
                      (tree (plist-get col :tree))
                      (wt (or (plist-get col :weight) (if is-sel 'medium 'normal)))
                      (fg (or (and (functionp col-fn) (funcall col-fn raw-v row st))
                              (if is-sel (egaf-ui--tok st :text)
                                (egaf-ui--tok st :text-secondary))))
                      (txt (cond ((functionp fmt-fn) (funcall fmt-fn raw-v row))
                                 ((stringp fmt-fn) (format fmt-fn (or raw-v 0.0)))
                                 ((stringp raw-v) raw-v)
                                 ((null raw-v) "—")
                                 (t (format "%s" raw-v))))
                      (fnt (cond (mono (egaf-ui--tok st :font-mono))
                                 (tab num-fnt)
                                 (t nil))))
                 (cond
                  ((functionp render-cell)
                   (let ((clip-cell (if (plist-member col :clip)
                                        (plist-get col :clip)
                                      t)))
                     (egaf-box :width 'fill :height row-height
                               :align (pcase align ('center 'center) ('right 'end) (_ 'start))
                               :justify 'center
                               :overflow (when clip-cell 'hidden)
                       (funcall render-cell raw-v row is-sel st))))
                  (tree
                   (let* ((depth (max 0 (or (egaf-ui--dt-row-get row :depth) 0)))
                          (has-ch (egaf-ui--dt-row-get row :has-children))
                          (collapsed (egaf-ui--dt-row-get row :collapsed))
                          (indent (+ 6.0 (* (float depth) 14.0))))
                     (egaf-hstack
                      :width 'fill :height row-height :overflow 'hidden
                      :padding (list 0 6 0 indent) :gap 4.0 :align 'center
                      (if has-ch
                          (egaf-box
                           :width 14.0 :height 18.0 :align 'center :justify 'center
                           :radius 3.0 :cursor 'hand :flex-shrink 0.0
                           :hover (list :bg (egaf-color-alpha (egaf-ui--tok st :text) 0.08))
                           :on-click (lambda (ev)
                                       (egaf-stop-propagation ev)
                                       (when (functionp toggle-expand-fn)
                                         (funcall toggle-expand-fn row rid)))
                           (egaf-text (if collapsed "▸" "▾")
                                      :size 10.0 :color (egaf-ui--tok st :text-muted)
                                      :ellipsis nil))
                        (when (> depth 0)
                          (egaf-spacer :width 10.0 :flex 0.0)))
                      (egaf-text txt :flex 1.0 :size 12.0 :font fnt
                                 :weight wt :color fg :ellipsis t))))
                  (t
                   (egaf-text txt
                              :width 'fill :height row-height :padding '(0 6)
                              :size 12.0 :font fnt :weight wt
                              :color fg :align align :valign 'middle
                              :ellipsis t)))))
             vis-columns)))))))))

;;;; Component-Isolated Pixel-Exact Time-Series & Sparkline Chart (`egaf-ui-chart')

(egaf-defcomponent egaf-ui-chart (&key title subtitle right-label
                                       series (y-max 'auto) format-y
                                       (height 118.0) flex (grid-lines 2)
                                       key id style)
  "Declarative pixel-exact GPU chart with isolated local hover scrubbing."
  (let* ((st (egaf-ui--st style))
         (scrub-sig (egaf-use-signal :scrub nil))
         (scrub-frac (egaf-sig-get scrub-sig))
         (fmt (or format-y (lambda (v) (format "%.0f" v))))
         (num-fnt (egaf-ui--num-font st))
         (vec-series
          (mapcar (lambda (s)
                    (list :label (or (plist-get s :label) "")
                          :vec (vconcat (plist-get s :values))
                          :color (or (plist-get s :color) (egaf-ui--tok st :accent))
                          :fill-alpha (float (or (plist-get s :fill-alpha) 0.13))))
                  series))
         (max-len (cl-loop for s in vec-series
                           maximize (length (plist-get s :vec))
                           into m finally return (or m 0)))
         (peak (let ((p 0.0))
                 (dolist (s vec-series)
                   (let ((v (plist-get s :vec)))
                     (dotimes (i (length v))
                       (let ((x (float (or (aref v i) 0.0))))
                         (when (> x p) (setq p x))))))
                 p))
         (eff-ymax (max 1.0 (if (numberp y-max)
                                (float y-max)
                              (* (max 1.0 peak) 1.15))))
         (scrub-idx (and (numberp scrub-frac) (> max-len 1)
                         (min (1- max-len)
                              (max 0 (round (* scrub-frac (1- max-len)))))))
         (header-readout
          (if scrub-idx
              (mapconcat
               (lambda (s)
                 (let* ((v (plist-get s :vec))
                        (n (length v))
                        (val (if (> n 0)
                                 (aref v (min (1- n) scrub-idx))
                               0.0))
                        (lbl (plist-get s :label)))
                   (if (string-empty-p lbl)
                       (funcall fmt val)
                     (format "%s %s" lbl (funcall fmt val)))))
               vec-series "  ·  ")
            right-label)))
    (egaf-vstack
     :key (or key id 'egaf-chart) :id (or id 'egaf-chart)
     :width 'fill :height height :flex flex
     :padding '(8 14 10 14) :gap 6.0
     :bg (egaf-ui--tok st :bg)
     :border-top (list 1.0 (egaf-ui--tok st :border))
     (when (or title subtitle header-readout)
       (egaf-hstack :width 'fill :height 18.0 :gap 8.0 :align 'center
                    :justify 'between :overflow 'hidden
         (egaf-hstack :flex 1.0 :gap 8.0 :align 'center :overflow 'hidden
           (when title
             (egaf-text title :size 11.5 :weight 'bold
                        :color (egaf-ui--tok st :text-secondary) :ellipsis t))
           (when subtitle
             (egaf-text subtitle :size 11.0
                        :color (egaf-ui--tok st :text-muted) :ellipsis t)))
         (when header-readout
           (egaf-text header-readout :size 11.0 :font num-fnt :weight 'medium
                      :color (if scrub-idx (egaf-ui--tok st :accent)
                               (egaf-ui--tok st :text-muted))
                      :align 'right :ellipsis nil :flex-shrink 0.0))))
     (egaf-vector
      :key (format "%s-vec" (or key id 'chart))
      :width 'fill :flex 1.0
      :view-box 'pixel
      :cursor 'crosshair
      :on-pointer-move
      (lambda (ev)
        (let ((f (plist-get ev :fraction-x)))
          (when (numberp f)
            (let ((q (/ (float (round (* f 200.0))) 200.0)))
              (unless (equal q (egaf-sig-peek scrub-sig))
                (egaf-sig-set scrub-sig q))))))
      :on-hover
      (lambda (ev)
        (when (eq (plist-get ev :type) 'hover-leave)
          (egaf-sig-set scrub-sig nil)))
      :render
      (lambda (w h)
        (let* ((cmds nil)
               (pad-t 4.0)
               (pad-b 3.0)
               (plot-h (max 8.0 (- h pad-t pad-b)))
               (grid-col (egaf-ui--tok st :border-subtle)))
          (when (> grid-lines 0)
            (dotimes (gi (1+ grid-lines))
              (let ((gy (+ pad-t (* plot-h (/ (float gi) (float grid-lines))))))
                (push (list :line :x1 0.0 :y1 gy :x2 w :y2 gy
                            :stroke grid-col :line-width 1.0)
                      cmds))))
          (dolist (s vec-series)
            (let* ((v (plist-get s :vec))
                   (n (length v))
                   (col (plist-get s :color))
                   (fa (plist-get s :fill-alpha)))
              (when (>= n 2)
                (let ((pts nil))
                  (dotimes (i n)
                    (let* ((px (* w (/ (float i) (float (1- n)))))
                           (val (max 0.0 (min eff-ymax (float (or (aref v i) 0.0)))))
                           (py (+ pad-t (* plot-h (- 1.0 (/ val eff-ymax))))))
                      (push (list px py) pts)))
                  (setq pts (nreverse pts))
                  (push (append (list :polyline :points pts
                                      :stroke col :line-width 1.6)
                                (when (> fa 0.005)
                                  (list :fill-under (egaf-color-alpha col fa))))
                        cmds)
                  (when scrub-idx
                    (let* ((si (min (1- n) scrub-idx))
                           (pt (nth si pts)))
                      (when pt
                        (push (list :circle :cx (car pt) :cy (cadr pt) :r 4.2
                                    :fill (egaf-ui--tok st :bg)
                                    :stroke col :line-width 1.8)
                              cmds))))))))
          (when (and scrub-idx (> max-len 1))
            (let ((sx (* w (/ (float scrub-idx) (float (1- max-len))))))
              (push (list :line :x1 sx :y1 0.0 :x2 sx :y2 h
                          :stroke (egaf-color-alpha (egaf-ui--tok st :text) 0.28)
                          :line-width 1.0)
                    cmds)))
          (nreverse cmds)))))))

(provide 'egaf-ui-data)
;;; egaf-ui-data.el ends here
