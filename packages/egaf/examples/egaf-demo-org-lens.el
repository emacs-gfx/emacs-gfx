;;; egaf-demo-org-lens.el --- Live 120 FPS GPU lens for any Org table -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Kinney Zhang
;; Author: Kinney Zhang <vhkdzszh@gmail.com>
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Self-contained single-file demonstration of EGFX + EGAF + Elisp fusion.
;; Instead of exporting an Org table into a black-box GUI and importing it
;; back, `egaf-demo-org-lens' binds a 120 FPS native GPU view directly to a
;; live `.org' buffer:
;;
;; 1. Zero-Import Reactive Buffer Sync (`egaf-use-buffer'):
;;    Edit any cell in the `.org' buffer (or press `C-/' undo) -> the GPU
;;    chart, inline progress bars, and row inspector update immediately.
;; 2. GPU Scrubbing Drives Org `#+TBLFM:' Live:
;;    Drag the 120 FPS slider, click `+ Row' / `Delete', or type in cell
;;    inputs -> the `.org' table re-aligns and recalculates `#+TBLFM:'
;;    formulas live (~1 ms) while recording native Emacs undo steps.
;; 3. Emacs Commands Penetrate the GPU Canvas (`C-s', `avy', `C-x C-q'):
;;    Inside `*egaf-demo-org-lens*', run `C-s' (`isearch'), or press `C-x C-q'
;;    to run `M-x flush-lines', `reverse-region', or type `+ New | Row' right
;;    on the GPU table and commit back to `.org' with `C-c C-c'.
;; 4. Inline Org Document Embedding (`M-x egaf-demo-org-lens-inline'):
;;    Mount a live interactive GPU bar & slider card inline underneath any
;;    Org table inside the `.org' prose buffer itself via `egaf-mount-inline'.
;;
;; Quick Start:
;;   M-x load-file RET .../egaf-demo-org-lens.el RET
;;   M-x egaf-demo-org-lens-sample RET

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'org)
(require 'org-table)
(require 'egaf)

(defgroup egaf-demo-org-lens nil
  "Live bidirectional GPU lens for Org-mode tables."
  :group 'applications
  :prefix "egaf-demo-org-lens-")

(defcustom egaf-demo-org-lens-default-theme 'emacs
  "Default palette for `egaf-demo-org-lens' (`emacs', `dark', or `light')."
  :type '(choice (const emacs) (const dark) (const light))
  :group 'egaf-demo-org-lens)

;;;; 1. Pure Org Table Parser & Atomic `#+TBLFM:' Reconciler

(defun egaf-demo-org-lens--parse-number (str)
  "Extract numeric float from cell string STR, or nil if non-numeric."
  (let ((s (replace-regexp-in-string "[,$% \t]" "" (or str ""))))
    (when (string-match-p "\\`[+-]?\\(?:[0-9]+\\(?:\\.[0-9]*\\)?\\|\\.[0-9]+\\)\\'" s)
      (float (string-to-number s)))))

(defun egaf-demo-org-lens--locate (buf anchor)
  "Return `(BEG END TBLFM)' for the Org table at ANCHOR in BUF, or nil."
  (when (and (buffer-live-p buf) (markerp anchor) (marker-position anchor))
    (with-current-buffer buf
      (save-excursion
        (goto-char anchor)
        (skip-chars-forward " \t\n")
        (when (org-at-table-p)
          (let ((beg (org-table-begin))
                (end (org-table-end))
                (tblfm nil))
            (set-marker anchor beg)
            (goto-char end)
            (while (looking-at "^[ \t]*\\(#\\+TBLFM:[^\n]*\\)\n?")
              (push (match-string-no-properties 1) tblfm)
              (goto-char (match-end 0)))
            (list beg end (and tblfm (string-join (nreverse tblfm) "\n")))))))))

(defun egaf-demo-org-lens--read (buf anchor)
  "Parse live Org table at ANCHOR in BUF into a structured model plist."
  (when-let* ((loc (egaf-demo-org-lens--locate buf anchor)))
    (with-current-buffer buf
      (save-excursion
        (goto-char (car loc))
        (let* ((raw (org-table-to-lisp))
               (has-hline (and (consp (cdr raw)) (eq (cadr raw) 'hline)))
               (first-row (cl-find-if #'consp raw))
               (ncols (length first-row))
               (headers (if has-hline
                            (mapcar #'substring-no-properties first-row)
                          (cl-loop for i from 1 to ncols
                                   collect (format "Col %d" i))))
               (data-src (cl-remove-if-not #'consp (if has-hline (cddr raw) raw)))
               (rows nil)
               (idx 0))
          (when (> ncols 0)
            (dolist (r data-src)
              (setq idx (1+ idx))
              (let ((cells (cl-loop for c from 0 below ncols
                                    collect (string-trim
                                             (substring-no-properties
                                              (or (nth c r) "")))))
                    (pl nil))
                (cl-loop for c from (1- ncols) downto 0 do
                         (setq pl (cons (intern (format ":c%d" c))
                                        (cons (nth c cells) pl))))
                (push (append (list :id idx :cells cells) pl) rows)))
            (setq rows (nreverse rows))
            (let* ((num-cols
                    (cl-loop for c from 0 below ncols
                             when (and rows
                                       (cl-some (lambda (r)
                                                  (egaf-demo-org-lens--parse-number
                                                   (nth c (plist-get r :cells))))
                                                rows)
                                       (cl-every (lambda (r)
                                                   (let ((v (nth c (plist-get r :cells))))
                                                     (or (string-empty-p v)
                                                         (egaf-demo-org-lens--parse-number v))))
                                                 rows))
                             collect c))
                   (label-col (or (cl-loop for c from 0 below ncols
                                           unless (memq c num-cols) return c)
                                  0)))
              (list :headers headers
                    :has-hline has-hline
                    :ncols ncols
                    :rows rows
                    :num-cols num-cols
                    :label-col label-col
                    :tblfm (nth 2 loc)))))))))

(defun egaf-demo-org-lens--formula-target-p (tblfm col-idx)
  "Return non-nil if 0-based COL-IDX is a `$N=' formula target in TBLFM."
  (and (stringp tblfm)
       (string-match-p (format "\\(?:\\`\\|::\\|[ \t]\\)\\$%d[ \t]*=" (1+ col-idx))
                       tblfm)))

(defun egaf-demo-org-lens--sanitize-cell (val)
  "Format cell value VAL cleanly without breaking Org table pipes."
  (replace-regexp-in-string "|" "/" (string-trim (format "%s" (or val "")))))

(defun egaf-demo-org-lens--write (buf anchor headers has-hline cell-rows
                                      &optional edited-col undo-step)
  "Atomically write CELL-ROWS back to BUF at ANCHOR, running `#+TBLFM:' & align."
  (when-let* ((loc (egaf-demo-org-lens--locate buf anchor)))
    (let* ((beg (nth 0 loc))
           (end (nth 1 loc))
           (tblfm (nth 2 loc))
           (ncols (max 1 (length headers)))
           (fmt-row (lambda (cells)
                      (concat "| "
                              (mapconcat #'egaf-demo-org-lens--sanitize-cell
                                         (cl-loop for i from 0 below ncols
                                                  collect (or (nth i cells) ""))
                                         " | ")
                              " |\n")))
           (aligned
            (with-temp-buffer
              (let ((org-inhibit-startup t))
                (org-mode))
              (when has-hline
                (insert (funcall fmt-row headers))
                (insert "|-" (mapconcat (lambda (_) "-") headers "+") "-|\n"))
              (dolist (r cell-rows)
                (insert (funcall fmt-row r)))
              (when (and tblfm cell-rows)
                (insert tblfm "\n"))
              (goto-char (point-min))
              (when (and tblfm cell-rows
                         (or (null edited-col)
                             (not (egaf-demo-org-lens--formula-target-p tblfm edited-col))))
                (when has-hline (forward-line 2))
                (ignore-errors (org-table-recalculate 'all t)))
              (goto-char (point-min))
              (when (org-at-table-p)
                (org-table-align))
              (goto-char (point-min))
              (buffer-substring-no-properties (org-table-begin) (org-table-end)))))
      (with-current-buffer buf
        (when undo-step
          (undo-boundary))
        (save-excursion
          (replace-region-contents beg end (lambda () aligned)))))))

;;;; 2. Domain Mutations (Slider, Cell Input, Add/Delete & `C-x C-q' Reconcile)

(defun egaf-demo-org-lens--active-metric (app model)
  "Return active numeric column index for APP and parsed MODEL."
  (let ((num-cols (plist-get model :num-cols))
        (cur (egaf-get app :metric)))
    (if (and (integerp cur) (memq cur num-cols))
        cur
      (car num-cols))))

(defun egaf-demo-org-lens--slider-ceiling (header peak)
  "Compute a clean slider max ceiling for column HEADER and numeric PEAK."
  (let ((h (downcase (or header ""))))
    (if (and (<= peak 100.0)
             (string-match-p "pct\\|progress\\|ratio\\|rate\\|%" h))
        100.0
      (let* ((p (max 20.0 (float peak)))
             (step (cond ((<= p 100.0) 25.0)
                         ((<= p 500.0) 100.0)
                         ((<= p 2500.0) 500.0)
                         (t 1000.0))))
        (* step (ceiling (* 1.25 p) step))))))

(defun egaf-demo-org-lens--set-cell (app model row-id col-idx new-val &optional undo-step)
  "Update cell `(ROW-ID, COL-IDX)' to NEW-VAL in APP's live source Org buffer."
  (let* ((rows (plist-get model :rows))
         (cell-rows (mapcar (lambda (r)
                              (let ((cp (copy-sequence (plist-get r :cells))))
                                (when (eql (plist-get r :id) row-id)
                                  (setf (nth col-idx cp) (format "%s" new-val)))
                                cp))
                            rows)))
    (egaf-demo-org-lens--write
     (egaf-untracked (egaf-get app :source-buf))
     (egaf-untracked (egaf-get app :anchor))
     (plist-get model :headers)
     (plist-get model :has-hline)
     cell-rows col-idx undo-step)))

(defun egaf-demo-org-lens--add-row (app model)
  "Append a new row to APP's live source Org table and select it."
  (let* ((ncols (plist-get model :ncols))
         (num-cols (plist-get model :num-cols))
         (label-col (plist-get model :label-col))
         (rows (plist-get model :rows))
         (next-id (1+ (length rows)))
         (new-cells (cl-loop for c from 0 below ncols
                             collect (cond ((= c label-col) (format "New Item %d" next-id))
                                           ((memq c num-cols) "20")
                                           (t "Active")))))
    (egaf-demo-org-lens--write
     (egaf-untracked (egaf-get app :source-buf))
     (egaf-untracked (egaf-get app :anchor))
     (plist-get model :headers)
     (plist-get model :has-hline)
     (append (mapcar (lambda (r) (plist-get r :cells)) rows) (list new-cells))
     nil t)
    (egaf-set app :selected next-id)))

(defun egaf-demo-org-lens--delete-selected (app model sel-id)
  "Delete selected row SEL-ID from APP's live source Org table."
  (let* ((rows (plist-get model :rows))
         (kept (cl-loop for r in rows
                        unless (eql (plist-get r :id) sel-id)
                        collect (plist-get r :cells))))
    (when (< (length kept) (length rows))
      (egaf-demo-org-lens--write
       (egaf-untracked (egaf-get app :source-buf))
       (egaf-untracked (egaf-get app :anchor))
       (plist-get model :headers)
       (plist-get model :has-hline)
       kept nil t)
      (egaf-set app :selected (max 1 (min sel-id (length kept)))))))

(defun egaf-demo-org-lens--parse-inserted-line (text ncols num-cols label-col)
  "Parse typed `C-x C-q' line TEXT into NCOLS cell strings.
NUM-COLS lists numeric column indices; LABEL-COL is the primary text column."
  (let* ((parts (if (string-match-p "|" text)
                    (mapcar #'string-trim
                            (split-string (string-trim text "[ \t|]+" "[ \t|]+") "|"))
                  nil)))
    (cl-loop for c from 0 below ncols
             collect (cond (parts (or (nth c parts) (if (memq c num-cols) "0" "")))
                           ((= c label-col) text)
                           ((memq c num-cols) "0")
                           (t "")))))

(defun egaf-demo-org-lens--commit-dom-diff (app model diff)
  "Reconcile `C-x C-q' (`egaf-dom-commit') DIFF directly into `.org' buffer."
  (let ((ncols (plist-get model :ncols))
        (num-cols (plist-get model :num-cols))
        (label-col (plist-get model :label-col))
        (cell-rows nil))
    (dolist (sp (plist-get diff :items))
      (pcase (plist-get sp :kind)
        ((or :existing :inserted-object)
         (push (copy-sequence (plist-get (plist-get sp :object) :cells)) cell-rows))
        (:inserted-text
         (push (egaf-demo-org-lens--parse-inserted-line
                (plist-get sp :text) ncols num-cols label-col)
               cell-rows))))
    (setq cell-rows (nreverse cell-rows))
    (egaf-demo-org-lens--write
     (egaf-untracked (egaf-get app :source-buf))
     (egaf-untracked (egaf-get app :anchor))
     (plist-get model :headers)
     (plist-get model :has-hline)
     cell-rows nil t)
    (egaf-notify app (format "Synced %d rows to Org" (length cell-rows))
                 :variant 'success)))

;;;; 3. Reactive 120 FPS GPU Views (Full Split-Window Lens & Inline Org Card)

(egaf-defcomponent egaf-demo-org-lens--panel ()
  "Live GPU lens subscribed reactively to `:source-buf' via `egaf-use-buffer'."
  (let* ((app (egaf-use-app))
         (st (egaf-use-style))
         (vw (car (egaf-use-viewport)))
         (src-buf (egaf-get app :source-buf))
         (anchor (egaf-get app :anchor))
         (drag-ceil-sig (egaf-use-signal :drag-ceil nil))
         (drag-ceil (egaf-sig-get drag-ceil-sig))
         ;; Single-line live subscription to the host `.org' buffer:
         (_live-text (and (buffer-live-p src-buf)
                          (egaf-sig-get (egaf-use-buffer :org-src src-buf))))
         (model (egaf-demo-org-lens--read src-buf anchor)))
    (if (null model)
        (egaf-vstack :width 'fill :height 'fill :align 'center :justify 'center
                     :bg (egaf-style-get st :bg)
          (egaf-empty-state "Org table unavailable"
                            :subtitle "Keep the source Org buffer and table live."
                            :icon 'info :style st))
      (let* ((headers (plist-get model :headers))
             (rows (plist-get model :rows))
             (ncols (plist-get model :ncols))
             (num-cols (plist-get model :num-cols))
             (label-col (plist-get model :label-col))
             (tblfm (plist-get model :tblfm))
             (metric (egaf-demo-org-lens--active-metric app model))
             (metric-key (and metric (intern (format ":c%d" metric))))
             (metric-title (if metric (nth metric headers) "Value"))
             (vals (if metric
                       (mapcar (lambda (r)
                                 (or (egaf-demo-org-lens--parse-number
                                      (nth metric (plist-get r :cells)))
                                     0.0))
                               rows)
                     nil))
             (total (cl-reduce #'+ vals :initial-value 0.0))
             (avg (if vals (/ total (float (length vals))) 0.0))
             (peak (if vals (apply #'max 1.0 vals) 100.0))
             (slider-max (or drag-ceil
                             (egaf-demo-org-lens--slider-ceiling metric-title peak)))
             (raw-sel (egaf-get app :selected 1))
             (sel-row (or (cl-find raw-sel rows :key (lambda (r) (plist-get r :id)))
                          (car rows)))
             (sel-id (and sel-row (plist-get sel-row :id)))
             (sel-cells (and sel-row (plist-get sel-row :cells)))
             (sel-label (if sel-cells (nth label-col sel-cells) "None"))
             (sel-val (if (and metric sel-cells)
                          (or (egaf-demo-org-lens--parse-number (nth metric sel-cells))
                              0.0)
                        0.0))
             (seg-items (mapcar (lambda (c) (list c (nth c headers))) num-cols))
             (sec-idx 0)
             (columns
              (append
               (cl-loop
                for c from 0 below ncols
                for ck = (intern (format ":c%d" c))
                for num-p = (memq c num-cols)
                for prim-p = (= c label-col)
                for active-m = (eql c metric)
                for hide-w = (unless (or prim-p active-m)
                               (setq sec-idx (1+ sec-idx))
                               (cond ((= sec-idx 1) 540)
                                     ((= sec-idx 2) 660)
                                     ((= sec-idx 3) 780)
                                     (t 900)))
                collect
                (let ((this-ck ck)
                      (this-num num-p))
                  (list :key this-ck
                        :title (nth c headers)
                        :width (if prim-p '(:minmax 116.0 (:fr 1)) 84.0)
                        :align (if this-num 'right 'left)
                        :tabular this-num
                        :hide-below hide-w
                        :sort-value
                        (when this-num
                          (lambda (r)
                            (or (egaf-demo-org-lens--parse-number
                                 (plist-get r this-ck))
                                -1.0e9))))))
               (when metric-key
                 (let ((mkey metric-key))
                   (list
                    (list :key 'share-bar
                          :title "Share"
                          :width 104.0
                          :hide-below 480
                          :sortable nil
                          :render
                          (lambda (_v row _sel s)
                            (let ((n (or (egaf-demo-org-lens--parse-number
                                          (plist-get row mkey))
                                         0.0)))
                              (egaf-box :padding '(10 8)
                                (egaf-progress (/ n (max 1.0 peak))
                                               :height 6.0 :style s))))))))))
             (edit-cols (cond ((< vw 620.0) 2)
                              ((< vw 900.0) 3)
                              (t (min 4 (max 1 ncols))))))
        (egaf-vstack :width 'fill :height 'fill :bg (egaf-style-get st :bg)
          ;; 1. Responsive Toolbar
          (egaf-toolbar
           :id 'lens-toolbar :breakpoint 760.0
           :left (egaf-hstack :gap 6.0 :align 'center
                   (egaf-button "+ Row" :id 'lens-btn-add :size 'xs :variant 'secondary
                                :on-click (lambda (_e)
                                            (egaf-demo-org-lens--add-row app model)))
                   (egaf-button "Delete" :id 'lens-btn-del :size 'xs :variant 'ghost
                                :disabled (null sel-row)
                                :on-click (lambda (_e)
                                            (when sel-id
                                              (egaf-demo-org-lens--delete-selected
                                               app model sel-id)))))
           :center (when (> (length seg-items) 1)
                     (egaf-segmented seg-items metric
                                     :id 'lens-metrics
                                     :item-width 74.0
                                     :on-change (lambda (v)
                                                  (egaf-sig-set drag-ceil-sig nil)
                                                  (egaf-set app :metric v))))
           :right (list
                   (egaf-button (capitalize
                                 (symbol-name (egaf-get app :theme 'emacs)))
                                :id 'lens-btn-theme :variant 'ghost :size 'xs
                                :on-click (lambda (_e) (egaf-cycle-palette app)))
                   (egaf-search-bar :bind :query :id 'lens-search
                                    :input-id 'lens-search-input
                                    :width (if (< vw 560.0) 124.0 168.0))))
          ;; 2. Live 120 FPS GPU Chart Strip
          (when (and metric vals)
            (egaf-box :width 'fill :padding '(8 14 10 14) :flex-shrink 0.0
                      :bg (egaf-style-get st :surface)
                      :border-bottom (list 1.0 (egaf-style-get st :border))
              (egaf-chart
               :key (format "lens-chart-%s" metric)
               :id 'lens-chart
               :height 108.0
               :title (if tblfm
                          (format "%s  ·  %s" metric-title tblfm)
                        metric-title)
               :right-label (format "Total %.0f  ·  Avg %.1f" total avg)
               :y-max 'auto
               :series (list (list :label metric-title
                                   :values vals
                                   :color (egaf-style-get st :accent))))))
          ;; 3. Virtualized Sortable Table with In-GUI `C-x C-q' Org Write-Back
          (egaf-data-table
           :key 'lens-dt :id 'lens-table :scroll-id 'lens-vlist
           :flex 1.0
           :row-id :id
           :bind :selected
           :filter :query
           :rows rows
           :columns columns
           :dom-collection 'org-rows
           :dom-title "Org Table Rows"
           :dom-editable '(:delete t :reorder t :insert t)
           :on-dom-commit (lambda (diff _rb)
                            (egaf-demo-org-lens--commit-dom-diff app model diff)))
          ;; 4. Live Selected-Row 60 FPS Scrub Slider & Cell Inputs
          (when sel-row
            (egaf-vstack :dom-ignore t
                         :width 'fill :gap 8.0 :padding '(10 14) :flex-shrink 0.0
                         :bg (egaf-style-get st :surface-chrome)
                         :border-top (list 1.0 (egaf-style-get st :border))
              (when metric
                (egaf-hstack :width 'fill :gap 12.0 :align 'center
                  (egaf-text (format "%s · %s" sel-label metric-title)
                             :size 12.0 :weight 'semibold
                             :color (egaf-style-get st :text)
                             :width (if (< vw 560.0) 136.0 184.0)
                             :flex-shrink 0.0 :ellipsis t)
                  (egaf-slider
                   :key (format "lens-sl-%s-%s" sel-id metric)
                   :id 'lens-slider
                   :flex 1.0
                   :min 0.0 :max slider-max :step 1.0
                   :value sel-val
                   :hover-format-fn (lambda (v) (format "%.0f" v))
                   :on-change
                   (lambda (v)
                     (unless (egaf-sig-peek drag-ceil-sig)
                       (egaf-sig-set drag-ceil-sig slider-max))
                     (egaf-demo-org-lens--set-cell
                      app model sel-id metric (round v) nil))
                   :on-commit
                   (lambda (_v)
                     (egaf-sig-set drag-ceil-sig nil)
                     (when (buffer-live-p src-buf)
                       (with-current-buffer src-buf
                         (undo-boundary)))))
                  (egaf-text (format "%.0f" sel-val)
                             :width 56.0 :align 'right :size 12.5 :weight 'semibold
                             :font "tabular" :flex-shrink 0.0 :ellipsis nil
                             :color (egaf-style-get st :accent))))
              (egaf-grid
               :width 'fill :gap 8.0
               :cols (make-list edit-cols '(:minmax 92.0 (:fr 1)))
               (cl-loop
                for c from 0 below ncols
                for col-name = (nth c headers)
                for cell-str = (or (nth c sel-cells) "")
                for formula-p = (egaf-demo-org-lens--formula-target-p tblfm c)
                unless formula-p
                collect
                (let ((this-c c))
                  (egaf-input
                   :key (format "lens-in-%s-%d" sel-id this-c)
                   :id (intern (format "lens-cell-%d" this-c))
                   :label col-name
                   :value cell-str
                   :on-change
                   (lambda (txt)
                     (egaf-demo-org-lens--set-cell
                      app model sel-id this-c txt nil))
                   :on-blur
                   (lambda ()
                     (when (buffer-live-p src-buf)
                       (with-current-buffer src-buf
                         (undo-boundary))))))))))
          ;; 5. Statusbar
          (egaf-statusbar
           :left (egaf-text
                  "Live Org Sync · Drag slider · C-s search · C-x C-q flush-lines · C-/ undo in Org"
                  :size 11.0 :color (egaf-style-get st :text-muted) :ellipsis t)
           :right (egaf-text
                   (format "%d rows  ·  %s"
                           (length rows)
                           (if (buffer-live-p src-buf) (buffer-name src-buf) "detached"))
                   :size 11.0 :font "tabular" :ellipsis nil
                   :color (egaf-style-get st :text-secondary))))))))

(egaf-defcomponent egaf-demo-org-lens--inline-card ()
  "Compact interactive GPU card mounted inline inside an `.org' buffer."
  (let* ((app (egaf-use-app))
         (st (egaf-use-style))
         (src-buf (egaf-get app :source-buf))
         (anchor (egaf-get app :anchor))
         (drag-ceil-sig (egaf-use-signal :inl-ceil nil))
         (drag-ceil (egaf-sig-get drag-ceil-sig))
         (_live-text (and (buffer-live-p src-buf)
                          (egaf-sig-get (egaf-use-buffer :org-inline src-buf))))
         (model (egaf-demo-org-lens--read src-buf anchor)))
    (if (null model)
        (egaf-box :width 'fill :height 'fill :align 'center :justify 'center
                  :bg (egaf-style-get st :surface)
          (egaf-text "Org table not found above inline card"
                     :size 12.0 :color (egaf-style-get st :text-muted)))
      (let* ((headers (plist-get model :headers))
             (rows (plist-get model :rows))
             (num-cols (plist-get model :num-cols))
             (label-col (plist-get model :label-col))
             (metric (or (egaf-demo-org-lens--active-metric app model) 0))
             (metric-title (nth metric headers))
             (vals (mapcar (lambda (r)
                             (or (egaf-demo-org-lens--parse-number
                                  (nth metric (plist-get r :cells)))
                                 0.0))
                           rows))
             (total (cl-reduce #'+ vals :initial-value 0.0))
             (peak (if vals (apply #'max 1.0 vals) 100.0))
             (slider-max (or drag-ceil
                             (egaf-demo-org-lens--slider-ceiling metric-title peak)))
             (sel-row (or (cl-find (egaf-get app :selected 1) rows
                                   :key (lambda (r) (plist-get r :id)))
                          (car rows)))
             (sel-id (and sel-row (plist-get sel-row :id)))
             (sel-cells (and sel-row (plist-get sel-row :cells)))
             (sel-val (if sel-cells
                          (or (egaf-demo-org-lens--parse-number (nth metric sel-cells))
                              0.0)
                        0.0))
             (seg-items (mapcar (lambda (c) (list c (nth c headers))) num-cols)))
        (egaf-vstack :width 'fill :height 'fill :padding '(10 14) :gap 8.0
                     :bg (egaf-style-get st :surface)
                     :border (list 1.0 (egaf-style-get st :border))
                     :radius (float (or (egaf-style-get st :radius-card) 10.0))
          (egaf-hstack :width 'fill :justify 'between :align 'center
            (egaf-text (format "Live Org Lens · %s (Total %.0f)" metric-title total)
                       :size 12.5 :weight 'semibold :color (egaf-style-get st :text))
            (when (> (length seg-items) 1)
              (egaf-segmented seg-items metric
                              :id 'inline-lens-metrics
                              :item-width 68.0
                              :on-change (lambda (v)
                                           (egaf-sig-set drag-ceil-sig nil)
                                           (egaf-set app :metric v)))))
          (egaf-scroll :scroll-id 'inline-lens-scroll :width 'fill :flex 1.0
            (egaf-vstack :width 'fill :gap 4.0
              (cl-loop
               for r in rows
               for rid = (plist-get r :id)
               for cells = (plist-get r :cells)
               for lbl = (nth label-col cells)
               for v = (or (egaf-demo-org-lens--parse-number (nth metric cells)) 0.0)
               for active-p = (eql rid sel-id)
               collect
               (let ((this-id rid))
                 (egaf-hstack
                  :key (format "inl-r-%d" this-id)
                  :id (intern (format "inline-row-%d" this-id))
                  :width 'fill :height 24.0 :padding '(0 8) :gap 10.0 :align 'center
                  :radius 6.0 :cursor 'hand
                  :bg (when active-p (egaf-style-get st :accent-soft))
                  :on-click (lambda (_e) (egaf-set app :selected this-id))
                  (egaf-text lbl :width 128.0 :size 11.5
                             :weight (if active-p 'semibold 'normal)
                             :color (egaf-style-get st :text) :ellipsis t)
                  (egaf-box :flex 1.0
                    (egaf-progress (/ v (max 1.0 peak)) :height 6.0 :style st))
                  (egaf-text (format "%.0f" v) :width 52.0 :align 'right
                             :size 11.5 :font "tabular" :ellipsis nil
                             :color (egaf-style-get st :text-secondary)))))))
          (when (and sel-row num-cols)
            (egaf-hstack :width 'fill :gap 10.0 :align 'center
                         :padding '(6 0 0 0)
                         :border-top (list 1.0 (egaf-style-get st :border-subtle))
              (egaf-text (nth label-col sel-cells)
                         :width 128.0 :size 11.5 :weight 'semibold
                         :color (egaf-style-get st :accent) :ellipsis t)
              (egaf-slider
               :key (format "inl-sl-%s-%s" sel-id metric)
               :id 'inline-lens-slider
               :flex 1.0 :min 0.0 :max slider-max :step 1.0 :value sel-val
               :on-change (lambda (v)
                            (unless (egaf-sig-peek drag-ceil-sig)
                              (egaf-sig-set drag-ceil-sig slider-max))
                            (egaf-demo-org-lens--set-cell
                             app model sel-id metric (round v) nil))
               :on-commit (lambda (_v)
                            (egaf-sig-set drag-ceil-sig nil)
                            (when (buffer-live-p src-buf)
                              (with-current-buffer src-buf (undo-boundary)))))
              (egaf-text (format "%.0f" sel-val) :width 52.0 :align 'right
                         :size 12.0 :weight 'semibold :font "tabular"
                         :color (egaf-style-get st :accent) :ellipsis nil))))))))

;;;; 4. Interactive Entry Commands

;;;###autoload
(defun egaf-demo-org-lens (&optional backend)
  "Open a live 120 FPS bidirectional GPU lens bound to the Org table at point.
Optional BACKEND overrides the `egfx' backend (e.g. `mock' for ERT tests)."
  (interactive)
  (unless (org-at-table-p)
    (user-error "Place point inside an Org table first (or run M-x egaf-demo-org-lens-sample)"))
  (let* ((src-buf (current-buffer))
         (anchor (copy-marker (org-table-begin)))
         (init-model (egaf-demo-org-lens--read src-buf anchor))
         (init-metric (car (plist-get init-model :num-cols)))
         (mock-p (or (eq backend 'mock)
                     (eq (bound-and-true-p egfx-default-backend) 'mock))))
    (when-let* ((old (egaf-app-find 'egaf-demo-org-lens)))
      (egaf-unmount old))
    (unless mock-p
      (let ((target-win
             (or (get-buffer-window "*egaf-demo-org-lens*")
                 (if (one-window-p t)
                     (split-window-horizontally)
                   (next-window)))))
        (when (and (window-live-p target-win)
                   (not (eq target-win (selected-window))))
          (select-window target-win))))
    (let ((app (egaf-app-open
                :name 'egaf-demo-org-lens
     :buffer "*egaf-demo-org-lens*"
     :backend backend
     :palette :theme
     :state (list :theme egaf-demo-org-lens-default-theme
                  :source-buf src-buf
                  :anchor anchor
                  :metric init-metric
                  :selected 1
                  :query "")
     :on-unmount (lambda (a)
                   (when-let* ((m (egaf-untracked (egaf-get a :anchor))))
                     (when (markerp m) (set-marker m nil))))
     :shortcuts
     (list (cons "+" (lambda (a)
                       (when-let* ((m (egaf-demo-org-lens--read
                                       (egaf-untracked (egaf-get a :source-buf))
                                       (egaf-untracked (egaf-get a :anchor)))))
                         (egaf-demo-org-lens--add-row a m))))
           (cons "D" (lambda (a)
                       (when-let* ((m (egaf-demo-org-lens--read
                                       (egaf-untracked (egaf-get a :source-buf))
                                       (egaf-untracked (egaf-get a :anchor)))))
                         (egaf-demo-org-lens--delete-selected
                          a m (egaf-untracked (egaf-get a :selected 1))))))
           (cons "/" (lambda (a) (egaf-focus a 'lens-search-input)))
           (cons "t" #'egaf-cycle-palette))
     :actions
     (list (list :add-row
                 (lambda (a)
                   (when-let* ((m (egaf-demo-org-lens--read
                                   (egaf-untracked (egaf-get a :source-buf))
                                   (egaf-untracked (egaf-get a :anchor)))))
                     (egaf-demo-org-lens--add-row a m)))
                 :doc "Append a row to the linked Org table" :keys "+")
           (list :delete-row
                 (lambda (a)
                   (when-let* ((m (egaf-demo-org-lens--read
                                   (egaf-untracked (egaf-get a :source-buf))
                                   (egaf-untracked (egaf-get a :anchor)))))
                     (egaf-demo-org-lens--delete-selected
                      a m (egaf-untracked (egaf-get a :selected 1)))))
                 :doc "Delete the selected row from the linked Org table" :keys "D")
           (list :set-metric
                 (lambda (a col-idx) (egaf-set a :metric col-idx))
                 :doc "Switch active visualized numeric column index"))
     :queries
     (list (list :table
                 (lambda (a)
                   (egaf-demo-org-lens--read
                    (egaf-untracked (egaf-get a :source-buf))
                    (egaf-untracked (egaf-get a :anchor))))
                 :doc "Return live parsed Org table model plist"))
                :render (lambda (_a _st _vw _vh)
                          (egaf-demo-org-lens--panel)))))
      (and app (egaf-app-buffer app)))))

;;;###autoload
(defun egaf-demo-org-lens-inline ()
  "Embed a live interactive 120 FPS GPU card inline below the Org table at point."
  (interactive)
  (unless (org-at-table-p)
    (user-error "Place point inside an Org table first"))
  (let* ((src-buf (current-buffer))
         (anchor (copy-marker (org-table-begin)))
         (loc (egaf-demo-org-lens--locate src-buf anchor))
         (init-model (egaf-demo-org-lens--read src-buf anchor))
         (init-metric (car (plist-get init-model :num-cols))))
    (save-excursion
      (goto-char (nth 1 loc))
      (while (looking-at "^[ \t]*#\\+TBLFM:[^\n]*\n?")
        (goto-char (match-end 0)))
      (unless (bolp) (insert "\n"))
      (insert "\n")
      (let ((app (egaf-mount-inline
                  :buffer src-buf
                  :columns 76
                  :rows 14
                  :palette egaf-demo-org-lens-default-theme
                  :state (list :source-buf src-buf
                               :anchor anchor
                               :metric init-metric
                               :selected 1)
                  :render (lambda (_a _st _vw _vh)
                            (egaf-demo-org-lens--inline-card)))))
        (insert "\n")
        app))))

;;;###autoload
(defun egaf-demo-org-lens-sample ()
  "Open a ready-to-play side-by-side `.org' table + live 120 FPS EGAF GPU lens."
  (interactive)
  (let ((buf (get-buffer-create "*Org Lens Sample*")))
    (with-current-buffer buf
      (let ((inhibit-read-only t))
        (erase-buffer)
        (org-mode)
        (insert "#+TITLE: Live Org Table <-> 120 FPS EGAF GPU Lens\n\n"
                "Try any of these live bidirectional workflows:\n"
                "1. Drag the GPU slider on the right -> watch `Hours' & `#+TBLFM:' `Cost' update here!\n"
                "2. Edit any number in this Org table (or press `C-/' undo) -> GPU chart updates live.\n"
                "3. In the GPU window, press `C-x C-q', run `M-x flush-lines RET Archived RET', then `C-c C-c'!\n"
                "4. Or put point in the table and run `M-x egaf-demo-org-lens-inline' for an in-doc card.\n\n"
                "| Stream         | Owner | Hours | Rate | Cost | Progress | Status   |\n"
                "|----------------+-------+-------+------+------+----------+----------|\n"
                "| Metal Renderer | Alice |    42 |  120 | 5040 |       92 | Active   |\n"
                "| Layout Engine  | Bob   |    36 |  110 | 3960 |       85 | Active   |\n"
                "| Spatial DOM    | Carol |    48 |  125 | 6000 |       78 | Review   |\n"
                "| OKLCH Theme    | Dave  |    20 |  105 | 2100 |      100 | Done     |\n"
                "| Legacy Adapter | Eve   |    14 |   95 | 1330 |       30 | Archived |\n"
                "#+TBLFM: $5=$3*$4\n")))
    (switch-to-buffer buf)
    (delete-other-windows)
    (goto-char (point-min))
    (search-forward "| Metal Renderer")
    (egaf-demo-org-lens)))

(provide 'egaf-demo-org-lens)
;;; egaf-demo-org-lens.el ends here
