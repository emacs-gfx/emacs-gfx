;;; egaf-market-api.el --- Non-blocking multi-market & trading bridge for EGAF -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Kinney Zhang
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Keep-Alive NDJSON client talking to the built-in zero-dependency
;; `scripts/market-worker.mjs' daemon for multi-market quotes (CN A-shares,
;; HK, US, futures, FX), candlesticks, sector breadth/heatmaps, full-coverage
;; options T-chains (ETF, CFFEX index, SHFE commodity, US equity/ETF), and
;; dual-mode paper/plan + LongPort OpenAPI broker execution.
;; Under headless `'mock' backend tests, serves deterministic offline fixtures
;; with zero subprocess or network I/O.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'seq)
(require 'subr-x)
(require 'egaf)

(defvar egaf-market-state-dir)
(defvar egaf-market-node-program)

(defvar egaf-market-persist-in-mock nil
  "When non-nil, read and write `settings.json' even under `'mock' backend.")

(defconst egaf-market-api-default-benchmarks
  '("sh000001" "sh000300" "sz399006" "hkHSTECH" "yh_^IXIC" "hf_GC" "yh_USDCNH=X")
  "Default global and A-share benchmark symbols shown in the top ticker bar.")

(defconst egaf-market-api-benchmark-catalog
  '(("sh000001"    :name "上证指数"   :group "A股核心" :market "CN-IDX" :last 3412.68  :change 22.14   :change_pct 0.65)
    ("sz399001"    :name "深证成指"   :group "A股核心" :market "CN-IDX" :last 10842.30 :change 64.10   :change_pct 0.59)
    ("sz399006"    :name "创业板指"   :group "A股核心" :market "CN-IDX" :last 2248.15  :change -9.80   :change_pct -0.43)
    ("sh000300"    :name "沪深300"    :group "A股核心" :market "CN-IDX" :last 3986.42  :change 38.32   :change_pct 0.97)
    ("sh000688"    :name "科创50"     :group "A股核心" :market "CN-IDX" :last 1018.54  :change 14.60   :change_pct 1.45)
    ("sh000016"    :name "上证50"     :group "A股核心" :market "CN-IDX" :last 2692.18  :change 18.40   :change_pct 0.69)
    ("sh000905"    :name "中证500"    :group "A股核心" :market "CN-IDX" :last 5892.35  :change 28.90   :change_pct 0.49)
    ("sh000852"    :name "中证1000"   :group "A股核心" :market "CN-IDX" :last 6124.80  :change -24.10  :change_pct -0.39)
    ("bj899050"    :name "北证50"     :group "A股核心" :market "CN-IDX" :last 1186.40  :change 19.20   :change_pct 1.65)
    ("hkHSI"       :name "恒生指数"   :group "港美指数" :market "HK"     :last 20098.40 :change 186.20  :change_pct 0.94)
    ("hkHSTECH"    :name "恒生科技"   :group "港美指数" :market "HK"     :last 4526.90  :change 74.20   :change_pct 1.67)
    ("yh_^IXIC"    :name "纳斯达克"   :group "港美指数" :market "US"     :last 20031.10 :change 148.50  :change_pct 0.75)
    ("yh_^GSPC"    :name "标普500"    :group "港美指数" :market "US"     :last 6042.80  :change 36.40   :change_pct 0.61)
    ("yh_^DJI"     :name "道琼斯"     :group "港美指数" :market "US"     :last 43328.50 :change 192.10  :change_pct 0.45)
    ("hf_GC"       :name "纽约黄金"   :group "宏观商品" :market "FUT"    :last 2654.20  :change 15.70   :change_pct 0.60)
    ("hf_CL"       :name "WTI原油"    :group "宏观商品" :market "FUT"    :last 70.42    :change -0.48   :change_pct -0.68)
    ("yh_USDCNH=X" :name "离岸人民币" :group "宏观商品" :market "FX"     :last 7.2845   :change -0.0115 :change_pct -0.16))
  "Curated global and A-share benchmark index catalog for top ticker bar.")

(defvar egaf-market-data-hook nil
  "Normal hook run with `(APP)' whenever live market or portfolio state updates.")

(cl-defstruct (egaf-market-client (:constructor egaf-market-client-create))
  proc
  buf
  (seq 0)
  (pending (make-hash-table :test #'eql))
  (cache (make-hash-table :test #'equal))
  mock-p
  (kline-gen 0)
  (opt-gen 0)
  (opt-kl-gen 0)
  (f9-gen 0)
  (scr-gen 0)
  (rev-gen 0)
  (ovl-gen 0)
  (pk-gen 0)
  ext-in-flight)

(declare-function egaf-market-ui-open-announcement-modal "egaf-market-ui"
                  (app title date column url body))

(defun egaf-market-api--cache-get (client key)
  "Return `(TS . DATA)' entry for KEY from CLIENT memory cache, or nil."
  (when (and (egaf-market-client-p client)
             (hash-table-p (egaf-market-client-cache client)))
    (gethash key (egaf-market-client-cache client))))

(defun egaf-market-api--cache-put (client key data)
  "Store DATA under KEY in CLIENT memory cache with bounded capacity."
  (when (and (egaf-market-client-p client)
             (hash-table-p (egaf-market-client-cache client))
             data)
    (let ((tbl (egaf-market-client-cache client)))
      (when (> (hash-table-count tbl) 160)
        (let ((oldest-k nil)
              (oldest-ts 1e18))
          (maphash (lambda (k v)
                     (when (and (consp v) (< (car v) oldest-ts))
                       (setq oldest-ts (car v) oldest-k k)))
                   tbl)
          (when oldest-k (remhash oldest-k tbl))))
      (puthash key (cons (float-time) data) tbl)))
  data)

;;;; Paths & Node Discovery

(defconst egaf-market-api--package-root
  (let* ((here (or (bound-and-true-p byte-compile-current-file)
                   (and load-file-name
                        (not (string-suffix-p ".eln" load-file-name))
                        load-file-name)
                   buffer-file-name))
         (dir (and (stringp here) (file-name-directory (file-truename here)))))
    (and dir
         (if (equal (file-name-nondirectory (directory-file-name dir)) "lisp")
             (file-name-directory (directory-file-name dir))
           dir)))
  "Load-time package root directory for `egaf-market'.")

(defun egaf-market-api--state-dir ()
  "Return expanded local state directory for `egaf-market'."
  (expand-file-name
   (or (and (boundp 'egaf-market-state-dir)
            (stringp egaf-market-state-dir)
            (not (string-empty-p egaf-market-state-dir))
            egaf-market-state-dir)
       (locate-user-emacs-file "egaf-market"))))

(defun egaf-market-api--worker-script ()
  "Locate `scripts/market-worker.mjs' adjacent to this package."
  (let ((cands (list (locate-library "egaf-market")
                     (locate-library "egaf-market-api")
                     (and (stringp egaf-market-api--package-root)
                          (expand-file-name "egaf-market.el"
                                            egaf-market-api--package-root))
                     (and load-file-name
                          (not (string-suffix-p ".eln" load-file-name))
                          load-file-name)
                     buffer-file-name)))
    (or (cl-loop for lib in cands
                 when (stringp lib)
                 for dir = (file-name-directory (file-truename lib))
                 for root = (if (equal (file-name-nondirectory
                                        (directory-file-name dir))
                                       "lisp")
                                (file-name-directory (directory-file-name dir))
                              dir)
                 for script = (expand-file-name "scripts/market-worker.mjs" root)
                 when (file-readable-p script)
                 return script)
        (expand-file-name "scripts/market-worker.mjs"
                          (or egaf-market-api--package-root default-directory)))))

(defun egaf-market-api--node-executable ()
  "Locate Node.js 18+ executable across variable `exec-path' and standard paths."
  (let* ((prog (or (and (boundp 'egaf-market-node-program) egaf-market-node-program)
                   "node"))
         (nvm-sym (getenv "NVM_SYMLINK"))
         (volta-home (getenv "VOLTA_HOME"))
         (extra
          (delq nil
                (append '("/opt/homebrew/bin"
                          "/usr/local/bin"
                          "~/.volta/bin"
                          "~/.local/bin"
                          "~/.fnm/current/bin"
                          "~/.asdf/shims"
                          "/snap/bin")
                        (list (and (stringp nvm-sym) (not (string-empty-p nvm-sym)) nvm-sym)
                              (and (stringp volta-home) (not (string-empty-p volta-home))
                                   (expand-file-name "bin" volta-home)))
                        (nreverse (ignore-errors
                                    (file-expand-wildcards "~/.nvm/versions/node/*/bin")))
                        (when (eq system-type 'windows-nt)
                          (append
                           (list "C:/Program Files/nodejs"
                                 "C:/Program Files (x86)/nodejs"
                                 "D:/Apps/nodejs"
                                 "C:/msys64/ucrt64/bin"
                                 "C:/msys64/mingw64/bin"
                                 (expand-file-name "scoop/shims" "~")
                                 (expand-file-name "scoop/apps/nodejs/current" "~")
                                 (expand-file-name "scoop/apps/nodejs-lts/current" "~")
                                 (expand-file-name "AppData/Local/Programs/nodejs" "~")
                                 (expand-file-name "AppData/Local/Microsoft/WinGet/Links" "~")
                                 (expand-file-name "AppData/Local/Volta/bin" "~"))
                           (nreverse
                            (ignore-errors
                              (file-expand-wildcards
                               (expand-file-name "AppData/Roaming/nvm/v*" "~")))))))))
         (exec-path (append (mapcar #'expand-file-name extra) exec-path)))
    (cond
     ((not (and (stringp prog) (not (string-empty-p prog)))) nil)
     ((file-name-directory prog)
      (or (executable-find (expand-file-name prog))
          (and (file-executable-p (expand-file-name prog))
               (expand-file-name prog))))
     (t (executable-find prog)))))

(defvar egaf-market-api--node-info-cache nil
  "Cached plist `(:ok BOOL :path STR :version STR :major INT)' for Node.js.")

(defun egaf-market-api-node-info (&optional force)
  "Probe Node.js 18+ executable availability (re-probing when FORCE is non-nil)."
  (if (and egaf-market-api--node-info-cache (not force))
      egaf-market-api--node-info-cache
    (let ((bin (egaf-market-api--node-executable)))
      (setq egaf-market-api--node-info-cache
            (if (not (and bin (file-executable-p bin)))
                (list :ok nil :path nil :version "" :major 0)
              (let* ((ver (string-trim
                           (or (ignore-errors
                                 (with-temp-buffer
                                   (when (zerop (call-process bin nil t nil "--version"))
                                     (buffer-string))))
                               "")))
                     (maj (if (string-match "\\`v?\\([0-9]+\\)" ver)
                              (string-to-number (match-string 1 ver))
                            0)))
                (list :ok (>= maj 18) :path bin :version ver :major maj)))))))

(defun egaf-market-api--snapshot-file ()
  "Return absolute path to `snapshot.json' for `0 ms' cold-boot hydration."
  (expand-file-name "snapshot.json" (egaf-market-api--state-dir)))

(defun egaf-market-api-load-snapshot ()
  "Read last-known local dashboard snapshot plist for `0 ms' cold boot, or nil."
  (when (or (not (eq egfx-default-backend 'mock))
            egaf-market-persist-in-mock)
    (let ((file (egaf-market-api--snapshot-file)))
      (when (file-readable-p file)
        (condition-case nil
            (with-temp-buffer
              (let ((coding-system-for-read 'utf-8))
                (insert-file-contents file))
              (json-parse-buffer :object-type 'plist
                                 :array-type 'list
                                 :null-object nil
                                 :false-object nil))
          (error nil))))))

(defvar egaf-market-api--snapshot-timer nil
  "Coalesced idle timer writing `snapshot.json'.")

(defun egaf-market-api--to-jsonable (val)
  "Convert `:object-type plist :array-type list' tree VAL for `json-serialize'."
  (cond
   ((null val) nil)
   ((memq val '(t :false)) val)
   ((vectorp val)
    (vconcat (mapcar #'egaf-market-api--to-jsonable val)))
   ((consp val)
    (if (keywordp (car val))
        (let ((out nil)
              (cur val))
          (while (and (consp cur) (consp (cdr cur)))
            (push (car cur) out)
            (push (egaf-market-api--to-jsonable (cadr cur)) out)
            (setq cur (cddr cur)))
          (nreverse out))
      (vconcat (mapcar #'egaf-market-api--to-jsonable val))))
   (t val)))

(defun egaf-market-api-save-snapshot-now (app)
  "Atomically write APP's live dashboard snapshot to `snapshot.json'."
  (when (and (or (not (eq egfx-default-backend 'mock))
                 egaf-market-persist-in-mock)
             (egaf-live-p app))
    (let* ((kl (egaf-untracked (egaf-get app :kline)))
           (bars (plist-get kl :bars)))
      (when (consp bars)
        (condition-case nil
            (let* ((dir (egaf-market-api--state-dir))
                   (file (expand-file-name "snapshot.json" dir))
                   (tmp (format "%s.tmp.%d" file (emacs-pid)))
                   (slim-kl (if (> (length bars) 180)
                                (plist-put (copy-sequence kl) :bars (last bars 180))
                              kl))
                   (payload
                    (egaf-market-api--to-jsonable
                     (list :selected_symbol (egaf-untracked (egaf-get app :selected-symbol))
                           :period (egaf-untracked (egaf-get app :period))
                           :benchmarks (egaf-untracked (egaf-get app :benchmarks))
                           :watchlist (egaf-untracked (egaf-get app :watchlist))
                           :watchlist_groups (egaf-untracked (egaf-get app :watchlist-groups))
                           :alerts (egaf-untracked (egaf-get app :alerts))
                           :kline slim-kl
                           :sectors (seq-take (egaf-untracked (egaf-get app :sectors)) 24)
                           :breadth (egaf-untracked (egaf-get app :breadth))
                           :portfolio (egaf-untracked (egaf-get app :portfolio))
                           :real_holdings (egaf-untracked (egaf-get app :real-holdings))
                           :updated_at (or (egaf-untracked (egaf-get app :updated-at)) "")))))
              (make-directory dir t)
              (let ((coding-system-for-write 'utf-8))
                (with-temp-file tmp
                  (insert (json-serialize payload :null-object nil :false-object :false))))
              (rename-file tmp file t))
          (error nil))))))

(defun egaf-market-api-save-snapshot-async (app)
  "Schedule debounced post-interaction atomic write of APP to `snapshot.json'."
  (when (and (or (not (eq egfx-default-backend 'mock))
                 egaf-market-persist-in-mock)
             (egaf-live-p app))
    (if (timerp egaf-market-api--snapshot-timer)
        (timer-set-time egaf-market-api--snapshot-timer (time-add (current-time) 2.0))
      (setq egaf-market-api--snapshot-timer
            (run-at-time
             2.0 nil
             (lambda ()
               (setq egaf-market-api--snapshot-timer nil)
               (when (egaf-live-p app)
                 (let ((idle-s (- (float-time)
                                  (float (or (egaf-untracked (egaf-get app :last-interact-ts)) 0.0)))))
                   (if (< idle-s 1.6)
                       (egaf-market-api-save-snapshot-async app)
                     (egaf-market-api-save-snapshot-now app))))))))))

(defun egaf-market-api--settings-file ()
  "Return absolute path to persisted UI preferences `settings.json'."
  (expand-file-name "settings.json" (egaf-market-api--state-dir)))

(defun egaf-market-api-load-settings ()
  "Load persisted interactive UI preferences plist from `settings.json'."
  (when (or (not (eq egfx-default-backend 'mock))
            egaf-market-persist-in-mock)
    (let ((file (egaf-market-api--settings-file)))
      (when (file-readable-p file)
        (condition-case nil
            (with-temp-buffer
              (let ((coding-system-for-read 'utf-8))
                (insert-file-contents file))
              (json-parse-buffer :object-type 'plist
                                 :array-type 'list
                                 :null-object nil
                                 :false-object :false))
          (error nil))))))

(defun egaf-market-api-save-settings (app)
  "Persist interactive UI preferences from APP atomically to `settings.json'."
  (when (and (egaf-live-p app)
             (or (not (eq egfx-default-backend 'mock))
                 egaf-market-persist-in-mock))
    (condition-case nil
        (let* ((dir (egaf-market-api--state-dir))
               (file (expand-file-name "settings.json" dir))
               (tmp (format "%s.tmp.%d" file (emacs-pid)))
               (bms (or (egaf-untracked (egaf-get app :benchmark-symbols))
                        egaf-market-api-default-benchmarks))
               (payload
                (list :version 1
                      :theme (symbol-name (or (egaf-untracked (egaf-get app :theme)) 'emacs))
                      :color_scheme (symbol-name (or (egaf-untracked (egaf-get app :color-scheme)) 'cn))
                      :font_preset (symbol-name (or (egaf-untracked (egaf-get app :font-preset)) 'quant))
                      :benchmark_symbols (vconcat bms)
                      :show_breadth (if (egaf-untracked (egaf-get app :show-breadth t)) t :false)
                      :adj (or (egaf-untracked (egaf-get app :adj)) "qfq")
                      :main_ind (symbol-name (or (egaf-untracked (egaf-get app :main-ind)) 'ma))
                      :sub_ind (symbol-name (or (egaf-untracked (egaf-get app :sub-ind)) 'vol))
                      :chart_count (round (or (egaf-untracked (egaf-get app :default-chart-count))
                                              (egaf-untracked (egaf-get app :chart-count))
                                              90))
                      :watch_open (if (egaf-untracked (egaf-get app :watch-open t)) t :false)
                      :f5_dock_open (if (egaf-untracked (egaf-get app :f5-dock-open t)) t :false)
                      :refresh_interval (float (or (egaf-untracked (egaf-get app :refresh-interval)) 5.0))
                      :paused (if (egaf-untracked (egaf-get app :paused nil)) t :false))))
          (make-directory dir t)
          (with-temp-buffer
            (insert (json-serialize payload) "\n")
            (let ((coding-system-for-write 'utf-8-unix))
              (write-region (point-min) (point-max) tmp nil 'silent)))
          (ignore-errors (set-file-modes tmp #o600))
          (rename-file tmp file t))
      (error nil))))

(defvar egaf-market-api--save-timers (make-hash-table :test #'eq :weakness 'key)
  "Coalesced timers for non-blocking `settings.json' writes in live GUI mode.")

(defun egaf-market-api-save-settings-async (app)
  "Schedule coalesced `egaf-market-api-save-settings' (sync in batch/tests)."
  (if (or noninteractive
          egaf-market-persist-in-mock
          (eq egfx-default-backend 'mock))
      (egaf-market-api-save-settings app)
    (when (and app (egaf-live-p app))
      (when-let* ((old (gethash app egaf-market-api--save-timers)))
        (when (timerp old) (ignore-errors (cancel-timer old))))
      (puthash app
               (run-at-time
                0.15 nil
                (lambda ()
                  (remhash app egaf-market-api--save-timers)
                  (when (egaf-live-p app)
                    (egaf-market-api-save-settings app))))
               egaf-market-api--save-timers))))

(defun egaf-market-api--mock-benchmarks (&optional symbols)
  "Build deterministic mock benchmark quote plists for SYMBOLS."
  (let ((syms (if (and symbols (> (length symbols) 0))
                  (append symbols nil)
                egaf-market-api-default-benchmarks)))
    (delq nil
          (mapcar
           (lambda (s)
             (when-let* ((ent (assoc s egaf-market-api-benchmark-catalog)))
               (let ((pl (cdr ent)))
                 (list :symbol s
                       :name (plist-get pl :name)
                       :market (plist-get pl :market)
                       :last (plist-get pl :last)
                       :change (plist-get pl :change)
                       :change_pct (plist-get pl :change_pct)))))
           syms))))

(defun egaf-market-api--json-to-lisp (str)
  "Parse JSON string STR into keyword-plist / list form."
  (json-parse-string str
                     :object-type 'plist
                     :array-type 'list
                     :null-object nil
                     :false-object nil))

;;;; Deterministic Offline Mock Fixtures (`egfx-default-backend' = `'mock')

(defun egaf-market-api--mock-bars (base-px &optional intraday-p count)
  "Synthesize deterministic OHLCV + indicator bars around BASE-PX."
  (let ((bars nil)
        (px (float base-px))
        (closes nil)
        (vols nil)
        (n (if intraday-p 241 (max 180 (or count 180)))))
    (dotimes (i n)
      (let* ((wave (+ (* (if intraday-p 0.08 0.42) (sin (* i 0.23)))
                      (* (if intraday-p 0.04 0.18) (cos (* i 0.57)))))
             (open px)
             (close (max 1.0 (+ px wave)))
             (high (+ (max open close) (+ 0.12 (* 0.10 (mod i 4)))))
             (low (max 0.5 (- (min open close) (+ 0.11 (* 0.09 (mod (1+ i) 3))))))
             (vol (+ 850000 (* 120000 (mod (* i 7) 11))))
             (dif (* 0.35 (sin (* i 0.21))))
             (dea (* 0.28 (sin (- (* i 0.21) 0.4))))
             (day-lbl
              (if intraday-p
                  (let ((mins (if (<= i 120)
                                  (+ (* 9 60) 30 i)
                                (+ (* 13 60) (- i 120)))))
                    (format "%02d:%02d" (/ mins 60) (mod mins 60)))
                (let* ((mo (+ 5 (/ i 22)))
                       (dy (1+ (mod i 28))))
                  (format "2026-%02d-%02d" (min 12 mo) dy)))))
        (setq px close)
        (push close closes)
        (push vol vols)
        (let* ((rev (reverse closes))
               (vrev (reverse vols))
               (len (length rev))
               (avg (lambda (xs k)
                      (when (>= len k)
                        (/ (apply #'+ (seq-subseq xs (- len k) len)) (float k)))))
               (m20 (funcall avg rev 20)))
          (push (list :day day-lbl
                      :open open :high high :low low :close close
                      :avg (+ (* 0.5 (float base-px)) (* 0.5 close))
                      :volume vol :amount (* vol close)
                      :turnover 1.42 :amplitude 2.15
                      :ma5 (funcall avg rev 5)
                      :ma10 (funcall avg rev 10)
                      :ma20 m20
                      :ma60 (funcall avg rev 60)
                      :ema12 (or (funcall avg rev 12) close)
                      :ema26 (or (funcall avg rev 26) close)
                      :ema50 (or (funcall avg rev 50) close)
                      :boll_mid m20
                      :boll_up (and m20 (+ m20 0.85))
                      :boll_dn (and m20 (- m20 0.85))
                      :vol_ma5 (funcall avg vrev 5)
                      :vol_ma10 (funcall avg vrev 10)
                      :macd_dif dif :macd_dea dea :macd_hist (* 2.0 (- dif dea))
                      :kdj_k (+ 52.0 (* 22.0 (sin (* i 0.3))))
                      :kdj_d (+ 50.0 (* 18.0 (sin (- (* i 0.3) 0.3))))
                      :kdj_j (+ 56.0 (* 30.0 (sin (* i 0.3))))
                      :rsi6 (+ 54.0 (* 16.0 (sin (* i 0.25))))
                      :rsi12 (+ 52.0 (* 12.0 (sin (* i 0.22))))
                      :rsi24 (+ 51.0 (* 9.0 (sin (* i 0.18)))))
                bars))))
    (nreverse bars)))

(defun egaf-market-api--mock-f5 (sym base)
  "Synthesize deterministic 5-level order book, ticks, and capital flow for SYM."
  (list :symbol sym
        :asks (list (list :level 5 :price (+ base 0.05) :vol 64)
                    (list :level 4 :price (+ base 0.04) :vol 48)
                    (list :level 3 :price (+ base 0.03) :vol 91)
                    (list :level 2 :price (+ base 0.02) :vol 37)
                    (list :level 1 :price (+ base 0.01) :vol 82))
        :bids (list (list :level 1 :price base :vol 126)
                    (list :level 2 :price (- base 0.01) :vol 94)
                    (list :level 3 :price (- base 0.02) :vol 53)
                    (list :level 4 :price (- base 0.03) :vol 77)
                    (list :level 5 :price (- base 0.04) :vol 112))
        :weibi 28.4 :weicha 140
        :outer_vol 112400 :inner_vol 84200
        :vol_ratio 1.38 :turnover_pct 2.16 :amplitude_pct 3.24
        :limit_up (* base 1.10) :limit_down (* base 0.90)
        :avg_price (- base 0.06)
        :total_cap 468892000000 :float_cap 382120000000
        :pe_ttm 18.13 :pe_dyn 17.71 :pb 4.84 :roe 22.42
        :revenue 45537000000 :rev_yoy 38.59 :profit_yoy 60.64
        :gross_margin 54.20 :net_margin 42.83 :debt_ratio 22.13
        :industry "有色金属" :industry_code "BK0478" :region "福建板块"
        :main_inflow 248600000 :super_inflow 162000000 :large_inflow 86600000
        :med_inflow -114200000 :small_inflow -134400000
        :ticks (list (list :time "14:59:57" :price base :vol 48 :dir "B")
                     (list :time "14:59:51" :price (- base 0.01) :vol 16 :dir "S")
                     (list :time "14:59:44" :price base :vol 92 :dir "B")
                     (list :time "14:59:36" :price (+ base 0.01) :vol 135 :dir "B")
                     (list :time "14:59:28" :price base :vol 24 :dir "S"))))

(defun egaf-market-api--mock-f9 (sym)
  "Synthesize deterministic F9 deep fundamentals fixture for SYM."
  (let* ((d (egaf-market-api--mock-dashboard sym "1D"))
         (q (plist-get (plist-get d :kline) :quote))
         (nm (or (plist-get q :name) sym))
         (base (or (plist-get q :last) 25.0)))
    (list :symbol (plist-get q :symbol)
          :quote q
          :f5 (egaf-market-api--mock-f5 (plist-get q :symbol) base)
          :overview (list :symbol (plist-get q :symbol) :name nm :org_name (concat nm "股份有限公司")
                          :market (or (plist-get q :market) "CN")
                          :industry "有色金属-贵金属-黄金" :region "福建"
                          :chairman "陈景河" :president "邹来昌" :secretary "郑友诚"
                          :employees 52400 :list_date "2008-04-25" :website "www.zijinmining.com"
                          :profile "全球大型跨国矿业集团，主营金、铜、锌、锂等矿产资源勘查与开发。"
                          :total_cap_yi 4688.9 :float_cap_yi 3821.2
                          :pe_ttm 18.13 :pe_dyn 17.71 :pb 4.84 :roe 22.42
                          :gross_margin 54.20 :net_margin 42.83 :debt_ratio 22.13)
          :valuation_band
          (list :metric "PE(TTM)" :years 3.0 :zone "合理偏低"
                :pe '(:current 18.13 :percentile 28.4 :min 11.2 :p20 15.6 :median 21.4 :p80 27.8 :max 34.5)
                :pb '(:current 4.84 :percentile 42.0 :min 2.6 :p20 3.4 :median 5.1 :p80 6.8 :max 8.2)
                :series (cl-loop for i from 0 below 30
                                 collect (list :day (format "25-%02d" (1+ (mod i 12)))
                                               :pe (+ 14.0 (* 9.0 (abs (sin (* i 0.22)))))
                                               :pb (+ 3.2 (* 2.4 (abs (cos (* i 0.19))))))))
          :reports
          (list '(:date "2026-11-03" :title "三季报点评：金铜量价齐升，矿山产能持续释放" :org "东吴证券" :rating "买入" :eps_next 2.81 :pe_next 9.8)
                '(:date "2026-10-28" :title "核心铜金资产步入收获期，自由现金流创新高" :org "中信证券" :rating "买入" :eps_next 2.88 :pe_next 9.5))
          :financials (list '(:report "2026三季报" :revenue_yi 455.37 :rev_yoy 38.59 :profit_yi 193.98 :profit_yoy 60.64 :roe 22.42 :gross_margin 54.20 :net_margin 42.83 :debt_ratio 22.13 :eps 6.66 :bps 31.91 :ocfps 5.84)
                            '(:report "2026中报"   :revenue_yi 283.40 :rev_yoy 29.10 :profit_yi 112.50 :profit_yoy 44.20 :roe 15.18 :gross_margin 52.80 :net_margin 39.70 :debt_ratio 23.05 :eps 3.86 :bps 29.40 :ocfps 3.62)
                            '(:report "2025年报"   :revenue_yi 418.60 :rev_yoy 12.40 :profit_yi 126.30 :profit_yoy 18.50 :roe 21.10 :gross_margin 49.60 :net_margin 30.18 :debt_ratio 24.80 :eps 4.32 :bps 27.15 :ocfps 4.95)
                            '(:report "2024年报"   :revenue_yi 372.41 :rev_yoy 5.20  :profit_yi 106.58 :profit_yoy 9.80  :roe 19.65 :gross_margin 47.20 :net_margin 28.62 :debt_ratio 25.40 :eps 3.65 :bps 24.80 :ocfps 4.41))
          :segments (list '(:kind "产品" :name "化学业务 (WuXi Chemistry)" :revenue_yi 393.73 :ratio_pct 86.46 :gross_margin 56.55)
                          '(:kind "产品" :name "测试业务 (WuXi Testing)" :revenue_yi 39.09 :ratio_pct 8.58 :gross_margin 37.95)
                          '(:kind "产品" :name "生物学业务 (WuXi Biology)" :revenue_yi 22.55 :ratio_pct 4.96 :gross_margin 41.20))
          :shareholders (list '(:rank 1 :name "HKSCC NOMINEES LIMITED" :type "H股" :shares_wan 55627.1 :ratio_pct 18.33 :change "+4583.6万")
                              '(:rank 2 :name "香港中央结算有限公司" :type "北向A股" :shares_wan 30972.2 :ratio_pct 10.21 :change "+4815.8万")
                              '(:rank 3 :name "G&C VI Limited" :type "流通A股" :shares_wan 14280.0 :ratio_pct 4.71 :change "不变"))
          :holder_count '(:date "2026-09-30" :holders 198420 :change_pct -6.42 :avg_focus "较集中")
          :capital_flow_days (list '(:day "12-19" :main_wan 18420 :main_pct 7.4)
                                   '(:day "12-22" :main_wan -9640 :main_pct -4.1)
                                   '(:day "12-23" :main_wan 31250 :main_pct 11.8)
                                   '(:day "12-24" :main_wan -2126 :main_pct -0.7)
                                   '(:day "12-25" :main_wan 24860 :main_pct 9.6))
          :announcements (list '(:date "2026-12-20" :title "关于2026年前三季度利润分配实施公告" :code "AN20261220001" :column "分红公告")
                               '(:date "2026-12-12" :title "关于回购公司A股股份进展并注销完成的公告" :code "AN20261212002" :column "股份回购"))
          :peers (list (list :symbol (plist-get q :symbol) :code "601899" :name nm :rank 1 :mcap_yi 6611.7 :rev_yi 2834.5 :profit_yi 735.1 :pe_ttm 9.25 :pe_fwd 8.40 :pb 3.17 :peg 0.19 :roe 28.30 :is_self t :is_avg nil)
                       '(:symbol "sh600547" :code "600547" :name "山东黄金" :rank 2 :mcap_yi 1114.7 :rev_yi 670.2 :profit_yi 38.6 :pe_ttm 28.4 :pe_fwd 22.1 :pb 4.12 :peg 0.65 :roe 14.20 :is_self nil :is_avg nil)
                       '(:symbol "sh600489" :code "600489" :name "中金黄金" :rank 3 :mcap_yi 930.7 :rev_yi 512.8 :profit_yi 34.2 :pe_ttm 21.6 :pe_fwd 18.2 :pb 2.95 :peg 0.58 :roe 13.80 :is_self nil :is_avg nil)
                       '(:symbol "" :code "AVG" :name "行业均值基准" :rank nil :mcap_yi 841.8 :rev_yi 410.0 :profit_yi 31.0 :pe_ttm 23.90 :pe_fwd 15.45 :pb 4.77 :peg 0.42 :roe 18.35 :is_self nil :is_avg t)))))

(defconst egaf-market-api--mock-extra-stocks
  '((:symbol "sh600519" :name "贵州茅台" :pinyin "gzmt" :market "CN" :type_label "沪A"
     :last 1531.49 :prev_close 1526.76 :open 1528.00 :high 1536.00 :low 1524.10
     :change 4.73 :change_pct 0.31 :volume 2450000 :amount 3750000000 :bid 1531.40 :ask 1531.50)
    (:symbol "sz002594" :name "比亚迪" :pinyin "byd" :market "CN" :type_label "深A"
     :last 286.20 :prev_close 280.80 :open 281.50 :high 288.00 :low 281.00
     :change 5.40 :change_pct 1.92 :volume 18400000 :amount 5260000000 :bid 286.18 :ask 286.22)
    (:symbol "hk09992" :name "泡泡玛特" :pinyin "ppmt" :market "HK" :type_label "港股"
     :last 141.30 :prev_close 141.60 :open 142.00 :high 143.10 :low 140.20
     :change -0.30 :change_pct -0.21 :volume 9120000 :amount 1288000000 :bid 141.20 :ask 141.30)
    (:symbol "yh_PDD" :name "拼多多" :pinyin "pdd" :market "US" :type_label "美股"
     :last 90.13 :prev_close 89.88 :open 89.95 :high 91.20 :low 89.40
     :change 0.25 :change_pct 0.28 :volume 7620000 :amount 686000000 :bid 90.12 :ask 90.14))
  "Extra non-watchlist mock stocks for offline omnibox & K-line search tests.")

(defun egaf-market-api--mock-dashboard (&optional symbol scale benchmarks)
  "Return deterministic multi-market dashboard plist for SYMBOL and SCALE."
  (let* ((sym (string-trim (or symbol "sh601899")))
         (sym-lo (downcase sym))
         (watch
          (list
           '(:symbol "sh000300" :name "沪深300" :market "CN-IDX" :last 3986.42 :prev_close 3948.10 :open 3952.00 :high 3995.20 :low 3945.80 :change 38.32 :change_pct 0.97 :volume 182000000 :amount 386000000000 :bid 3986.20 :ask 3986.50)
           '(:symbol "sh601899" :name "紫金矿业" :market "CN" :last 17.86 :prev_close 17.32 :open 17.40 :high 18.02 :low 17.35 :change 0.54 :change_pct 3.12 :volume 196400000 :amount 3480000000 :bid 17.85 :ask 17.86)
           '(:symbol "sh600030" :name "中信证券" :market "CN" :last 29.45 :prev_close 28.90 :open 29.02 :high 29.78 :low 28.85 :change 0.55 :change_pct 1.90 :volume 142000000 :amount 4180000000 :bid 29.44 :ask 29.45)
           '(:symbol "sh601857" :name "中国石油" :market "CN" :last 8.42 :prev_close 8.51 :open 8.50 :high 8.54 :low 8.38 :change -0.09 :change_pct -1.06 :volume 98000000 :amount 825000000 :bid 8.41 :ask 8.42)
           '(:symbol "hk00700" :name "腾讯控股" :market "HK" :last 426.80 :prev_close 419.20 :open 421.00 :high 429.40 :low 420.00 :change 7.60 :change_pct 1.81 :volume 18500000 :amount 7860000000 :bid 426.60 :ask 426.80)
           '(:symbol "hk01810" :name "小米集团-W" :market "HK" :last 32.65 :prev_close 31.80 :open 31.95 :high 32.90 :low 31.85 :change 0.85 :change_pct 2.67 :volume 92000000 :amount 2980000000 :bid 32.60 :ask 32.65)
           '(:symbol "yh_NVDA" :name "英伟达" :market "US" :last 141.83 :prev_close 140.81 :open 140.02 :high 143.57 :low 139.88 :change 1.02 :change_pct 0.72 :volume 116820000 :amount 16620000000 :bid 141.81 :ask 141.84)
           '(:symbol "yh_AAPL" :name "苹果" :market "US" :last 258.40 :prev_close 255.10 :open 255.80 :high 259.20 :low 254.90 :change 3.30 :change_pct 1.29 :volume 41200000 :amount 10640000000 :bid 258.38 :ask 258.42)
           '(:symbol "hf_GC" :name "COMEX黄金" :market "FUT" :last 2654.20 :prev_close 2638.50 :open 2640.00 :high 2661.80 :low 2637.10 :change 15.70 :change_pct 0.60 :volume 142000 :amount nil :bid 2654.10 :ask 2654.30)))
         (universe (append watch egaf-market-api--mock-extra-stocks))
         (q (or (cl-find-if
                 (lambda (r)
                   (or (equal (plist-get r :symbol) sym)
                       (equal (plist-get r :name) sym)
                       (equal (plist-get r :pinyin) sym-lo)
                       (and (not (string-empty-p sym-lo))
                            (string-match-p (regexp-quote sym-lo)
                                            (downcase (format "%s %s %s"
                                                              (or (plist-get r :symbol) "")
                                                              (or (plist-get r :name) "")
                                                              (or (plist-get r :pinyin) "")))))))
                 universe)
                (nth 1 watch)))
         (base (or (plist-get q :last) 18.0)))
    (list
     :benchmarks (egaf-market-api--mock-benchmarks benchmarks)
     :watchlist watch
     :watchlist_groups
     (list '(:id "core" :name "核心持仓" :symbols ("sh601899" "sh600030" "hk00700"))
           '(:id "global" :name "海外科技" :symbols ("hk00700" "hk01810" "yh_NVDA" "yh_AAPL")))
     :alerts
     (list '(:id "AL101" :symbol "sh601899" :name "紫金矿业" :kind "price_above"
             :threshold 19.20 :enabled t :triggered nil :triggered_at "" :note "突破前高加仓"))
     :active_symbol (plist-get q :symbol)
     :kline (let* ((pcode (cond ((equal scale "1d") "1d")
                                ((equal scale "5d") "5d")
                                ((stringp scale) scale)
                                (t "1D")))
                   (intra-p (member pcode '("1d" "5d"))))
              (list :symbol (plist-get q :symbol)
                    :name (plist-get q :name)
                    :period pcode
                    :adj "qfq"
                    :mode (if intra-p "intraday" "candle")
                    :prev_close (or (plist-get q :prev_close) base)
                    :quote q
                    :f5 (egaf-market-api--mock-f5 (plist-get q :symbol) base)
                    :drawings '((:id "DR1" :kind "hline" :price 17.20 :label "颈线支撑")
                                (:id "DR2" :kind "trend" :date_a "2026-11-18" :price_a 16.40
                                 :date_b "2026-12-18" :price_b 18.10 :ray t :label "上升趋势线"))
                    :note_dates '("2026-11-18" "2026-12-12")
                    :bars (egaf-market-api--mock-bars base intra-p)))
     :breadth '(:up 3384 :down 1612 :flat 148 :turnover_yi 15480)
     :sectors
     (list '(:code "s1" :name "半导体" :change_pct 3.64 :amount_yi 1420.5 :count 158 :leader "中芯国际 (+6.8%)" :leader_symbol "sh688981")
           '(:code "s2" :name "有色金属" :change_pct 2.85 :amount_yi 968.2 :count 82 :leader "紫金矿业 (+3.1%)" :leader_symbol "sh601899")
           '(:code "s3" :name "证券保险" :change_pct 1.92 :amount_yi 1285.0 :count 64 :leader "中信证券 (+1.9%)" :leader_symbol "sh600030")
           '(:code "s4" :name "消费电子" :change_pct 1.48 :amount_yi 894.6 :count 112 :leader "立讯精密 (+4.2%)" :leader_symbol "sz002475")
           '(:code "s5" :name "汽车整车" :change_pct 0.86 :amount_yi 742.0 :count 46 :leader "比亚迪 (+2.1%)" :leader_symbol "sz002594")
           '(:code "s6" :name "银行" :change_pct 0.24 :amount_yi 610.4 :count 42 :leader "招商银行 (+0.9%)" :leader_symbol "sh600036")
           '(:code "s7" :name "电力公用" :change_pct -0.45 :amount_yi 512.8 :count 94 :leader "长江电力 (-0.3%)" :leader_symbol "sh600900")
           '(:code "s8" :name "石油化工" :change_pct -1.08 :amount_yi 486.3 :count 52 :leader "中国石油 (-1.1%)" :leader_symbol "sh601857")
           '(:code "s9" :name "煤炭开采" :change_pct -1.64 :amount_yi 395.1 :count 38 :leader "中国神华 (-1.5%)" :leader_symbol "sh601088"))
     :portfolio
     (list :mode "paper"
           :broker_configured nil
           :cash 924500.0
           :equity 1015730.0
           :market_value 91230.0
           :unrealized_pnl 3730.0
           :realized_pnl 12480.0
           :stop_risk -4120.0
           :win_rate 66.7
           :positions
           (list '(:id "T101" :symbol "sh601899" :name "紫金矿业" :side "long" :qty 3000 :multiplier 1
                   :entry 16.95 :last 17.86 :stop 16.10 :target 19.80 :market_value 53580.0
                   :pnl 2730.0 :pnl_pct 5.37 :stop_risk -2550.0 :opened_at "2026-12-18 10:15" :reason "金铜共振突破60日线")
                 '(:id "T102" :symbol "sh600030" :name "中信证券" :side "long" :qty 1278 :multiplier 1
                   :entry 28.67 :last 29.45 :stop 27.44 :target 33.00 :market_value 37650.0
                   :pnl 1000.0 :pnl_pct 2.72 :stop_risk -1570.0 :opened_at "2026-12-22 14:20" :reason "两市万亿量能底仓"))
           :plans
           (list '(:id "P201" :symbol "hk00700" :name "腾讯控股" :side "long" :qty 200 :multiplier 1
                   :trigger 418.00 :last 426.80 :dist_pct -2.06 :stop 399.00 :target 465.00
                   :triggered nil :created_at "2026-12-24 09:30" :reason "回踩20日均线接多"))
           :trades
           (list '(:id "T098-C1" :symbol "yh_NVDA" :name "英伟达" :side "long" :qty 100 :multiplier 1
                   :entry 129.40 :exit 141.88 :pnl 12480.0 :r_multiple 2.45
                   :opened_at "2026-12-05 22:35" :closed_at "2026-12-23 23:10" :reason "算力财报波段止盈")))
     :real_holdings
     (list :count 2 :total_value_cny 131796.0 :total_cost_cny 113850.0
           :today_pnl_cny 1840.0 :today_pct 1.42
           :total_pnl_cny 17946.0 :total_return_pct 15.76
           :top_weight_pct 59.4 :fx_usdcny 7.18 :fx_hkdcny 0.92
           :industries (list '(:name "港股资产" :value_cny 78216.0 :weight_pct 59.4)
                             '(:name "沪深A股/ETF" :value_cny 53580.0 :weight_pct 40.6))
           :items (list '(:symbol "hk00700" :code "00700" :name "腾讯控股" :market "HK" :currency "HKD"
                          :fx 0.92 :qty 200 :cost 360.00 :last 425.09 :change_pct 1.65
                          :value_cny 78216.0 :cost_cny 66240.0 :today_pnl_cny 1260.0
                          :pnl_cny 11976.0 :pnl_pct 18.08 :weight_pct 59.4 :note "港股核心长仓")
                        '(:symbol "sh601899" :code "601899" :name "紫金矿业" :market "CN" :currency "CNY"
                          :fx 1.0 :qty 3000 :cost 15.87 :last 17.86 :change_pct 1.10
                          :value_cny 53580.0 :cost_cny 47610.0 :today_pnl_cny 580.0
                          :pnl_cny 5970.0 :pnl_pct 12.54 :weight_pct 40.6 :note "金铜底仓")))
     :updated_at "15:00:00")))

(defun egaf-market-api--mock-options (&optional underlying expiry)
  "Return deterministic T-quote option chain fixture for UNDERLYING."
  (let* ((u (or underlying "510050"))
         (exp (or expiry "2027-01"))
         (spot (if (equal u "AAPL") 258.40 2.826))
         (step (if (equal u "AAPL") 5.0 0.05))
         (atm (if (equal u "AAPL") 260.0 2.85))
         (rows nil))
    (dotimes (i 15)
      (let* ((off (- i 7))
             (k (+ atm (* off step)))
             (moneyness (/ (- k spot) spot))
             (iv (+ 18.4 (* 140.0 moneyness moneyness) (* -12.0 moneyness)))
             (c-intr (max 0.0 (- spot k)))
             (p-intr (max 0.0 (- k spot)))
             (c-px (max 0.005 (+ c-intr (* spot 0.022 (exp (- (* 8.0 (abs moneyness))))))))
             (p-px (max 0.005 (+ p-intr (* spot 0.022 (exp (- (* 8.0 (abs moneyness))))))))
             (c-del (/ 1.0 (+ 1.0 (exp (* 14.0 moneyness)))))
             (p-del (- c-del 1.0)))
        (push (list :strike k
                    :is_atm (= off 0)
                    :C_code (format "op_%s_C_%g" u k)
                    :C_name (format "%s 购 %g" u k)
                    :C_itm (< k spot)
                    :C_last c-px :C_bid (* 0.99 c-px) :C_ask (* 1.01 c-px)
                    :C_chg_pct (* -3.2 off) :C_oi (+ 4200 (* 700 (- 8 (abs off))))
                    :C_vol (+ 1800 (* 320 (- 8 (abs off))))
                    :C_iv iv :C_delta c-del :C_gamma 2.45 :C_theta -0.018 :C_vega 0.14
                    :C_intrinsic c-intr :C_time_val (max 0.0 (- c-px c-intr)) :C_theo c-px
                    :C_breakeven (+ k c-px)
                    :C_premium_pct (* 100.0 (/ (- (+ k c-px) spot) spot))
                    :C_leverage (min 99.0 (* (/ spot c-px) (abs c-del)))
                    :P_code (format "op_%s_P_%g" u k)
                    :P_name (format "%s 沽 %g" u k)
                    :P_itm (> k spot)
                    :P_last p-px :P_bid (* 0.99 p-px) :P_ask (* 1.01 p-px)
                    :P_chg_pct (* 2.9 off) :P_oi (+ 3900 (* 680 (- 8 (abs off))))
                    :P_vol (+ 1600 (* 300 (- 8 (abs off))))
                    :P_iv (+ iv 0.6) :P_delta p-del :P_gamma 2.45 :P_theta -0.017 :P_vega 0.14
                    :P_intrinsic p-intr :P_time_val (max 0.0 (- p-px p-intr)) :P_theo p-px
                    :P_breakeven (- k p-px)
                    :P_premium_pct (* 100.0 (/ (- spot (- k p-px)) spot))
                    :P_leverage (min 99.0 (* (/ spot p-px) (abs p-del))))
              rows)))
    (list :underlying u
          :name (cond ((equal u "AAPL") "苹果 (AAPL)")
                      ((equal u "mo") "中证1000股指期权 (MO)")
                      ((equal u "159915") "易方达创业板ETF期权")
                      (t "华夏上证50ETF期权"))
          :market (if (member u '("AAPL" "NVDA" "SPY" "QQQ" "TSLA")) "US" "CN-ETF")
          :multiplier (if (member u '("AAPL" "NVDA" "SPY" "QQQ" "TSLA" "mo" "io" "ho")) 100 10000)
          :spot spot
          :atm_strike atm
          :atm_index 7
          :atm_iv 18.40
          :max_pain atm
          :total_call_oi 98400
          :total_put_oi 91500
          :total_call_vol 41200
          :total_put_vol 37600
          :pcr_oi 0.93
          :pcr_vol 0.91
          :skew_25d 3.45
          :total_strikes 15
          :days_left 28
          :expiry exp
          :expiries '("2027-01" "2027-02" "2027-03" "2027-06" "2027-09" "2027-12")
          :presets
          '((:id "510050" :label "50ETF" :group "CN-ETF")
            (:id "510300" :label "300ETF沪" :group "CN-ETF")
            (:id "159919" :label "300ETF深" :group "CN-ETF")
            (:id "510500" :label "500ETF沪" :group "CN-ETF")
            (:id "159922" :label "500ETF深" :group "CN-ETF")
            (:id "159915" :label "创业板ETF" :group "CN-ETF")
            (:id "588000" :label "科创50" :group "CN-ETF")
            (:id "588080" :label "科创50易" :group "CN-ETF")
            (:id "159901" :label "深100ETF" :group "CN-ETF")
            (:id "io" :label "IO沪深300" :group "CN-IDX")
            (:id "mo" :label "MO中证1000" :group "CN-IDX")
            (:id "ho" :label "HO上证50" :group "CN-IDX")
            (:id "au" :label "AU沪金" :group "CN-CMD")
            (:id "ag" :label "AG沪银" :group "CN-CMD")
            (:id "cu" :label "CU沪铜" :group "CN-CMD")
            (:id "al" :label "AL沪铝" :group "CN-CMD")
            (:id "rb" :label "RB螺纹" :group "CN-CMD")
            (:id "sc" :label "SC原油" :group "CN-CMD")
            (:id "SPY" :label "SPY标普" :group "US")
            (:id "QQQ" :label "QQQ纳指" :group "US")
            (:id "NVDA" :label "NVDA" :group "US")
            (:id "AAPL" :label "AAPL" :group "US")
            (:id "TSLA" :label "TSLA" :group "US"))
          :rows (nreverse rows))))

;;;; Keep-Alive NDJSON Process Lifecycle

(defun egaf-market-api-stop (client)
  "Terminate Keep-Alive worker subprocess owned by CLIENT."
  (when (egaf-market-client-p client)
    (let ((p (egaf-market-client-proc client))
          (b (egaf-market-client-buf client)))
      (setf (egaf-market-client-proc client) nil)
      (clrhash (egaf-market-client-pending client))
      (when (process-live-p p)
        (ignore-errors (delete-process p)))
      (when (buffer-live-p b)
        (ignore-errors (kill-buffer b))))))

(defun egaf-market-api--handle-output (client chunk)
  "Accumulate NDJSON CHUNK from worker and resolve pending callbacks."
  (let ((buf (egaf-market-client-buf client))
        (ready nil))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (goto-char (point-max))
        (insert chunk)
        (goto-char (point-min))
        (while (search-forward "\n" nil t)
          (let ((line (string-trim (buffer-substring-no-properties (point-min) (1- (point))))))
            (delete-region (point-min) (point))
            (unless (string-empty-p line)
              (condition-case nil
                  (let* ((msg (egaf-market-api--json-to-lisp line))
                         (id (plist-get msg :id))
                         (cb (and id (gethash id (egaf-market-client-pending client)))))
                    (when cb
                      (remhash id (egaf-market-client-pending client))
                      (push (cons cb msg) ready)))
                (error nil)))))))
    (dolist (pair (nreverse ready))
      (condition-case nil
          (save-current-buffer
            (funcall (car pair) (cdr pair)))
        (error nil)))))

(defun egaf-market-api--ensure-worker (client)
  "Ensure Keep-Alive `market-worker.mjs' process is running for CLIENT."
  (if (process-live-p (egaf-market-client-proc client))
      (egaf-market-client-proc client)
    (let ((node (egaf-market-api--node-executable))
          (script (egaf-market-api--worker-script)))
      (unless (and node (file-exists-p script))
        (error "egaf-market: Node.js 18+ or market-worker.mjs not found"))
      (let* ((buf (generate-new-buffer " *egaf-market-worker*"))
             (process-connection-type nil)
             (proc (make-process
                    :name "egaf-market-worker"
                    :buffer nil
                    :noquery t
                    :coding 'utf-8-unix
                    :command (list node script "--state-dir" (egaf-market-api--state-dir))
                    :filter (lambda (_p out)
                              (egaf-market-api--handle-output client out))
                    :sentinel (lambda (_p _ev)
                                (maphash (lambda (_k cb)
                                           (ignore-errors
                                             (funcall cb '(:ok nil :error "Worker exited"))))
                                         (egaf-market-client-pending client))
                                (clrhash (egaf-market-client-pending client))))))
        (setf (egaf-market-client-buf client) buf
              (egaf-market-client-proc client) proc)
        proc))))

(defun egaf-market-api-call (client op params callback)
  "Send async RPC OP with PARAMS to CLIENT; invoke CALLBACK `(OK DATA ERR)'."
  (if (egaf-market-client-mock-p client)
      (pcase op
        ((or "bootstrap" "poll")
         (funcall callback t
                  (egaf-market-api--mock-dashboard
                   (plist-get params :symbol)
                   (or (plist-get params :period) (plist-get params :scale))
                   (plist-get params :benchmarks))
                  nil))
        ("quotes"
         (funcall callback t
                  (list :items (egaf-market-api--mock-benchmarks (plist-get params :symbols)))
                  nil))
        ("kline"
         (let* ((d (egaf-market-api--mock-dashboard
                    (plist-get params :symbol)
                    (or (plist-get params :period) (plist-get params :scale))))
                (kl (copy-sequence (plist-get d :kline)))
                (req-days (or (plist-get params :days) 180)))
           (when (and (numberp req-days) (> req-days 180)
                      (not (equal (plist-get kl :mode) "intraday")))
             (let ((base (or (plist-get (plist-get kl :quote) :last) 18.0)))
               (setq kl (plist-put kl :bars (egaf-market-api--mock-bars base nil req-days)))))
           (funcall callback t kl nil)))
        ("ann_detail"
         (funcall callback t
                  (list :art_code (or (plist-get params :art_code) "AN001")
                        :title "关于2026年前三季度利润分配实施公告"
                        :date "2026-12-20"
                        :short_name "紫金矿业"
                        :content "证券代码：601899  证券简称：紫金矿业\n\n本公司董事会及全体董事保证本公告内容不存在任何虚假记载、误导性陈述或者重大遗漏。\n\n重要内容提示：\n1. 每股分配比例：A股每股派发现金红利人民币 0.28 元（含税）。\n2. 股权登记日：2026-12-28；除权（息）日及现金红利发放日：2026-12-29。"
                        :pdf_url "https://pdf.dfcfw.com/pdf/sample.pdf")
                  nil))
        ("review"
         (pcase (or (plist-get params :kind) "telegraph")
           ("limitup"
            (funcall callback t
                     (list :kind "limitup" :date "2026-12-25"
                           :zt_count 48 :dt_count 9 :zb_count 14 :seal_rate_pct 77.4 :max_boards 4
                           :ladder (list '(:boards 4 :count 2 :items ((:symbol "sz002101" :name "广东鸿图" :code "002101" :theme "汽车零部" :stat "4天4板")))
                                         '(:boards 3 :count 3 :items ((:symbol "sz002439" :name "启明星辰" :code "002439" :theme "网络安全" :stat "3天3板")))
                                         '(:boards 2 :count 6 :items ((:symbol "sh600392" :name "盛和资源" :code "600392" :theme "稀土永磁" :stat "2天2板"))))
                           :rows (list '(:symbol "sz002101" :code "002101" :name "广东鸿图" :last 10.66 :change_pct 10.01 :boards 4 :stat "4天4板" :first_seal "09:25:00" :open_count 0 :seal_yi 2.19 :amount_yi 1.56 :turnover_pct 2.21 :theme "汽车零部")
                                       '(:symbol "sz002439" :code "002439" :name "启明星辰" :last 17.41 :change_pct 9.98 :boards 3 :stat "3天3板" :first_seal "09:38:12" :open_count 1 :seal_yi 1.85 :amount_yi 23.04 :turnover_pct 18.48 :theme "网络安全")))
                     nil))
           ("lhb"
            (funcall callback t
                     (list :kind "lhb" :date "2026-12-25" :count 2
                           :rows (list '(:symbol "sz002439" :code "002439" :name "启明星辰" :date "2026-12-25" :last 17.41 :change_pct 9.98 :net_wan 31493 :buy_wan 52180 :sell_wan 20687 :net_ratio_pct 13.67 :reason "3家机构净买入，深股通专用联动" :has_inst t)
                                       '(:symbol "sh600392" :code "600392" :name "盛和资源" :date "2026-12-25" :last 15.65 :change_pct 9.98 :net_wan 18420 :buy_wan 31200 :sell_wan 12780 :net_ratio_pct 12.32 :reason "1家机构买入，主升突破" :has_inst t)))
                     nil))
           ("radar"
            (funcall callback t
                     (list :kind "radar" :count 3
                           :items (list '(:id "r1" :time "14:58:21" :symbol "sh601899" :code "601899" :name "紫金矿业" :tag "大笔买入" :bull t :detail "6820手 · 价17.86")
                                        '(:id "r2" :time "14:55:10" :symbol "sz002101" :code "002101" :name "广东鸿图" :tag "封涨停板" :bull t :detail "+10.01%")
                                        '(:id "r3" :time "14:49:03" :symbol "sh601857" :code "601857" :name "中国石油" :tag "大笔卖出" :bull nil :detail "4200手 · 价8.42")))
                     nil))
           ("margin"
            (funcall callback t
                     (list :kind "margin" :date "2026-12-24" :total_yi 22137.4 :rz_yi 22015.2 :rq_yi 122.2 :net_buy_yi 48.6
                           :rows (list '(:date "2026-12-24" :day "12-24" :total_yi 22137.4 :rz_yi 22015.2 :rq_yi 122.2 :net_buy_yi 48.6)
                                       '(:date "2026-12-23" :day "12-23" :total_yi 22088.8 :rz_yi 21966.6 :rq_yi 122.2 :net_buy_yi 31.2)
                                       '(:date "2026-12-22" :day "12-22" :total_yi 22057.6 :rz_yi 21935.4 :rq_yi 122.2 :net_buy_yi -18.4)))
                     nil))
           ("capital"
            (funcall callback t
                     (list :kind "capital" :date "2026-12-25"
                           :block_rows (list '(:id "b1" :date "2026-12-25" :symbol "sz300017" :code "300017" :name "网宿科技" :close 11.42 :deal_price 11.20 :premium_pct -1.93 :amt_wan 6840 :buyer "机构专用" :seller "中信证券上海分公司")
                                             '(:id "b2" :date "2026-12-25" :symbol "sh601899" :code "601899" :name "紫金矿业" :close 17.86 :deal_price 17.86 :premium_pct 0.00 :amt_wan 12400 :buyer "机构专用" :seller "华泰证券总部"))
                           :holder_rows (list '(:id "h1" :date "2026-12-25" :symbol "sz002798" :code "002798" :name "帝欧水华" :holder "四川发展纾困基金" :direction "增持" :change_shares "+420.0万股" :after_pct 6.18)))
                     nil))
           ("calendar"
            (funcall callback t
                     (list :kind "calendar" :date "2026-12-25" :count 2
                           :rows (list '(:symbol "sh601899" :code "601899" :name "紫金矿业" :notice_date "2026-12-25" :report_period "2026-12-31" :predict_type "预增" :yoy_pct 52.0 :yoy_range "+48.0% ~ +56.0%" :profit_range_yi "315 ~ 332亿" :summary "矿产金铜产量与销售均价同比显著增长")
                                       '(:symbol "sz002594" :code "002594" :name "比亚迪" :notice_date "2026-12-24" :report_period "2026-12-31" :predict_type "预增" :yoy_pct 34.0 :yoy_range "+30.0% ~ +38.0%" :profit_range_yi "390 ~ 414亿" :summary "高端车型与海外出口放量带动盈利提升")))
                     nil))
           ("macro"
            (funcall callback t
                     (list :kind "macro" :date "2026-12-25"
                           :cn2y 1.121 :cn10y 1.5497 :cn30y 1.9613
                           :us2y 4.85 :us10y 5.04 :us30y 5.43 :spread_bp 349
                           :north_turnover_yi 1249.12 :south_net_yi 6.64 :south_turnover_yi 500.74
                           :yield_series
                           (list '(:date "2026-12-18" :day "12-18" :cn10y 1.58 :us10y 4.96 :spread_bp 338)
                                 '(:date "2026-12-23" :day "12-23" :cn10y 1.52 :us10y 5.03 :spread_bp 351)
                                 '(:date "2026-12-25" :day "12-25" :cn10y 1.55 :us10y 5.04 :spread_bp 349))
                           :assets
                           (list '(:code "UDI" :symbol "" :category "汇率与美元" :name "美元指数" :last 105.96 :change -0.17 :change_pct -0.16 :high 106.18 :low 105.96)
                                 '(:code "USDCNH" :symbol "yh_USDCNH=X" :category "汇率与美元" :name "美元兑离岸人民币" :last 6.6841 :change 0.0042 :change_pct 0.06 :high 6.689 :low 6.6787)
                                 '(:code "GC00Y" :symbol "hf_GC" :category "大宗与避险" :name "COMEX黄金" :last 3651.5 :change 32.9 :change_pct 0.91 :high 3677.6 :low 3621.4)
                                 '(:code "CL00Y" :symbol "hf_CL" :category "大宗与避险" :name "NYMEX原油" :last 80.63 :change -0.66 :change_pct -0.81 :high 81.43 :low 80.24)))
                     nil))
           (_
            (funcall callback t
                     (list :kind "telegraph" :count 3
                           :items (list '(:id "t1" :time "14:56:12" :date "2026-12-26" :title "工信部：加快推进算力互联互通与新一代半导体研发" :body "重点支持高性能计算芯片、智能传感与工业软件关键技术攻关。" :important t :symbol "sh688981" :source "东财7×24")
                                        '(:id "t2" :time "14:42:05" :date "2026-12-26" :title "沪深两市主力资金尾盘回流金融与有色金属板块" :body "紫金矿业、中信证券等获大单净流入居前。" :important nil :symbol "sh601899" :source "东财7×24")
                                        '(:id "t3" :time "14:18:30" :date "2026-12-26" :title "COMEX黄金期货突破关键整数关口，贵金属板块走强" :body "避险买盘与央行购金预期持续支撑金价。" :important t :symbol "hf_GC" :source "东财7×24")))
                     nil))))
        ("watchlist_group_save"
         (funcall callback t
                  (list :groups (list (list :id (or (plist-get params :id) "grp_new")
                                            :name (or (plist-get params :name) "新分组")
                                            :symbols (if (plist-get params :symbol)
                                                         (list (plist-get params :symbol))
                                                       '("sh601899")))))
                  nil))
        ("watchlist_group_delete"
         (funcall callback t '(:groups ((:id "core" :name "核心持仓" :symbols ("sh601899")))) nil))
        ("watchlist_group_toggle_sym"
         (funcall callback t
                  (list :added t
                        :groups (list (list :id (or (plist-get params :group_id) "core")
                                            :name "核心持仓"
                                            :symbols (list (or (plist-get params :symbol) "sh601899")))))
                  nil))
        ("watchlist_pin_top"
         (let* ((d (egaf-market-api--mock-dashboard))
                (sym (or (plist-get params :symbol) "hk00700"))
                (wl (plist-get d :watchlist))
                (hit (cl-find sym wl :test #'equal :key (lambda (r) (plist-get r :symbol))))
                (rest (cl-remove sym wl :test #'equal :key (lambda (r) (plist-get r :symbol)))))
           (funcall callback t (list :symbol sym :watchlist (if hit (cons hit rest) wl)) nil)))
        ("alert_add"
         (let ((it (list :id "AL999"
                         :symbol (or (plist-get params :symbol) "sh601899")
                         :name (or (plist-get params :name) "紫金矿业")
                         :kind (or (plist-get params :kind) "price_above")
                         :threshold (or (plist-get params :threshold) 20.0)
                         :enabled t :triggered nil :triggered_at ""
                         :note (or (plist-get params :note) ""))))
           (funcall callback t (list :alert it :alerts (list it)) nil)))
        ((or "alert_toggle" "alert_delete" "alerts_clear_triggered" "alerts_get")
         (funcall callback t '(:alerts ()) nil))
        ("drawing_add"
         (let ((knd (or (plist-get params :kind) "hline")))
           (funcall callback t
                    (list :symbol (plist-get params :symbol)
                          :drawings
                          (list (if (equal knd "hline")
                                    (list :id "DR99" :kind "hline"
                                          :price (or (plist-get params :price) 18.0)
                                          :label (or (plist-get params :label) "支撑/压力"))
                                  (list :id "DR99" :kind knd
                                        :date_a (or (plist-get params :date_a) "2026-11-20")
                                        :price_a (or (plist-get params :price_a) 16.5)
                                        :date_b (or (plist-get params :date_b) "2026-12-20")
                                        :price_b (or (plist-get params :price_b) 18.6)
                                        :ray t
                                        :label (or (plist-get params :label) "画线")))))
                    nil)))
        ((or "drawing_undo" "drawing_delete" "drawing_clear")
         (funcall callback t (list :symbol (plist-get params :symbol) :drawings nil) nil))
        ("notes_list"
         (funcall callback t
                  (list :symbol (or (plist-get params :symbol) "sh601899")
                        :note_dates '("2026-12-20")
                        :items (list '(:id "NT1" :date "2026-12-20" :created_at "2026-12-20 15:10"
                                       :tag "建仓逻辑" :price 17.86 :change_pct 1.25
                                       :text "金铜景气周期上行，回踩60日均线缩量企稳。")))
                  nil))
        ("note_save"
         (let* ((dt (or (plist-get params :date) "2026-12-25"))
                (it (list :id "NT99" :date dt :created_at "2026-12-25 15:30"
                          :tag (or (plist-get params :tag) "盘面备忘")
                          :price (or (plist-get params :price) 17.86)
                          :change_pct (or (plist-get params :change_pct) 0.5)
                          :text (or (plist-get params :text) "盘面记录"))))
           (funcall callback t
                    (list :symbol (or (plist-get params :symbol) "sh601899")
                          :item it :items (list it) :note_dates (list dt))
                    nil)))
        ("note_delete"
         (funcall callback t
                  (list :symbol (or (plist-get params :symbol) "sh601899")
                        :items nil :note_dates nil)
                  nil))
        ("multi_pk"
         (let* ((raw-syms (append (plist-get params :symbols) nil))
                (syms (or raw-syms '("sh601899" "sh600547" "hk00700"))))
           (funcall callback t
                    (list :symbols syms
                          :days (or (plist-get params :days) 250)
                          :series
                          (cl-loop for s in syms for idx from 0 collect
                                   (list :symbol s
                                         :name (pcase s ("sh600547" "山东黄金") ("hk00700" "腾讯控股") (_ "紫金矿业"))
                                         :return_pct (- 24.5 (* idx 7.2))
                                         :points (cl-loop for di from 0 below 30 collect
                                                          (list :day (format "2026-11-%02d" (1+ di))
                                                                :pct (* (- 1.1 (* idx 0.3)) di 0.8)))))
                          :rows
                          (cl-loop for s in syms for idx from 0 collect
                                   (list :symbol s :code s
                                         :name (pcase s ("sh600547" "山东黄金") ("hk00700" "腾讯控股") (_ "紫金矿业"))
                                         :market (if (string-prefix-p "hk" s) "HK" "CN")
                                         :last (+ 17.86 (* idx 12.0)) :change_pct (- 1.8 (* idx 0.6))
                                         :period_return_pct (- 24.5 (* idx 7.2))
                                         :max_drawdown_pct (- -14.2 (* idx 3.1))
                                         :volatility_pct (+ 26.0 (* idx 4.0))
                                         :mcap_yi (- 6611.7 (* idx 1800.0))
                                         :pe_ttm (+ 9.25 (* idx 5.4)) :pb (+ 3.17 (* idx 0.4))
                                         :roe (- 28.3 (* idx 5.2))
                                         :gross_margin (+ 34.0 (* idx 6.0)) :net_margin (+ 21.0 (* idx 3.0))
                                         :rev_yi (- 2834.0 (* idx 600.0)) :rev_yoy (- 18.4 (* idx 4.0))
                                         :profit_yi (- 575.0 (* idx 160.0)) :profit_yoy (- 32.0 (* idx 7.0)))))
                    nil)))
        ((or "real_holdings" "real_holding_upsert" "real_holdings_set")
         (let ((d (egaf-market-api--mock-dashboard)))
           (funcall callback t (plist-get d :real_holdings) nil)))
        ("real_holding_delete"
         (funcall callback t
                  '(:count 0 :total_value_cny 0 :total_cost_cny 0 :today_pnl_cny 0
                    :today_pct 0 :total_pnl_cny 0 :total_return_pct 0 :top_weight_pct 0
                    :fx_usdcny 7.18 :fx_hkdcny 0.92 :items () :industries ())
                  nil))
        ("health_check"
         (funcall callback t
                  '(:node_version "v22.0.0" :platform "darwin-arm64" :checked_at "14:59:00"
                    :sources ((:id "sina" :name "新浪财经实时行情" :ok t :latency_ms 86 :detail "正常 · 86 ms")
                              (:id "eastmoney" :name "东方财富数据中心" :ok t :latency_ms 94 :detail "正常 · 94 ms")
                              (:id "tencent" :name "腾讯财经极速盘口" :ok t :latency_ms 72 :detail "正常 · 72 ms")
                              (:id "global_us" :name "美股与全球衍生品源" :ok t :latency_ms 240 :detail "正常 · 240 ms")))
                  nil))
        ("f5"
         (funcall callback t
                  (egaf-market-api--mock-f5 (or (plist-get params :symbol) "sh601899") 17.86)
                  nil))
        ("f9"
         (funcall callback t
                  (egaf-market-api--mock-f9 (or (plist-get params :symbol) "sh601899"))
                  nil))
        ("screener"
         (let* ((d (egaf-market-api--mock-dashboard))
                (preset (or (plist-get params :preset) "cn_inflow"))
                (bcode (plist-get params :board_code))
                (bname (plist-get params :board_name))
                (base-rows
                 (cl-loop
                  for idx from 0
                  for r in (append (plist-get d :watchlist) egaf-market-api--mock-extra-stocks)
                  collect
                  (list :symbol (plist-get r :symbol)
                        :code (replace-regexp-in-string "\\`[a-z]+_?" "" (plist-get r :symbol))
                        :name (plist-get r :name)
                        :market (plist-get r :market)
                        :industry (or bname "有色/金融/科技")
                        :last (plist-get r :last)
                        :change_pct (plist-get r :change_pct)
                        :amount_yi (+ 18.0 (* idx 6.5))
                        :turnover_pct (+ 1.2 (* (mod idx 5) 2.1))
                        :vol_ratio 1.36
                        :inflow_wan (* (- 10 idx) 3400)
                        :mcap_yi (+ 120.0 (* idx 380.0))
                        :pe_ttm (+ 11.0 (* (mod idx 6) 5.5))
                        :pb 2.85
                        :roe (+ 12.0 (* (mod idx 5) 3.2))
                        :ytd_pct 24.5
                        :in_watchlist t)))
                (mkt-rows
                 (cond
                  ((equal preset "cbond")
                   (list '(:symbol "sh113691" :code "113691" :name "和邦转债" :market "CBOND"
                           :industry "和邦生物 (+1.4%)" :stock_symbol "sh603077" :stock_name "和邦生物"
                           :transfer_price 2.00 :conv_value 88.00 :premium_pct 12.07 :double_low 110.69
                           :rating "AA" :last 98.618 :change_pct 0.85 :amount_yi 2.46 :in_watchlist nil)
                         '(:symbol "sz127089" :code "127089" :name "晶澳转债" :market "CBOND"
                           :industry "晶澳科技 (+2.1%)" :stock_symbol "sz002459" :stock_name "晶澳科技"
                           :transfer_price 16.50 :conv_value 94.20 :premium_pct 10.40 :double_low 114.40
                           :rating "AA+" :last 104.000 :change_pct 1.32 :amount_yi 4.15 :in_watchlist nil)))
                  ((or bcode bname) base-rows)
                  ((equal preset "hk_hot")
                   (cl-remove-if-not (lambda (r) (equal (plist-get r :market) "HK")) base-rows))
                  ((equal preset "us_hot")
                   (cl-remove-if-not (lambda (r) (equal (plist-get r :market) "US")) base-rows))
                  ((equal preset "cn_gainers")
                   (sort (copy-sequence base-rows)
                         (lambda (a b)
                           (> (or (plist-get a :change_pct) 0.0)
                              (or (plist-get b :change_pct) 0.0)))))
                  ((equal preset "cn_active")
                   (sort (copy-sequence base-rows)
                         (lambda (a b)
                           (> (or (plist-get a :amount_yi) 0.0)
                              (or (plist-get b :amount_yi) 0.0)))))
                  (t base-rows))))
           (funcall callback t
                    (list :preset preset
                          :board_code bcode
                          :board_name bname
                          :total (length mkt-rows)
                          :rows mkt-rows)
                    nil)))
        ((or "sectors" "boards")
         (let ((d (egaf-market-api--mock-dashboard)))
           (funcall callback t
                    (list :kind (or (plist-get params :kind) "industry")
                          :sectors (plist-get d :sectors)
                          :breadth (plist-get d :breadth))
                    nil)))
        ("options_chain"
         (funcall callback t
                  (egaf-market-api--mock-options
                   (plist-get params :underlying) (plist-get params :expiry))
                  nil))
        ("option_kline"
         (funcall callback t
                  (list :code (or (plist-get params :code) "op_510050_C_2.85")
                        :source "exchange"
                        :bars (egaf-market-api--mock-bars 0.142 nil 45))
                  nil))
        ("market_radar"
         (funcall callback t
                  (list :kind "radar" :count 3
                        :items (list '(:id "r1" :time "14:58:21" :symbol "sh601899" :code "601899" :name "紫金矿业" :tag "大笔买入" :bull t :detail "6820手 · 价17.86")
                                     '(:id "r2" :time "14:55:10" :symbol "sz002101" :code "002101" :name "广东鸿图" :tag "封涨停板" :bull t :detail "+10.01%")
                                     '(:id "r3" :time "14:49:03" :symbol "sh601857" :code "601857" :name "中国石油" :tag "大笔卖出" :bull nil :detail "4200手 · 价8.42")))
                  nil))
        ("search_quotes"
         (let* ((d (egaf-market-api--mock-dashboard))
                (q (downcase (string-trim (or (plist-get params :query) ""))))
                (wl (plist-get d :watchlist))
                (pool (append (mapcar (lambda (r) (plist-put (copy-sequence r) :in_watchlist t)) wl)
                              (mapcar (lambda (r) (plist-put (copy-sequence r) :in_watchlist nil))
                                      egaf-market-api--mock-extra-stocks)))
                (hits (if (string-empty-p q)
                          (seq-take pool 10)
                        (cl-remove-if-not
                         (lambda (r)
                           (let ((hay (downcase (format "%s %s %s %s"
                                                        (or (plist-get r :symbol) "")
                                                        (or (plist-get r :name) "")
                                                        (or (plist-get r :pinyin) "")
                                                        (or (plist-get r :market) "")))))
                             (string-match-p (regexp-quote q) hay)))
                         pool))))
           (funcall callback t (list :query q :items hits) nil)))
        ("watchlist_toggle"
         (let* ((d (egaf-market-api--mock-dashboard))
                (sym (or (plist-get params :symbol) "sh600519"))
                (wl (plist-get d :watchlist))
                (exists (cl-find sym wl :test #'equal :key (lambda (r) (plist-get r :symbol))))
                (next (if exists
                          (cl-remove sym wl :test #'equal :key (lambda (r) (plist-get r :symbol)))
                        (cons (list :symbol sym :name (if (equal sym "sh600519") "贵州茅台" sym)
                                    :market "CN" :last 1531.49 :change_pct 0.31)
                              wl))))
           (funcall callback t (list :symbol sym :in_watchlist (not exists) :watchlist next) nil)))
        ("watchlist_add"
         (funcall callback t
                  (egaf-market-api--mock-dashboard (plist-get params :symbol) 240)
                  nil))
        ("watchlist_set"
         (let* ((d (egaf-market-api--mock-dashboard))
                (syms (plist-get params :symbols))
                (w (cl-remove-if-not
                    (lambda (r) (member (plist-get r :symbol) syms))
                    (plist-get d :watchlist))))
           (funcall callback t (list :symbols syms :watchlist (or w (plist-get d :watchlist))) nil)))
        ((or "place_order" "close_position" "cancel_plans")
         (let ((d (egaf-market-api--mock-dashboard)))
           (funcall callback t (list :ok t :portfolio (plist-get d :portfolio)) nil)))
        (_ (funcall callback t nil nil)))
    (condition-case err
        (let* ((proc (egaf-market-api--ensure-worker client))
               (id (cl-incf (egaf-market-client-seq client)))
               (payload (json-serialize
                         (list :id id
                               :op op
                               :state_dir (egaf-market-api--state-dir)
                               :params (or params (make-hash-table :size 0))))))
          (puthash id
                   (lambda (msg)
                     (if (plist-get msg :ok)
                         (funcall callback t (plist-get msg :data) nil)
                       (funcall callback nil nil (or (plist-get msg :error) "RPC failed"))))
                   (egaf-market-client-pending client))
          (process-send-string proc (concat payload "\n")))
      (error
       (funcall callback nil nil (error-message-string err))))))

;;;; High-Level App State Commit Helpers

(defvar egaf-market-api--deferred-poll-timer nil
  "Debounced timer applying an in-flight `poll' payload after pan/zoom settles.")

(defvar egaf-market-api--deferred-poll-state nil
  "Pending `(APP SYM PER DATA)' stashed while user is actively panning/zooming.")

(defun egaf-market-api-apply-dashboard (app data &optional from-poll-p)
  "Commit dashboard snapshot DATA plist onto live EGAF APP reactively.
When FROM-POLL-P is non-nil and the user is mid-gesture (`:last-interact-ts'),
defers committing DATA until 1.6s after the gesture settles so background
quotes never trigger a full root re-render mid-pan or mid-zoom."
  (when (and (egaf-live-p app) data)
    (let ((idle-s (- (float-time)
                     (float (or (egaf-untracked (egaf-get app :last-interact-ts)) 0.0)))))
      (if (and from-poll-p (< idle-s 1.6))
          (let ((sym (egaf-untracked (egaf-get app :selected-symbol)))
                (per (egaf-untracked (egaf-get app :period)))
                (wait (max 0.35 (- 1.65 idle-s))))
            (setq egaf-market-api--deferred-poll-state (list app sym per data))
            (if (timerp egaf-market-api--deferred-poll-timer)
                (timer-set-time egaf-market-api--deferred-poll-timer
                                (time-add (current-time) wait))
              (setq egaf-market-api--deferred-poll-timer
                    (run-at-time
                     wait nil
                     (lambda ()
                       (setq egaf-market-api--deferred-poll-timer nil)
                       (pcase-let ((`(,dapp ,dsym ,dper ,ddata)
                                    egaf-market-api--deferred-poll-state))
                         (setq egaf-market-api--deferred-poll-state nil)
                         (when (and (egaf-live-p dapp)
                                    ddata
                                    (equal (egaf-untracked (egaf-get dapp :selected-symbol)) dsym)
                                    (equal (egaf-untracked (egaf-get dapp :period)) dper))
                           (egaf-market-api-apply-dashboard dapp ddata t))))))))
        (let* ((client (egaf-untracked (egaf-get app :client)))
               (kl (plist-get data :kline))
               (kl-bars (plist-get kl :bars))
               (cur-kl (egaf-untracked (egaf-get app :kline))))
          (when (and client kl kl-bars)
            (let ((ksym (or (plist-get kl :symbol) (plist-get data :active_symbol)))
                  (kper (or (plist-get kl :period) (egaf-untracked (egaf-get app :period)) "1D"))
                  (kadj (or (plist-get kl :adj) (egaf-untracked (egaf-get app :adj)) "qfq")))
              (when ksym
                (egaf-market-api--cache-put client (format "kline:%s:%s:%s" ksym kper kadj) kl))))
          (egaf-batch
            (when-let* ((bm (plist-get data :benchmarks)))
              (egaf-set app :benchmarks bm))
            (when-let* ((wl (plist-get data :watchlist)))
              (egaf-set app :watchlist wl))
            (when (plist-member data :watchlist_groups)
              (egaf-set app :watchlist-groups (plist-get data :watchlist_groups)))
            (when (plist-member data :alerts)
              (egaf-set app :alerts (plist-get data :alerts)))
            (when-let* ((sym (plist-get data :active_symbol)))
              (egaf-set app :selected-symbol sym))
            (when (and kl (or kl-bars (null (plist-get cur-kl :bars))))
              ;; Preserve deeper panned history bars if user extended beyond 360 bars!
              (let ((cur-bars (plist-get cur-kl :bars)))
                (if (and (> (length cur-bars) (length kl-bars))
                         (> (length kl-bars) 30)
                         (equal (plist-get cur-kl :symbol) (plist-get kl :symbol))
                         (equal (plist-get cur-kl :period) (plist-get kl :period))
                         (equal (plist-get cur-kl :adj) (plist-get kl :adj)))
                    (let* ((first-new-day (plist-get (car kl-bars) :day))
                           (prefix (cl-loop for b in cur-bars
                                            while (and first-new-day
                                                       (string< (or (plist-get b :day) "") first-new-day))
                                            collect b))
                           (merged-bars (append prefix kl-bars))
                           (merged (plist-put (copy-sequence kl) :bars merged-bars)))
                      (egaf-set app :kline merged)
                      (egaf-set app :kline-bars merged-bars))
                  (egaf-set app :kline kl)
                  (egaf-set app :kline-bars kl-bars))))
            (when-let* ((sec (plist-get data :sectors)))
              (egaf-set app :sectors sec))
            (when-let* ((br (plist-get data :breadth)))
              (egaf-set app :breadth br))
            (when-let* ((pf (plist-get data :portfolio)))
              (egaf-set app :portfolio pf))
            (when (plist-member data :real_holdings)
              (egaf-set app :real-holdings (plist-get data :real_holdings)))
            (when-let* ((ts (plist-get data :updated_at)))
              (egaf-set app :updated-at ts))
            (egaf-set app :is-snapshot nil)
            (egaf-set app :loading nil)))
        (egaf-market-api-save-snapshot-async app)
        (dolist (al (plist-get data :newly_triggered_alerts))
          (let* ((nm (or (plist-get al :name) (plist-get al :symbol) ""))
                 (knd (plist-get al :kind))
                 (th (plist-get al :threshold))
                 (val (plist-get al :triggered_val))
                 (msg (format "⚡ 预警触发: %s %s %g (当前 %s)"
                              nm
                              (pcase knd
                                ("price_below" "跌破 ≤")
                                ("pct_above" "涨幅 ≥")
                                ("pct_below" "跌幅 ≤")
                                (_ "突破 ≥"))
                              (or th 0)
                              (if (numberp val) (format "%g" val) "—"))))
            (egaf-ui-notify app msg :variant 'warning :duration 5.0 :placement 'top-center)
            (when (and (eq system-type 'darwin)
                       (not (eq egfx-default-backend 'mock)))
              (ignore-errors
                (start-process
                 "egaf-market-os-alert" nil "osascript" "-e"
                 (format "display notification %S with title \"EGAF 行情预警\"" msg))))))
        (run-hook-with-args 'egaf-market-data-hook app)))))

(defun egaf-market-api-select-symbol (app symbol &optional period adj)
  "Switch active chart view on APP to SYMBOL with optional PERIOD and ADJ."
  (when (and (egaf-live-p app) (stringp symbol) (not (string-empty-p symbol)))
    (let ((layout (egaf-untracked (egaf-get app :chart-layout '1x1)))
          (gfocus (or (egaf-untracked (egaf-get app :grid-focus)) 0)))
      (if (and (null period) (null adj) (memq layout '(1x2 2x2)) (> gfocus 0))
          (let ((gsyms (copy-sequence (or (egaf-untracked (egaf-get app :grid-symbols))
                                          (list "sh601899" "sh000300" "hk00700" "yh_NVDA")))))
            (when (< gfocus (length gsyms))
              (setf (nth gfocus gsyms) symbol)
              (egaf-set app :grid-symbols gsyms)
              (egaf-market-api-load-grid-cell app gfocus symbol)))
        (let* ((client (egaf-untracked (egaf-get app :client)))
               (prev-sym (egaf-untracked (egaf-get app :selected-symbol)))
               (prev-per (egaf-untracked (egaf-get app :period)))
               (prev-adj (egaf-untracked (egaf-get app :adj)))
               (eff-period (or period prev-per "1D"))
               (eff-adj (or adj prev-adj "qfq"))
               (view-changed (not (and (equal symbol prev-sym)
                                       (equal eff-period prev-per)
                                       (equal eff-adj prev-adj))))
               (ckey (format "kline:%s:%s:%s" symbol eff-period eff-adj))
               (hit (egaf-market-api--cache-get client ckey))
               (fresh-hit-p (and hit (< (- (float-time) (car hit)) 4.0)))
               (gen (cl-incf (egaf-market-client-kline-gen client))))
          (egaf-batch
            (egaf-set app :last-interact-ts (float-time))
            (egaf-set app :selected-symbol symbol)
            (egaf-set app :period eff-period)
            (egaf-set app :adj eff-adj)
            (egaf-set app :ticket-symbol symbol)
            (when view-changed
              (egaf-set app :chart-offset 0)
              (egaf-set app :ruler-a nil)
              (egaf-set app :ruler-b nil))
            (when hit
              (egaf-set app :kline (cdr hit))
              (egaf-set app :kline-bars (plist-get (cdr hit) :bars))))
          (when hit
            (run-hook-with-args 'egaf-market-data-hook app))
          (when (and (not (equal eff-period prev-per))
                     (egaf-untracked (egaf-get app :overlay-symbol)))
            (egaf-market-api-load-overlay
             app (egaf-untracked (egaf-get app :overlay-symbol))))
          (when (memq layout '(1x2 2x2))
            (let ((gs (copy-sequence (or (egaf-untracked (egaf-get app :grid-symbols))
                                         '("sh601899" "hk00700" "yh_NVDA" "sh000300")))))
              (setf (nth 0 gs) symbol)
              (egaf-set app :grid-symbols gs))
            (egaf-market-api-load-grid-cell app 0 symbol eff-period))
          (when (eq layout 'mtf)
            (egaf-market-api-load-grid-cell app 0 symbol "1d")
            (egaf-market-api-load-grid-cell app 1 symbol "1D")
            (egaf-market-api-load-grid-cell app 2 symbol "1W"))
          (unless (and fresh-hit-p (not (egaf-market-client-mock-p client)))
            (if (and hit (egaf-market-client-mock-p client))
                (when (eq (egaf-untracked (egaf-get app :tab)) 'f9)
                  (egaf-market-api-load-f9 app (or (plist-get (cdr hit) :symbol) symbol)))
              (egaf-market-api-call
               client "kline"
               (list :symbol symbol :period eff-period :adj eff-adj :days 360)
               (lambda (ok data err)
                 (when (and (egaf-live-p app)
                            (= gen (egaf-market-client-kline-gen client)))
                   (if ok
                       (let ((rsym (or (plist-get data :symbol) symbol)))
                         (egaf-market-api--cache-put client ckey data)
                         (egaf-market-api--cache-put
                          client (format "kline:%s:%s:%s" rsym eff-period eff-adj) data)
                         (egaf-batch
                           (egaf-set app :kline data)
                           (egaf-set app :kline-bars (plist-get data :bars))
                           (egaf-set app :selected-symbol rsym)
                           (egaf-set app :ticket-symbol rsym)
                           (when-let* ((q (plist-get data :quote))
                                       (px (plist-get q :last)))
                             (when (string-empty-p (or (egaf-untracked (egaf-get app :ticket-price)) ""))
                               (egaf-set app :ticket-price (format "%g" px)))))
                         (run-hook-with-args 'egaf-market-data-hook app)
                         (when (eq (egaf-untracked (egaf-get app :tab)) 'f9)
                           (egaf-market-api-load-f9 app rsym)))
                     (unless (or hit
                                 (and (equal (plist-get (egaf-untracked (egaf-get app :kline)) :symbol)
                                             symbol)
                                      (plist-get (egaf-untracked (egaf-get app :kline)) :bars)))
                       (egaf-ui-notify app (format "行情暂未就绪: %s" err)
                                    :variant 'warning :placement 'top-center)))))))))))))

(defun egaf-market-api-load-f9 (app &optional symbol)
  "Fetch deep F9 company fundamentals, financials, and shareholders onto APP."
  (when (egaf-live-p app)
    (let* ((client (egaf-untracked (egaf-get app :client)))
           (sym (or symbol (egaf-untracked (egaf-get app :selected-symbol)) "sh603259"))
           (ckey (format "f9:%s" sym))
           (hit (egaf-market-api--cache-get client ckey))
           (gen (cl-incf (egaf-market-client-f9-gen client))))
      (egaf-batch
        (egaf-set app :last-interact-ts (float-time))
        (if hit
            (progn
              (egaf-set app :f9-data (cdr hit))
              (egaf-set app :f9-loading nil))
          (egaf-set app :f9-loading t)))
      (unless (and hit (< (- (float-time) (car hit)) 20.0))
        (egaf-market-api-call
         client "f9" (list :symbol sym)
         (lambda (ok data err)
           (when (and (egaf-live-p app)
                      (= gen (egaf-market-client-f9-gen client)))
             (egaf-batch
               (egaf-set app :f9-loading nil)
               (if ok
                   (progn
                     (egaf-market-api--cache-put client ckey data)
                     (egaf-set app :f9-data data))
                 (unless hit
                   (egaf-ui-notify app (format "F9 资料暂未就绪: %s" err)
                                :variant 'warning :placement 'top-center)))))))))))

(defun egaf-market-api-load-screener (app &optional overrides)
  "Fetch multi-factor Eastmoney screener / board constituents onto APP."
  (when (egaf-live-p app)
    (let* ((client (egaf-untracked (egaf-get app :client)))
           (preset (or (plist-get overrides :preset)
                       (egaf-untracked (egaf-get app :scr-preset)) "cn_inflow"))
           (bcode (if (plist-member overrides :board_code)
                      (plist-get overrides :board_code)
                    (egaf-untracked (egaf-get app :scr-board-code))))
           (bname (if (plist-member overrides :board_name)
                      (plist-get overrides :board_name)
                    (egaf-untracked (egaf-get app :scr-board-name))))
           (mcap (or (plist-get overrides :mcap)
                     (egaf-untracked (egaf-get app :scr-mcap)) "all"))
           (pe (or (plist-get overrides :pe)
                   (egaf-untracked (egaf-get app :scr-pe)) "all"))
           (chg (or (plist-get overrides :chg)
                    (egaf-untracked (egaf-get app :scr-chg)) "all"))
           (turn (or (plist-get overrides :turn)
                     (egaf-untracked (egaf-get app :scr-turn)) "all"))
           (ckey (format "scr:%s:%s:%s:%s:%s:%s:%s"
                         preset (or bcode "") (or bname "") mcap pe chg turn))
           (hit (egaf-market-api--cache-get client ckey))
           (gen (cl-incf (egaf-market-client-scr-gen client))))
      (egaf-batch
        (egaf-set app :last-interact-ts (float-time))
        (egaf-set app :scr-preset preset)
        (egaf-set app :scr-board-code bcode)
        (egaf-set app :scr-board-name bname)
        (egaf-set app :scr-mcap mcap)
        (egaf-set app :scr-pe pe)
        (egaf-set app :scr-chg chg)
        (egaf-set app :scr-turn turn)
        (if hit
            (progn
              (egaf-set app :scr-data (cdr hit))
              (egaf-set app :scr-loading nil))
          (egaf-set app :scr-loading t)))
      (ignore-errors (egaf-scroll-to app 'mkt-screener-scroll 0.0))
      (unless (and hit (< (- (float-time) (car hit)) 8.0))
        (egaf-market-api-call
         client "screener"
         (append (list :preset preset :mcap mcap :pe pe :chg chg :turn turn)
                 (when (and (stringp bcode) (not (string-empty-p bcode)))
                   (list :board_code bcode))
                 (when (and (stringp bname) (not (string-empty-p bname)))
                   (list :board_name bname)))
         (lambda (ok data err)
           (when (and (egaf-live-p app)
                      (= gen (egaf-market-client-scr-gen client)))
             (egaf-batch
               (egaf-set app :scr-loading nil)
               (if ok
                   (progn
                     (egaf-market-api--cache-put client ckey data)
                     (egaf-set app :scr-data data))
                 (unless hit
                   (egaf-ui-notify app (format "选股列表暂未就绪: %s" err)
                                :variant 'warning :placement 'top-center)))))))))))

(defun egaf-market-api-load-boards (app &optional kind)
  "Load Industry (`\"industry\"') or Concept (`\"concept\"') boards onto APP."
  (when (egaf-live-p app)
    (let* ((client (egaf-untracked (egaf-get app :client)))
           (eff-kind (or kind (egaf-untracked (egaf-get app :board-kind)) "industry"))
           (ckey (format "boards:%s" eff-kind))
           (hit (egaf-market-api--cache-get client ckey)))
      (egaf-batch
        (egaf-set app :last-interact-ts (float-time))
        (egaf-set app :board-kind eff-kind)
        (when hit
          (when-let* ((sec (plist-get (cdr hit) :sectors)))
            (egaf-set app :sectors sec))
          (when-let* ((br (plist-get (cdr hit) :breadth)))
            (egaf-set app :breadth br))))
      (unless (and hit (< (- (float-time) (car hit)) 12.0))
        (egaf-market-api-call
         client "boards" (list :kind eff-kind)
         (lambda (ok data _err)
           (when (and ok (egaf-live-p app))
             (egaf-market-api--cache-put client ckey data)
             (egaf-batch
               (when-let* ((sec (plist-get data :sectors)))
                 (egaf-set app :sectors sec))
               (when-let* ((br (plist-get data :breadth)))
                 (egaf-set app :breadth br))))))))))

(defun egaf-market-api-load-options (app &optional underlying expiry)
  "Fetch T-quote option chain for UNDERLYING and EXPIRY onto APP."
  (when (egaf-live-p app)
    (let* ((client (egaf-untracked (egaf-get app :client)))
           (u (or underlying (egaf-untracked (egaf-get app :opt-underlying)) "510050"))
           (exp (if underlying expiry (or expiry (egaf-untracked (egaf-get app :opt-expiry)))))
           (ckey (format "opt:%s:%s" u (or exp "")))
           (hit (egaf-market-api--cache-get client ckey))
           (gen (cl-incf (egaf-market-client-opt-gen client))))
      (egaf-batch
        (egaf-set app :last-interact-ts (float-time))
        (egaf-set app :opt-underlying u)
        (if hit
            (let* ((d (cdr hit))
                   (rows (plist-get d :rows))
                   (atm (plist-get d :atm_strike)))
              (egaf-set app :opt-chain d)
              (egaf-set app :opt-expiry (plist-get d :expiry))
              (egaf-set app :opt-selected-strike (or atm (plist-get (car rows) :strike)))
              (egaf-set app :opt-loading nil))
          (egaf-set app :opt-loading t)))
      (unless (and hit (< (- (float-time) (car hit)) 8.0))
        (egaf-market-api-call
         client "options_chain" (delq nil (list :underlying u (and exp :expiry) exp))
         (lambda (ok data err)
           (when (and (egaf-live-p app)
                      (= gen (egaf-market-client-opt-gen client)))
             (if ok
                 (let* ((rows (plist-get data :rows))
                        (atm (plist-get data :atm_strike)))
                   (egaf-market-api--cache-put client ckey data)
                   (egaf-batch
                     (egaf-set app :opt-chain data)
                     (egaf-set app :opt-expiry (plist-get data :expiry))
                     (egaf-set app :opt-selected-strike (or atm (plist-get (car rows) :strike)))
                     (egaf-set app :opt-loading nil))
                   (when (eq (egaf-untracked (egaf-get app :opt-dock-sub)) 'kline)
                     (egaf-market-api-load-option-kline app)))
               (egaf-set app :opt-loading nil)
               (unless hit
                 (egaf-ui-notify app (format "期权链暂未就绪: %s" err)
                              :variant 'warning :placement 'top-center))))))))))

(defun egaf-market-api-load-option-kline (app &optional row side)
  "Fetch daily K-line bars for selected option contract ROW and SIDE."
  (when (egaf-live-p app)
    (let* ((client (egaf-untracked (egaf-get app :client)))
           (chain (egaf-untracked (egaf-get app :opt-chain)))
           (rows (plist-get chain :rows))
           (sel-k (egaf-untracked (egaf-get app :opt-selected-strike)))
           (eff-side (or side (egaf-untracked (egaf-get app :opt-selected-side)) 'call))
           (p-side (if (eq eff-side 'put) "P" "C"))
           (r (or row
                  (cl-find sel-k rows :key (lambda (x) (plist-get x :strike))
                           :test (lambda (a b) (and (numberp a) (numberp b) (< (abs (- a b)) 1e-5))))
                  (cl-find-if (lambda (x) (plist-get x :is_atm)) rows)
                  (car rows))))
      (when r
        (let* ((code (plist-get r (if (eq eff-side 'put) :P_code :C_code)))
               (iv (plist-get r (if (eq eff-side 'put) :P_iv :C_iv)))
               (u (or (plist-get chain :underlying) (egaf-untracked (egaf-get app :opt-underlying)) "510050"))
               (exp (or (plist-get chain :expiry) ""))
               (k (plist-get r :strike))
               (gen (cl-incf (egaf-market-client-opt-kl-gen client))))
          (egaf-market-api-call
           client "option_kline"
           (list :code (or code "") :underlying u :side p-side
                 :strike k :expiry exp :iv (or iv 22.0)
                 :days_left (or (plist-get chain :days_left) 30))
           (lambda (ok data _err)
             (when (and ok (egaf-live-p app)
                        (= gen (egaf-market-client-opt-kl-gen client)))
               (egaf-set app :opt-contract-kline data)))))))))

(defun egaf-market-api-load-radar (app)
  "Fetch live intraday stock anomaly radar stream onto APP."
  (when (egaf-live-p app)
    (let ((client (egaf-untracked (egaf-get app :client)))
          (sym (egaf-untracked (egaf-get app :selected-symbol))))
      (egaf-market-api-call
       client "market_radar" (list :symbol (or sym ""))
       (lambda (ok data _err)
         (when (and ok (egaf-live-p app))
           (egaf-set app :radar-items (plist-get data :items))))))))

(defun egaf-market-api-refresh-benchmarks (app &optional symbols)
  "Immediately refresh top ticker bar benchmarks for SYMBOLS on APP."
  (when (egaf-live-p app)
    (let* ((client (egaf-untracked (egaf-get app :client)))
           (syms (or symbols
                     (egaf-untracked (egaf-get app :benchmark-symbols))
                     egaf-market-api-default-benchmarks)))
      (egaf-market-api-call
       client "quotes" (list :symbols (vconcat syms))
       (lambda (ok data _err)
         (when (and ok (egaf-live-p app))
           (when-let* ((items (plist-get data :items)))
             (egaf-set app :benchmarks items))))))))

(defun egaf-market-api-extend-kline-history (app)
  "Lazily fetch +450 older historical K-line bars when panning near left edge."
  (when (egaf-live-p app)
    (let* ((client (egaf-untracked (egaf-get app :client)))
           (kl (egaf-untracked (egaf-get app :kline)))
           (bars (plist-get kl :bars))
           (cur-len (length bars))
           (sym (or (plist-get kl :symbol) (egaf-untracked (egaf-get app :selected-symbol))))
           (per (or (plist-get kl :period) (egaf-untracked (egaf-get app :period)) "1D"))
           (adj (or (plist-get kl :adj) (egaf-untracked (egaf-get app :adj)) "qfq"))
           (req-key (format "%s:%s:%s:%d" sym per adj cur-len)))
      (when (and client sym
                 (not (member per '("1d" "5d")))
                 (not (plist-get kl :exhausted))
                 (< cur-len 1850)
                 (not (equal (egaf-market-client-ext-in-flight client) req-key)))
        (setf (egaf-market-client-ext-in-flight client) req-key)
        (let ((next-days (min 1950 (+ (max 360 cur-len) 480))))
          (egaf-market-api-call
           client "kline"
           (list :symbol sym :period per :adj adj :days next-days)
           (lambda (ok data _err)
             (when (egaf-market-client-p client)
               (setf (egaf-market-client-ext-in-flight client) nil))
             (when (and ok (egaf-live-p app))
               (let ((new-bars (plist-get data :bars)))
                 (when (and (> (length new-bars) cur-len)
                            (equal (egaf-untracked (egaf-get app :selected-symbol))
                                   (plist-get data :symbol))
                            (equal (egaf-untracked (egaf-get app :period)) per))
                   (egaf-market-api--cache-put
                    client (format "kline:%s:%s:%s" sym per adj) data)
                   ;; Update `:bars' in-place on `:kline' without dirtying root
                   ;; watchlist/F5/toolbar, and notify ONLY `egaf-market-kline-chart'
                   ;; via `:kline-bars'!
                   (let ((cur-kl (egaf-untracked (egaf-get app :kline))))
                     (if (consp cur-kl)
                         (progn
                           (plist-put cur-kl :bars new-bars)
                           (when (plist-get data :exhausted)
                             (plist-put cur-kl :exhausted t)))
                       (egaf-set app :kline data)))
                   (egaf-set app :kline-bars new-bars)))))))))))

(defun egaf-market-api-load-overlay (app &optional overlay-sym)
  "Load or clear normalized comparison overlay K-lines for OVERLAY-SYM on APP."
  (when (egaf-live-p app)
    (if (or (null overlay-sym) (string-empty-p overlay-sym))
        (egaf-batch
          (egaf-set app :overlay-symbol nil)
          (egaf-set app :overlay-kline nil))
      (let* ((client (egaf-untracked (egaf-get app :client)))
             (per (or (egaf-untracked (egaf-get app :period)) "1D"))
             (gen (cl-incf (egaf-market-client-ovl-gen client))))
        (egaf-set app :overlay-symbol overlay-sym)
        (egaf-market-api-call
         client "kline"
         (list :symbol overlay-sym :period per :adj "qfq" :days 750 :include_f5 :false)
         (lambda (ok data _err)
           (when (and ok (egaf-live-p app)
                      (= gen (egaf-market-client-ovl-gen client)))
             (egaf-set app :overlay-kline data))))))))

(defun egaf-market-api-load-grid-cell (app slot symbol &optional period)
  "Fetch K-line data into multi-chart cell SLOT (`0..3') for SYMBOL and PERIOD."
  (when (and (egaf-live-p app) (stringp symbol) (not (string-empty-p symbol)))
    (let* ((client (egaf-untracked (egaf-get app :client)))
           (eff-per (or period (egaf-untracked (egaf-get app :period)) "1D"))
           (adj (or (egaf-untracked (egaf-get app :adj)) "qfq"))
           (ckey (format "kline:%s:%s:%s" symbol eff-per adj))
           (hit (egaf-market-api--cache-get client ckey))
           (put-cell
            (lambda (kl-data)
              (let ((cur (copy-sequence (or (egaf-untracked (egaf-get app :grid-klines))
                                            (list nil nil nil nil)))))
                (when (< slot (length cur))
                  (setf (nth slot cur) kl-data)
                  (egaf-set app :grid-klines cur))))))
      (when hit
        (funcall put-cell (cdr hit)))
      (unless (and hit (< (- (float-time) (car hit)) 8.0))
        (egaf-market-api-call
         client "kline"
         (list :symbol symbol :period eff-per :adj adj :days 240 :include_f5 :false)
         (lambda (ok data _err)
           (when (and ok (egaf-live-p app))
             (egaf-market-api--cache-put client ckey data)
             (funcall put-cell data))))))))

(defun egaf-market-api-load-review (app &optional kind)
  "Fetch `复盘/快讯' workspace data for KIND (`\"telegraph\"', `\"limitup\"', `\"lhb\"')."
  (when (egaf-live-p app)
    (let* ((client (egaf-untracked (egaf-get app :client)))
           (eff-k (or kind
                      (symbol-name (or (egaf-untracked (egaf-get app :review-sub)) 'telegraph))))
           (ckey (format "review:%s" eff-k))
           (hit (egaf-market-api--cache-get client ckey))
           (gen (cl-incf (egaf-market-client-rev-gen client))))
      (egaf-batch
        (egaf-set app :last-interact-ts (float-time))
        (if hit
            (progn
              (egaf-set app :review-data (cdr hit))
              (egaf-set app :review-loading nil))
          (egaf-set app :review-loading t)))
      (unless (and hit (< (- (float-time) (car hit)) 10.0))
        (egaf-market-api-call
         client "review" (list :kind eff-k)
         (lambda (ok data err)
           (when (and (egaf-live-p app)
                      (= gen (egaf-market-client-rev-gen client)))
             (egaf-batch
               (egaf-set app :review-loading nil)
               (if ok
                   (progn
                     (egaf-market-api--cache-put client ckey data)
                     (egaf-set app :review-data data))
                 (unless hit
                   (egaf-ui-notify app (format "复盘快讯暂未就绪: %s" err)
                                :variant 'warning :placement 'top-center)))))))))))

(defun egaf-market-api-open-announcement (app ann)
  "Fetch announcement body for ANN plist and open centered GPU modal on APP."
  (let* ((client (and (egaf-live-p app) (egaf-untracked (egaf-get app :client))))
         (acode (or (plist-get ann :code) ""))
         (atitle (or (plist-get ann :title) "公司公告"))
         (adate (or (plist-get ann :date) ""))
         (acol (or (plist-get ann :column) "公告"))
         (aurl (or (plist-get ann :url) ""))
         (show-doc
          (lambda (body pdf-url)
            (when (egaf-live-p app)
              (let ((best-url (if (and (stringp pdf-url) (not (string-empty-p pdf-url)))
                                  pdf-url
                                aurl)))
                (egaf-market-ui-open-announcement-modal
                 app atitle adate acol best-url body))))))
    (if (or (null client) (string-empty-p acode))
        (funcall show-doc "" "")
      (unless (egaf-market-client-mock-p client)
        (egaf-ui-notify app "正在拉取公告全文…" :variant 'info :duration 1.2 :placement 'top-center))
      (egaf-market-api-call
       client "ann_detail" (list :art_code acode)
       (lambda (ok data _err)
         (if ok
             (funcall show-doc (plist-get data :content) (plist-get data :pdf_url))
           (funcall show-doc "" "")))))))

(defun egaf-market-api-group-save (app name &optional id symbol)
  "Create or rename custom watchlist group NAME (optional ID, initial SYMBOL)."
  (when (and (egaf-live-p app) (stringp name) (not (string-empty-p (string-trim name))))
    (let ((client (egaf-untracked (egaf-get app :client))))
      (egaf-market-api-call
       client "watchlist_group_save"
       (append (list :name (string-trim name))
               (when id (list :id id))
               (when symbol (list :symbol symbol)))
       (lambda (ok data _err)
         (when (and ok (egaf-live-p app))
           (let ((grps (plist-get data :groups)))
             (egaf-set app :watchlist-groups grps)
             (when-let* ((last-g (car (last grps))))
               (unless id
                 (egaf-set app :watch-filter (plist-get last-g :id))))
             (egaf-ui-notify app (format "已保存自选分组: %s" (string-trim name))
                          :variant 'success :placement 'top-center))))))))

(defun egaf-market-api-group-delete (app id)
  "Delete custom watchlist group ID on APP."
  (when (and (egaf-live-p app) (stringp id))
    (let ((client (egaf-untracked (egaf-get app :client))))
      (egaf-market-api-call
       client "watchlist_group_delete" (list :id id)
       (lambda (ok data _err)
         (when (and ok (egaf-live-p app))
           (egaf-batch
             (egaf-set app :watchlist-groups (plist-get data :groups))
             (when (equal (egaf-untracked (egaf-get app :watch-filter)) id)
               (egaf-set app :watch-filter 'all)))
           (egaf-ui-notify app "已删除自选分组" :variant 'info :placement 'top-center)))))))

(defun egaf-market-api-group-toggle-sym (app group-id symbol)
  "Toggle membership of SYMBOL in custom watchlist GROUP-ID on APP."
  (when (and (egaf-live-p app) group-id symbol)
    (let ((client (egaf-untracked (egaf-get app :client))))
      (egaf-market-api-call
       client "watchlist_group_toggle_sym"
       (list :group_id group-id :symbol symbol)
       (lambda (ok data _err)
         (when (and ok (egaf-live-p app))
           (egaf-set app :watchlist-groups (plist-get data :groups))
           (egaf-ui-notify app (if (plist-get data :added) "已移入自选分组" "已从该分组移除")
                        :variant 'info :placement 'top-center)))))))

(defun egaf-market-api-watchlist-pin-top (app symbol)
  "Pin SYMBOL to the top of APP's watchlist."
  (when (and (egaf-live-p app) symbol)
    (let ((client (egaf-untracked (egaf-get app :client))))
      (egaf-market-api-call
       client "watchlist_pin_top" (list :symbol symbol)
       (lambda (ok data _err)
         (when (and ok (egaf-live-p app))
           (when-let* ((wl (plist-get data :watchlist)))
             (egaf-set app :watchlist wl))
           (egaf-ui-notify app "已置顶至自选首位" :variant 'info :placement 'top-center)))))))

(defun egaf-market-api-alert-add (app symbol kind threshold &optional name note on-done)
  "Create live price or %chg alert on APP and persist to `alerts.json'."
  (when (and (egaf-live-p app) symbol (numberp threshold))
    (let ((client (egaf-untracked (egaf-get app :client))))
      (egaf-market-api-call
       client "alert_add"
       (list :symbol symbol :kind kind :threshold threshold
             :name (or name "") :note (or note ""))
       (lambda (ok data err)
         (when (egaf-live-p app)
           (if ok
               (let ((als (plist-get data :alerts)))
                 (egaf-set app :alerts als)
                 (when (functionp on-done) (funcall on-done als))
                 (egaf-ui-notify app (format "⚡ 已添加预警: %s %s %g"
                                          (or name symbol)
                                          (if (string-suffix-p "below" kind) "≤" "≥")
                                          threshold)
                              :variant 'success :placement 'top-center))
             (egaf-ui-notify app (format "添加预警失败: %s" err)
                          :variant 'warning :placement 'top-center))))))))

(defun egaf-market-api-alert-toggle (app id &optional on-done)
  "Enable or pause alert ID on APP."
  (when (and (egaf-live-p app) id)
    (egaf-market-api-call
     (egaf-untracked (egaf-get app :client))
     "alert_toggle" (list :id id)
     (lambda (ok data _err)
       (when (and ok (egaf-live-p app))
         (let ((als (plist-get data :alerts)))
           (egaf-set app :alerts als)
           (when (functionp on-done) (funcall on-done als))))))))

(defun egaf-market-api-alert-delete (app id &optional on-done)
  "Delete alert ID on APP."
  (when (and (egaf-live-p app) id)
    (egaf-market-api-call
     (egaf-untracked (egaf-get app :client))
     "alert_delete" (list :id id)
     (lambda (ok data _err)
       (when (and ok (egaf-live-p app))
         (let ((als (plist-get data :alerts)))
           (egaf-set app :alerts als)
           (when (functionp on-done) (funcall on-done als))))))))

(defun egaf-market-api-alerts-clear-triggered (app &optional on-done)
  "Remove all already-triggered alerts on APP."
  (when (egaf-live-p app)
    (egaf-market-api-call
     (egaf-untracked (egaf-get app :client))
     "alerts_clear_triggered" nil
     (lambda (ok data _err)
       (when (and ok (egaf-live-p app))
         (let ((als (plist-get data :alerts)))
           (egaf-set app :alerts als)
           (when (functionp on-done) (funcall on-done als))))))))

(defun egaf-market-api-drawing-add (app symbol price &optional label)
  "Persist horizontal line at PRICE with optional LABEL on SYMBOL in APP."
  (when (and (egaf-live-p app) symbol (numberp price) (> price 0))
    (egaf-market-api-call
     (egaf-untracked (egaf-get app :client))
     "drawing_add" (list :symbol symbol :kind "hline" :price price :label (or label "画线"))
     (lambda (ok data _err)
       (when (and ok (egaf-live-p app))
         (let* ((kl (copy-sequence (egaf-untracked (egaf-get app :kline)))))
           (when (equal (plist-get kl :symbol) (plist-get data :symbol))
             (egaf-set app :kline (plist-put kl :drawings (plist-get data :drawings))))
           (egaf-ui-notify app (format "已在 %s 标注水平线" (format "%.2f" price))
                        :variant 'info :placement 'top-center)))))))

(defun egaf-market-api-drawing-add-2pt (app symbol kind date-a price-a date-b price-b &optional label)
  "Persist 2-point KIND drawing (DATE-A, PRICE-A, DATE-B, PRICE-B, LABEL) on APP.
SYMBOL identifies the target security."
  (when (and (egaf-live-p app) symbol (numberp price-a) (numberp price-b))
    (egaf-market-api-call
     (egaf-untracked (egaf-get app :client))
     "drawing_add"
     (list :symbol symbol :kind kind
           :date_a (or date-a "") :price_a price-a
           :date_b (or date-b "") :price_b price-b
           :ray t :label (or label (if (equal kind "fib") "黄金分割" "趋势线")))
     (lambda (ok data _err)
       (when (and ok (egaf-live-p app))
         (let ((kl (copy-sequence (egaf-untracked (egaf-get app :kline)))))
           (when (equal (plist-get kl :symbol) (plist-get data :symbol))
             (egaf-set app :kline (plist-put kl :drawings (plist-get data :drawings))))
           (egaf-ui-notify app (if (equal kind "fib") "已绘制黄金分割回撤位" "已绘制两点趋势射线")
                        :variant 'info :placement 'top-center)))))))

(defun egaf-market-api-drawing-undo (app symbol)
  "Remove the most recently added drawing on SYMBOL in APP."
  (when (and (egaf-live-p app) symbol)
    (egaf-market-api-call
     (egaf-untracked (egaf-get app :client))
     "drawing_undo" (list :symbol symbol)
     (lambda (ok data _err)
       (when (and ok (egaf-live-p app))
         (let ((kl (copy-sequence (egaf-untracked (egaf-get app :kline)))))
           (when (equal (plist-get kl :symbol) (plist-get data :symbol))
             (egaf-set app :kline (plist-put kl :drawings (plist-get data :drawings)))))
         (egaf-ui-notify app "已撤销上一条画线" :variant 'info :placement 'top-center))))))

(defun egaf-market-api-drawing-clear (app symbol)
  "Clear all user-drawn lines on SYMBOL in APP."
  (when (and (egaf-live-p app) symbol)
    (egaf-market-api-call
     (egaf-untracked (egaf-get app :client))
     "drawing_clear" (list :symbol symbol)
     (lambda (ok data _err)
       (when (and ok (egaf-live-p app))
         (let* ((kl (copy-sequence (egaf-untracked (egaf-get app :kline)))))
           (when (equal (plist-get kl :symbol) (plist-get data :symbol))
             (egaf-set app :kline (plist-put kl :drawings nil))))
         (egaf-ui-notify app "已清除当前标的画线" :variant 'info :placement 'top-center))))))

(defun egaf-market-api--sync-kline-note-dates (app symbol note-dates)
  "Update `:note_dates' to NOTE-DATES on APP when active K-line matches SYMBOL."
  (when (egaf-live-p app)
    (let ((kl (copy-sequence (egaf-untracked (egaf-get app :kline)))))
      (when (equal (plist-get kl :symbol) symbol)
        (egaf-set app :kline (plist-put kl :note_dates note-dates))))))

(defun egaf-market-api-notes-load (app symbol callback)
  "Fetch persisted in-GUI research notes for SYMBOL on APP and call CALLBACK."
  (when (and (egaf-live-p app) symbol)
    (egaf-market-api-call
     (egaf-untracked (egaf-get app :client))
     "notes_list" (list :symbol symbol)
     (lambda (ok data _err)
       (when (and ok (egaf-live-p app))
         (egaf-market-api--sync-kline-note-dates
          app (plist-get data :symbol) (plist-get data :note_dates))
         (when (functionp callback)
           (funcall callback (plist-get data :items))))))))

(defun egaf-market-api-note-save (app symbol date tag text &optional price change-pct callback)
  "Save in-GUI research note TEXT (DATE, TAG) for SYMBOL on APP.
Optional PRICE, CHANGE-PCT, and CALLBACK update timeline state."
  (when (and (egaf-live-p app) symbol)
    (egaf-market-api-call
     (egaf-untracked (egaf-get app :client))
     "note_save"
     (list :symbol symbol :date (or date "") :tag (or tag "盘面备忘")
           :text text :price price :change_pct change-pct)
     (lambda (ok data err)
       (when (egaf-live-p app)
         (if ok
             (progn
               (egaf-market-api--sync-kline-note-dates
                app (plist-get data :symbol) (plist-get data :note_dates))
               (when (functionp callback)
                 (funcall callback (plist-get data :items)))
               (egaf-ui-notify app "已保存盘面备忘并同步至 K 线锚点"
                            :variant 'success :placement 'top-center))
           (egaf-ui-notify app (format "保存失败: %s" err)
                        :variant 'warning :placement 'top-center)))))))

(defun egaf-market-api-note-delete (app symbol id &optional callback)
  "Delete in-GUI research note ID for SYMBOL on APP and call CALLBACK."
  (when (and (egaf-live-p app) symbol id)
    (egaf-market-api-call
     (egaf-untracked (egaf-get app :client))
     "note_delete" (list :symbol symbol :id id)
     (lambda (ok data _err)
       (when (and ok (egaf-live-p app))
         (egaf-market-api--sync-kline-note-dates
          app (plist-get data :symbol) (plist-get data :note_dates))
         (when (functionp callback)
           (funcall callback (plist-get data :items))))))))

(defun egaf-market-api-load-pk (app &optional symbols days)
  "Fetch 2-to-4 stock comparison for SYMBOLS and DAYS onto APP."
  (when (egaf-live-p app)
    (let* ((client (egaf-untracked (egaf-get app :client)))
           (eff-syms (or symbols
                         (egaf-untracked (egaf-get app :pk-symbols))
                         (list (or (egaf-untracked (egaf-get app :selected-symbol)) "sh601899")
                               "sh600547" "sh600489")))
           (eff-days (or days (egaf-untracked (egaf-get app :pk-days)) 250))
           (gen (cl-incf (egaf-market-client-pk-gen client))))
      (egaf-batch
        (egaf-set app :pk-symbols eff-syms)
        (egaf-set app :pk-days eff-days)
        (egaf-set app :pk-loading t))
      (egaf-market-api-call
       client "multi_pk" (list :symbols (vconcat eff-syms) :days eff-days)
       (lambda (ok data err)
         (when (and (egaf-live-p app) (= gen (egaf-market-client-pk-gen client)))
           (egaf-batch
             (egaf-set app :pk-loading nil)
             (if ok
                 (progn
                   (when-let* ((rs (plist-get data :symbols)))
                     (egaf-set app :pk-symbols rs))
                   (egaf-set app :pk-data data))
               (egaf-ui-notify app (format "多股对比暂未就绪: %s" err)
                            :variant 'warning :placement 'top-center)))))))))

(defun egaf-market-api-real-holding-upsert (app symbol qty cost &optional note on-done)
  "Upsert real broker holding SYMBOL (QTY, COST, NOTE) on APP, then call ON-DONE."
  (when (and (egaf-live-p app) symbol)
    (egaf-market-api-call
     (egaf-untracked (egaf-get app :client))
     "real_holding_upsert"
     (list :symbol symbol :qty qty :cost cost :note (or note ""))
     (lambda (ok data err)
       (when (egaf-live-p app)
         (if ok
             (progn
               (egaf-set app :real-holdings data)
               (when (functionp on-done) (funcall on-done data))
               (egaf-ui-notify app "实盘持仓账本已更新"
                            :variant 'success :placement 'top-center))
           (egaf-ui-notify app (format "录入持仓失败: %s" err)
                        :variant 'warning :placement 'top-center)))))))

(defun egaf-market-api-real-holding-delete (app symbol &optional on-done)
  "Remove real broker holding SYMBOL on APP, then call ON-DONE."
  (when (and (egaf-live-p app) symbol)
    (egaf-market-api-call
     (egaf-untracked (egaf-get app :client))
     "real_holding_delete" (list :symbol symbol)
     (lambda (ok data _err)
       (when (and ok (egaf-live-p app))
         (egaf-set app :real-holdings data)
         (when (functionp on-done) (funcall on-done data))
         (egaf-ui-notify app "已从实盘记账本移除" :variant 'info :placement 'top-center))))))

(defun egaf-market-api-real-holdings-set (app items)
  "Batch replace real holdings list with ITEMS on APP."
  (when (egaf-live-p app)
    (egaf-market-api-call
     (egaf-untracked (egaf-get app :client))
     "real_holdings_set" (list :items (vconcat items))
     (lambda (ok data err)
       (when (egaf-live-p app)
         (if ok
             (progn
               (egaf-set app :real-holdings data)
               (egaf-ui-notify app (format "实盘持仓账本已同步 (%d 只标的)"
                                        (or (plist-get data :count) 0))
                            :variant 'success :placement 'top-center))
           (egaf-ui-notify app (format "同步失败: %s" err)
                        :variant 'danger :placement 'top-center)))))))

(defun egaf-market-api-health-check (app callback)
  "Probe upstream data-source latency on APP and pass report plist to CALLBACK."
  (when (egaf-live-p app)
    (egaf-market-api-call
     (egaf-untracked (egaf-get app :client))
     "health_check" nil
     (lambda (ok data err)
       (when (functionp callback)
         (funcall callback ok data err))))))

(provide 'egaf-market-api)
;;; egaf-market-api.el ends here
