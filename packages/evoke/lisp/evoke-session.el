;;; evoke-session.el --- Single unified session engine for all Evoke frontdoors -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; The ONE runtime state machine shared across every Evoke frontdoor:
;; - Hub / Domain profiles (`outcome = 'act', non-blocking)
;; - Transparent `completing-read' (`outcome = 'return', blocking re-entrant stack)
;; - Cursor `evoke-act' (`mode = 'act-at-point', anchored at point)
;;
;; Manages static source snapshots, `#` two-stage async streams with stale
;; generation cancellation, virtualized group headers, query history (`M-r'),
;; multi-select marks, debounced rich previews with 32-entry LRU cache, and
;; keyboard-vs-pointer hover arbitration.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'egaf)
(require 'evoke-core)
(require 'evoke-match)

(defconst evoke--row-height 44.0
  "Fixed virtual row height in pixels for the candidate list.")

(defconst evoke--preview-cache-limit 32
  "Maximum number of cached rich preview nodes per session.")

(cl-defstruct (evoke-session (:constructor evoke--session-make))
  "Live runtime state for a single Evoke session."
  id
  name
  profile
  (mode 'hub)       ; `hub' | `domain' | `completing' | `act-at-point'
  (outcome 'act)    ; `act' | `return'
  title
  prompt
  placeholder
  popup
  caller-buffer
  caller-window
  parent-frame
  sources
  sections
  (scope 'all)
  narrow-source
  (query "")
  (history-idx -1)
  history-draft
  (raw-cache (make-hash-table :test #'eq))
  (async-items (make-hash-table :test #'eq))
  (async-jobs (make-hash-table :test #'eq))
  (async-timers (make-hash-table :test #'eq))
  (async-gen 0)
  loading-p
  ;; Completing-read adapter hooks (nil for Hub/Domain)
  dynamic-items-fn
  path-complete-fn
  path-up-fn
  path-mode-p
  require-match
  default-value
  ;; Filtered items & virtualized group rows
  items
  display-rows
  item-row-index
  (selected-idx 0)
  (marks (make-hash-table :test #'equal))
  action-menu-p
  (action-idx 0)
  ;; Preview scheduler
  (preview-gen 0)
  preview-timer
  preview-item-id
  preview-rich-node
  (preview-cache (make-hash-table :test #'equal))
  preview-cache-order
  (preview-visible-p nil)
  (layout-mode 'rich)
  ;; Pointer vs keyboard hover arbitration
  (pointer-locked-p t)
  pointer-last-xy
  on-close)

(defvar evoke--session-stack nil
  "LIFO stack of live `evoke-session' objects (topmost first).")

(defvar evoke--session-seq 0
  "Monotonic counter for unique `evoke-session' IDs.")

(defun evoke-current-session ()
  "Return the topmost live `evoke-session', or nil."
  (cl-find-if (lambda (s)
                (and (evoke-session-p s)
                     (egaf-popup-live-p (evoke-session-popup s))))
              evoke--session-stack))

(defun evoke--session-app (session)
  "Return underlying `egaf-app' of SESSION, or nil."
  (when (evoke-session-p session)
    (when-let* ((pop (evoke-session-popup session)))
      (and (egaf-popup-live-p pop) (egaf-popup-app pop)))))

(defun evoke--session-bump (session)
  "Trigger a coalesced reactive UI redraw for SESSION."
  (when-let* ((app (evoke--session-app session)))
    (egaf-update app :rev #'1+)))

(defun evoke--session-set-query-text (session text)
  "Programmatically replace SESSION's search input text with TEXT."
  (let ((txt (or text "")))
    (setf (evoke-session-query session) txt)
    (when-let* ((app (evoke--session-app session)))
      (ignore-errors (egaf-app-set-input app 'evoke-search-input txt))
      (egaf-set app :query txt))))

;;;; Active Sources & Scope Resolution

(defun evoke--session-enabled-sources (session)
  "Return list of currently enabled `evoke--source-def' objects in SESSION."
  (let ((buf (evoke-session-caller-buffer session)))
    (cl-remove-if-not
     (lambda (sdef)
       (let ((pred (evoke--source-def-enabled-p sdef)))
         (or (null pred)
             (if (buffer-live-p buf)
                 (with-current-buffer buf (ignore-errors (funcall pred)))
               (ignore-errors (funcall pred))))))
     (evoke-sources (evoke-session-sources session)))))

(defun evoke--session-rebuild-sections (session)
  "Populate SESSION sections list from its enabled sources."
  (if (evoke-session-dynamic-items-fn session)
      (setf (evoke-session-sections session) nil
            (evoke-session-scope session) 'all)
    (let ((defs (evoke--session-enabled-sources session)))
      (setf (evoke-session-sections session)
            (if (> (length defs) 1)
                (cons (cons 'all "All")
                      (mapcar (lambda (d)
                                (cons (evoke--source-def-name d)
                                      (evoke--source-def-title d)))
                              defs))
              (mapcar (lambda (d)
                        (cons (evoke--source-def-name d)
                              (evoke--source-def-title d)))
                      defs)))
      (unless (assq (evoke-session-scope session) (evoke-session-sections session))
        (setf (evoke-session-scope session)
              (or (caar (evoke-session-sections session)) 'all))))))

(defun evoke--session-selected-item (session)
  "Return currently highlighted `evoke-item' in SESSION, or nil."
  (let* ((items (evoke-session-items session))
         (idx (evoke-session-selected-idx session)))
    (and items (>= idx 0) (< idx (length items))
         (nth idx items))))

(defun evoke--session-active-targets (session)
  "Return list of marked `evoke-item's, or single selected item."
  (let ((marks (evoke-session-marks session)))
    (if (> (hash-table-count marks) 0)
        (let (out)
          (dolist (it (evoke-session-items session))
            (when (gethash (evoke-item-id it) marks)
              (push it out)))
          (or (nreverse out)
              (let (fallback)
                (maphash (lambda (_k v) (push v fallback)) marks)
                (nreverse fallback))))
      (when-let* ((cur (evoke--session-selected-item session)))
        (list cur)))))

;;;; Async Stream Lifecycle (`#' Two-Stage Support)

(defun evoke--session-cancel-async (session)
  "Cancel all in-flight async timers and subprocess jobs on SESSION."
  (maphash (lambda (_k tm)
             (when (timerp tm) (ignore-errors (cancel-timer tm))))
           (evoke-session-async-timers session))
  (clrhash (evoke-session-async-timers session))
  (maphash (lambda (_k job)
             (when (and job (fboundp 'egaf-process-cancel))
               (ignore-errors (egaf-process-cancel job))))
           (evoke-session-async-jobs session))
  (clrhash (evoke-session-async-jobs session))
  (setf (evoke-session-loading-p session) nil))

(defun evoke--session-start-async-source (session sdef query gen)
  "Schedule async source SDEF for primary part of QUERY tagged with GEN."
  (let* ((sname (evoke--source-def-name sdef))
         (min-q (or (evoke--source-def-min-query sdef) 0))
         (deb (or (evoke--source-def-debounce sdef) 0.08))
         (split (evoke-split-async-query query))
         (primary (car split)))
    (if (< (length primary) min-q)
        (remhash sname (evoke-session-async-items session))
      (setf (evoke-session-loading-p session) t)
      (let ((start-fn
             (lambda ()
               (when (and (eq gen (evoke-session-async-gen session))
                          (evoke--session-app session))
                 (puthash sname nil (evoke-session-async-items session))
                 (let* ((emit
                         (lambda (batch)
                           (when (eq gen (evoke-session-async-gen session))
                             (dolist (it batch)
                               (when (evoke-item-p it)
                                 (unless (evoke-item-source it)
                                   (setf (evoke-item-source it) sname))
                                 (unless (evoke-item-category it)
                                   (setf (evoke-item-category it)
                                         (evoke--source-def-category sdef)))))
                             (let ((cur (gethash sname (evoke-session-async-items session))))
                               (puthash sname (nconc cur (copy-sequence batch))
                                        (evoke-session-async-items session)))
                             (evoke--session-recompute-visible session t))))
                        (done
                         (lambda ()
                           (when (eq gen (evoke-session-async-gen session))
                             (remhash sname (evoke-session-async-jobs session))
                             (when (zerop (hash-table-count (evoke-session-async-jobs session)))
                               (setf (evoke-session-loading-p session) nil))
                             (evoke--session-recompute-visible session t))))
                        (buf (evoke-session-caller-buffer session))
                        (job (if (buffer-live-p buf)
                                 (with-current-buffer buf
                                   (funcall (evoke--source-def-async sdef)
                                            primary emit done))
                               (funcall (evoke--source-def-async sdef)
                                        primary emit done))))
                   (when job
                     (puthash sname job (evoke-session-async-jobs session))))))))
        (if (or noninteractive (<= deb 0.0))
            (funcall start-fn)
          (puthash sname (run-at-time deb nil start-fn)
                   (evoke-session-async-timers session)))))))

;;;; Candidate Collection, Filtering & Group Row Assembly

(defun evoke--session-fetch-static (session sdef &optional force-refresh)
  "Return cached or freshly collected static items for SDEF in SESSION."
  (let* ((sname (evoke--source-def-name sdef))
         (cache (evoke-session-raw-cache session))
         (hit (unless force-refresh (gethash sname cache 'miss))))
    (if (not (eq hit 'miss))
        hit
      (let* ((fn (evoke--source-def-items sdef))
             (buf (evoke-session-caller-buffer session))
             (raw (when (functionp fn)
                    (if (buffer-live-p buf)
                        (with-current-buffer buf (ignore-errors (funcall fn)))
                      (ignore-errors (funcall fn))))))
        (dolist (it raw)
          (when (evoke-item-p it)
            (unless (evoke-item-source it)
              (setf (evoke-item-source it) sname))
            (unless (evoke-item-category it)
              (setf (evoke-item-category it) (evoke--source-def-category sdef)))))
        (puthash sname raw cache)
        raw))))

(defun evoke--session-recompute-visible (session &optional keep-scroll)
  "Filter cached/dynamic/async items in SESSION and rebuild display rows."
  (let* ((query (or (evoke-session-query session) ""))
         (dyn-fn (evoke-session-dynamic-items-fn session))
         (narrow (evoke-session-narrow-source session))
         (scope (or narrow (evoke-session-scope session)))
         (all-p (and (null dyn-fn) (eq scope 'all)))
         (combined nil)
         (show-groups-p nil))
    (if (functionp dyn-fn)
        (let ((buf (evoke-session-caller-buffer session)))
          (setq combined
                (if (buffer-live-p buf)
                    (with-current-buffer buf (funcall dyn-fn query))
                  (funcall dyn-fn query))
                show-groups-p t))
      (let* ((defs (evoke--session-enabled-sources session))
             (active-defs (if all-p
                              defs
                            (cl-remove-if-not
                             (lambda (d) (eq (evoke--source-def-name d) scope))
                             defs))))
        (setq show-groups-p all-p)
        (dolist (sdef active-defs)
          (let* ((sname (evoke--source-def-name sdef))
                 (stitle (evoke--source-def-title sdef))
                 (async-p (not (null (evoke--source-def-async sdef))))
                 (raw (if async-p
                          (gethash sname (evoke-session-async-items session))
                        (evoke--session-fetch-static session sdef)))
                 (split (and async-p (evoke-split-async-query query)))
                 (sec-q (and split (cdr split)))
                 (eff-mode (if (and async-p sec-q (not (string-empty-p sec-q)))
                               'emacs
                             (evoke--source-def-match-mode sdef)))
                 (eff-q (if async-p
                            (if (and sec-q (not (string-empty-p sec-q)))
                                sec-q
                              (car split))
                          query))
                 (lim (when all-p (evoke--source-def-default-limit sdef)))
                 (matched (evoke-match-items
                           raw eff-q
                           :match-mode eff-mode
                           :frecency-p (not async-p)
                           :limit lim)))
            (when all-p
              (dolist (it matched)
                (setf (evoke-item-group it) stitle)))
            (setq combined (nconc combined matched))))))
    (let* ((n (length combined))
           (cur-i (evoke-session-selected-idx session))
           (next-i (if (> n 0) (max 0 (min (1- n) cur-i)) 0))
           (built (evoke--build-display-rows combined show-groups-p)))
      (setf (evoke-session-items session) combined
            (evoke-session-display-rows session) (car built)
            (evoke-session-item-row-index session) (cdr built)
            (evoke-session-selected-idx session) (if keep-scroll next-i 0))
      (unless keep-scroll
        (when-let* ((app (evoke--session-app session)))
          (ignore-errors (egaf-scroll-to app 'evoke-list-scroll 0.0))))
      (evoke--session-schedule-preview session)
      (evoke--session-bump session))))

(defun evoke--session-refresh (session &optional force-static)
  "Refresh static (when FORCE-STATIC) and async sources in SESSION."
  (when force-static
    (clrhash (evoke-session-raw-cache session)))
  (evoke--session-cancel-async session)
  (unless (evoke-session-dynamic-items-fn session)
    (let* ((gen (cl-incf (evoke-session-async-gen session)))
           (query (or (evoke-session-query session) ""))
           (narrow (evoke-session-narrow-source session))
           (scope (or narrow (evoke-session-scope session)))
           (defs (evoke--session-enabled-sources session))
           (active-defs (if (eq scope 'all)
                            defs
                          (cl-remove-if-not
                           (lambda (d) (eq (evoke--source-def-name d) scope))
                           defs))))
      (dolist (sdef active-defs)
        (when (evoke--source-def-async sdef)
          (evoke--session-start-async-source session sdef query gen)))))
  (evoke--session-recompute-visible session nil))

;;;; Narrowing (Scope Pill), Query Changes & History Cycling

(defun evoke--session-find-narrow-source (session ch)
  "Find enabled source in SESSION whose `:narrow-key' equals CH."
  (cl-find ch (evoke--session-enabled-sources session)
           :key #'evoke--source-def-narrow-key
           :test #'eql))

(defun evoke--session-on-query-change (session new-query)
  "Handle live search text change to NEW-QUERY in SESSION."
  (let ((q (or new-query "")))
    (setf (evoke-session-history-idx session) -1)
    ;; Narrow-key trigger: in multi-source `all' scope, "<key> " locks onto source.
    (if (and (null (evoke-session-dynamic-items-fn session))
             (eq (evoke-session-scope session) 'all)
             (null (evoke-session-narrow-source session))
             (= (length q) 2)
             (= (aref q 1) ?\s)
             (evoke--session-find-narrow-source session (aref q 0)))
        (let ((sdef (evoke--session-find-narrow-source session (aref q 0))))
          (setf (evoke-session-narrow-source session) (evoke--source-def-name sdef)
                (evoke-session-selected-idx session) 0
                (evoke-session-action-menu-p session) nil)
          (evoke--session-set-query-text session "")
          (evoke--session-refresh session nil))
      ;; `find-file' path shortcuts: typing `~/' or `//' resets directory prefix.
      (when (evoke-session-path-mode-p session)
        (cond
         ((string-suffix-p "/~/" q)
          (setq q "~/")
          (evoke--session-set-query-text session q))
         ((and (> (length q) 2) (string-suffix-p "//" q)
               (not (string-prefix-p "//" q)))
          (setq q "/")
          (evoke--session-set-query-text session q))))
      (setf (evoke-session-query session) q
            (evoke-session-selected-idx session) 0
            (evoke-session-action-menu-p session) nil)
      (evoke--session-refresh session nil))))

(defun evoke--session-clear-narrow (session)
  "Clear active Scope Pill narrowing in SESSION and return to `all'."
  (when (evoke-session-narrow-source session)
    (setf (evoke-session-narrow-source session) nil
          (evoke-session-selected-idx session) 0)
    (evoke--session-refresh session nil)
    t))

(defun evoke--session-cycle-history (session delta)
  "Cycle through SESSION profile's query history by DELTA (`M-r')."
  (let* ((hist (evoke-history-get (or (evoke-session-profile session)
                                      (evoke-session-name session))))
         (n (length hist)))
    (when (> n 0)
      (let ((cur (evoke-session-history-idx session)))
        (when (< cur 0)
          (setf (evoke-session-history-draft session) (evoke-session-query session)))
        (let ((next (+ cur delta)))
          (cond
           ((< next 0)
            (setf (evoke-session-history-idx session) -1)
            (evoke--session-set-query-text
             session (or (evoke-session-history-draft session) ""))
            (evoke--session-refresh session nil))
           (t
            (let ((idx (mod next n)))
              (setf (evoke-session-history-idx session) idx)
              (evoke--session-set-query-text session (nth idx hist))
              (evoke--session-refresh session nil)))))))))

;;;; Navigation, Pointer Arbitration, Scope Cycling & Multi-Mark

(defun evoke--session-move (session delta &optional absolute-p)
  "Move selection in SESSION by DELTA (or to ABSOLUTE-P index)."
  (setf (evoke-session-pointer-locked-p session) t)
  (if (or (evoke-session-action-menu-p session)
          (eq (evoke-session-mode session) 'act-at-point))
      (let* ((item (evoke--session-selected-item session))
             (acts (plist-get (evoke-actions-for item) :all))
             (n (length acts)))
        (when (> n 0)
          (let* ((cur (evoke-session-action-idx session))
                 (next (if absolute-p
                           (max 0 (min (1- n) delta))
                         (mod (+ cur delta) n))))
            (setf (evoke-session-action-idx session) next)
            (evoke--session-bump session))))
    (let ((n (length (evoke-session-items session))))
      (when (> n 0)
        (let* ((cur (evoke-session-selected-idx session))
               (next (cond
                      (absolute-p (max 0 (min (1- n) delta)))
                      ((> (abs delta) 1) (max 0 (min (1- n) (+ cur delta))))
                      (t (mod (+ cur delta) n))))
               (rvec (evoke-session-item-row-index session))
               (vrow (if (and (vectorp rvec) (< next (length rvec)))
                         (aref rvec next)
                       next)))
          (setf (evoke-session-selected-idx session) next)
          (when-let* ((app (evoke--session-app session)))
            (ignore-errors
              (egaf-scroll-into-view app 'evoke-list-scroll vrow evoke--row-height)))
          (evoke--session-schedule-preview session)
          (evoke--session-bump session))))))

(defun evoke--session-pointer-hover (session idx ev)
  "Select IDX on pointer movement EV only after real cursor displacement (> 4 px)."
  (let* ((x (float (or (plist-get ev :x) 0.0)))
         (y (float (or (plist-get ev :y) 0.0)))
         (last (evoke-session-pointer-last-xy session))
         (moved (or (null last)
                    (> (abs (- x (car last))) 4.0)
                    (> (abs (- y (cdr last))) 4.0))))
    (when moved
      (setf (evoke-session-pointer-last-xy session) (cons x y)
            (evoke-session-pointer-locked-p session) nil))
    (unless (or (evoke-session-pointer-locked-p session)
                (evoke-session-action-menu-p session)
                (= idx (evoke-session-selected-idx session)))
      (setf (evoke-session-selected-idx session) idx)
      (evoke--session-schedule-preview session)
      (evoke--session-bump session))))

(defun evoke--session-cycle-scope (session delta)
  "Cycle active section tab in SESSION by DELTA."
  (let* ((secs (evoke-session-sections session))
         (n (length secs)))
    (when (> n 1)
      (let* ((cur (or (evoke-session-narrow-source session)
                      (evoke-session-scope session)))
             (pos (or (cl-position cur secs :key #'car) 0))
             (next (car (nth (mod (+ pos delta) n) secs))))
        (setf (evoke-session-narrow-source session) nil
              (evoke-session-scope session) next
              (evoke-session-selected-idx session) 0
              (evoke-session-action-menu-p session) nil)
        (evoke--session-refresh session nil)))))

(defun evoke--session-set-scope (session scope-sym)
  "Switch SESSION directly to section tab SCOPE-SYM."
  (when (assq scope-sym (evoke-session-sections session))
    (setf (evoke-session-narrow-source session) nil
          (evoke-session-scope session) scope-sym
          (evoke-session-selected-idx session) 0
          (evoke-session-action-menu-p session) nil)
    (evoke--session-refresh session nil)))

(defun evoke--session-toggle-mark (session)
  "Toggle multi-select mark on the currently selected item in SESSION."
  (when-let* ((it (evoke--session-selected-item session)))
    (let ((id (evoke-item-id it))
          (marks (evoke-session-marks session)))
      (if (gethash id marks)
          (remhash id marks)
        (puthash id it marks)))
    (evoke--session-move session 1)))

(defun evoke--session-toggle-action-menu (session)
  "Toggle in-place right-pane Action Palette (`C-.') in SESSION."
  (when (and (evoke--session-selected-item session)
             (not (eq (evoke-session-mode session) 'act-at-point)))
    (setf (evoke-session-action-menu-p session)
          (not (evoke-session-action-menu-p session))
          (evoke-session-action-idx session) 0)
    (evoke--session-bump session)))

(defun evoke--session-scroll-preview (session delta)
  "Scroll SESSION's right preview pane vertically by DELTA pixels."
  (when-let* ((app (evoke--session-app session)))
    (let* ((off (ignore-errors (egaf-scroll-offset app 'evoke-preview-scroll)))
           (cur (cond ((consp off) (float (or (cdr off) 0.0)))
                      ((numberp off) (float off))
                      (t 0.0))))
      (ignore-errors
        (egaf-scroll-to app 'evoke-preview-scroll (max 0.0 (+ cur (float delta))))))))

;;;; Debounced Rich Preview Scheduler & 32-Entry LRU Cache

(defun evoke--session-cancel-preview-timer (session)
  "Cancel pending debounced preview timer on SESSION."
  (when (timerp (evoke-session-preview-timer session))
    (ignore-errors (cancel-timer (evoke-session-preview-timer session))))
  (setf (evoke-session-preview-timer session) nil))

(defun evoke--session-preview-cache-put (session key node)
  "Insert preview NODE under KEY into SESSION's bounded LRU cache."
  (let ((tbl (evoke-session-preview-cache session))
        (ord (delq key (evoke-session-preview-cache-order session))))
    (puthash key node tbl)
    (push key ord)
    (while (> (length ord) evoke--preview-cache-limit)
      (let ((evict (car (last ord))))
        (setq ord (nbutlast ord))
        (remhash evict tbl)))
    (setf (evoke-session-preview-cache-order session) ord)))

(defun evoke--session-schedule-preview (session)
  "Schedule debounced rich preview computation for SESSION's selected item."
  (evoke--session-cancel-preview-timer session)
  (let* ((item (evoke--session-selected-item session))
         (gen (cl-incf (evoke-session-preview-gen session))))
    (if (null item)
        (setf (evoke-session-preview-item-id session) nil
              (evoke-session-preview-rich-node session) nil)
      (let* ((id (evoke-item-id item))
             (pdef (evoke-previewer-get (evoke-item-category item)))
             (rich-fn (and pdef (evoke--previewer-def-rich pdef)))
             (cache-key (cons (evoke-item-category item) id))
             (cached (gethash cache-key (evoke-session-preview-cache session) 'miss)))
        (setf (evoke-session-preview-item-id session) id)
        (cond
         ((not (eq cached 'miss))
          (setf (evoke-session-preview-rich-node session) cached))
         ((not (functionp rich-fn))
          (setf (evoke-session-preview-rich-node session) nil))
         (t
          (setf (evoke-session-preview-rich-node session) 'loading)
          (let* ((deb (or (evoke--previewer-def-debounce pdef)
                          evoke-preview-debounce))
                 (run-rich
                  (lambda ()
                    (setf (evoke-session-preview-timer session) nil)
                    (when (and (eq gen (evoke-session-preview-gen session))
                               (evoke--session-app session))
                      (let* ((app (evoke--session-app session))
                             (st (egaf-style app))
                             (node (ignore-errors (funcall rich-fn item st))))
                        (evoke--session-preview-cache-put session cache-key node)
                        (setf (evoke-session-preview-rich-node session) node)
                        (evoke--session-bump session))))))
            (if (or noninteractive (<= deb 0.0)
                    (eq (evoke-session-mode session) 'act-at-point))
                (funcall run-rich)
              (setf (evoke-session-preview-timer session)
                    (run-at-time deb nil run-rich))))))))))

;;;; Unified Submission, Action Execution & Export

(defun evoke--session-submit (session &optional force-raw)
  "Handle `RET' (or `C-RET' when FORCE-RAW) uniformly across all frontdoors."
  (cond
   ;; Action Palette or `act-at-point' mode executes highlighted action.
   ((or (evoke-session-action-menu-p session)
        (eq (evoke-session-mode session) 'act-at-point))
    (when-let* ((it (evoke--session-selected-item session))
                (acts (plist-get (evoke-actions-for it) :all))
                (act (nth (evoke-session-action-idx session) acts)))
      (evoke--session-run-action session act)))
   ;; Blocking `completing-read' outcome returns selected or raw string.
   ((eq (evoke-session-outcome session) 'return)
    (let* ((q (or (evoke-session-query session) ""))
           (it (unless force-raw (evoke--session-selected-item session)))
           (def (evoke-session-default-value session))
           (req (evoke-session-require-match session))
           (val (cond
                 (force-raw q)
                 (it (let ((v (evoke-item-value it)))
                       (cond ((stringp v) v)
                             ((symbolp v) (symbol-name v))
                             ((bufferp v) (buffer-name v))
                             (t (or (evoke-item-title it) q)))))
                 ((and (string-empty-p q) (stringp def)) def)
                 ((and (string-empty-p q) (consp def) (stringp (car def))) (car def))
                 ((not req) q)
                 (t nil))))
      (cond
       ((stringp val)
        (evoke-history-push (or (evoke-session-profile session)
                                (evoke-session-name session))
                            q)
        (when it
          (evoke-record-visit (evoke-item-category it)
                              (or (evoke-item-id it) val)))
        (egaf-popup-finish (evoke-session-popup session) val))
       (t
        (when-let* ((app (evoke--session-app session)))
          (egaf-ui-notify app "No match" :variant 'warning :duration 1.2))))))
   ;; Standard `'act' outcome runs primary action on selected item.
   (t
    (evoke-history-push (or (evoke-session-profile session)
                            (evoke-session-name session))
                        (evoke-session-query session))
    (when-let* ((it (evoke--session-selected-item session))
                (prim (plist-get (evoke-actions-for it) :primary)))
      (evoke--session-run-action session prim)))))

(defun evoke--session-run-action (session action &optional explicit-items)
  "Execute `evoke--action-def' ACTION on EXPLICIT-ITEMS or active targets."
  (when (and (evoke-session-p session) (evoke--action-def-p action))
    (let* ((targets (or explicit-items (evoke--session-active-targets session)))
           (fn (evoke--action-def-fn action))
           (after (evoke--action-def-after action))
           (batch-p (evoke--action-def-batch-p action))
           (pop (evoke-session-popup session))
           (cbuf (evoke-session-caller-buffer session))
           (cwin (evoke-session-caller-window session))
           (blocking-p (eq (evoke-session-outcome session) 'return)))
      (when (and targets (functionp fn))
        (evoke-history-push (or (evoke-session-profile session)
                                (evoke-session-name session))
                            (evoke-session-query session))
        (dolist (it targets)
          (evoke-record-visit (evoke-item-category it)
                              (or (evoke-item-id it) (evoke-item-title it))))
        (when (and (eq after 'close) (not blocking-p))
          (egaf-popup-close pop nil))
        (let ((invoke
               (lambda ()
                 (if batch-p
                     (funcall fn targets)
                   (dolist (it targets)
                     (funcall fn it))))))
          (cond
           ((and (eq after 'close) (not blocking-p))
            (when (window-live-p cwin)
              (select-window cwin))
            (funcall invoke))
           ((buffer-live-p cbuf)
            (with-current-buffer cbuf (funcall invoke)))
           (t (funcall invoke))))
        ;; Inside blocking `completing-read', `'close' actions abort read cleanly
        ;; after executing (matching `embark-act' quit-after-action semantics).
        (when (and blocking-p (eq after 'close))
          (egaf-popup-abort pop))
        (pcase after
          ('stay-refresh
           (clrhash (evoke-session-marks session))
           (clrhash (evoke-session-preview-cache session))
           (setf (evoke-session-action-menu-p session) nil)
           (evoke--session-refresh session t))
          ('stay
           (setf (evoke-session-action-menu-p session) nil)
           (when-let* ((app (evoke--session-app session)))
             (egaf-ui-notify app (format "%s (%d)"
                                      (evoke--action-def-label action)
                                      (length targets))
                          :variant 'info :duration 1.6))
           (evoke--session-bump session)))))))

(defun evoke--session-export (session)
  "Promote SESSION's current filtered results into a native Emacs buffer."
  (when (evoke-session-p session)
    (let* ((items (evoke-session-items session))
           (sel (evoke--session-selected-item session))
           (scope (or (evoke-session-narrow-source session)
                      (evoke-session-scope session)))
           (cat (or (and sel (evoke-item-category sel))
                    (and (car items) (evoke-item-category (car items)))))
           (exp-fn (evoke-exporter-for cat (unless (eq scope 'all) scope)))
           (query (evoke-session-query session))
           (pop (evoke-session-popup session))
           (blocking-p (eq (evoke-session-outcome session) 'return)))
      (when (functionp exp-fn)
        (if blocking-p
            (progn
              (run-at-time 0 nil exp-fn items query scope)
              (egaf-popup-abort pop))
          (egaf-popup-close pop nil)
          (funcall exp-fn items query scope))))))

(defun evoke--session-cleanup (session)
  "Release timers, async jobs, and stack registration for SESSION."
  (evoke--session-cancel-async session)
  (evoke--session-cancel-preview-timer session)
  (setq evoke--session-stack (delq session evoke--session-stack)))

(provide 'evoke-session)
;;; evoke-session.el ends here
