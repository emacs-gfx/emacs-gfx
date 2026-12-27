;;; evoke-ui.el --- Single unified 120 FPS EGAF view for all Evoke frontdoors -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Pure declarative EGAF rendering serving every Evoke frontdoor through one
;; cohesive visual grammar:
;; - Hub / Domain profiles (`All` with Raycast-style virtualized group headers,
;;   section tabs, Scope Pill, match highlights, live rich preview & actions)
;; - Transparent `completing-read` (`rich` two-pane or `compact` single-pane
;;   with clean prompt header, metadata annotations, and `Full Buffer ↗`)
;; - Cursor `evoke-act` (`at-point` focused preview + single-key action card)

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'egaf)
(require 'evoke-core)
(require 'evoke-session)

(defconst evoke--narrow-breakpoint 720.0
  "Viewport width below which the right preview pane collapses on demand.")

(defun evoke--ui-resolve-icon (item)
  "Resolve built-in EGAF icon symbol for `evoke-item' ITEM."
  (let ((ic (and (evoke-item-p item) (evoke-item-icon item))))
    (cond
     ((and (symbolp ic) ic) ic)
     (t
      (pcase (and (evoke-item-p item) (evoke-item-category item))
        ('buffer 'layers)
        ('file 'code)
        ('project-file 'code)
        ('directory 'folder)
        ('bookmark 'star)
        ('command 'terminal)
        ('symbol 'info)
        ('org-heading 'list)
        ('kill-ring 'sparkles)
        ('grep-line 'search)
        ('git-change 'sliders)
        ('url 'radio)
        (_ 'info))))))

(defun evoke--ui-badge-color (item st)
  "Resolve optional semantic accent color for ITEM's badge from style ST."
  (let ((bc (evoke-item-badge-color item)))
    (cond
     ((and (keywordp bc) (egaf-style-get st bc)) (egaf-style-get st bc))
     ((stringp bc) bc)
     (t nil))))

(defun evoke--ui-title-node (title spans base-px is-sel fg accent)
  "Render candidate TITLE with optional match SPANS highlighted in ACCENT."
  (let ((safe-title (or title "")))
    (if (or (null spans) (string-empty-p safe-title))
        (egaf-text safe-title
                   :size (- base-px 0.5)
                   :weight (if is-sel 'semibold 'normal)
                   :color fg
                   :ellipsis t)
      (let* ((max-len 68)
             (trunc (> (length safe-title) max-len))
             (txt (if trunc (concat (substring safe-title 0 (1- max-len)) "…") safe-title))
             (tlen (length txt))
             (pos 0)
             (segs nil))
        (dolist (sp spans)
          (let ((s (max pos (min tlen (car sp))))
                (e (max pos (min tlen (cdr sp)))))
            (when (> s pos)
              (push (list :text (substring txt pos s)
                          :weight (if is-sel 'semibold 'normal)
                          :color fg)
                    segs))
            (when (> e s)
              (push (list :text (substring txt s e)
                          :weight 'bold
                          :color accent)
                    segs))
            (setq pos (max pos e))))
        (when (< pos tlen)
          (push (list :text (substring txt pos tlen)
                      :weight (if is-sel 'semibold 'normal)
                      :color fg)
                segs))
        (apply #'egaf-rich-text
               :size (- base-px 0.5)
               :color fg
               :line-height 1.15
               :width 'fill
               (nreverse segs))))))

(defun evoke--ui-placeholder (session)
  "Compute contextual search placeholder for SESSION."
  (or (evoke-session-placeholder session)
      (cond
       ((evoke-session-prompt session)
        (format "Filter %s…" (string-trim-right (evoke-session-prompt session) "[: \t]+")))
       (t
        (let ((scope (or (evoke-session-narrow-source session)
                         (evoke-session-scope session))))
          (if (eq scope 'all)
              "Type to search, or b / f / r / m / o / y / / / > / g + Space…"
            (if-let* ((sdef (evoke-source-get scope)))
                (if (evoke--source-def-async sdef)
                    (format "Search %s (use # to refine)…"
                            (downcase (evoke--source-def-title sdef)))
                  (format "Filter %s…" (downcase (evoke--source-def-title sdef))))
              "Type to filter…")))))))

(defun evoke--ui-render-header-bar (session st base-px narrow-p)
  "Render Row 1: section tabs (or completing-read prompt) + Export CTA."
  (let* ((sections (evoke-session-sections session))
         (prompt (evoke-session-prompt session))
         (active-scope (or (evoke-session-narrow-source session)
                           (evoke-session-scope session)))
         (elev (egaf-style-get st :surface-elevated))
         (surf2 (egaf-style-get st :surface-2))
         (hov (egaf-style-get st :surface-hover))
         (bdr-sub (egaf-style-get st :border-subtle))
         (fg (egaf-style-get st :text))
         (fg-sec (egaf-style-get st :text-secondary))
         (accent (egaf-style-get st :accent))
         (mark-n (hash-table-count (evoke-session-marks session)))
         (has-items (not (null (evoke-session-items session)))))
    (egaf-hstack
     :key 'evoke-section-bar :id 'evoke-section-bar
     :width 'fill :height 40.0 :padding '(0 12) :gap 4.0 :align 'center
     :border-bottom (list 1.0 bdr-sub)
     (cond
      (sections
       (mapcar
        (lambda (pair)
          (let* ((sc-sym (car pair))
                 (sc-lbl (cdr pair))
                 (is-cur (eq active-scope sc-sym))
                 (sc-id (intern (format "evoke-sec-%s" sc-sym))))
            (egaf-box
             :key sc-id :id sc-id
             :height 26.0 :padding '(0 9) :radius 6.0
             :align 'center :justify 'center :cursor 'pointer :flex-shrink 0.0
             :bg (if is-cur elev 'transparent)
             :border (when is-cur (list 1.0 bdr-sub))
             :hover (unless is-cur (list :bg hov))
             :on-click (lambda (_e) (evoke--session-set-scope session sc-sym))
             (egaf-text sc-lbl
                        :size (- base-px 1.2)
                        :weight (if is-cur 'semibold 'normal)
                        :color (if is-cur fg fg-sec)
                        :ellipsis nil))))
        sections))
      (t
       (egaf-hstack
        :gap 8.0 :align 'center :overflow 'hidden
        (egaf-icon 'sparkles :size 13.5 :color accent)
        (egaf-text (or prompt (evoke-session-title session) "Evoke")
                   :size (- base-px 0.5) :weight 'semibold :color fg :ellipsis t))))
     (egaf-spacer)
     (when (> mark-n 0)
       (egaf-hstack
        :key 'evoke-mark-pill :height 22.0 :padding '(0 8) :gap 4.0 :radius 99.0
        :align 'center :justify 'center :flex-shrink 0.0
        :bg (egaf-color-alpha accent 0.16)
        (egaf-box :width 5.5 :height 5.5 :radius 99.0 :bg accent :flex-shrink 0.0)
        (egaf-text (format "%d marked" mark-n)
                   :size (- base-px 2.5) :weight 'semibold :color accent)))
     (when (and narrow-p (eq (evoke-session-layout-mode session) 'rich))
       (let ((pv-on (evoke-session-preview-visible-p session)))
         (egaf-box
          :key 'evoke-btn-preview-toggle :id 'evoke-btn-preview-toggle
          :height 24.0 :padding '(0 8) :radius 6.0
          :align 'center :justify 'center :cursor 'pointer :flex-shrink 0.0
          :bg (if pv-on (egaf-color-alpha accent 0.18) surf2)
          :hover (list :bg hov)
          :on-click (lambda (_e)
                      (setf (evoke-session-preview-visible-p session) (not pv-on))
                      (evoke--session-bump session))
          (egaf-text (if pv-on "List" "Preview")
                     :size (- base-px 2.0) :weight 'semibold
                     :color (if pv-on accent fg-sec)))))
     (when has-items
       (egaf-box
        :key 'evoke-btn-export :id 'evoke-btn-export
        :height 24.0 :padding '(0 9) :radius 6.0
        :align 'center :justify 'center :cursor 'pointer :flex-shrink 0.0
        :bg surf2 :hover (list :bg hov)
        :on-click (lambda (_e) (evoke--session-export session))
        (egaf-text "Full Buffer ↗"
                   :size (- base-px 2.0) :weight 'semibold :color fg-sec))))))

(defun evoke--ui-render-search-bar (session app st base-px)
  "Render Row 2: search icon, optional Scope Pill chip, and live IME input."
  (let* ((in-bg (egaf-style-get st :input-bg))
         (surf2 (egaf-style-get st :surface-2))
         (hov (egaf-style-get st :surface-hover))
         (bdr (egaf-style-get st :border))
         (bdr-sub (egaf-style-get st :border-subtle))
         (fg (egaf-style-get st :text))
         (fg-mut (egaf-style-get st :text-muted))
         (fg-sub (egaf-style-get st :text-subtle))
         (accent (egaf-style-get st :accent))
         (narrow (evoke-session-narrow-source session))
         (narrow-def (and narrow (evoke-source-get narrow)))
         (query (or (egaf-get app :query) ""))
         (has-q (not (string-empty-p query)))
         (loading (evoke-session-loading-p session)))
    (egaf-hstack
     :key 'evoke-search-row :id 'evoke-search-row
     :width 'fill :height 48.0 :padding '(0 12) :gap 8.0 :align 'center
     :border-bottom (list 1.0 bdr-sub)
     (egaf-hstack
      :key 'evoke-search-shell :id 'evoke-search-shell
      :flex 1.0 :height 32.0 :padding '(0 8 0 10) :gap 6.0
      :align 'center :radius 7.0 :bg in-bg
      :border (list 1.0 (if (or has-q narrow-def) (egaf-color-alpha accent 0.55) bdr))
      (egaf-icon 'search :size 13.5 :color (if (or has-q narrow-def) accent fg-mut))
      (when narrow-def
        (egaf-hstack
         :key 'evoke-scope-pill :id 'evoke-scope-pill
         :height 21.0 :padding '(0 6 0 7) :gap 4.0 :radius 5.0
         :align 'center :justify 'center :flex-shrink 0.0 :cursor 'pointer
         :bg (egaf-color-alpha accent 0.18)
         :on-click (lambda (_e) (evoke--session-clear-narrow session))
         (egaf-text (evoke--source-def-title narrow-def)
                    :size (- base-px 2.0) :weight 'semibold :color accent)
         (egaf-icon 'close :size 8.5 :color accent)))
      (egaf-editable
       :key 'evoke-search-input :id 'evoke-search-input
       :flex 1.0 :height 26.0 :padding '(0 2)
       :no-focus-ring t
       :model (egaf-bind app :query)
       :placeholder (evoke--ui-placeholder session)
       :size base-px :color fg
       :placeholder-color fg-sub
       :caret-color accent
       :on-change (lambda (txt) (evoke--session-on-query-change session txt))
       :on-submit (lambda (_txt) (evoke--session-submit session nil)))
      (when loading
        (egaf-box :key 'evoke-loading-dot :width 7.0 :height 7.0
                  :radius 99.0 :bg accent :flex-shrink 0.0))
      (if has-q
          (egaf-box
           :key 'evoke-search-clear :id 'evoke-search-clear
           :width 18.0 :height 18.0 :radius 4.0 :flex-shrink 0.0
           :align 'center :justify 'center :cursor 'pointer
           :bg surf2 :hover (list :bg hov)
           :on-click (lambda (_e)
                       (evoke--session-set-query-text session "")
                       (evoke--session-on-query-change session ""))
           (egaf-icon 'close :size 9.0 :color fg-mut))
        (egaf-box
         :key 'evoke-search-hint :height 18.0 :padding '(0 5) :radius 4.0
         :align 'center :justify 'center :flex-shrink 0.0 :bg surf2
         (egaf-text "/" :size (- base-px 2.5) :color fg-mut)))))))

(defun evoke--ui-render-display-row (session st base-px entry _vidx)
  "Render a single virtualized display ENTRY (group header or candidate row)."
  (if (eq (car-safe entry) :evoke-group)
      (let* ((gtitle (nth 1 entry))
             (gcnt (nth 2 entry))
             (bdr-sub (egaf-style-get st :border-subtle))
             (fg-sub (egaf-style-get st :text-subtle))
             (gid (intern (format "evoke-grp-%s" gtitle))))
        (egaf-hstack
         :key gid :id gid
         :width 'fill :height evoke--row-height :padding '(14 10 4 10)
         :gap 8.0 :align 'center
         (egaf-text (upcase gtitle) :size (- base-px 3.0) :weight 'bold :color fg-sub)
         (egaf-text (format "%d" gcnt) :size (- base-px 3.2) :color fg-sub)
         (egaf-box :flex 1.0 :height 1.0 :bg bdr-sub)))
    (let* ((idx (car entry))
           (it (cdr entry))
           (is-sel (= idx (evoke-session-selected-idx session)))
           (marked (not (null (gethash (evoke-item-id it) (evoke-session-marks session)))))
           (elev (egaf-style-get st :surface-elevated))
           (surf2 (egaf-style-get st :surface-2))
           (hov (egaf-style-get st :surface-hover))
           (bdr-sub (egaf-style-get st :border-subtle))
           (fg (egaf-style-get st :text))
           (fg-sec (egaf-style-get st :text-secondary))
           (fg-mut (egaf-style-get st :text-muted))
           (accent (egaf-style-get st :accent))
           (bcol (evoke--ui-badge-color it st))
           (row-id (intern (format "evoke-row-%d" idx)))
           (sub (or (evoke-item-subtitle it) ""))
           (badge (or (evoke-item-badge it) "")))
      (egaf-box
       :key row-id :width 'fill :height evoke--row-height :padding '(2 0)
       (egaf-hstack
        :id row-id :width 'fill :height (- evoke--row-height 4.0)
        :padding '(0 10) :gap 9.0 :radius 7.0 :align 'center :cursor 'pointer
        :bg (cond (is-sel elev)
                  (marked (egaf-color-alpha accent 0.09))
                  (t 'transparent))
        :border (cond (is-sel (list 1.0 bdr-sub))
                      (marked (list 1.0 (egaf-color-alpha accent 0.35)))
                      (t nil))
        :hover (unless is-sel (list :bg hov))
        :on-pointer-move (lambda (ev) (evoke--session-pointer-hover session idx ev))
        :on-click (lambda (_ev)
                    (setf (evoke-session-selected-idx session) idx)
                    (evoke--session-submit session nil))
        (when marked
          (egaf-box :width 5.5 :height 5.5 :radius 99.0 :bg accent :flex-shrink 0.0))
        (egaf-icon (evoke--ui-resolve-icon it)
                   :size 15.0
                   :color (if is-sel accent fg-sec))
        (egaf-vstack
         :flex 1.0 :gap 1.0 :overflow 'hidden
         (evoke--ui-title-node (evoke-item-title it)
                               (evoke-item-match-spans it)
                               base-px is-sel fg accent)
         (unless (string-empty-p sub)
           (egaf-text sub :size (- base-px 2.2) :color fg-mut :ellipsis t)))
        (unless (string-empty-p badge)
          (egaf-hstack
           :height 20.0 :padding '(0 7) :gap 4.0 :radius 5.0
           :align 'center :justify 'center :flex-shrink 0.0
           :bg (if bcol (egaf-color-alpha bcol 0.15) surf2)
           (when bcol
             (egaf-box :width 5.0 :height 5.0 :radius 99.0 :bg bcol :flex-shrink 0.0))
           (egaf-text badge :size (- base-px 2.6) :weight 'semibold :color fg-sec))))))))

(defun evoke--ui-render-action-palette (session item st base-px &optional at-point-p)
  "Render in-place Action Palette (`C-.') or `act-at-point' action list for ITEM."
  (let* ((acts (plist-get (evoke-actions-for item) :all))
         (sel-a (evoke-session-action-idx session))
         (elev (egaf-style-get st :surface-elevated))
         (surf2 (egaf-style-get st :surface-2))
         (hov (egaf-style-get st :surface-hover))
         (bdr-sub (egaf-style-get st :border-subtle))
         (fg (egaf-style-get st :text))
         (fg-sec (egaf-style-get st :text-secondary))
         (fg-mut (egaf-style-get st :text-muted))
         (accent (egaf-style-get st :accent))
         (danger (egaf-style-get st :danger))
         (i -1))
    (egaf-vstack
     :key 'evoke-action-palette :id 'evoke-action-palette
     :width 'fill :height 'fill :gap 7.0
     (unless at-point-p
       (egaf-hstack
        :width 'fill :align 'center :justify 'between
        (egaf-text "Actions (press key)" :size (- base-px 0.5) :weight 'bold :color fg)
        (egaf-box
         :id 'evoke-act-back :height 22.0 :padding '(0 7) :radius 5.0
         :align 'center :justify 'center :cursor 'pointer
         :bg surf2 :hover (list :bg hov)
         :on-click (lambda (_e) (evoke--session-toggle-action-menu session))
         (egaf-text "Back (ESC)" :size (- base-px 2.5) :color fg-sec))))
     (unless at-point-p
       (egaf-text (or (evoke-item-title item) "")
                  :size (- base-px 2.0) :color fg-mut :ellipsis t))
     (egaf-scroll
      :scroll-id 'evoke-action-scroll :width 'fill :flex 1.0 :show-scrollbar t
      (egaf-vstack
       :width 'fill :gap 3.0
       (mapcar
        (lambda (act)
          (setq i (1+ i))
          (let* ((idx i)
                 (is-sel (= idx sel-a))
                 (dng (evoke--action-def-danger act))
                 (key (evoke--action-def-key act)))
            (egaf-hstack
             :key (intern (format "evoke-act-%d" idx))
             :id (intern (format "evoke-act-%d" idx))
             :width 'fill :height 30.0 :padding '(0 10) :gap 8.0 :radius 6.0
             :align 'center :justify 'between :cursor 'pointer
             :bg (cond ((and is-sel dng) (egaf-color-alpha danger 0.20))
                       (is-sel elev)
                       (t 'transparent))
             :border (when is-sel (list 1.0 bdr-sub))
             :hover (unless is-sel (list :bg hov))
             :on-click (lambda (_e) (evoke--session-run-action session act))
             (egaf-text (evoke--action-def-label act)
                        :size (- base-px 1.0)
                        :weight (if is-sel 'semibold 'normal)
                        :color (cond (dng danger) (is-sel accent) (t fg)))
             (when (and (stringp key) (not (string-empty-p key)))
               (egaf-box
                :height 18.0 :padding '(0 6) :radius 4.0
                :align 'center :justify 'center :bg surf2
                (egaf-text key :size (- base-px 2.8) :color fg-mut))))))
        acts))))))

(defun evoke--ui-render-action-buttons (session item st base-px)
  "Render bottom quick-action button grid for ITEM."
  (let* ((resolved (evoke-actions-for item))
         (prim (plist-get resolved :primary))
         (quick (plist-get resolved :quick))
         (more (plist-get resolved :more))
         (ret-p (eq (evoke-session-outcome session) 'return))
         (q1 (nth 0 quick))
         (q2 (nth 1 quick))
         (q3 (nth 2 quick))
         (surf2 (egaf-style-get st :surface-2))
         (hov (egaf-style-get st :surface-hover))
         (bdr (egaf-style-get st :border))
         (bdr-sub (egaf-style-get st :border-subtle))
         (fg-sec (egaf-style-get st :text-secondary))
         (danger (egaf-style-get st :danger))
         (cta-bg (egaf-style-get st :cta-bg))
         (cta-hov (egaf-style-get st :cta-hover))
         (cta-fg (egaf-style-get st :cta-text))
         (fmt-lbl (lambda (act)
                    (let ((k (evoke--action-def-key act)))
                      (if (and (stringp k) (not (string-empty-p k))
                               (not (string= k "RET")))
                          (format "%s (%s)" (evoke--action-def-label act) k)
                        (evoke--action-def-label act))))))
    (egaf-vstack
     :key 'evoke-action-buttons :width 'fill :gap 6.0 :flex-shrink 0.0
     (when (or ret-p prim q1)
       (egaf-hstack
        :width 'fill :gap 8.0
        (when (or ret-p prim)
          (egaf-box
           :id 'evoke-btn-primary :height 32.0 :flex 1.0 :radius 7.0
           :align 'center :justify 'center :cursor 'pointer
           :bg cta-bg :border (list 1.0 bdr) :hover (list :bg cta-hov)
           :on-click (lambda (_e)
                       (if ret-p
                           (evoke--session-submit session nil)
                         (evoke--session-run-action session prim)))
           (egaf-text (if ret-p "Select" (evoke--action-def-label prim))
                      :size (- base-px 1.0) :weight 'semibold
                      :color cta-fg :ellipsis nil)))
        (when q1
          (egaf-box
           :id 'evoke-btn-q1 :height 32.0 :flex 1.0 :radius 7.0
           :align 'center :justify 'center :cursor 'pointer
           :bg surf2 :border (list 1.0 bdr-sub) :hover (list :bg hov)
           :on-click (lambda (_e) (evoke--session-run-action session q1))
           (egaf-text (evoke--action-def-label q1)
                      :size (- base-px 1.0) :weight 'semibold
                      :color fg-sec :ellipsis nil)))))
     (when (or q2 q3 more)
       (egaf-hstack
        :width 'fill :gap 8.0
        (when q2
          (let ((dng (evoke--action-def-danger q2)))
            (egaf-box
             :id 'evoke-btn-q2 :height 26.0 :flex 1.0 :radius 6.0
             :align 'center :justify 'center :cursor 'pointer
             :bg surf2
             :hover (list :bg (if dng (egaf-color-alpha danger 0.18) hov))
             :on-click (lambda (_e) (evoke--session-run-action session q2))
             (egaf-text (funcall fmt-lbl q2)
                        :size (- base-px 2.2) :color (if dng danger fg-sec)
                        :ellipsis t))))
        (when q3
          (let ((dng (evoke--action-def-danger q3)))
            (egaf-box
             :id 'evoke-btn-q3 :height 26.0 :flex 1.0 :radius 6.0
             :align 'center :justify 'center :cursor 'pointer
             :bg surf2
             :hover (list :bg (if dng (egaf-color-alpha danger 0.18) hov))
             :on-click (lambda (_e) (evoke--session-run-action session q3))
             (egaf-text (funcall fmt-lbl q3)
                        :size (- base-px 2.2) :color (if dng danger fg-sec)
                        :ellipsis t))))
        (when (and more (not (and q2 q3)))
          (egaf-box
           :id 'evoke-btn-more :height 26.0 :flex 1.0 :radius 6.0
           :align 'center :justify 'center :cursor 'pointer
           :bg surf2 :hover (list :bg hov)
           :on-click (lambda (_e) (evoke--session-toggle-action-menu session))
           (egaf-text "More (C-.)"
                      :size (- base-px 2.2) :color fg-sec))))))))

(defun evoke--ui-render-preview-pane (session st base-px pane-width)
  "Render right pane: fast header + debounced rich preview + actions."
  (let* ((item (evoke--session-selected-item session))
         (in-bg (egaf-style-get st :input-bg))
         (bdr-sub (egaf-style-get st :border-subtle))
         (fg-mut (egaf-style-get st :text-muted)))
    (egaf-vstack
     :key 'evoke-preview-pane :id 'evoke-preview-pane
     :width pane-width :height 'fill :padding 12.0 :gap 10.0
     :bg in-bg :border-left (when (numberp pane-width) (list 1.0 bdr-sub))
     :flex-shrink 0.0 :overflow 'hidden
     (cond
      ((null item)
       (egaf-vstack :width 'fill :height 'fill :align 'center :justify 'center
         (egaf-text "Select an item to preview" :size (- base-px 1.5) :color fg-mut)))
      ((evoke-session-action-menu-p session)
       (evoke--ui-render-action-palette session item st base-px))
      (t
       (let* ((pdef (evoke-previewer-get (evoke-item-category item)))
              (fast-fn (and pdef (evoke--previewer-def-fast pdef)))
              (fast-node (when (functionp fast-fn)
                           (ignore-errors (funcall fast-fn item st))))
              (rich (and (equal (evoke-session-preview-item-id session)
                                (evoke-item-id item))
                         (evoke-session-preview-rich-node session))))
         (list
          fast-node
          (egaf-scroll
           :key 'evoke-preview-scroll :scroll-id 'evoke-preview-scroll
           :width 'fill :flex 1.0 :show-scrollbar t
           (cond
            ((eq rich 'loading)
             (egaf-vstack :width 'fill :gap 8.0 :padding '(4 0)
               (egaf-ui-skeleton :width 'fill :height 12.0 :lines 4 :gap 8.0 :animate nil)))
            ((egaf-node-p rich) rich)
            (t (egaf-spacer))))
          (evoke--ui-render-action-buttons session item st base-px))))))))

(defun evoke--ui-footer-hints (session)
  "Build dynamic shortcut hint string for SESSION's footer."
  (cond
   ((eq (evoke-session-mode session) 'act-at-point)
    "Press action key · ↑/↓ Move · RET Execute · ESC Close")
   ((evoke-session-action-menu-p session)
    "Press action key · ↑/↓ Move · RET Execute · ESC Back")
   ((eq (evoke-session-outcome session) 'return)
    (if (evoke-session-path-mode-p session)
        "↑/↓ Move · TAB Complete · DEL Up Dir · RET Select · C-RET Raw · C-. Actions · ESC Quit"
      "↑/↓ Move · RET Select · C-RET Raw · C-. Actions · M-e Export · ESC Quit"))
   (t
    (let* ((item (evoke--session-selected-item session))
           (parts (list "↑/↓ Move" "TAB Section")))
      (when item
        (let* ((resolved (evoke-actions-for item))
               (prim (plist-get resolved :primary))
               (quick (plist-get resolved :quick)))
          (when prim
            (setq parts (append parts (list (format "RET %s" (evoke--action-def-label prim))))))
          (dolist (q quick)
            (when-let* ((k (evoke--action-def-key q)))
              (setq parts (append parts (list (format "%s %s" k (evoke--action-def-label q)))))))))
      (setq parts (append parts (list "C-. Actions" "C-SPC Mark" "M-r Hist" "ESC Close")))
      (string-join parts " · ")))))

(defun evoke--ui-render-act-at-point (session st base-px)
  "Render compact cursor-anchored `evoke-act' card (target preview + actions)."
  (let* ((item (evoke--session-selected-item session))
         (surf (egaf-style-get st :surface-chrome))
         (bdr (egaf-style-get st :border))
         (bdr-sub (egaf-style-get st :border-subtle))
         (fg-mut (egaf-style-get st :text-muted))
         (pdef (and item (evoke-previewer-get (evoke-item-category item))))
         (fast-fn (and pdef (evoke--previewer-def-fast pdef)))
         (fast-node (when (and item (functionp fast-fn))
                      (ignore-errors (funcall fast-fn item st)))))
    (egaf-vstack
     :key 'evoke-root :id 'evoke-root
     :width 'fill :height 'fill :bg surf :border (list 1.0 bdr)
     :radius 10.0 :overflow 'hidden
     (when fast-node
       (egaf-box :width 'fill :padding '(10 12) :border-bottom (list 1.0 bdr-sub)
         fast-node))
     (egaf-box :width 'fill :flex 1.0 :padding '(8 10) :overflow 'hidden
       (when item
         (evoke--ui-render-action-palette session item st base-px t)))
     (egaf-hstack
      :key 'evoke-footer :id 'evoke-footer
      :width 'fill :height 26.0 :padding '(0 12) :align 'center
      :border-top (list 1.0 bdr-sub)
      (egaf-text (evoke--ui-footer-hints session)
                 :size (- base-px 2.8) :color fg-mut :ellipsis t)))))

(defun evoke--ui-render (session app st vw _vh)
  "Top-level pure declarative EGAF render function for SESSION."
  (let* ((_rev (egaf-get app :rev 0))
         (base-px 13.0))
    (if (eq (evoke-session-mode session) 'act-at-point)
        (evoke--ui-render-act-at-point session st base-px)
      (let* ((surf (egaf-style-get st :surface-chrome))
             (bdr (egaf-style-get st :border))
             (bdr-sub (egaf-style-get st :border-subtle))
             (fg-sec (egaf-style-get st :text-secondary))
             (fg-mut (egaf-style-get st :text-muted))
             (items (evoke-session-items session))
             (rows (evoke-session-display-rows session))
             (n (length items))
             (narrow-p (< (float vw) evoke--narrow-breakpoint))
             (rich-layout (eq (evoke-session-layout-mode session) 'rich))
             (show-right (and rich-layout
                              (or (not narrow-p)
                                  (evoke-session-preview-visible-p session)
                                  (evoke-session-action-menu-p session))))
             (show-left (or (not narrow-p) (not show-right)))
             (right-w (cond ((not show-right) nil)
                            (narrow-p 'fill)
                            ((< (float vw) 800.0) 272.0)
                            (t 312.0))))
        (egaf-vstack
         :key 'evoke-root :id 'evoke-root
         :width 'fill :height 'fill
         :bg surf :border (list 1.0 bdr) :radius 10.0 :overflow 'hidden
         (evoke--ui-render-header-bar session st base-px narrow-p)
         (evoke--ui-render-search-bar session app st base-px)
         (egaf-hstack
          :key 'evoke-body :id 'evoke-body
          :width 'fill :flex 1.0 :overflow 'hidden
          (when show-left
            (egaf-scroll
             :key 'evoke-list-scroll :id 'evoke-list-scroll
             :scroll-id 'evoke-list-scroll
             :flex 1.0 :height 'fill :padding '(6 8) :show-scrollbar t
             :virtual-items rows
             :item-height evoke--row-height
             :overscan 6
             :empty-node
             (egaf-vstack
              :key 'evoke-empty :width 'fill :height 250.0
              :align 'center :justify 'center :gap 6.0
              (egaf-text (if (evoke-session-loading-p session)
                             "Searching…"
                           "No matching items")
                         :size base-px :weight 'semibold :color fg-sec)
              (egaf-text (if (eq (evoke-session-outcome session) 'return)
                             "Press C-RET to submit your raw input"
                           "Try another query or press TAB to switch section")
                         :size (- base-px 1.5) :color fg-mut))
             :render-item
             (lambda (entry vidx)
               (evoke--ui-render-display-row session st base-px entry vidx))))
          (when show-right
            (evoke--ui-render-preview-pane session st base-px right-w)))
         (egaf-hstack
          :key 'evoke-footer :id 'evoke-footer
          :width 'fill :height 28.0 :padding '(0 12) :gap 12.0
          :justify 'between :align 'center
          :border-top (list 1.0 bdr-sub)
          (egaf-text (evoke--ui-footer-hints session)
                     :size (- base-px 2.5) :color fg-mut :ellipsis t)
          (egaf-text (format "%d %s" n (if (= n 1) "item" "items"))
                     :size (- base-px 2.2) :color fg-sec :flex-shrink 0.0)))))))

(provide 'evoke-ui)
;;; evoke-ui.el ends here
