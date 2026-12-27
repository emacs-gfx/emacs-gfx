;;; egaf-bench.el --- Universal performance benchmark & bottleneck profiler for EGAF -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Universal, zero-idle-overhead performance benchmark and root-cause bottleneck
;; diagnostic toolkit for EGAF applications (`M-x egaf-bench-app',
;; `egaf-bench-run', `egaf-bench-all', `egaf-bench-measure'):
;;
;; - Decomposes every interactive frame into mutually exclusive pipeline stages:
;;   `:render' (app VNode builder), `:reconcile' (component memoization & CSS),
;;   `:layout' (Flex/Grid/text layout & glyph metrics), `:scene' (Elisp diff +
;;   native GPU scene apply), `:dom' (Spatial Text-DOM projection & hit scans,
;;   both synchronous and deferred timers), `:input' (event routing & callbacks),
;;   and `:gc' (Emacs garbage-collection pauses).
;; - Exercises real user interaction paths automatically on any `egaf-defapp':
;;   `cold-render', `control-clicks' (real pointer down/up/click + command hooks
;;   across discovered safe controls), `hover-sweep' (pointer scrubbing across
;;   controls, rows, and charts), `scroll-steps' (fast-path & virtual-slice
;;   boundary jumps), `keyboard-nav' (`j'/`k'/`TAB'/`ESC'), `text-input'
;;   (character-by-character in-canvas typing), `resize-sweep' (`1200 -> 860 ->
;;   500 dp'), and `state-tick' (periodic progress / telemetry ticks).
;; - Classifies bottlenecks automatically into `[FRAMEWORK]' vs `[APP]' layers
;;   with concrete root-cause explanations and actionable optimization hints.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'egfx)
(require 'egaf-signal)
(require 'egaf-node)
(require 'egaf-component)
(require 'egaf-layout)
(require 'egaf-scene)
(require 'egaf-runtime)
(require 'egaf-dom)
(require 'egaf-emacs)

(defconst egaf-bench--default-scenarios
  '(cold-render
    control-clicks
    hover-sweep
    scroll-steps
    keyboard-nav
    text-input
    resize-sweep
    state-tick)
  "Ordered interaction stress scenarios executed by `egaf-bench-run'.")

(defconst egaf-bench--unsafe-control-regexp
  (concat "\\(?:\\`\\|[-_:/ ]\\)"
          "\\(?:quit\\|exit\\|close\\|del\\|delete\\|remove\\|kill\\|clear\\|"
          "disc\\|disconnect\\|reconnect\\|connect\\|login\\|logout\\|qr\\|"
          "sms\\|broker\\|export\\|report\\|note\\|dired\\|new-term\\|"
          "open-web\\|open-dl\\|find-file\\|switch-buffer\\|describe\\|"
          "dl\\|download\\|transcribe\\|submit\\|send\\|post\\|create\\|"
          "reset\\|flip\\|dock\\|expand\\|omnibox\\|prompt\\|play\\|mute\\|"
          "vol\\|volume\\|fav\\|like\\|clap\\|star\\|sub-pl\\|follow\\|"
          "buy\\|sell\\|order\\|retry\\|btn-node\\|node-badge\\|workspace-sidebar\\)"
          "\\(?:\\'\\|[-_:/0-9 ]\\)")
  "Regexp matching control IDs/keys excluded from automated click fuzzing.
Prevents benchmarking from starting audio playback, deleting user data,
spawning external windows/processes, or closing the benchmarked buffer.")

(defconst egaf-bench--unsafe-label-regexp
  (concat "\\(?:退出\\|关闭\\|删除\\|清空\\|断开\\|重连\\|连接\\|登录\\|扫码\\|"
          "下载\\|转写\\|发送\\|提交\\|新建\\|创建\\|恢复默认\\|导出\\|长桥\\|"
          "笔记\\|报告\\|播放\\|暂停\\|静音\\|收藏\\|喜欢\\|平仓\\|下单\\|"
          "终端\\|浏览器\\|Find File\\|Switch Buffer\\|Describe Function\\|"
          "Workspace Sidebar\\|Quit\\|Close\\|Delete\\|Clear\\|Disconnect\\|"
          "Connect\\|Login\\|Terminal\\|Dired\\|Browser\\|Web\\|URL\\|"
          "Approve\\|Kill\\|×\\)")
  "Regexp matching visible button labels skipped during automated clicks.")

;;;; Statistical Helpers

(defun egaf-bench--percentile (sorted-nums pct)
  "Return PCT (`0.0..1.0') percentile from ascending SORTED-NUMS list."
  (if (null sorted-nums)
      0.0
    (let* ((n (length sorted-nums))
           (pos (* (max 0.0 (min 1.0 (float pct))) (1- n)))
           (lo (floor pos))
           (hi (min (1- n) (1+ lo)))
           (frac (- pos lo))
           (v0 (float (nth lo sorted-nums)))
           (v1 (float (nth hi sorted-nums))))
      (+ v0 (* frac (- v1 v0))))))

(defun egaf-bench--mean (nums)
  "Return arithmetic mean of NUMS list, or 0.0."
  (if (null nums)
      0.0
    (/ (cl-loop for x in nums sum (float x))
       (float (length nums)))))

;;;; Core Phase-Decomposed Measurement Primitive (`egaf-bench-measure')

(defun egaf-bench--drain-sync (app)
  "Flush pending synchronous EGAF render/scene commits and command hooks on APP."
  (when (egaf-live-p app)
    (when (or (egaf-app-dirty app)
              (egaf-app-root-dirty app)
              (memq app egaf--pending-apps)
              (timerp (egaf-app-flush-timer app)))
      (if (and (not (egaf-app-headless app)) (egaf-app-canvas app))
          (egaf--flush-app app)
        (egaf--ensure-layout-tree app)))
    (when (timerp (egaf-app-recommit-timer app))
      (egaf--cancel-recommit-timer app)
      (when (and (not (egaf-app-headless app)) (egaf-app-canvas app))
        (egaf--recommit-scene app)))
    (let ((buf (egaf-app-buffer app)))
      (when (and (buffer-live-p buf)
                 (not (egaf-app-headless app))
                 egaf-dom-enabled)
        (with-current-buffer buf
          (when (egaf-app-dom app)
            (egaf-dom--post-command)
            (egaf-dom--pre-redisplay (get-buffer-window buf t))))))))

(defun egaf-bench--drain-deferred-dom (app)
  "Flush any pending deferred `egaf-dom' timer on APP and return elapsed ms."
  (let ((st (and (egaf-live-p app) (egaf-app-dom app))))
    (if (and st
             egaf-dom-enabled
             (not (egaf-app-headless app))
             (or (timerp (egaf--dom-state-timer st))
                 (egaf--dom-state-dirty st)))
        (let ((t0 (float-time)))
          (when (timerp (egaf--dom-state-timer st))
            (ignore-errors (cancel-timer (egaf--dom-state-timer st)))
            (setf (egaf--dom-state-timer st) nil))
          (egaf--dom-project app)
          (* 1000.0 (- (float-time) t0)))
      0.0)))

(cl-defun egaf-bench-measure (app thunk &key label (flush-dom t))
  "Execute THUNK on live `egaf-app' APP and return a phase-timing sample plist.
Drains pending reactive commits, buffer `post-command-hook', and
`pre-redisplay-functions' inside `:sync-ms'.  When FLUSH-DOM is non-nil,
also flushes any pending `egaf-dom-sync-delay' timer into `:deferred-dom-ms'
so background main-thread projection cost is never hidden."
  (let* ((sink (make-vector 20 0))
         (_ (dotimes (i 7) (aset sink i 0.0)))
         (egaf--bench-sink sink)
         (egaf--bench-in-dom nil)
         (gc0 gcs-done)
         (gce0 (float gc-elapsed))
         (t0 (float-time))
         (_ (progn
              (funcall thunk)
              (egaf-bench--drain-sync app)))
         (sync-ms (* 1000.0 (- (float-time) t0)))
         (def-dom-ms (if flush-dom
                         (egaf-bench--drain-deferred-dom app)
                       0.0))
         (total-ms (+ sync-ms def-dom-ms))
         (gc-cnt (max 0 (- gcs-done gc0)))
         (gc-ms (max 0.0 (* 1000.0 (- (float gc-elapsed) gce0))))
         (ren-ms (float (aref sink 0)))
         (rec-ms (float (aref sink 1)))
         (lay-ms (float (aref sink 2)))
         (scw-ms (float (aref sink 3)))
         (sca-ms (float (aref sink 4)))
         (scn-ms (+ scw-ms sca-ms))
         (dom-ms (float (aref sink 5)))
         (inp-ms (max 0.0 (- total-ms ren-ms rec-ms lay-ms scn-ms dom-ms))))
    (list :label label
          :total-ms total-ms
          :sync-ms sync-ms
          :deferred-dom-ms def-dom-ms
          :render-ms ren-ms
          :reconcile-ms rec-ms
          :layout-ms lay-ms
          :scene-ms scn-ms
          :scene-walk-ms scw-ms
          :scene-apply-ms sca-ms
          :dom-ms dom-ms
          :input-ms inp-ms
          :gc-ms gc-ms
          :gc-count gc-cnt
          :root-renders (aref sink 7)
          :comp-renders (aref sink 8)
          :comp-hits (aref sink 9)
          :static-hits (aref sink 10)
          :lbox-nodes (aref sink 11)
          :layout-memo-hits (aref sink 12)
          :text-measures (aref sink 13)
          :text-measure-misses (aref sink 14)
          :scene-ops (aref sink 15)
          :image-resolves (aref sink 16)
          :dom-projects (aref sink 17)
          :dom-rewrites (aref sink 18)
          :dom-hit-scans (aref sink 19))))

;;;; Non-Blocking Safety Harness & Layout Node Discovery

(defmacro egaf-bench--with-safe-env (&rest body)
  "Evaluate BODY while preventing minibuffer hangs or focus/bell side effects."
  (declare (indent 0) (debug t))
  `(let ((inhibit-message t)
         (ring-bell-function #'ignore)
         (egaf-motion-enabled nil))
     (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) nil))
               ((symbol-function 'yes-or-no-p) (lambda (&rest _) nil))
               ((symbol-function 'read-string) (lambda (&rest _) ""))
               ((symbol-function 'read-passwd) (lambda (&rest _) ""))
               ((symbol-function 'completing-read)
                (lambda (_prompt coll &rest _)
                  (if (consp coll)
                      (let ((first (car coll)))
                        (if (consp first) (format "%s" (car first)) (format "%s" first)))
                    ""))))
       ,@body)))

(defun egaf-bench--lbox-center (lb vw vh)
  "Return visible `(CX . CY)' inside viewport `VW x VH' for LB, or nil."
  (let* ((ax (float (or (egaf-lbox-abs-x lb) 0.0)))
         (ay (float (or (egaf-lbox-abs-y lb) 0.0)))
         (w (float (or (egaf-lbox-w lb) 0.0)))
         (h (float (or (egaf-lbox-h lb) 0.0)))
         (clip (egaf-lbox-clip-rect lb))
         (x0 (max 0.0 ax (if clip (nth 0 clip) 0.0)))
         (y0 (max 0.0 ay (if clip (nth 1 clip) 0.0)))
         (x1 (min vw (+ ax w) (if clip (+ (nth 0 clip) (nth 2 clip)) vw)))
         (y1 (min vh (+ ay h) (if clip (+ (nth 1 clip) (nth 3 clip)) vh))))
    (when (and (> (- x1 x0) 3.0) (> (- y1 y0) 3.0))
      (cons (* 0.5 (+ x0 x1)) (* 0.5 (+ y0 y1))))))

(defun egaf-bench--safe-clickable-p (app lb)
  "Return non-nil when clickable `egaf-lbox' LB is safe for automated clicking."
  (let* ((node (egaf-lbox-node lb))
         (props (and node (egaf-node-props node))))
    (when (and props
               (not (plist-get props :disabled))
               (functionp (plist-get props :on-click)))
      (let* ((id (egaf-lbox-id lb))
             (key (egaf-lbox-key lb))
             (id-str (downcase (format "%s %s" (or id "") (or key ""))))
             (txt (string-trim (or (egaf--collect-lbox-text lb) ""))))
        (and (not (let ((case-fold-search t))
                    (string-match-p egaf-bench--unsafe-control-regexp id-str)))
             (not (and (not (string-empty-p txt))
                       (string-match-p egaf-bench--unsafe-label-regexp txt)))
             ;; Verify topmost hit at LB's center actually reaches LB (not occluded)
             (when-let* ((pt (egaf-bench--lbox-center
                              lb (egaf-app-width app) (egaf-app-height app)))
                         (chain (egaf--hit-chain (egaf-app-lbox app) (car pt) (cdr pt))))
               (memq lb chain)))))))

(defun egaf-bench--discover-click-targets (app &optional limit)
  "Discover up to LIMIT safe, visible clickable controls `(LABEL CX CY)' in APP."
  (let ((root (egaf-app-lbox app))
        (vw (float (or (egaf-app-width app) 1000.0)))
        (vh (float (or (egaf-app-height app) 680.0)))
        (seen (make-hash-table :test #'equal))
        (nav-targets nil)
        (other-targets nil))
    (cl-labels
        ((walk (lb)
           (when lb
             (when (egaf-bench--safe-clickable-p app lb)
               (when-let* ((pt (egaf-bench--lbox-center lb vw vh)))
                 (let* ((id (egaf-lbox-id lb))
                        (key (egaf-lbox-key lb))
                        (txt (string-trim (or (egaf--collect-lbox-text lb) "")))
                        (lbl (cond
                              ((and id (symbolp id)) (symbol-name id))
                              ((not (string-empty-p txt))
                               (truncate-string-to-width txt 24 nil nil "…"))
                              (key (format "%s" key))
                              (t (format "@%.0f,%.0f" (car pt) (cdr pt)))))
                        (dedupe (or id (and (not (string-empty-p txt)) txt) key)))
                   (unless (gethash dedupe seen)
                     (puthash dedupe t seen)
                     (let ((rec (list lbl (car pt) (cdr pt)))
                           (s (downcase (format "%s" lbl))))
                       (if (or (< (cdr pt) 92.0)
                               (> (cdr pt) (- vh 64.0))
                               (< (car pt) 220.0)
                               (string-match-p "tab\\|seg\\|nav\\|filter\\|sub\\|world\\|wf-" s))
                           (push rec nav-targets)
                         (push rec other-targets)))))))
             (dolist (ch (egaf-lbox-children lb))
               (walk ch)))))
      (walk root))
    (seq-take (append (nreverse nav-targets) (nreverse other-targets))
              (or limit 16))))

(defun egaf-bench--discover-hover-points (app &optional count)
  "Collect up to COUNT diverse `(LABEL CX CY)' hover coordinates across APP."
  (let ((root (egaf-app-lbox app))
        (vw (float (or (egaf-app-width app) 1000.0)))
        (vh (float (or (egaf-app-height app) 680.0)))
        (pts nil))
    (cl-labels
        ((walk (lb)
           (when lb
             (let* ((node (egaf-lbox-node lb))
                    (props (and node (egaf-node-props node))))
               (when (or (egaf--interactive-p lb)
                         (plist-get props :on-pointer-move)
                         (plist-get props :on-hover)
                         (plist-get props :hover)
                         (plist-get props :hover-style))
                 (when-let* ((pt (egaf-bench--lbox-center lb vw vh)))
                   (push (list (format "%s" (or (egaf-lbox-id lb)
                                                (egaf-lbox-key lb)
                                                "hover"))
                               (car pt) (cdr pt))
                         pts))))
             (dolist (ch (egaf-lbox-children lb))
               (walk ch)))))
      (walk root))
    (setq pts (nreverse pts))
    ;; Add synthetic sweep points across chart/canvas body so crosshairs scrub too
    (dotimes (i 8)
      (let ((fx (+ 0.18 (* 0.09 i)))
            (fy (+ 0.30 (* 0.06 (mod i 4)))))
        (push (list (format "sweep-%d" (1+ i)) (* vw fx) (* vh fy)) pts)))
    (seq-take pts (or count 24))))

(defun egaf-bench--discover-scrolls (app)
  "Return list of `(SCROLL-ID LBOX MAX-SY VIRTUAL-P)' in APP, richest first."
  (let ((out nil))
    (cl-labels
        ((walk (lb)
           (when lb
             (let* ((node (egaf-lbox-node lb))
                    (props (and node (egaf-node-props node))))
               (when (eq (and node (egaf-node-type node)) 'scroll)
                 (let ((sid (or (plist-get props :scroll-id)
                                (egaf-node-key node)
                                (egaf-lbox-id lb)
                                (egaf-lbox-key lb)))
                       (msy (float (or (egaf-lbox-max-scroll-y lb) 0.0)))
                       (vp (not (null (plist-member props :virtual-items)))))
                   (when sid
                     (push (list sid lb msy vp) out)))))
             (dolist (ch (egaf-lbox-children lb))
               (walk ch)))))
      (walk (egaf-app-lbox app)))
    (sort out (lambda (a b)
                (if (not (eq (nth 3 a) (nth 3 b)))
                    (nth 3 a)
                  (> (nth 2 a) (nth 2 b)))))))

(defun egaf-bench--real-click-at (app x y &optional skip-hover)
  "Dispatch native pointer click sequence (`down -> up -> click') at X, Y.
Positions hover first unless SKIP-HOVER is non-nil."
  (let ((base (list :x (float x) :y (float y) :button 'left :modifiers nil)))
    (if (and (not (egaf-app-headless app)) (egaf-app-canvas app))
        (progn
          (unless skip-hover
            (egaf--handle-hover app (append '(:type hover-move) base)))
          (egaf--handle-pointer-down app (append '(:type pointer-down) base))
          (egaf--handle-pointer-up app (append '(:type pointer-up) base))
          (egaf--handle-click app (append '(:type click) base)))
      ;; Headless layout-tree fallback
      (when-let* ((chain (egaf--hit-chain (egaf-app-lbox app) (float x) (float y))))
        (egaf--dispatch-chain app chain 'click :on-click-capture :on-click
                              (append '(:type click) base) nil)))))

;;;; Scenario Runners

(defun egaf-bench--run-cold-render (app flush-dom)
  "Measure full uncached root render + layout + scene + DOM projection on APP."
  (let ((samples nil))
    (dotimes (i 3)
      (push
       (egaf-bench-measure
        app
        (lambda ()
          (when-let* ((dom-st (egaf-app-dom app)))
            (setf (egaf--dom-state-content-sig dom-st) nil))
          (setf (egaf-app-root-dirty app) t)
          (if (and (not (egaf-app-headless app)) (egaf-app-canvas app))
              (egaf--flush-app app)
            (egaf--ensure-layout-tree app)))
        :label (format "cold-%d" (1+ i))
        :flush-dom flush-dom)
       samples))
    (nreverse samples)))

(defun egaf-bench--close-open-popups (app)
  "Cleanly dismiss any floating `egaf-popup' or modal overlay opened on APP."
  (when (and (fboundp 'egaf-popup-active) (fboundp 'egaf-popup-close))
    (let ((guard 0))
      (while (and (egaf-popup-active) (< guard 8))
        (setq guard (1+ guard))
        (ignore-errors (egaf-popup-close (egaf-popup-active) t)))))
  (when (egaf-live-p app)
    (let ((guard 0))
      (while (and (< guard 6)
                  (cl-some (lambda (e) (not (memq (car e) '(:toast :tooltip))))
                           (egaf-app-overlays app)))
        (setq guard (1+ guard))
        (unless (ignore-errors (egaf-dismiss-or-escape app))
          (egaf-overlay-clear app nil)))
      (when (cl-some (lambda (e) (not (memq (car e) '(:toast :tooltip))))
                     (egaf-app-overlays app))
        (egaf-overlay-clear app nil)))))

(defun egaf-bench--run-control-clicks (app flush-dom)
  "Click discovered safe interactive controls via real pointer events on APP."
  (when (and (not noninteractive)
             (not (egaf-app-headless app))
             (fboundp 'egaf--popup-prewarm))
    (ignore-errors (egaf--popup-prewarm (egaf--app-frame app))))
  (let* ((initial (egaf-bench--discover-click-targets app 10))
         (samples nil)
         (clicked (make-hash-table :test #'equal)))
    (dolist (tgt initial)
      (let ((lbl (nth 0 tgt))
            (cx (nth 1 tgt))
            (cy (nth 2 tgt)))
        (puthash lbl t clicked)
        ;; Pre-position cursor over target (hover is benchmarked in `hover-sweep')
        (when (and (not (egaf-app-headless app)) (egaf-app-canvas app))
          (egaf--handle-hover
           app (list :type 'hover-move :x (float cx) :y (float cy) :modifiers nil))
          (egaf-bench--drain-sync app))
        (push (egaf-bench-measure
               app
               (lambda () (egaf-bench--real-click-at app cx cy t))
               :label lbl
               :flush-dom flush-dom)
              samples)
        (egaf-bench--with-safe-env
          (when (or (and (fboundp 'egaf-popup-active) (egaf-popup-active))
                    (cl-some (lambda (e) (not (memq (car e) '(:toast :tooltip))))
                             (egaf-app-overlays app)))
            (egaf-bench--close-open-popups app)
            (egaf-bench--drain-sync app)))
        ;; Also test 1 newly exposed control on switched tabs/views
        (let ((fresh (cl-find-if
                      (lambda (c) (not (gethash (nth 0 c) clicked)))
                      (egaf-bench--discover-click-targets app 8))))
          (when (and fresh (< (length samples) 16))
            (puthash (nth 0 fresh) t clicked)
            (when (and (not (egaf-app-headless app)) (egaf-app-canvas app))
              (egaf--handle-hover
               app (list :type 'hover-move
                         :x (float (nth 1 fresh))
                         :y (float (nth 2 fresh))
                         :modifiers nil))
              (egaf-bench--drain-sync app))
            (push (egaf-bench-measure
                   app
                   (lambda ()
                     (egaf-bench--real-click-at app (nth 1 fresh) (nth 2 fresh) t))
                   :label (nth 0 fresh)
                   :flush-dom flush-dom)
                  samples)
            (egaf-bench--with-safe-env
              (when (or (and (fboundp 'egaf-popup-active) (egaf-popup-active))
                        (cl-some (lambda (e) (not (memq (car e) '(:toast :tooltip))))
                                 (egaf-app-overlays app)))
                (egaf-bench--close-open-popups app)
                (egaf-bench--drain-sync app)))))))
    ;; Click first nav item again so the app returns to its primary home tab
    (when initial
      (let ((home (car initial)))
        (when (and (not (egaf-app-headless app)) (egaf-app-canvas app))
          (egaf--handle-hover
           app (list :type 'hover-move
                     :x (float (nth 1 home))
                     :y (float (nth 2 home))
                     :modifiers nil))
          (egaf-bench--drain-sync app))
        (push (egaf-bench-measure
               app
               (lambda ()
                 (egaf-bench--real-click-at app (nth 1 home) (nth 2 home) t))
               :label (format "return:%s" (nth 0 home))
               :flush-dom flush-dom)
              samples)))
    (egaf-bench--with-safe-env
      (egaf-bench--close-open-popups app)
      (egaf-bench--drain-sync app))
    (nreverse samples)))

(defun egaf-bench--run-hover-sweep (app flush-dom)
  "Sweep 24 pointer-move / hover events across interactive elements on APP."
  (let ((pts (egaf-bench--discover-hover-points app 22))
        (samples nil))
    (dolist (pt pts)
      (let ((lbl (nth 0 pt))
            (cx (nth 1 pt))
            (cy (nth 2 pt)))
        (push (egaf-bench-measure
               app
               (lambda ()
                 (when (and (not (egaf-app-headless app)) (egaf-app-canvas app))
                   (egaf--handle-hover
                    app (list :type 'hover-move :x cx :y cy :modifiers nil))))
               :label lbl
               :flush-dom flush-dom)
              samples)))
    (push (egaf-bench-measure
           app
           (lambda ()
             (when (and (not (egaf-app-headless app)) (egaf-app-canvas app))
               (egaf--handle-hover app '(:type hover-leave))))
           :label "hover-leave"
           :flush-dom flush-dom)
          samples)
    (nreverse samples)))

(defun egaf-bench--run-scroll-steps (app flush-dom)
  "Benchmark small fast-path scroll steps & virtual-slice jumps on APP."
  (let* ((scrolls (egaf-bench--discover-scrolls app))
         (primary (car scrolls))
         (samples nil))
    (if (null primary)
        nil
      (let* ((sid (nth 0 primary))
             (max-sy (max 120.0 (nth 2 primary)))
             (orig-sy (cdr (egaf-scroll-offset app sid)))
             (steps '(24.0 52.0 84.0 260.0 520.0 860.0 440.0 120.0 36.0 0.0)))
        (dolist (raw-y steps)
          (let ((ty (min max-sy raw-y)))
            (push (egaf-bench-measure
                   app
                   (lambda () (egaf-scroll-to app sid ty nil))
                   :label (format "%s@%.0f" sid ty)
                   :flush-dom flush-dom)
                  samples)))
        (egaf-scroll-to app sid orig-sy nil)
        (egaf-bench--drain-sync app)
        (nreverse samples)))))

(defun egaf-bench--run-keyboard-nav (app flush-dom)
  "Benchmark Emacs keyboard navigation (`j', `k', `TAB', `ESC') + hooks on APP."
  (let ((buf (egaf-app-buffer app))
        (samples nil))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (dolist (spec '((egaf-dom-next-line   . "j-down-1")
                        (egaf-dom-next-line   . "j-down-2")
                        (egaf-dom-next-line   . "j-down-3")
                        (egaf-dom-prev-line   . "k-up-1")
                        (egaf-dom-prev-line   . "k-up-2")
                        (egaf-dom-next-action . "TAB-next-1")
                        (egaf-dom-next-action . "TAB-next-2")
                        (egaf-dom-prev-action . "S-TAB-prev")
                        (egaf-dismiss-or-escape . "ESC-reset")))
          (let ((cmd (car spec))
                (lbl (cdr spec)))
            (push (egaf-bench-measure
                   app
                   (lambda ()
                     (let ((this-command cmd))
                       (ignore-errors
                         (if (eq cmd 'egaf-dismiss-or-escape)
                             (egaf-dismiss-or-escape app)
                           (funcall cmd)))))
                   :label lbl
                   :flush-dom flush-dom)
                  samples)))))
    (nreverse samples)))

(defun egaf-bench--run-text-input (app flush-dom)
  "Benchmark live in-canvas typing & backspacing on APP's `egaf-editable'."
  (let ((ed-id nil)
        (ed-entry nil))
    (maphash (lambda (k v)
               (when (and (null ed-id)
                          (not (plist-get (egaf-node-props (plist-get v :node))
                                          :read-only))
                          (not (plist-get (egaf-node-props (plist-get v :node))
                                          :disabled)))
                 (setq ed-id k ed-entry v)))
             (egaf-app-editable-map app))
    (if (null ed-id)
        nil
      (ignore ed-entry)
      (let ((samples nil))
        (push (egaf-bench-measure
               app
               (lambda () (egaf-focus app ed-id))
               :label (format "focus:%s" ed-id)
               :flush-dom flush-dom)
              samples)
        (dolist (ch '("e" "g" "a" "f"))
          (let ((c ch))
            (push (egaf-bench-measure
                   app
                   (lambda () (egaf-editable-type app ed-id c))
                   :label (format "type:%s" c)
                   :flush-dom flush-dom)
                  samples)))
        (dotimes (i 4)
          (push (egaf-bench-measure
                 app
                 (lambda () (egaf--editable-handle-action app 'backspace))
                 :label (format "backspace-%d" (1+ i))
                 :flush-dom flush-dom)
                samples))
        (push (egaf-bench-measure
               app
               (lambda ()
                 (ignore-errors (egaf-dismiss-or-escape app))
                 (egaf-focus app nil))
               :label "blur"
               :flush-dom flush-dom)
              samples)
        (nreverse samples)))))

(defun egaf-bench--run-resize-sweep (app flush-dom)
  "Benchmark responsive 3-width layout adaptation (`1200 -> 860 -> 500 dp')."
  (let* ((orig-w (float (or (egaf-app-width app) 1180.0)))
         (orig-h (float (or (egaf-app-height app) 760.0)))
         (sc (max 0.5 (float (or (egaf-app-cached-scale app) 1.0))))
         (cv (egaf-app-canvas app))
         (samples nil))
    (dolist (target-w (list 1200.0 860.0 500.0 orig-w))
      (let ((tw target-w))
        (push
         (egaf-bench-measure
          app
          (lambda ()
            (if (and cv (egfx-live-p cv) (not (egaf-app-headless app)))
                (cl-letf (((symbol-function 'egfx-canvas-size)
                           (lambda (_c) (cons (* tw sc) (* orig-h sc)))))
                  (egaf--flush-app app))
              (setf (egaf-app-width app) tw
                    (egaf-app-root-dirty app) t)
              (egaf--ensure-layout-tree app)))
          :label (format "width-%.0fdp" tw)
          :flush-dom flush-dom)
         samples)))
    (nreverse samples)))

(defun egaf-bench--detect-tick-key (app)
  "Detect high-frequency reactive progress/telemetry key on APP, or nil."
  (let ((ht (egaf-app-state app)))
    (cond
     ((gethash :pos-sec ht) :pos-sec)
     ((gethash :chart-offset ht) :chart-offset)
     (t nil))))

(defun egaf-bench--run-state-tick (app flush-dom)
  "Benchmark 10 periodic reactive progress or telemetry refresh ticks on APP."
  (let* ((tick-key (egaf-bench--detect-tick-key app))
         (orig-val (and tick-key (egaf-untracked (egaf-get app tick-key))))
         (samples nil))
    (unwind-protect
        (dotimes (i 10)
          (let ((step (1+ i)))
            (push
             (egaf-bench-measure
              app
              (lambda ()
                (cond
                 ((eq tick-key :pos-sec)
                  (egaf-set app :pos-sec (+ (float (or orig-val 0.0)) (* 0.5 step))))
                 ((eq tick-key :chart-offset)
                  (egaf-set app :chart-offset (mod step 5)))
                 (t
                  (setf (egaf-app-root-dirty app) t)
                  (egaf-refresh app))))
              :label (format "tick-%s-%d" (or tick-key "refresh") step)
              :flush-dom flush-dom)
             samples)))
      (when tick-key
        (egaf-set app tick-key orig-val)
        (egaf-bench--drain-sync app)
        (when flush-dom (egaf-bench--drain-deferred-dom app))))
    (nreverse samples)))

;;;; Scenario Aggregation & Root-Cause Bottleneck Classifier

(defsubst egaf-bench--sample-jank-p (sample)
  "Return non-nil when SAMPLE blocked the main thread >= 16 ms in a single turn.
Checks both the synchronous interactive frame (`:sync-ms') and the deferred
`egaf-dom' idle timer turn (`:deferred-dom-ms') independently."
  (>= (max (float (or (plist-get sample :sync-ms) 0.0))
           (float (or (plist-get sample :deferred-dom-ms) 0.0)))
      16.0))

(defun egaf-bench--summarize-scenario (name samples)
  "Aggregate sample plists SAMPLES under scenario NAME into a summary plist."
  (let* ((totals (sort (mapcar (lambda (s) (plist-get s :total-ms)) samples) #'<))
         (syncs (sort (mapcar (lambda (s) (plist-get s :sync-ms)) samples) #'<))
         (def-doms (sort (mapcar (lambda (s) (plist-get s :deferred-dom-ms)) samples) #'<))
         (slowest (car (sort (copy-sequence samples)
                             (lambda (a b)
                               (> (plist-get a :total-ms) (plist-get b :total-ms))))))
         (avg-of (lambda (k)
                   (egaf-bench--mean (mapcar (lambda (s) (or (plist-get s k) 0.0)) samples))))
         (sum-of (lambda (k)
                   (cl-loop for s in samples sum (or (plist-get s k) 0)))))
    (list :name name
          :count (length samples)
          :p50-ms (egaf-bench--percentile totals 0.50)
          :p95-ms (egaf-bench--percentile totals 0.95)
          :max-ms (if totals (car (last totals)) 0.0)
          :mean-ms (egaf-bench--mean totals)
          :sync-p95-ms (egaf-bench--percentile syncs 0.95)
          :deferred-dom-p95-ms (egaf-bench--percentile def-doms 0.95)
          :jank-16ms (cl-count-if #'egaf-bench--sample-jank-p samples)
          :slowest-target (and slowest (plist-get slowest :label))
          :slowest-sample slowest
          :phase-avg (list :render-ms (funcall avg-of :render-ms)
                           :reconcile-ms (funcall avg-of :reconcile-ms)
                           :layout-ms (funcall avg-of :layout-ms)
                           :scene-ms (funcall avg-of :scene-ms)
                           :scene-walk-ms (funcall avg-of :scene-walk-ms)
                           :scene-apply-ms (funcall avg-of :scene-apply-ms)
                           :dom-ms (funcall avg-of :dom-ms)
                           :input-ms (funcall avg-of :input-ms)
                           :gc-ms (funcall avg-of :gc-ms))
          :counters (list :root-renders (funcall sum-of :root-renders)
                          :comp-renders (funcall sum-of :comp-renders)
                          :comp-hits (funcall sum-of :comp-hits)
                          :static-hits (funcall sum-of :static-hits)
                          :lbox-nodes-avg (round (funcall avg-of :lbox-nodes))
                          :layout-memo-hits (funcall sum-of :layout-memo-hits)
                          :text-measures (funcall sum-of :text-measures)
                          :text-measure-misses (funcall sum-of :text-measure-misses)
                          :scene-ops (funcall sum-of :scene-ops)
                          :image-resolves (funcall sum-of :image-resolves)
                          :dom-projects (funcall sum-of :dom-projects)
                          :dom-rewrites (funcall sum-of :dom-rewrites)
                          :dom-hit-scans (funcall sum-of :dom-hit-scans)
                          :gc-count (funcall sum-of :gc-count))
          :samples samples)))

(defun egaf-bench--classify-bottlenecks (app scenarios)
  "Classify `[FRAMEWORK]' vs `[APP]' bottlenecks from SCENARIOS on APP."
  (let ((findings nil)
        (tick-key (egaf-bench--detect-tick-key app)))
    (dolist (sc scenarios)
      (let* ((sname (plist-get sc :name))
             (p95 (plist-get sc :p95-ms))
             (max-ms (plist-get sc :max-ms))
             (ph (plist-get sc :phase-avg))
             (cnt (plist-get sc :counters))
             (slow-s (plist-get sc :slowest-sample))
             (ren-ms (plist-get ph :render-ms))
             (rec-ms (plist-get ph :reconcile-ms))
             (lay-ms (plist-get ph :layout-ms))
             (scn-ms (plist-get ph :scene-ms))
             (dom-ms (plist-get ph :dom-ms))
             (inp-ms (plist-get ph :input-ms))
             (gc-ms (plist-get ph :gc-ms))
             (slow-dom (or (and slow-s (plist-get slow-s :dom-ms)) dom-ms))
             (slow-ren (or (and slow-s (plist-get slow-s :render-ms)) ren-ms))
             (slow-lay (or (and slow-s (plist-get slow-s :layout-ms)) lay-ms))
             (slow-scn (or (and slow-s (plist-get slow-s :scene-ms)) scn-ms))
             (slow-inp (or (and slow-s (plist-get slow-s :input-ms)) inp-ms)))
        ;; 1. Spatial Text-DOM projection / hit-scan bottleneck (`[FRAMEWORK]')
        (when (and (not (eq sname 'cold-render))
                   (or (>= dom-ms 2.5) (>= slow-dom 5.0)))
          (push (list :severity (if (>= slow-dom 10.0) 'high 'medium)
                      :layer 'framework
                      :stage 'dom
                      :scenario sname
                      :metric-ms slow-dom
                      :summary (format "egaf-dom spent %.2f ms peak (%.2f ms avg) across %d projections / %d buffer rewrites / %d span scans"
                                       slow-dom dom-ms
                                       (plist-get cnt :dom-projects)
                                       (plist-get cnt :dom-rewrites)
                                       (plist-get cnt :dom-hit-scans))
                      :recommendation "Avoid synchronous DOM projection in navigation clicks/post-command-hook, memoize formatted collection rows by object identity, and mark ticking clocks `:dom-ignore t'.")
                findings))
        ;; 2. Unisolated high-frequency progress/state subscription (`[APP]')
        (when (and (eq sname 'state-tick)
                   (eq tick-key :pos-sec)
                   (> (plist-get cnt :root-renders) 0)
                   (>= (+ ren-ms lay-ms dom-ms) 1.5))
          (push (list :severity (if (>= p95 8.0) 'high 'medium)
                      :layer 'app
                      :stage 'render
                      :scenario sname
                      :metric-ms p95
                      :summary (format "Ticking `:pos-sec' invalidated root `:render' %d times (p95 %.2f ms)"
                                       (plist-get cnt :root-renders) p95)
                      :recommendation "Isolate `:pos-sec' readers (seek bar, progress ring, elapsed timestamp) inside `egaf-defcomponent' with `:dom-ignore t' so playback ticks never re-render the root view.")
                findings))
        ;; 3. Component memoization churn (`[FRAMEWORK]' or `[APP]')
        (when (and (memq sname '(control-clicks state-tick keyboard-nav))
                   (>= (plist-get cnt :comp-renders) 4)
                   (= (plist-get cnt :comp-hits) 0)
                   (>= (+ rec-ms lay-ms) 2.5))
          (push (list :severity 'medium
                      :layer 'framework
                      :stage 'reconcile
                      :scenario sname
                      :metric-ms (+ rec-ms lay-ms)
                      :summary (format "%d component renders with 0 memo hits (reconcile %.2f ms + layout %.2f ms)"
                                       (plist-get cnt :comp-renders) rec-ms lay-ms)
                      :recommendation "Stabilize closure/column props across renders and cache canonical root context so clean `egaf-defcomponent' subtrees short-circuit in O(1).")
                findings))
        ;; 4. Heavy app `:render` tree construction / linear scans (`[APP]')
        (when (and (>= slow-ren 3.0)
                   (or (not (eq sname 'cold-render)) (>= slow-ren 6.0)))
          (push (list :severity (if (>= slow-ren 8.0) 'high 'medium)
                      :layer 'app
                      :stage 'render
                      :scenario sname
                      :metric-ms slow-ren
                      :summary (format "App `:render' took %.2f ms peak (%.2f ms avg) on `%s'"
                                       slow-ren ren-ms (or (plist-get sc :slowest-target) sname))
                      :recommendation "Pre-index collections by ID instead of O(N) `cl-find'/`cl-member' in `:render', memoize OKLCH/WCAG color derivations, and virtualize long lists.")
                findings))
        ;; 5. Synchronous I/O or heavy work inside event handler (`[APP]' / `[FRAMEWORK]')
        (when (and (memq sname '(control-clicks hover-sweep keyboard-nav))
                   (>= slow-inp 3.5))
          (push (list :severity (if (>= slow-inp 8.0) 'high 'medium)
                      :layer (if (eq sname 'hover-sweep) 'framework 'app)
                      :stage 'input
                      :scenario sname
                      :metric-ms slow-inp
                      :summary (format "Input dispatch & callback spent %.2f ms peak outside render pipeline on `%s'"
                                       slow-inp (or (plist-get sc :slowest-target) sname))
                      :recommendation "Defer JSON/settings disk writes out of click handlers via coalesced timer and index LBox keys/IDs in O(1) hash tables.")
                findings))
        ;; 6. Layout / text measurement bottleneck (`[FRAMEWORK]' or `[APP]')
        (when (>= slow-lay 4.5)
          (let ((many-nodes (> (plist-get cnt :lbox-nodes-avg) 650)))
            (push (list :severity (if (>= slow-lay 10.0) 'high 'medium)
                        :layer (if many-nodes 'app 'framework)
                        :stage 'layout
                        :scenario sname
                        :metric-ms slow-lay
                        :summary (format "Layout took %.2f ms peak (%d avg LBox nodes, %d text measures, %d memo hits)"
                                         slow-lay
                                         (plist-get cnt :lbox-nodes-avg)
                                         (plist-get cnt :text-measures)
                                         (plist-get cnt :layout-memo-hits))
                        :recommendation (if many-nodes
                                            "Use `egaf-ui-virtual-list' or `egaf-ui-data-table' so off-screen rows do not instantiate LBox subtrees."
                                          "Cache nested-scroll layout checks and preserve structural node identity for layout memo hits."))
                  findings)))
        ;; 7. Scene diff / image syscall / FFI apply bottleneck (`[FRAMEWORK]')
        (when (>= slow-scn 3.5)
          (push (list :severity (if (>= slow-scn 8.0) 'high 'medium)
                      :layer 'framework
                      :stage 'scene
                      :scenario sname
                      :metric-ms slow-scn
                      :summary (format "Scene commit took %.2f ms peak (walk %.2f ms + apply %.2f ms, %d image resolves, %d ops)"
                                       slow-scn
                                       (plist-get ph :scene-walk-ms)
                                       (plist-get ph :scene-apply-ms)
                                       (plist-get cnt :image-resolves)
                                       (plist-get cnt :scene-ops))
                      :recommendation "Eliminate per-frame `file-readable-p' / `stat()' syscalls on cached images and memoize hex/alpha color parsing.")
                findings))
        ;; 8. Garbage collection pause during interaction (`[FRAMEWORK]')
        (when (and (not (eq sname 'cold-render))
                   (or (> (plist-get cnt :gc-count) 0) (>= gc-ms 2.0))
                   (>= max-ms 6.0))
          (push (list :severity 'medium
                      :layer 'framework
                      :stage 'gc
                      :scenario sname
                      :metric-ms gc-ms
                      :summary (format "%d GC pause(s) (%.2f ms avg) triggered during `%s'"
                                       (plist-get cnt :gc-count) gc-ms sname)
                      :recommendation "Reduce transient plist/string/closure allocation in hot hover, scroll, and DOM projection paths.")
                findings))))
    (sort (nreverse findings)
          (lambda (a b)
            (> (or (plist-get a :metric-ms) 0.0)
               (or (plist-get b :metric-ms) 0.0))))))

;;;; Public Benchmark Runner & Report Formatter

(defun egaf-bench--await-initial-hydration (app &optional max-wait)
  "Allow async Keep-Alive workers/probes up to MAX-WAIT seconds to hydrate APP."
  (when (and (egaf-live-p app) (not noninteractive))
    (let ((deadline (+ (float-time) (or max-wait 1.1))))
      (while (and (< (float-time) deadline)
                  (or (egaf-untracked (egaf-get app :loading))
                      (let ((snap (egaf-untracked (egaf-get app :snapshot))))
                        (and snap
                             (plist-member snap :processes)
                             (<= (length (plist-get snap :processes)) 2)))))
        (accept-process-output nil 0.04))
      (egaf-bench--drain-sync app)
      (egaf-bench--drain-deferred-dom app))))

(cl-defun egaf-bench-run (app-or-name &key scenarios (iterations 1) (warmup t) (flush-dom t))
  "Run universal EGAF interaction benchmark suite against APP-OR-NAME.
Returns a structured diagnostic report plist with per-scenario p50/p95/max
latencies, exclusive stage timings, counters, and `[FRAMEWORK]' vs `[APP]'
root-cause bottleneck classifications."
  (let* ((existing (egaf-app-find app-or-name))
         (created-buf nil)
         (saved-win-buf (window-buffer (selected-window)))
         (app existing))
    (unwind-protect
        (egaf-bench--with-safe-env
          (unless (and app (egaf-live-p app))
            (cond
             ((and (symbolp app-or-name) (fboundp app-or-name))
              (let ((res (save-window-excursion (funcall app-or-name))))
                (setq app (or (egaf-app-find app-or-name)
                              (and (bufferp res) (egaf-buffer-app res))))
                (when (and app (buffer-live-p (egaf-app-buffer app)))
                  (setq created-buf (egaf-app-buffer app))
                  (unless noninteractive
                    (set-window-buffer (selected-window) created-buf)
                    (redisplay t)))))
             ((symbolp app-or-name)
              (setq app (egaf-app-ensure app-or-name :headless noninteractive))
              (when (and app (buffer-live-p (egaf-app-buffer app)))
                (setq created-buf (egaf-app-buffer app))))))
          (unless (and app (egaf-live-p app))
            (error "egaf-bench-run: could not resolve or mount EGAF app `%S'" app-or-name))
          ;; Ensure buffer is visible in a live window during GUI benchmarks so
          ;; Metal/D3D11/Vulkan canvas and Spatial DOM hooks run identically to real use.
          (when (and (not noninteractive)
                     (not (egaf-app-headless app))
                     (buffer-live-p (egaf-app-buffer app))
                     (null (get-buffer-window (egaf-app-buffer app) t)))
            (set-window-buffer (selected-window) (egaf-app-buffer app))
            (redisplay t))
          (when created-buf
            (egaf-bench--await-initial-hydration app 1.1))
          ;; Pause background poll timer during deterministic measurement window
          (let* ((poll-tm (egaf-app-poll-timer app))
                 (_ (when (timerp poll-tm)
                      (ignore-errors (cancel-timer poll-tm))
                      (setf (egaf-app-poll-timer app) nil)))
                 (sc-list (or scenarios egaf-bench--default-scenarios))
                 (iters (max 1 (or iterations 1)))
                 (gc-cons-threshold (max gc-cons-threshold egaf-frame-gc-threshold))
                 (sc-results nil))
            (when warmup
              (egaf-bench--drain-sync app)
              (egaf-bench--drain-deferred-dom app)
              (garbage-collect))
            (dolist (sc-sym sc-list)
              (let ((acc nil))
                (dotimes (_ iters)
                  (let ((batch
                         (pcase sc-sym
                           ('cold-render    (egaf-bench--run-cold-render app flush-dom))
                           ('control-clicks (egaf-bench--run-control-clicks app flush-dom))
                           ('hover-sweep    (egaf-bench--run-hover-sweep app flush-dom))
                           ('scroll-steps   (egaf-bench--run-scroll-steps app flush-dom))
                           ('keyboard-nav   (egaf-bench--run-keyboard-nav app flush-dom))
                           ('text-input     (egaf-bench--run-text-input app flush-dom))
                           ('resize-sweep   (egaf-bench--run-resize-sweep app flush-dom))
                           ('state-tick     (egaf-bench--run-state-tick app flush-dom))
                           (_ nil))))
                    (when batch
                      (setq acc (nconc acc batch)))))
                (when acc
                  (push (egaf-bench--summarize-scenario sc-sym acc) sc-results))))
            (setq sc-results (nreverse sc-results))
            (let* ((interactive-samples
                    (cl-loop for sr in sc-results
                             unless (eq (plist-get sr :name) 'cold-render)
                             append (plist-get sr :samples)))
                   (all-samples
                    (or interactive-samples
                        (cl-loop for sr in sc-results append (plist-get sr :samples))))
                   (totals (sort (mapcar (lambda (s) (plist-get s :total-ms)) all-samples) #'<))
                   (syncs (sort (mapcar (lambda (s) (plist-get s :sync-ms)) all-samples) #'<))
                   (n-tot (max 1 (length totals)))
                   (jank-16 (cl-count-if #'egaf-bench--sample-jank-p all-samples))
                   (sub-5 (cl-count-if (lambda (x) (<= x 5.0)) totals))
                   (p50 (egaf-bench--percentile totals 0.50))
                   (p95 (egaf-bench--percentile totals 0.95))
                   (pmax (if totals (car (last totals)) 0.0))
                   (tot-gc-cnt (cl-loop for s in all-samples sum (or (plist-get s :gc-count) 0)))
                   (tot-gc-ms (cl-loop for s in all-samples sum (or (plist-get s :gc-ms) 0.0)))
                   (grade (cond
                           ((and (= jank-16 0) (<= p95 4.0) (<= pmax 10.0)) "A+ (120Hz Sub-4ms)")
                           ((and (= jank-16 0) (<= p95 12.0))               "A  (60Hz Zero-Jank)")
                           ((<= p95 16.0)                                   "B  (Occasional Spike)")
                           (t                                               "C  (Jank Detected)")))
                   (bottlenecks (egaf-bench--classify-bottlenecks app sc-results)))
              (list :app (or (egaf-app-name app) app-or-name)
                    :backend (if (egaf-app-headless app)
                                 'headless
                               (or (and (egaf-app-canvas app)
                                        (plist-get (egfx-canvas-info
                                                    (egaf-app-canvas app))
                                                   :backend))
                                   egfx-default-backend))
                    :viewport (cons (round (or (egaf-app-width app) 0))
                                    (round (or (egaf-app-height app) 0)))
                    :scale (float (or (egaf-app-cached-scale app) 1.0))
                    :timestamp (format-time-string "%Y-%m-%d %H:%M:%S")
                    :summary (list :samples (length totals)
                                   :interactive-p50-ms p50
                                   :interactive-p95-ms p95
                                   :interactive-max-ms pmax
                                   :sync-p95-ms (egaf-bench--percentile syncs 0.95)
                                   :jank-frames-16ms jank-16
                                   :sub-5ms-ratio (* 100.0 (/ (float sub-5) n-tot))
                                   :total-gc-count tot-gc-cnt
                                   :total-gc-ms tot-gc-ms
                                   :grade grade)
                    :scenarios sc-results
                    :bottlenecks bottlenecks))))
      (when (and (buffer-live-p saved-win-buf)
                 (window-live-p (selected-window))
                 (not (eq (window-buffer (selected-window)) saved-win-buf)))
        (ignore-errors (set-window-buffer (selected-window) saved-win-buf)))
      (when (buffer-live-p created-buf)
        (when-let* ((a (egaf-buffer-app created-buf)))
          (ignore-errors (egaf-unmount a)))
        (let ((kill-buffer-query-functions nil))
          (ignore-errors (kill-buffer created-buf)))))))

(defun egaf-bench--format-one-report (rep)
  "Format single app benchmark plist REP as a Markdown diagnostic section."
  (let* ((app-nm (plist-get rep :app))
         (bk (plist-get rep :backend))
         (vp (plist-get rep :viewport))
         (sc (plist-get rep :scale))
         (sum (plist-get rep :summary))
         (scs (plist-get rep :scenarios))
         (bns (plist-get rep :bottlenecks))
         (lines nil))
    (push (format "## `%s` — %s" app-nm (plist-get sum :grade)) lines)
    (push (format "- Backend: `%s` | Viewport: `%dx%d dp` (`%.2fx`) | Interactive Samples: `%d`"
                  bk (car vp) (cdr vp) sc (plist-get sum :samples))
          lines)
    (push (format "- Interactive Latency: **p50 `%.2f ms`** | **p95 `%.2f ms`** (sync `%.2f ms`) | **max `%.2f ms`** | `<=5ms`: `%.1f%%` | `>=16ms` jank: `%d` | GC: `%d` (`%.2f ms`)\n"
                  (plist-get sum :interactive-p50-ms)
                  (plist-get sum :interactive-p95-ms)
                  (plist-get sum :sync-p95-ms)
                  (plist-get sum :interactive-max-ms)
                  (plist-get sum :sub-5ms-ratio)
                  (plist-get sum :jank-frames-16ms)
                  (plist-get sum :total-gc-count)
                  (plist-get sum :total-gc-ms))
          lines)
    (push "| Scenario | N | p50 (ms) | p95 (ms) | max (ms) | Render | Reconcile | Layout | Scene | DOM | Input | Slowest Target |" lines)
    (push "|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---|" lines)
    (dolist (sr scs)
      (let ((ph (plist-get sr :phase-avg)))
        (push (format "| `%s` | %d | %.2f | %.2f | %.2f | %.2f | %.2f | %.2f | %.2f | %.2f | %.2f | `%s` |"
                      (plist-get sr :name)
                      (plist-get sr :count)
                      (plist-get sr :p50-ms)
                      (plist-get sr :p95-ms)
                      (plist-get sr :max-ms)
                      (plist-get ph :render-ms)
                      (plist-get ph :reconcile-ms)
                      (plist-get ph :layout-ms)
                      (plist-get ph :scene-ms)
                      (plist-get ph :dom-ms)
                      (plist-get ph :input-ms)
                      (or (plist-get sr :slowest-target) "-"))
              lines)))
    (push "" lines)
    (if (null bns)
        (push "- Bottlenecks: **None detected** (all interactive paths within sub-frame budget).\n" lines)
      (push "### Detected Bottlenecks (`[FRAMEWORK]` vs `[APP]`)" lines)
      (dolist (b bns)
        (push (format "- **[%s / %s]** (`%s` · `%s` · `%.2f ms`): %s\n  - Fix: %s"
                      (upcase (symbol-name (plist-get b :layer)))
                      (upcase (symbol-name (plist-get b :severity)))
                      (plist-get b :scenario)
                      (plist-get b :stage)
                      (plist-get b :metric-ms)
                      (plist-get b :summary)
                      (plist-get b :recommendation))
              lines))
      (push "" lines))
    (string-join (nreverse lines) "\n")))

(defun egaf-bench-format-report (report)
  "Format benchmark plist REPORT (or list of reports) into Markdown text."
  (if (and (consp report) (keywordp (car report)))
      (concat "# EGAF Performance Benchmark & Bottleneck Report\n\n"
              (egaf-bench--format-one-report report))
    (let ((header
           (list "# EGAF Multi-App Performance Benchmark & Bottleneck Report\n"
                 "| App | Grade | p50 (ms) | p95 (ms) | sync p95 | max (ms) | <=5ms | >=16ms Jank | Bottlenecks |"
                 "|---|---|---:|---:|---:|---:|---:|---:|---:|"))
          (rows nil))
      (dolist (r report)
        (let ((s (plist-get r :summary)))
          (push (format "| `%s` | %s | %.2f | %.2f | %.2f | %.2f | %.1f%% | %d | %d |"
                        (plist-get r :app)
                        (plist-get s :grade)
                        (plist-get s :interactive-p50-ms)
                        (plist-get s :interactive-p95-ms)
                        (plist-get s :sync-p95-ms)
                        (plist-get s :interactive-max-ms)
                        (plist-get s :sub-5ms-ratio)
                        (plist-get s :jank-frames-16ms)
                        (length (plist-get r :bottlenecks)))
                rows)))
      (concat (string-join (append header (nreverse rows)) "\n")
              "\n\n"
              (mapconcat #'egaf-bench--format-one-report report "\n")))))

(defun egaf-bench-app (&optional app-or-name)
  "Benchmark EGAF application APP-OR-NAME and open `*EGAF Benchmark*' report."
  (interactive)
  (let* ((target
          (or app-or-name
              (and (egaf-buffer-app) (or (egaf-app-name (egaf-buffer-app))
                                         (egaf-buffer-app)))
              (let ((cands (append (egaf-registered-apps)
                                   (when (fboundp 'egaf-gallery) '(egaf-gallery)))))
                (if (null cands)
                    (user-error "No EGAF applications registered")
                  (intern (completing-read
                           "Benchmark EGAF application: "
                           (mapcar #'symbol-name (delete-dups cands))
                           nil t))))))
         (report (egaf-bench-run target))
         (md (egaf-bench-format-report report)))
    (unless noninteractive
      (egaf-open-text-view "*EGAF Benchmark*" md
                           :header-line (format " EGAF Performance Diagnostic — %s (%s)"
                                                (plist-get report :app)
                                                (plist-get (plist-get report :summary) :grade))))
    report))

(cl-defun egaf-bench-all (&key apps scenarios (iterations 1))
  "Benchmark multiple EGAF APPS (default primary registered apps)."
  (let* ((targets
          (or apps
              (cl-remove-if
               (lambda (sym)
                 (string-suffix-p "-sidebar" (symbol-name sym)))
               (delete-dups (append (egaf-registered-apps)
                                    (when (fboundp 'egaf-gallery)
                                      '(egaf-gallery)))))))
         (reports nil))
    (dolist (t-app targets)
      (push (egaf-bench-run t-app :scenarios scenarios :iterations iterations)
            reports))
    (nreverse reports)))

(provide 'egaf-bench)
;;; egaf-bench.el ends here
