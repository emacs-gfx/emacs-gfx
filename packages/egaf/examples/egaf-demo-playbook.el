;;; egaf-demo-playbook.el --- 7-stage live Elisp x 120 FPS GPU playbook -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Kinney Zhang
;; Author: Kinney Zhang <vhkdzszh@gmail.com>
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Systematic interactive demonstration of how Emacs Lisp operates, inspects,
;; extends, hot-patches, and composes a 120 FPS native GPU application.
;;
;; Run `M-x egaf-demo-playbook' to open a side-by-side workbench:
;; - Left pane (`*EGAF Elisp Playbook*', `org-mode'): a 7-stage progressive
;;   literate playbook where every stage explains one architectural dimension
;;   and provides runnable `#+begin_src emacs-lisp' blocks (`C-c C-c' with
;;   zero confirmation prompt).
;; - Right pane (`*egaf-demo-studio*', 120 FPS GPU `egaf-defapp'): a live
;;   target workbench exposing reactive state, O(1) GPU pulse bars, an
;;   isolated `egaf-defcomponent' hero strip, a virtualized `egaf-data-table'
;;   with Spatial Buffer `egaf-dom' reconciliation, and a Magit-style `?'
;;   `transient' control panel.
;;
;; Seven Progressive Stages Covered:
;;   Stage 1 (D1/D2): Headless boot, pure-Lisp RPC (`egaf-app-query' /
;;                    `egaf-app-call'), reactive `egaf-watch', and zero-loss
;;                    promotion to a live 120 FPS GPU window.
;;   Stage 2 (D2/D1): 3-line Org table <-> GPU bidirectional data pipe plus
;;                    single-char atomic pixel-box inline embedding
;;                    (`egaf-mount-inline').
;;   Stage 3 (D4):    Spatial Buffer isomorphism (`egaf-dom-object-at',
;;                    `C-s', `avy', bimodal `M-w'/`C-y') and programmatic
;;                    text-algebra surgery (`egaf-dom-apply-edit').
;;   Stage 4 (D3):    Live UI geometry introspection (`egaf-app-nodes') and
;;                    zero-focus-steal automation (`egaf-app-click',
;;                    `egaf-app-set-input').
;;   Stage 5 (D5):    Non-invasive user extensions (`egaf-register-action',
;;                    `egaf-register-query' auto-growing `?' `transient'),
;;                    AOP `egaf-after-action-hook', and external 120 FPS GPU
;;                    HUD injection (`egaf-overlay-set').
;;   Stage 6 (D5/D6): Live aesthetic/OKLCH morphing (`egaf-set-style'),
;;                    zero-restart `egaf-defcomponent' hot-swapping, and O(1)
;;                    retained GPU scene patching (`egaf-scene-patch-batch').
;;   Stage 7 (D6):    Cross-surface Lisp pipeline combining custom queries,
;;                    zero-disk hardware GPU `egfx-snapshot', and structured
;;                    Org report generation (`egaf-open-text-view').

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'org)
(require 'org-table)
(require 'ob)
(require 'ob-emacs-lisp)
(require 'egfx)
(require 'egaf)

(defgroup egaf-demo-playbook nil
  "Interactive 7-stage Elisp x 120 FPS GPU live playbook."
  :group 'applications
  :prefix "egaf-demo-")

(defcustom egaf-demo-studio-default-theme 'emacs
  "Default palette for `egaf-demo-studio' (`emacs', `dark', or `light')."
  :type '(choice (const emacs) (const dark) (const light))
  :group 'egaf-demo-playbook)

(defvar egaf-demo-playbook--audit-log nil
  "Recent actions captured by Stage 5's `egaf-after-action-hook' demo.")

(defvar egaf-demo-playbook--watch-stop nil
  "Cleanup closure for Stage 1's reactive `egaf-watch' subscription.")

(defvar egaf-demo-playbook--last-watch nil
  "Latest `(OLD -> NEW)' selection transition recorded by Stage 1's watcher.")

;;;; 1. Target 120 FPS GPU Application (`egaf-demo-studio')

(defun egaf-demo-studio--default-items ()
  "Return initial pipeline stage items for `egaf-demo-studio'."
  (list (list :id 1 :name "SDF Vector Pass"     :layer "gpu"   :load 86 :ms 0.34 :status "Active")
        (list :id 2 :name "Glyph Atlas Cache"   :layer "gpu"   :load 72 :ms 0.21 :status "Active")
        (list :id 3 :name "Spatial Span Index"  :layer "dom"   :load 64 :ms 0.18 :status "Active")
        (list :id 4 :name "OKLCH Face Synth"    :layer "emacs" :load 58 :ms 0.12 :status "Pinned")
        (list :id 5 :name "Action Transient Bus":layer "emacs" :load 45 :ms 0.09 :status "Active")
        (list :id 6 :name "Legacy X11 Blitter"  :layer "gpu"   :load 16 :ms 1.85 :status "Archived")))

(defun egaf-demo-studio--initial-state ()
  "Construct initial reactive state plist for `egaf-demo-studio'."
  (list :theme egaf-demo-studio-default-theme
        :tab 'all
        :query ""
        :selected 1
        :next-id 7
        :items (egaf-demo-studio--default-items)))

(defun egaf-demo-studio--visible-items (items tab)
  "Filter ITEMS by active layer symbol TAB (`all', `gpu', `dom', `emacs')."
  (if (or (null tab) (eq tab 'all))
      items
    (let ((want (symbol-name tab)))
      (cl-remove-if-not (lambda (it) (equal (plist-get it :layer) want))
                        items))))

(defun egaf-demo-studio--parse-dom-line (txt next-id)
  "Parse a typed `C-x C-q' line TXT into a new task plist with NEXT-ID."
  (let* ((parts (and (string-match-p "|" txt)
                     (mapcar #'string-trim
                             (split-string (string-trim txt "[ \t|]+" "[ \t|]+")
                                           "|"))))
         (name (or (car parts) (string-trim txt)))
         (layer (let ((l (downcase (or (nth 1 parts) "gpu"))))
                  (if (member l '("gpu" "dom" "emacs")) l "gpu")))
         (load (max 0 (min 100 (string-to-number (or (nth 2 parts) "70")))))
         (status (or (nth 3 parts) "Active")))
    (list :id next-id :name (if (string-empty-p name) "Custom Stage" name)
          :layer layer :load load :ms 0.25 :status status)))

(defun egaf-demo-studio--commit-dom (app diff)
  "Reconcile Spatial Buffer `C-x C-q' / `egaf-dom-apply-edit' DIFF onto APP."
  (let ((nid (egaf-untracked (egaf-get app :next-id 10)))
        (out nil))
    (dolist (sp (plist-get diff :items))
      (pcase (plist-get sp :kind)
        (:existing
         (let ((cp (copy-sequence (plist-get sp :object))))
           (when (plist-get sp :changed)
             (setq cp (plist-put cp :name (plist-get sp :text))))
           (push cp out)))
        (:inserted-object
         (let ((cp (copy-sequence (plist-get sp :object))))
           (setq cp (plist-put cp :id nid)
                 nid (1+ nid))
           (push cp out)))
        (:inserted-text
         (push (egaf-demo-studio--parse-dom-line (plist-get sp :text) nid) out)
         (setq nid (1+ nid)))))
    (setq out (nreverse out))
    (egaf-batch
      (egaf-set app :items out)
      (egaf-set app :next-id nid)
      (when out
        (let ((cur (egaf-untracked (egaf-get app :selected))))
          (unless (cl-find cur out :key (lambda (r) (plist-get r :id)))
            (egaf-set app :selected (plist-get (car out) :id))))))
    (egaf-notify app (format "Reconciled %d pipeline stages" (length out))
                 :variant 'success)))

(defun egaf-demo-studio--default-hero-view (items total avg)
  "Render baseline telemetry banner for ITEMS, TOTAL, and AVG."
  (let* ((st (egaf-use-style))
         (loads (or (mapcar (lambda (r) (float (or (plist-get r :load) 0)))
                            items)
                    '(0.0))))
    (egaf-hstack :id 'studio-hero :width 'fill :gap 14.0
                 :padding '(8 14 10 14) :align 'center :flex-shrink 0.0
                 :bg (egaf-style-get st :surface)
                 :border-bottom (list 1.0 (egaf-style-get st :border))
      ;; 4 retained GPU pulse bars addressable in O(1) via `egaf-scene-patch-batch'
      (egaf-vstack :dom-ignore t :width 68.0 :gap 4.0 :align 'center
                   :flex-shrink 0.0
        (egaf-hstack :height 36.0 :gap 4.0 :align 'end
          (egaf-box :id 'studio-pulse-1 :width 8.0 :height 16.0 :radius 3.0
                    :bg (egaf-style-get st :accent))
          (egaf-box :id 'studio-pulse-2 :width 8.0 :height 28.0 :radius 3.0
                    :bg (egaf-style-get st :accent))
          (egaf-box :id 'studio-pulse-3 :width 8.0 :height 20.0 :radius 3.0
                    :bg (egaf-style-get st :accent))
          (egaf-box :id 'studio-pulse-4 :width 8.0 :height 32.0 :radius 3.0
                    :bg (egaf-style-get st :accent)))
        (egaf-text "O(1) GPU" :size 10.0 :font "tabular"
                   :color (egaf-style-get st :text-muted) :ellipsis nil))
      (egaf-box :flex 1.0
        (egaf-chart
         :key 'studio-chart :id 'studio-chart :height 88.0
         :title "Stage Load Telemetry"
         :right-label (format "Total %.0f  ·  Avg %.1f%%" total avg)
         :y-max 100.0
         :format-y (lambda (v) (format "%.0f%%" v))
         :series (list (list :label "Load"
                             :values loads
                             :color (egaf-style-get st :accent))))))))

(egaf-defcomponent egaf-demo-studio-hero (&key items total avg)
  "Isolated hero telemetry banner (hot-swappable in Stage 6 via `C-c C-c')."
  (egaf-demo-studio--default-hero-view items total avg))

(defun egaf-demo-studio--install-default-hero ()
  "Restore baseline `egaf-demo-studio-hero' component after Stage 6 hot-swap."
  (eval '(egaf-defcomponent egaf-demo-studio-hero (&key items total avg)
           "Isolated hero telemetry banner (hot-swappable in Stage 6)."
           (egaf-demo-studio--default-hero-view items total avg))
        t))

(egaf-define-transient egaf-demo-studio-dispatch egaf-demo-studio
  "Magit-style `transient' control panel for `egaf-demo-studio'.
Automatically grows a `Custom (User)' column after Stage 5 registers actions!"
  :banner (lambda (a)
            (if a
                (format "EGAF Studio (%d stages · tab=%s)"
                        (length (egaf-untracked (egaf-get a :items)))
                        (egaf-untracked (egaf-get a :tab 'all)))
              "EGAF Studio (Headless / Closed)"))
  (("Layer Filter"
    ("1" "All Stages"   :action :select-tab :args (all))
    ("2" "GPU Layer"    :action :select-tab :args (gpu))
    ("3" "DOM Layer"    :action :select-tab :args (dom))
    ("4" "Emacs Layer"  :action :select-tab :args (emacs)))
   ("Stage Mutations"
    ("+" "Add Probe Stage" :action :add-task :args ("Transient Probe" "gpu" 82))
    ("b" "Boost Selected"  :action :boost-selected :args (10) :transient t)
    ("R" "Reset Defaults"  :action :reset))))

(defun egaf-demo-studio--render (app st vw _vh)
  "Render responsive 120 FPS view for `egaf-demo-studio' at width VW."
  (let* ((tab (egaf-get app :tab 'all))
         (all-items (egaf-get app :items))
         (vis-items (egaf-demo-studio--visible-items all-items tab))
         (loads (mapcar (lambda (r) (float (or (plist-get r :load) 0))) vis-items))
         (total (cl-reduce #'+ loads :initial-value 0.0))
         (avg (if loads (/ total (float (length loads))) 0.0))
         (sel-id (egaf-get app :selected 1))
         (sel-row (or (cl-find sel-id all-items :key (lambda (r) (plist-get r :id)))
                      (car all-items)))
         (eff-id (and sel-row (plist-get sel-row :id)))
         (sel-load (float (or (and sel-row (plist-get sel-row :load)) 0))))
    (egaf-vstack :width 'fill :height 'fill :bg (egaf-style-get st :bg)
      ;; 1. Responsive Toolbar (`:breakpoint 760.0')
      (egaf-toolbar
       :id 'studio-toolbar :breakpoint 760.0
       :left (egaf-hstack :gap 6.0 :align 'center
               (egaf-button "+ Task" :id 'studio-btn-add :size 'xs :variant 'secondary
                            :on-click (lambda (_e)
                                        (egaf-app-call app :add-task "Live Probe" "gpu" 78)))
               (egaf-button "Boost" :id 'studio-btn-boost :size 'xs :variant 'ghost
                            :on-click (lambda (_e)
                                        (egaf-app-call app :boost-selected 8)))
               (egaf-button "? Menu" :id 'studio-btn-menu :size 'xs :variant 'ghost
                            :on-click (lambda (_e)
                                        (call-interactively #'egaf-demo-studio-dispatch))))
       :center (egaf-segmented '((all "All") (gpu "GPU") (dom "DOM") (emacs "Emacs"))
                               :bind :tab :id 'studio-tabs :item-width 62.0)
       :right (list
               (egaf-button (capitalize (symbol-name (egaf-get app :theme 'emacs)))
                            :id 'studio-btn-theme :variant 'ghost :size 'xs
                            :on-click (lambda (_e) (egaf-cycle-palette app)))
               (egaf-search-bar :bind :query :id 'studio-search
                                :input-id 'studio-search-input
                                :width (if (< vw 560.0) 118.0 162.0))))
      ;; 2. Isolated Hero Component (Hot-Redefinable in Stage 6!)
      (egaf-demo-studio-hero :key 'hero :items vis-items :total total :avg avg)
      ;; 3. Elastic Virtualized Data Table with Full Spatial Buffer `egaf-dom'
      (egaf-data-table
       :key 'studio-dt :id 'studio-table :scroll-id 'studio-vlist
       :flex 1.0
       :row-id :id
       :bind :selected
       :filter :query
       :filter-keys '(:name :layer :status)
       :where (unless (eq tab 'all)
                (lambda (r) (equal (plist-get r :layer) (symbol-name tab))))
       :rows all-items
       :dom-collection 'tasks
       :dom-title "Pipeline Stages"
       :dom-editable '(:delete t :reorder t :insert t :rename t)
       :on-dom-commit (lambda (diff _rb) (egaf-demo-studio--commit-dom app diff))
       :on-activate (lambda (row _id _idx)
                      (egaf-notify app (format "Stage: %s (%d%%)"
                                               (plist-get row :name)
                                               (or (plist-get row :load) 0))
                                   :variant 'info))
       :columns
       (list (list :key :name :title "Stage" :width '(:minmax 118.0 (:fr 1))
                   :header-id 'studio-sort-name)
             (list :key :layer :title "Layer" :width 68.0 :hide-below 560 :mono t)
             (list :key :status :title "Status" :width 84.0 :hide-below 680)
             (list :key :ms :title "Frame" :width 76.0 :align 'right
                   :tabular t :hide-below 610 :format "%.2f ms")
             (list :key :load :title "Load" :width 64.0 :align 'right
                   :tabular t :format "%d%%" :header-id 'studio-sort-load)
             (list :key 'meter :title "Meter" :width 94.0 :hide-below 480
                   :sortable nil
                   :render (lambda (_v row _sel s)
                             (let ((pct (/ (float (or (plist-get row :load) 0)) 100.0)))
                               (egaf-box :padding '(10 8)
                                 (egaf-progress pct :height 6.0 :style s)))))))
      ;; 4. Selected Stage Live 60 FPS Scrub Strip (`:dom-ignore t')
      (when sel-row
        (egaf-hstack :dom-ignore t :width 'fill :gap 12.0 :padding '(8 14)
                     :align 'center :flex-shrink 0.0
                     :bg (egaf-style-get st :surface-chrome)
                     :border-top (list 1.0 (egaf-style-get st :border))
          (egaf-text (plist-get sel-row :name)
                     :width (if (< vw 560.0) 120.0 168.0)
                     :size 12.0 :weight 'semibold
                     :color (egaf-style-get st :text)
                     :flex-shrink 0.0 :ellipsis t)
          (egaf-slider
           :key (format "st-sl-%s" eff-id)
           :id 'studio-load-slider
           :flex 1.0 :min 0.0 :max 100.0 :step 1.0 :value sel-load
           :hover-format-fn (lambda (v) (format "%.0f%%" v))
           :on-change (lambda (v)
                        (egaf-app-call app :set-load eff-id (round v))))
          (egaf-text (format "%.0f%%" sel-load)
                     :width 44.0 :align 'right :size 12.0 :weight 'semibold
                     :font "tabular" :flex-shrink 0.0 :ellipsis nil
                     :color (egaf-style-get st :accent))))
      ;; 5. Statusbar
      (egaf-statusbar
       :left (egaf-text "? Transient · C-c C-a Actions · C-s Search · C-x C-q Edit"
                        :size 11.0 :color (egaf-style-get st :text-muted) :ellipsis t)
       :right (egaf-text (format "%d/%d stages" (length vis-items) (length all-items))
                         :size 11.0 :font "tabular" :ellipsis nil
                         :color (egaf-style-get st :text-secondary))))))

(defvar-keymap egaf-demo-studio-map
  :doc "User-extensible keymap for `egaf-demo-studio'."
  "?" #'egaf-demo-studio-dispatch)

(egaf-defapp egaf-demo-studio
  :doc "Open the 120 FPS EGAF target workbench paired with `egaf-demo-playbook'."
  :buffer "*egaf-demo-studio*"
  :palette :theme
  :keymap egaf-demo-studio-map
  :state #'egaf-demo-studio--initial-state
  :render #'egaf-demo-studio--render
  :shortcuts
  (list (cons "1" (lambda (a) (egaf-set a :tab 'all)))
        (cons "2" (lambda (a) (egaf-set a :tab 'gpu)))
        (cons "3" (lambda (a) (egaf-set a :tab 'dom)))
        (cons "4" (lambda (a) (egaf-set a :tab 'emacs)))
        (cons "/" (lambda (a) (egaf-focus a 'studio-search-input)))
        (cons "t" #'egaf-cycle-palette))
  :actions
  (list
   (list :select-tab
         (lambda (a tab)
           (let ((sym (if (symbolp tab) tab (intern (format "%s" tab)))))
             (egaf-set a :tab sym)
             sym))
         :doc "Switch active layer filter tab (`all', `gpu', `dom', `emacs')")
   (list :add-task
         (lambda (a name &optional layer load status)
           (let* ((nid (egaf-untracked (egaf-get a :next-id 10)))
                  (item (list :id nid
                              :name (format "%s" (or name "New Stage"))
                              :layer (format "%s" (or layer "gpu"))
                              :load (max 0 (min 100 (round (or load 75))))
                              :ms 0.22
                              :status (format "%s" (or status "Active"))))
                  (cur (egaf-untracked (egaf-get a :items))))
             (egaf-batch
               (egaf-set a :items (append cur (list item)))
               (egaf-set a :next-id (1+ nid))
               (egaf-set a :selected nid))
             item))
         :doc "Append a new pipeline stage and select it" :keys "+")
   (list :set-load
         (lambda (a id-or-name new-load)
           (let* ((clamped (max 0 (min 100 (round new-load))))
                  (updated nil)
                  (next (mapcar
                         (lambda (it)
                           (if (or (equal (plist-get it :id) id-or-name)
                                   (equal (plist-get it :name) id-or-name))
                               (let ((cp (plist-put (copy-sequence it) :load clamped)))
                                 (setq updated cp)
                                 cp)
                             it))
                         (egaf-untracked (egaf-get a :items)))))
             (egaf-set a :items next)
             updated))
         :doc "Update `:load' percentage on stage matching ID-OR-NAME")
   (list :boost-selected
         (lambda (a &optional delta)
           (let* ((sel (egaf-untracked (egaf-get a :selected 1)))
                  (items (egaf-untracked (egaf-get a :items)))
                  (row (or (cl-find sel items :key (lambda (r) (plist-get r :id)))
                           (car items))))
             (when row
               (egaf-app-call a :set-load (plist-get row :id)
                              (+ (or (plist-get row :load) 0) (or delta 10))))))
         :doc "Boost `:load' on the currently selected stage" :keys "b")
   (list :import-rows
         (lambda (a rows)
           (let* ((clean (cl-remove-if-not #'consp rows))
                  (data (if (and clean
                                 (stringp (caar clean))
                                 (string-equal-ignore-case (caar clean) "Stage"))
                            (cdr clean)
                          clean))
                  (idx 0)
                  (built
                   (mapcar
                    (lambda (r)
                      (setq idx (1+ idx))
                      (if (keywordp (car r))
                          (plist-put (copy-sequence r) :id idx)
                        (list :id idx
                              :name (string-trim (substring-no-properties
                                                  (format "%s" (or (nth 0 r) ""))))
                              :layer (downcase (string-trim (substring-no-properties
                                                             (format "%s" (or (nth 1 r) "gpu")))))
                              :load (max 0 (min 100 (string-to-number
                                                     (substring-no-properties
                                                      (format "%s" (or (nth 2 r) "0"))))))
                              :ms 0.24
                              :status (string-trim (substring-no-properties
                                                    (format "%s" (or (nth 3 r) "Active")))))))
                    data)))
             (egaf-batch
               (egaf-set a :items built)
               (egaf-set a :next-id (1+ idx))
               (egaf-set a :tab 'all)
               (egaf-set a :query "")
               (when built (egaf-set a :selected 1)))
             (length built)))
         :doc "Replace stages from Lisp plists or `org-table-to-lisp' rows")
   (list :reset
         (lambda (a)
           (egaf-batch
             (egaf-set a :tab 'all)
             (egaf-set a :query "")
             (egaf-set a :selected 1)
             (egaf-set a :next-id 7)
             (egaf-set a :items (egaf-demo-studio--default-items)))
           'reset-ok)
         :doc "Reset workbench stages and filters to defaults"))
  :queries
  (list
   (list :summary
         (lambda (a)
           (let* ((items (egaf-untracked (egaf-get a :items)))
                  (n (length items))
                  (sum (cl-loop for r in items sum (or (plist-get r :load) 0))))
             (list :headless (egaf-headless-p a)
                   :tab (egaf-untracked (egaf-get a :tab 'all))
                   :count n
                   :avg-load (if (> n 0) (/ (float sum) n) 0.0)
                   :selected (egaf-untracked (egaf-get a :selected)))))
         :doc "Return headless flag, active tab, stage count, and average load")
   (list :tasks
         (lambda (a &optional layer)
           (let ((items (egaf-untracked (egaf-get a :items))))
             (if layer
                 (cl-remove-if-not
                  (lambda (r) (equal (plist-get r :layer) (format "%s" layer)))
                  items)
               items)))
         :doc "Return stage plist list (optionally filtered by LAYER)")
   (list :org-table
         (lambda (a)
           (cons '("Stage" "Layer" "Load" "Status")
                 (cons 'hline
                       (mapcar (lambda (r)
                                 (list (plist-get r :name)
                                       (plist-get r :layer)
                                       (number-to-string (or (plist-get r :load) 0))
                                       (plist-get r :status)))
                               (egaf-untracked (egaf-get a :items))))))
         :doc "Export live stages as an `org-table-to-lisp' compatible table"))
  :bookmark-make
  (lambda (a)
    (let ((tab (egaf-untracked (egaf-get a :tab 'all)))
          (q (egaf-untracked (egaf-get a :query ""))))
      (cons (format "EGAF Studio (%s)" tab)
            (list (cons 'tab tab) (cons 'query q)))))
  :bookmark-jump
  (lambda (a rec)
    (egaf-batch
      (egaf-set a :tab (or (alist-get 'tab rec) 'all))
      (egaf-set a :query (or (alist-get 'query rec) "")))))

;;;; 2. Playbook Helpers (Window Placement, Audit Hook & Org Table Write-Back)

(defun egaf-demo-playbook--audit-hook (app action args _result)
  "Stage 5 `egaf-after-action-hook' recording APP's ACTION and ARGS."
  (when (eq (egaf-app-name app) 'egaf-demo-studio)
    (push (list :action action :args args) egaf-demo-playbook--audit-log)))

(defun egaf-demo-studio-show ()
  "Show `*egaf-demo-studio*' in right split window without stealing focus."
  (interactive)
  (let* ((mock-p (eq (bound-and-true-p egfx-default-backend) 'mock))
         (live (egaf-app-find 'egaf-demo-studio)))
    (cond
     ((and (egaf-live-p live)
           (not (egaf-headless-p live))
           (or mock-p (get-buffer-window "*egaf-demo-studio*")))
      live)
     (mock-p
      (egaf-demo-studio)
      (egaf-app-find 'egaf-demo-studio))
     (t
      (let ((origin (selected-window))
            (right-win (or (get-buffer-window "*egaf-demo-studio*")
                           (if (one-window-p t)
                               (split-window-horizontally)
                             (next-window)))))
        (unwind-protect
            (progn
              (when (window-live-p right-win)
                (select-window right-win))
              (egaf-demo-studio))
          (when (window-live-p origin)
            (select-window origin)))
        (egaf-app-find 'egaf-demo-studio))))))

(defun egaf-demo-playbook--read-named-table (name)
  "Read `#+NAME: NAME' Org table in current buffer via `org-table-to-lisp'."
  (save-excursion
    (goto-char (point-min))
    (let ((case-fold-search t))
      (unless (re-search-forward
               (format "^[ \t]*#\\+NAME:[ \t]*%s[ \t]*$" (regexp-quote name))
               nil t)
        (user-error "Org table `%s' not found in playbook" name)))
    (forward-line 1)
    (skip-chars-forward " \t\n")
    (unless (org-at-table-p)
      (user-error "No Org table below `#+NAME: %s'" name))
    (mapcar (lambda (row)
              (if (listp row)
                  (mapcar (lambda (cell)
                            (if (stringp cell)
                                (substring-no-properties cell)
                              cell))
                          row)
                row))
            (org-table-to-lisp))))

(defun egaf-demo-playbook--write-named-table (name lisp-table)
  "Write LISP-TABLE (`org-table-to-lisp' shape) back into `#+NAME: NAME'."
  (save-excursion
    (goto-char (point-min))
    (let ((case-fold-search t))
      (unless (re-search-forward
               (format "^[ \t]*#\\+NAME:[ \t]*%s[ \t]*$" (regexp-quote name))
               nil t)
        (user-error "Org table `%s' not found in playbook" name)))
    (forward-line 1)
    (skip-chars-forward " \t\n")
    (let* ((beg (org-table-begin))
           (end (org-table-end))
           (aligned
            (with-temp-buffer
              (let ((org-inhibit-startup t))
                (org-mode))
              (dolist (row lisp-table)
                (if (eq row 'hline)
                    (insert "|---+---+---+---|\n")
                  (insert "| " (mapconcat (lambda (c) (format "%s" c)) row " | ") " |\n")))
              (goto-char (point-min))
              (org-table-align)
              (buffer-substring-no-properties (point-min) (point-max)))))
      (replace-region-contents beg end (lambda () aligned)))))

(defun egaf-demo-playbook--mount-inline-card ()
  "Mount Stage 2C's atomic single-char inline GPU card inside the playbook."
  (save-excursion
    (goto-char (point-min))
    (when (search-forward "#+NAME: stage2-inline-slot" nil t)
      (forward-line 1)
      ;; Clean any prior inline card overlay at this slot before remounting
      (dolist (ov (overlays-in (point) (min (point-max) (+ (point) 4))))
        (when (eq (car-safe (overlay-get ov 'display)) 'space)
          (delete-region (overlay-start ov) (overlay-end ov))))
      (unless (looking-at-p "\n")
        (insert "\n"))
      (egaf-mount-inline
       :buffer (current-buffer)
       :columns 58
       :rows 6
       :palette egaf-demo-studio-default-theme
       :render
       (lambda (_in-app st _vw _vh)
         (let* ((studio (egaf-app-find 'egaf-demo-studio))
                (items (and studio (egaf-get studio :items)))
                (sel (and studio (egaf-get studio :selected 1)))
                (row (or (cl-find sel items :key (lambda (r) (plist-get r :id)))
                         (car items)))
                (nm (if row (plist-get row :name) "No active stage"))
                (ld (float (or (and row (plist-get row :load)) 0))))
           (egaf-vstack :width 'fill :height 'fill :padding '(10 14) :gap 8.0
                        :justify 'between
                        :bg (egaf-style-get st :surface)
                        :border (list 1.0 (egaf-style-get st :border))
                        :radius (float (or (egaf-style-get st :radius-card) 10.0))
             (egaf-hstack :width 'fill :justify 'between :align 'center
               (egaf-text "Atomic Inline GPU Card (1-Char Image Glyph)"
                          :size 12.0 :weight 'semibold :color (egaf-style-get st :text))
               (egaf-text (format "%d stages live" (length items))
                          :size 11.0 :font "tabular" :ellipsis nil
                          :color (egaf-style-get st :text-muted)))
             (egaf-hstack :width 'fill :gap 10.0 :align 'center
               (egaf-text nm :width 152.0 :size 12.0 :weight 'medium
                          :color (egaf-style-get st :accent) :ellipsis t)
               (egaf-slider
                :key (format "inl-st-%s" (and row (plist-get row :id)))
                :id 'playbook-inline-slider
                :flex 1.0 :min 0.0 :max 100.0 :step 1.0 :value ld
                :on-change (lambda (v)
                             (when (and studio row)
                               (egaf-app-call studio :set-load
                                              (plist-get row :id) (round v)))))
               (egaf-text (format "%.0f%%" ld) :width 42.0 :align 'right
                          :size 12.0 :weight 'semibold :font "tabular"
                          :color (egaf-style-get st :accent) :ellipsis nil)))))))))

;;;; 3. Seven-Stage Literate Org Playbook Content

(defun egaf-demo-playbook--org-document ()
  "Return the 7-stage executable Org document for `*EGAF Elisp Playbook*'."
  "#+TITLE: Operating 120 FPS Native GPU Apps from Emacs Lisp
#+STARTUP: showall

Press =C-c C-c= inside any =emacs-lisp= block below (zero prompts!) and watch
the live 120 FPS GPU workbench on the right respond in real time.

- In an Electron/Qt desktop app, the UI is a *sealed pixel appliance*.
- In EGAF + EGFX, a 120 FPS GPU app is a *first-class live Lisp object* sharing
  three synchronized planes in one VM: *Lisp Signals/RPC* <-> *Retained GPU Scene*
  <-> *Emacs Kernel Spatial Buffer*.

* Stage 1: Headless Service, Pure-Lisp RPC & Zero-Loss GUI Promotion
A GUI window is just an optional lens. Close any open window, boot
=egaf-demo-studio= *headlessly* (zero window, zero GPU cost), mutate & query
structured Lisp state, then attach the 120 FPS GPU window in place:

#+NAME: stage1-headless
#+begin_src emacs-lisp :lexical yes :results value pp
;; 1A. Unmount any window, boot headlessly, add a GPU stage & query pure Lisp:
(when-let* ((open-app (egaf-app-find 'egaf-demo-studio)))
  (egaf-unmount open-app))
(when (get-buffer \"*egaf-demo-studio*\")
  (kill-buffer \"*egaf-demo-studio*\"))
(egaf-app-ensure 'egaf-demo-studio :headless t)
(egaf-app-call 'egaf-demo-studio :add-task \"WGSL Raymarcher\" \"gpu\" 94 \"Active\")
(egaf-app-query 'egaf-demo-studio :summary)
#+end_src

Now promote that running headless instance onto the right-hand 120 FPS GPU
window (notice =WGSL Raymarcher= is already there!) and subscribe via =egaf-watch=:

#+NAME: stage1-promote
#+begin_src emacs-lisp :lexical yes :results value pp
;; 1B. Attach 120 FPS GPU window in place & watch `:selected' signal from Elisp:
(when (functionp egaf-demo-playbook--watch-stop)
  (funcall egaf-demo-playbook--watch-stop))
(let ((app (egaf-demo-studio-show)))
  (setq egaf-demo-playbook--watch-stop
        (egaf-watch (egaf-bind app :selected)
                    (lambda (new old)
                      (setq egaf-demo-playbook--last-watch (list old '-> new)))))
  (egaf-app-query 'egaf-demo-studio :summary))
#+end_src

* Stage 2: 3-Line Org Table <-> GPU Pipe & Atomic Inline Image-Box
Because Org and EGAF live in the same Lisp heap, there is no serialization wall.
Edit the normal Org table below, send it into the 120 FPS GPU view, and pull
modified state right back into Org:

#+NAME: stage2-plan
| Stage               | Layer | Load | Status   |
|---------------------+-------+------+----------|
| Metal Command Queue | gpu   |   88 | Active   |
| Spatial Span Tree   | dom   |   76 | Active   |
| OKLCH Face Synth    | emacs |   64 | Pinned   |
| Legacy X11 Blitter  | gpu   |   18 | Archived |

#+NAME: stage2-send-org
#+begin_src emacs-lisp :lexical yes :results value pp
;; 2A. Pipe normal Org table above straight into the 120 FPS GPU workbench:
(egaf-demo-studio-show)
(let ((rows (egaf-demo-playbook--read-named-table \"stage2-plan\")))
  (list :imported (egaf-app-call 'egaf-demo-studio :import-rows rows)
        :summary  (egaf-app-query 'egaf-demo-studio :summary)))
#+end_src

#+NAME: stage2-pull-org
#+begin_src emacs-lisp :lexical yes :results value pp
;; 2B. Boost selected stage via Elisp (or drag the GPU slider first!) and write
;;     live GPU state straight back into `#+NAME: stage2-plan' above:
(egaf-app-call 'egaf-demo-studio :boost-selected 7)
(let ((tbl (egaf-app-query 'egaf-demo-studio :org-table)))
  (egaf-demo-playbook--write-named-table \"stage2-plan\" tbl)
  tbl)
#+end_src

Or embed a live 120 FPS GPU card *inline right below* as a single-character
atomic pixel glyph (try =C-x C-+= font scaling, smooth scrolling, or =Backspace=
on the card to delete & auto-unmount it like a native inline image!):

#+NAME: stage2-inline
#+begin_src emacs-lisp :lexical yes :results value pp
;; 2C. Mount an interactive 120 FPS GPU card inline at `stage2-inline-slot'
;;     synced live with the right-hand GPU workbench:
(egaf-demo-studio-show)
(let ((inl (egaf-demo-playbook--mount-inline-card)))
  (list :inline-live (egaf-live-p inl)))
#+end_src

#+NAME: stage2-inline-slot

* Stage 3: Spatial Buffer Isomorphism & Pure-Elisp Text-Algebra Surgery
Every 2D GPU text glyph maps bidirectionally to Emacs's C-kernel =Buffer Text=,
=point=, =region=, and =overlays= (with ='egaf-object= Lisp plists attached).
=C-s= (=isearch=), =avy=, bimodal =M-w=/=C-y=, and =C-x C-q= work with *zero*
plugin glue — and Elisp can apply buffer text commands directly to GPU data:

#+NAME: stage3-dom-surgery
#+begin_src emacs-lisp :lexical yes :results value pp
;; 3A. Run standard Emacs `flush-lines' + `reverse-region' as a pure-Elisp
;;     functional operator on the live 120 FPS GPU stage table:
(egaf-demo-studio-show)
(egaf-dom-apply-edit
 'egaf-demo-studio
 (lambda ()
   (flush-lines \"Archived\")
   (reverse-region (point-min) (point-max)))
 'tasks)
(list :first-object-at-point
      (with-current-buffer \"*egaf-demo-studio*\"
        (egaf-dom-goto-collection 'tasks)
        (egaf-dom-object-at))
      :remaining-names
      (mapcar (lambda (r) (plist-get r :name))
              (egaf-dom-items 'tasks 'egaf-demo-studio)))
#+end_src

* Stage 4: UI Geometry Introspection & Zero-Focus-Steal Automation
=egaf-app-nodes= exposes every laid-out widget's =(x y w h)= pixel box, while
=egaf-app-click= and =egaf-app-set-input= drive the GUI *without stealing your
active editing cursor*:

#+NAME: stage4-automation
#+begin_src emacs-lisp :lexical yes :results value pp
;; 4A. Inspect GPU widget rects & drive tabs/search/buttons while keeping point here:
(egaf-demo-studio-show)
(let ((origin-buf (buffer-name)))
  (egaf-app-click 'egaf-demo-studio 'studio-tabs-all)
  (egaf-app-set-input 'egaf-demo-studio 'studio-search-input \"Metal\" t)
  (egaf-app-click 'egaf-demo-studio 'studio-btn-boost)
  (egaf-app-set-input 'egaf-demo-studio 'studio-search-input \"\" t)
  (list :cursor-stayed-in origin-buf
        :watch-event egaf-demo-playbook--last-watch
        :sample-nodes (seq-take (egaf-app-nodes 'egaf-demo-studio) 4)))
#+end_src

* Stage 5: Non-Invasive =init.el= Extensions, AOP Hooks & Custom GPU HUD
Hack any third-party GPU app like =Dired= or =Magit= without editing its source:
inject new actions/queries (press =?= in the right pane afterward to see
=Custom (User)= auto-added to its =transient= menu!), attach an action audit
hook, and overlay a custom 120 FPS floating GPU HUD:

#+NAME: stage5-extend
#+begin_src emacs-lisp :lexical yes :results value pp
;; 5A. Inject `:rebalance-loads' (`r' key + `?' transient) & `:hot-stages' query,
;;     attach `egaf-after-action-hook', and mount a floating 120 FPS HUD pill:
(egaf-demo-studio-show)
(setq egaf-demo-playbook--audit-log nil)
(add-hook 'egaf-after-action-hook #'egaf-demo-playbook--audit-hook)

(egaf-register-action
 'egaf-demo-studio :rebalance-loads
 (lambda (app)
   (egaf-set app :items
             (mapcar (lambda (it)
                       (plist-put (copy-sequence it)
                                  :load (max 80 (or (plist-get it :load) 80))))
                     (egaf-untracked (egaf-get app :items))))
   'rebalanced)
 :doc \"Floor all stage loads to >= 80%\" :keys \"r\")

(egaf-register-query
 'egaf-demo-studio :hot-stages
 (lambda (app &optional threshold)
   (let ((min-l (or threshold 80)))
     (cl-remove-if-not (lambda (it) (>= (or (plist-get it :load) 0) min-l))
                       (egaf-untracked (egaf-get app :items)))))
 :doc \"Return stages at or above THRESHOLD load\")

(let ((app (egaf-app-find 'egaf-demo-studio)))
  (egaf-overlay-set
   app :user-hud
   (lambda (st vw vh)
     (egaf-portal
      :key \"playbook-hud\" :x (max 14.0 (- vw 250.0)) :y (max 14.0 (- vh 122.0)) :z 240
      (egaf-hstack
       :id 'studio-user-hud :padding '(7 12) :gap 8.0 :align 'center
       :bg (egaf-style-get st :surface-elevated)
       :border (egaf-style-get st :accent) :border-width 1.5 :radius 999.0
       :cursor 'hand
       :on-click (lambda (e) (egaf-overlay-clear (plist-get e :app) :user-hud))
       (egaf-icon 'check :size 12.0 :color (egaf-style-get st :accent))
       (egaf-text \"User HUD Active (click/ESC)\" :size 11.5 :weight 'semibold
                  :color (egaf-style-get st :text) :ellipsis nil))))))

(egaf-app-call 'egaf-demo-studio :rebalance-loads)
(list :hot-count (length (egaf-app-query 'egaf-demo-studio :hot-stages 80))
      :intercepted-hook (car egaf-demo-playbook--audit-log))
#+end_src

* Stage 6: Live Homoiconic UI Hot-Swapping, Aesthetic Morph & O(1) GPU Patch
Because components are Lisp functions and tokens are live OKLCH values, you can
morph the entire design system, hot-redefine =egaf-demo-studio-hero= to add an
anti-aliased SDF Donut Ring Gauge *with zero restart*, and patch GPU bars in O(1):

#+NAME: stage6-hotswap
#+begin_src emacs-lisp :lexical yes :results value pp
;; 6A. Hot-redefine `egaf-demo-studio-hero' with an SDF Donut Ring Gauge,
;;     switch aesthetic, and patch retained GPU pulse bars in O(1):
(egaf-demo-studio-show)
(egaf-defcomponent egaf-demo-studio-hero (&key items total avg)
  \"Hot-swapped hero component adding a live SDF vector ring gauge!\"
  (let* ((st (egaf-use-style))
         (loads (or (mapcar (lambda (r) (float (or (plist-get r :load) 0))) items)
                    '(0.0)))
         (sweep (* 3.6 (max 0.0 (min 100.0 avg)))))
    (egaf-hstack :id 'studio-hero :width 'fill :gap 14.0
                 :padding '(8 14 10 14) :align 'center :flex-shrink 0.0
                 :bg (egaf-style-get st :surface)
                 :border-bottom (list 1.0 (egaf-style-get st :border))
      (egaf-zstack :dom-ignore t :width 78.0 :height 78.0
                   :align 'center :justify 'center :flex-shrink 0.0
        (egaf-vector :width 78.0 :height 78.0 :view-box '(78 78)
          (list :arc :cx 39 :cy 39 :r 33 :inner-r 24 :start 0 :sweep 360
                :fill (egaf-style-get st :track))
          (list :arc :cx 39 :cy 39 :r 33 :inner-r 24 :start -90 :sweep sweep
                :fill (egaf-style-get st :accent)))
        (egaf-text (format \"%.0f%%\" avg) :size 13.0 :weight 'bold
                   :font \"tabular\" :color (egaf-style-get st :text) :ellipsis nil))
      (egaf-hstack :dom-ignore t :height 42.0 :gap 4.0 :align 'end :flex-shrink 0.0
        (egaf-box :id 'studio-pulse-1 :width 7.0 :height 14.0 :radius 3.0
                  :bg (egaf-style-get st :accent))
        (egaf-box :id 'studio-pulse-2 :width 7.0 :height 30.0 :radius 3.0
                  :bg (egaf-style-get st :accent))
        (egaf-box :id 'studio-pulse-3 :width 7.0 :height 22.0 :radius 3.0
                  :bg (egaf-style-get st :accent))
        (egaf-box :id 'studio-pulse-4 :width 7.0 :height 36.0 :radius 3.0
                  :bg (egaf-style-get st :accent)))
      (egaf-box :flex 1.0
        (egaf-chart
         :key 'studio-chart :id 'studio-chart :height 88.0
         :title \"Hot-Swapped Ring + Telemetry\"
         :right-label (format \"Total %.0f  ·  Avg %.1f%%\" total avg)
         :y-max 100.0
         :series (list (list :label \"Load\" :values loads
                             :color (egaf-style-get st :accent))))))))

(let ((app (egaf-app-find 'egaf-demo-studio)))
  (egaf-set-style app :palette 'emacs :aesthetic 'brutalist)
  (egaf-refresh app)
  (let ((patched (egaf-scene-patch-batch
                  app '((studio-pulse-1 :h 36.0 :anchor-bottom t)
                        (studio-pulse-2 :h 18.0 :anchor-bottom t)
                        (studio-pulse-3 :h 40.0 :anchor-bottom t)
                        (studio-pulse-4 :h 24.0 :anchor-bottom t)))))
    (list :hot-swapped t :aesthetic 'brutalist :o1-patched-bars patched)))
#+end_src

* Stage 7: Cross-Surface Lisp Pipeline & Zero-Disk Hardware GPU Snapshot
Combine everything into a 10-line \"Unix Pipe for GUIs\": query custom Lisp data
from the live GPU app, capture an offscreen hardware GPU frame into a native
Emacs image via =egfx-snapshot= (zero temp files!), and synthesize a structured
Org report buffer:

#+NAME: stage7-pipeline
#+begin_src emacs-lisp :lexical yes :results value pp
;; 7A. Query live GPU state + capture zero-disk GPU frame -> native Org report:
(let* ((app (egaf-demo-studio-show))
       (sum (egaf-app-query 'egaf-demo-studio :summary))
       (hot (if (assq :hot-stages (egaf-app-queries 'egaf-demo-studio))
                (egaf-app-query 'egaf-demo-studio :hot-stages 80)
              (egaf-app-query 'egaf-demo-studio :tasks)))
       (img (let ((raw (egfx-snapshot (egaf-canvas-of app) :format 'image)))
              (when (and raw (eq (car-safe raw) 'image))
                (setf (image-property raw :max-width) 380))
              raw))
       (rep (egaf-open-text-view
             \"*EGAF Pipeline Report*\"
             (lambda ()
               (insert \"#+TITLE: Automated GPU Pipeline Snapshot\n\n\"
                       (format \"- Active Tab: =%s=  |  Stages: =%d=  |  Avg Load: =%.1f%%=\n\n\"
                               (plist-get sum :tab)
                               (plist-get sum :count)
                               (plist-get sum :avg-load)))
               (when img
                 (insert-image img \"[GPU Snapshot]\")
                 (insert \"\n\n\"))
               (insert \"* High-Load Stages\n\")
               (dolist (r hot)
                 (insert (format \"- *%s* (=%s=) :: %d%% load\n\"
                                 (plist-get r :name)
                                 (plist-get r :layer)
                                 (or (plist-get r :load) 0)))))
             :mode #'org-mode
             :pop nil)))
  (list :report-buffer (buffer-name rep)
        :snapshot-captured (and img (eq (car img) 'image))
        :reported-stages (length hot)))
#+end_src
")

;;;; 4. Interactive Playbook Commands (`egaf-demo-playbook' & Stage Runners)

(defconst egaf-demo-playbook--stage-blocks
  '((1 "stage1-headless" "stage1-promote")
    (2 "stage2-send-org" "stage2-pull-org" "stage2-inline")
    (3 "stage3-dom-surgery")
    (4 "stage4-automation")
    (5 "stage5-extend")
    (6 "stage6-hotswap")
    (7 "stage7-pipeline"))
  "Ordered mapping from stage number 1..7 to named Org Babel blocks.")

;;;###autoload
(defun egaf-demo-playbook-run-stage (stage)
  "Execute all `#+begin_src emacs-lisp' blocks for STAGE (1..7) in playbook."
  (interactive "nRun Playbook Stage (1-7): ")
  (let ((buf (get-buffer "*EGAF Elisp Playbook*"))
        (blocks (cdr (assq stage egaf-demo-playbook--stage-blocks)))
        (last-res nil))
    (unless (buffer-live-p buf)
      (user-error "Open `M-x egaf-demo-playbook' first"))
    (unless blocks
      (user-error "Stage must be an integer between 1 and 7 (got %S)" stage))
    (with-current-buffer buf
      (dolist (bname blocks)
        (save-excursion
          (goto-char (point-min))
          (let ((case-fold-search t))
            (unless (re-search-forward
                     (format "^[ \t]*#\\+NAME:[ \t]*%s[ \t]*$"
                             (regexp-quote bname))
                     nil t)
              (error "Missing block `%s' in playbook" bname)))
          (forward-line 1)
          (setq last-res (org-babel-execute-src-block)))))
    last-res))

;;;###autoload
(defun egaf-demo-playbook-run-all ()
  "Execute Stages 1 through 7 sequentially in `*EGAF Elisp Playbook*'."
  (interactive)
  (cl-loop for s from 1 to 7
           collect (cons s (egaf-demo-playbook-run-stage s))))

;;;###autoload
(defun egaf-demo-playbook-reset ()
  "Reset `*EGAF Elisp Playbook*', custom hooks, hero component, and studio app."
  (interactive)
  (when (functionp egaf-demo-playbook--watch-stop)
    (ignore-errors (funcall egaf-demo-playbook--watch-stop))
    (setq egaf-demo-playbook--watch-stop nil))
  (setq egaf-demo-playbook--audit-log nil
        egaf-demo-playbook--last-watch nil)
  (remove-hook 'egaf-after-action-hook #'egaf-demo-playbook--audit-hook)
  (egaf-demo-studio--install-default-hero)
  (when-let* ((app (egaf-app-find 'egaf-demo-studio)))
    (egaf-overlay-clear app :user-hud)
    (egaf-set-style app :palette egaf-demo-studio-default-theme :aesthetic 'modern)
    (egaf-app-call app :reset)
    (egaf-refresh app))
  (when-let* ((buf (get-buffer "*EGAF Elisp Playbook*")))
    (with-current-buffer buf
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert (egaf-demo-playbook--org-document))
        (goto-char (point-min))))))

;;;###autoload
(defun egaf-demo-playbook (&optional backend)
  "Open the side-by-side 7-Stage Elisp x 120 FPS GPU Interactive Playbook.
Optional BACKEND (`mock') runs headlessly for automated ERT verification."
  (interactive)
  (remove-hook 'egaf-after-action-hook #'egaf-demo-playbook--audit-hook)
  (when (functionp egaf-demo-playbook--watch-stop)
    (ignore-errors (funcall egaf-demo-playbook--watch-stop))
    (setq egaf-demo-playbook--watch-stop nil))
  (setq egaf-demo-playbook--audit-log nil
        egaf-demo-playbook--last-watch nil)
  (egaf-demo-studio--install-default-hero)
  (when-let* ((old (egaf-app-find 'egaf-demo-studio)))
    (egaf-unmount old))
  (let ((pbuf (get-buffer-create "*EGAF Elisp Playbook*"))
        (mock-p (or (eq backend 'mock)
                    (eq (bound-and-true-p egfx-default-backend) 'mock))))
    (with-current-buffer pbuf
      (let ((inhibit-read-only t)
            (org-inhibit-startup t))
        (erase-buffer)
        (org-mode)
        (setq-local org-confirm-babel-evaluate nil
                    header-line-format
                    " EGAF Elisp Playbook — C-c C-c runs elisp block · M-n/M-p next/prev block · C-c C-r reset")
        (local-set-key (kbd "M-n") #'org-babel-next-src-block)
        (local-set-key (kbd "M-p") #'org-babel-previous-src-block)
        (local-set-key (kbd "C-c C-r") #'egaf-demo-playbook-reset)
        (insert (egaf-demo-playbook--org-document))
        (goto-char (point-min))
        (search-forward "#+begin_src emacs-lisp" nil t)
        (beginning-of-line)))
    (if mock-p
        (let ((egfx-default-backend 'mock))
          (egaf-demo-studio)
          pbuf)
      (switch-to-buffer pbuf)
      (delete-other-windows)
      (egaf-demo-studio-show)
      pbuf)))

(provide 'egaf-demo-playbook)
;;; egaf-demo-playbook.el ends here
