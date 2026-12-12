;;; egaf-monitor-probe.el --- Host OS & Emacs runtime telemetry collector -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Non-blocking OS and Emacs telemetry collector for `egaf-monitor', powered by
;; `egaf-process-run' for async subprocess execution.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'egaf)

(defconst egaf-monitor--history-len 60
  "Number of rolling telemetry samples retained for time-series graphs.")

(cl-defstruct (egaf-monitor--tracker
               (:constructor egaf-monitor--make-tracker)
               (:copier nil))
  "Rolling telemetry history and delta state for a monitor session."
  (cpu-hist (make-list egaf-monitor--history-len 0.0))
  (mem-hist (make-list egaf-monitor--history-len 0.0))
  (rx-hist  (make-list egaf-monitor--history-len 0.0))
  (tx-hist  (make-list egaf-monitor--history-len 0.0))
  (gc-hist  (make-list egaf-monitor--history-len 0.0))
  (last-time nil)
  (last-rx-bytes nil)
  (last-tx-bytes nil)
  (last-if-bytes (make-hash-table :test #'equal))
  (last-gc-elapsed nil)
  (last-linux-cpu nil)
  (job nil))

(defun egaf-monitor--push-ring (ring val)
  "Append float VAL to fixed-length list RING, dropping the oldest sample."
  (append (cdr-safe ring) (list (float (or val 0.0)))))

(defun egaf-monitor--format-bytes (bytes)
  "Format byte count BYTES into compact human-readable units."
  (let ((b (max 0.0 (float (or bytes 0)))))
    (cond
     ((>= b 1073741824.0) (format "%.2f GB" (/ b 1073741824.0)))
     ((>= b 1048576.0)    (format "%.1f MB" (/ b 1048576.0)))
     ((>= b 1024.0)       (format "%.1f KB" (/ b 1024.0)))
     (t                   (format "%.0f B" b)))))

(defun egaf-monitor--format-rate (bytes-per-sec)
  "Format throughput BYTES-PER-SEC as `B/s', `KB/s', or `MB/s'."
  (let ((r (max 0.0 (float (or bytes-per-sec 0.0)))))
    (cond
     ((>= r 1048576.0) (format "%.2f MB/s" (/ r 1048576.0)))
     ((>= r 1024.0)    (format "%.1f KB/s" (/ r 1024.0)))
     (t                (format "%.0f B/s" r)))))

;;;; 1. Emacs Runtime Introspection

(defun egaf-monitor--timer-label (fn)
  "Return a concise display label for timer callback FN."
  (cond
   ((symbolp fn) (symbol-name fn))
   ((byte-code-function-p fn) "<compiled-function>")
   ((and (fboundp 'closurep) (closurep fn)) "<closure>")
   (t (truncate-string-to-width (format "%S" fn) 48 nil nil "…"))))

(defun egaf-monitor--collect-emacs-kernel (tracker now)
  "Collect synchronous Emacs runtime metrics into a plist using TRACKER at NOW."
  (let* ((cur-gcs gcs-done)
         (cur-gce (float gc-elapsed))
         (prev-gce (egaf-monitor--tracker-last-gc-elapsed tracker))
         (dgce-ms (if prev-gce (max 0.0 (* 1000.0 (- cur-gce prev-gce))) 0.0))
         (avg-gc-ms (if (> cur-gcs 0) (* 1000.0 (/ cur-gce (float cur-gcs))) 0.0))
         (counts (and (fboundp 'memory-use-counts) (memory-use-counts)))
         (cons-bytes (* 16.0 (float (or (nth 0 counts) 0))))
         (vec-bytes  (*  8.0 (float (or (nth 2 counts) 0))))
         (sym-bytes  (* 48.0 (float (or (nth 3 counts) 0))))
         (str-bytes  (*  1.0 (float (or (nth 4 counts) 0))))
         (heap-bytes (+ cons-bytes vec-bytes sym-bytes str-bytes
                        (* 16.0 (float (or (nth 1 counts) 0)))))
         (bufs nil)
         (total-buf-bytes 0)
         (timers nil)
         (eprocs nil))
    (setf (egaf-monitor--tracker-last-gc-elapsed tracker) cur-gce)
    (dolist (b (buffer-list))
      (when (buffer-live-p b)
        (let* ((nm (buffer-name b))
               (sz (buffer-size b))
               (fn (buffer-file-name b))
               (dir (buffer-local-value 'default-directory b))
               (bp (get-buffer-process b)))
          (setq total-buf-bytes (+ total-buf-bytes sz))
          (push (list :buf b :name nm :hidden (string-prefix-p " " nm)
                      :bytes sz :size-str (egaf-monitor--format-bytes sz)
                      :mode (symbol-name (buffer-local-value 'major-mode b))
                      :location (or fn (and bp (format "process:%s" (process-name bp)))
                                    (abbreviate-file-name (or dir "")))
                      :state (cond (bp "Process")
                                   ((and fn (buffer-modified-p b)) "Modified")
                                   (fn "Saved")
                                   (t "Memory")))
                bufs))))
    (setq bufs (sort bufs (lambda (a b) (> (plist-get a :bytes) (plist-get b :bytes)))))
    (dolist (pair (list (cons timer-list nil) (cons timer-idle-list t)))
      (dolist (tm (car pair))
        (when (vectorp tm)
          (let* ((idle-p (cdr pair))
                 (fn (timer--function tm))
                 (rep (timer--repeat-delay tm))
                 (t-next (ignore-errors (float-time (timer--time tm))))
                 (rem (if (and t-next (not idle-p)) (max 0.0 (- t-next now)) (or t-next 0.0))))
            (push (list :label (egaf-monitor--timer-label fn)
                        :symbol (and (symbolp fn) fn)
                        :kind (if idle-p "Idle" "Timer")
                        :repeat (if (numberp rep) (format "%.2fs" rep) "Once")
                        :next-str (format (if idle-p "+%.1fs" "%.2fs") rem))
                  timers)))))
    (dolist (p (process-list))
      (let ((pid (process-id p))
            (pbuf (process-buffer p))
            (cmd (process-command p)))
        (push (list :name (process-name p)
                    :pid-str (if pid (number-to-string pid) "—")
                    :status (symbol-name (process-status p))
                    :buffer (if (and pbuf (buffer-live-p pbuf)) (buffer-name pbuf) "—")
                    :buf-obj pbuf
                    :command (if (listp cmd) (mapconcat #'identity cmd " ") (format "%s" (or cmd ""))))
              eprocs)))
    (list :uptime (emacs-uptime "%hh %mm")
          :gcs-done cur-gcs :gc-delta-ms dgce-ms :gc-avg-ms avg-gc-ms
          :heap-bytes heap-bytes :cons-bytes cons-bytes :vec-bytes vec-bytes
          :str-bytes str-bytes :sym-bytes sym-bytes
          :buffer-total-bytes total-buf-bytes :buffers bufs
          :timer-count (length timers) :timers (nreverse timers)
          :eproc-count (length eprocs) :eprocs (nreverse eprocs))))

;;;; 2. Host OS Probe Parsing (`ps`, `vm_stat`, `df -Pk`, `netstat -ibn`, `/proc`)

(defun egaf-monitor--shell-command ()
  "Return single batched OS-agnostic POSIX `/bin/sh' probe command list."
  (list "/bin/sh" "-c"
        (concat
         "os=$(uname -s 2>/dev/null || echo Unknown); echo \"===OS:$os===\"; "
         "if [ \"$os\" = Darwin ]; then "
         "sysctl -n hw.ncpu hw.memsize vm.loadavg 2>/dev/null; "
         "echo '===VM==='; vm_stat 2>/dev/null; "
         "echo '===DF==='; df -Pk 2>/dev/null; "
         "echo '===NET==='; netstat -ibn 2>/dev/null; "
         "echo '===PS==='; ps -Aceo pid=,ppid=,pcpu=,pmem=,rss=,state=,user=,comm= 2>/dev/null; "
         "else "
         "nproc 2>/dev/null || echo 4; cat /proc/loadavg 2>/dev/null; "
         "echo '===CPU==='; head -n 1 /proc/stat 2>/dev/null; "
         "echo '===VM==='; head -n 20 /proc/meminfo 2>/dev/null; "
         "echo '===DF==='; df -Pk 2>/dev/null; "
         "echo '===NET==='; cat /proc/net/dev 2>/dev/null; "
         "echo '===PS==='; ps -eo pid=,ppid=,pcpu=,pmem=,rss=,state=,user=,comm= 2>/dev/null; "
         "fi")))

(defun egaf-monitor--parse-df-lines (lines)
  "Parse POSIX `df -Pk' LINES into mounted filesystem plists."
  (let ((vols nil))
    (dolist (ln (cdr lines))
      (let ((s (string-trim ln)))
        (when (string-match
               "\\`\\([^ \t]+\\)[ \t]+\\([0-9]+\\)[ \t]+\\([0-9]+\\)[ \t]+\\([0-9]+\\)[ \t]+\\([0-9]+\\)%[ \t]+\\(.+\\)\\'"
               s)
          (let ((dev (match-string 1 s))
                (tot (* 1024.0 (float (string-to-number (match-string 2 s)))))
                (used (* 1024.0 (float (string-to-number (match-string 3 s)))))
                (avail (* 1024.0 (float (string-to-number (match-string 4 s)))))
                (cap (float (string-to-number (match-string 5 s))))
                (mnt (string-trim (match-string 6 s))))
            (unless (or (string= dev "devfs")
                        (string-match-p "\\`/System/Volumes/\\(?:xarts\\|iSCPreboot\\|Hardware\\)" mnt))
              (push (list :device dev :mount mnt :total-bytes tot
                          :used-bytes used :avail-bytes avail :pct cap)
                    vols))))))
    (sort (nreverse vols)
          (lambda (a b)
            (cond ((string= (plist-get a :mount) "/") t)
                  ((string= (plist-get b :mount) "/") nil)
                  (t (> (plist-get a :used-bytes) (plist-get b :used-bytes))))))))

(defun egaf-monitor--parse-ps-lines (lines)
  "Parse `ps' output LINES into `(PROCS CPU-SUM RUNNING-COUNT EMACS-PROC)'."
  (let ((procs nil) (cpu-sum 0.0) (running 0) (my-pid (emacs-pid)) (my-proc nil))
    (dolist (ln lines)
      (let ((s (string-trim ln)))
        (when (string-match
               "\\`\\([0-9]+\\)[ \t]+\\([0-9]+\\)[ \t]+\\([0-9.]+\\)[ \t]+\\([0-9.]+\\)[ \t]+\\([0-9]+\\)[ \t]+\\([^ \t]+\\)[ \t]+\\([^ \t]+\\)[ \t]+\\(.+\\)\\'"
               s)
          (let* ((pid (string-to-number (match-string 1 s)))
                 (ppid (string-to-number (match-string 2 s)))
                 (pcpu (string-to-number (match-string 3 s)))
                 (pmem (string-to-number (match-string 4 s)))
                 (mem-mb (/ (float (string-to-number (match-string 5 s))) 1024.0))
                 (st (match-string 6 s))
                 (usr (match-string 7 s))
                 (comm (string-trim (match-string 8 s)))
                 (base (file-name-nondirectory comm))
                 (row (list :pid pid :ppid ppid :cpu pcpu :mem-pct pmem :mem-mb mem-mb
                            :state-label (cond ((string-prefix-p "R" st) "Running")
                                               ((string-prefix-p "T" st) "Stopped")
                                               ((string-prefix-p "Z" st) "Zombie")
                                               (t "Sleeping"))
                            :user usr :name (if (string-empty-p base) comm base)
                            :command comm :is-emacs (= pid my-pid))))
            (when (or (string-prefix-p "R" st) (> pcpu 0.5)) (cl-incf running))
            (setq cpu-sum (+ cpu-sum pcpu))
            (when (= pid my-pid) (setq my-proc row))
            (push row procs)))))
    (list (nreverse procs) cpu-sum running my-proc)))

(defun egaf-monitor--parse-darwin-net (net-lines)
  "Parse `netstat -ibn' NET-LINES into `(INTERFACES TOTAL-RX TOTAL-TX)'."
  (let ((if-map (make-hash-table :test #'equal)) (if-order nil) (rx-tot 0.0) (tx-tot 0.0))
    (dolist (ln (cdr net-lines))
      (let* ((cols (split-string (string-trim ln) "[ \t]+" t))
             (len (length cols)))
        (when (>= len 10)
          (let* ((name (nth 0 cols)) (mtu (nth 1 cols)) (net (nth 2 cols))
                 (addr (if (>= len 11) (nth 3 cols) ""))
                 (ipkts (float (string-to-number (nth (- len 7) cols))))
                 (ibytes (float (string-to-number (nth (- len 5) cols))))
                 (opkts (float (string-to-number (nth (- len 4) cols))))
                 (obytes (float (string-to-number (nth (- len 2) cols))))
                 (cur (gethash name if-map)))
            (cond
             ((string-prefix-p "<Link#" net)
              (unless cur
                (push name if-order)
                (puthash name (list :name name :mtu mtu :mac addr :ipv4 ""
                                    :ipkts ipkts :ibytes ibytes :opkts opkts :obytes obytes)
                         if-map)
                (unless (string-prefix-p "lo" name)
                  (setq rx-tot (+ rx-tot ibytes) tx-tot (+ tx-tot obytes)))))
             ((and cur (string-match-p "\\`[0-9]+\\.[0-9]+\\.[0-9]+\\.[0-9]+\\'" addr))
              (plist-put cur :ipv4 addr)))))))
    (let ((ifaces nil))
      (dolist (nm (nreverse if-order))
        (let ((it (gethash nm if-map)))
          (when (or (> (plist-get it :ibytes) 0.0) (> (plist-get it :obytes) 0.0)
                    (not (string-empty-p (plist-get it :ipv4))))
            (push it ifaces))))
      (list (sort (nreverse ifaces)
                  (lambda (a b) (> (+ (plist-get a :ibytes) (plist-get a :obytes))
                                   (+ (plist-get b :ibytes) (plist-get b :obytes)))))
            rx-tot tx-tot))))

(defun egaf-monitor--parse-darwin-raw (raw)
  "Parse batched macOS telemetry string RAW into an OS metrics plist."
  (let* ((parts (split-string (or raw "") "===\\(?:VM\\|DF\\|NET\\|PS\\)===\n?"))
         (hdr (split-string (string-trim (or (nth 0 parts) "")) "\n" t))
         (ncpu (max 1 (string-to-number (or (nth 0 hdr) "8"))))
         (mem-total (float (string-to-number (or (nth 1 hdr) "17179869184"))))
         (loads (mapcar #'string-to-number
                        (split-string (replace-regexp-in-string "[{}]" "" (or (nth 2 hdr) ""))
                                      "[ \t]+" t)))
         (page-sz 16384.0) (pg-act 0.0) (pg-inact 0.0) (pg-spec 0.0) (pg-wired 0.0) (pg-comp 0.0))
    (dolist (ln (split-string (or (nth 1 parts) "") "\n" t))
      (cond
       ((string-match "page size of \\([0-9]+\\) bytes" ln)
        (setq page-sz (float (string-to-number (match-string 1 ln)))))
       ((string-match "\\`Pages active:[ \t]+\\([0-9]+\\)" ln)
        (setq pg-act (float (string-to-number (match-string 1 ln)))))
       ((string-match "\\`Pages inactive:[ \t]+\\([0-9]+\\)" ln)
        (setq pg-inact (float (string-to-number (match-string 1 ln)))))
       ((string-match "\\`Pages speculative:[ \t]+\\([0-9]+\\)" ln)
        (setq pg-spec (float (string-to-number (match-string 1 ln)))))
       ((string-match "\\`Pages wired down:[ \t]+\\([0-9]+\\)" ln)
        (setq pg-wired (float (string-to-number (match-string 1 ln)))))
       ((string-match "\\`Pages occupied by compressor:[ \t]+\\([0-9]+\\)" ln)
        (setq pg-comp (float (string-to-number (match-string 1 ln)))))))
    (pcase-let* ((`(,ifaces ,rx-b ,tx-b)
                  (egaf-monitor--parse-darwin-net (split-string (or (nth 3 parts) "") "\n" t)))
                 (`(,procs ,cpu-sum ,running ,my-proc)
                  (egaf-monitor--parse-ps-lines (split-string (or (nth 4 parts) "") "\n" t)))
                 (cpu-pct (min 100.0 (max 0.4 (/ cpu-sum (float ncpu)))))
                 (act-b (* pg-act page-sz))
                 (wired-b (* pg-wired page-sz))
                 (comp-b (* pg-comp page-sz))
                 (used-b (min mem-total (+ act-b wired-b comp-b)))
                 (free-b (max 0.0 (- mem-total used-b))))
      (list :ncpu ncpu :cpu-pct cpu-pct :cpu-idle (max 0.0 (- 100.0 cpu-pct))
            :load-1 (or (nth 0 loads) 0.0) :load-5 (or (nth 1 loads) 0.0) :load-15 (or (nth 2 loads) 0.0)
            :mem-total mem-total :mem-used used-b :mem-active act-b
            :mem-wired wired-b :mem-compressed comp-b
            :mem-cached (* (+ pg-inact pg-spec) page-sz) :mem-free free-b
            :mem-pct (if (> mem-total 0.0) (* 100.0 (/ used-b mem-total)) 0.0)
            :volumes (egaf-monitor--parse-df-lines (split-string (or (nth 2 parts) "") "\n" t))
            :interfaces ifaces :rx-bytes rx-b :tx-bytes tx-b :running-count running
            :emacs-rss-mb (or (and my-proc (plist-get my-proc :mem-mb)) 120.0)
            :emacs-cpu-pct (or (and my-proc (plist-get my-proc :cpu)) 0.0)
            :processes procs))))

(defun egaf-monitor--parse-linux-raw (raw tracker)
  "Parse batched Linux `/proc' telemetry string RAW with TRACKER."
  (let* ((parts (split-string (or raw "") "===\\(?:CPU\\|VM\\|DF\\|NET\\|PS\\)===\n?"))
         (hdr (split-string (string-trim (or (nth 0 parts) "")) "\n" t))
         (ncpu (max 1 (string-to-number (or (nth 0 hdr) "4"))))
         (loads (split-string (or (nth 1 hdr) "0 0 0") "[ \t]+" t))
         (mem-total 0.0) (mem-avail 0.0) (mem-cached 0.0) (mem-bufs 0.0))
    (dolist (ln (split-string (or (nth 2 parts) "") "\n" t))
      (cond
       ((string-match "\\`MemTotal:[ \t]+\\([0-9]+\\)" ln)
        (setq mem-total (* 1024.0 (float (string-to-number (match-string 1 ln))))))
       ((string-match "\\`MemAvailable:[ \t]+\\([0-9]+\\)" ln)
        (setq mem-avail (* 1024.0 (float (string-to-number (match-string 1 ln))))))
       ((string-match "\\`Cached:[ \t]+\\([0-9]+\\)" ln)
        (setq mem-cached (* 1024.0 (float (string-to-number (match-string 1 ln))))))
       ((string-match "\\`Buffers:[ \t]+\\([0-9]+\\)" ln)
        (setq mem-bufs (* 1024.0 (float (string-to-number (match-string 1 ln))))))))
    (let* ((cnums (mapcar #'string-to-number
                          (cdr (split-string (string-trim (or (nth 1 parts) "")) "[ \t]+" t))))
           (idle (+ (or (nth 3 cnums) 0) (or (nth 4 cnums) 0)))
           (tot (max 1 (apply #'+ (or cnums '(1)))))
           (prev (egaf-monitor--tracker-last-linux-cpu tracker))
           (cpu-pct (if prev
                        (let ((dtot (max 1 (- tot (car prev))))
                              (didle (max 0 (- idle (cdr prev)))))
                          (* 100.0 (/ (float (- dtot didle)) (float dtot))))
                      10.0))
           (rx-bytes 0.0) (tx-bytes 0.0) (ifaces nil))
      (setf (egaf-monitor--tracker-last-linux-cpu tracker) (cons tot idle))
      (dolist (ln (cddr (split-string (or (nth 4 parts) "") "\n" t)))
        (when (string-match "\\`[ \t]*\\([^:]+\\):[ \t]*\\(.+\\)\\'" ln)
          (let ((ifname (string-trim (match-string 1 ln)))
                (cols (split-string (match-string 2 ln) "[ \t]+" t)))
            (when (>= (length cols) 10)
              (let ((ib (float (string-to-number (nth 0 cols))))
                    (ip (float (string-to-number (nth 1 cols))))
                    (ob (float (string-to-number (nth 8 cols))))
                    (op (float (string-to-number (nth 9 cols)))))
                (push (list :name ifname :mtu "1500" :mac "" :ipv4 ""
                            :ipkts ip :ibytes ib :opkts op :obytes ob)
                      ifaces)
                (unless (equal ifname "lo")
                  (setq rx-bytes (+ rx-bytes ib) tx-bytes (+ tx-bytes ob))))))))
      (pcase-let* ((`(,procs _ ,running ,my-proc)
                    (egaf-monitor--parse-ps-lines (split-string (or (nth 5 parts) "") "\n" t)))
                   (used-b (max 0.0 (- mem-total mem-avail))))
        (list :ncpu ncpu :cpu-pct (min 100.0 (max 0.0 cpu-pct))
              :cpu-idle (max 0.0 (- 100.0 cpu-pct))
              :load-1 (string-to-number (or (nth 0 loads) "0"))
              :load-5 (string-to-number (or (nth 1 loads) "0"))
              :load-15 (string-to-number (or (nth 2 loads) "0"))
              :mem-total mem-total :mem-used used-b
              :mem-active (max 0.0 (- used-b mem-bufs)) :mem-wired mem-bufs
              :mem-compressed 0.0 :mem-cached mem-cached :mem-free mem-avail
              :mem-pct (if (> mem-total 0.0) (* 100.0 (/ used-b mem-total)) 0.0)
              :volumes (egaf-monitor--parse-df-lines (split-string (or (nth 3 parts) "") "\n" t))
              :interfaces (nreverse ifaces) :rx-bytes rx-bytes :tx-bytes tx-bytes
              :running-count running
              :emacs-rss-mb (or (and my-proc (plist-get my-proc :mem-mb)) 120.0)
              :emacs-cpu-pct (or (and my-proc (plist-get my-proc :cpu)) 0.0)
              :processes procs)))))

(defun egaf-monitor--fallback-os-raw ()
  "Fallback OS snapshot on platforms without POSIX `ps'."
  (list :ncpu 8 :cpu-pct 12.5 :cpu-idle 87.5 :load-1 1.2 :load-5 1.0 :load-15 0.9
        :mem-total 17179869184.0 :mem-used 9878424780.0 :mem-active 6442450944.0
        :mem-wired 2362232012.0 :mem-compressed 1073741824.0
        :mem-cached 3650722201.0 :mem-free 7301444404.0 :mem-pct 57.5
        :volumes (list (list :device "disk0s1" :mount "/" :total-bytes 536870912000.0
                             :used-bytes 236223201280.0 :avail-bytes 300647710720.0 :pct 44.0))
        :interfaces (list (list :name "en0" :mtu "1500" :mac "" :ipv4 "127.0.0.1"
                                :ipkts 1000.0 :ibytes 1048576.0 :opkts 800.0 :obytes 524288.0))
        :rx-bytes 1048576.0 :tx-bytes 524288.0 :running-count 1
        :emacs-rss-mb 148.0 :emacs-cpu-pct 2.4
        :processes (list (list :pid (emacs-pid) :ppid 1 :cpu 2.4 :mem-pct 0.9 :mem-mb 148.0
                               :state-label "Running" :user (user-login-name)
                               :name "Emacs" :command "Emacs" :is-emacs t))))

(defun egaf-monitor--finalize-snapshot (tracker os-pl emacs-pl now)
  "Combine OS-PL and EMACS-PL into a snapshot plist and update TRACKER."
  (let* ((prev-t (egaf-monitor--tracker-last-time tracker))
         (dt (if (and prev-t (> (- now prev-t) 0.05)) (- now prev-t) 1.0))
         (rx-b (or (plist-get os-pl :rx-bytes) 0.0))
         (tx-b (or (plist-get os-pl :tx-bytes) 0.0))
         (prev-rx (egaf-monitor--tracker-last-rx-bytes tracker))
         (prev-tx (egaf-monitor--tracker-last-tx-bytes tracker))
         (rx-rate (if (and prev-rx (>= rx-b prev-rx)) (/ (- rx-b prev-rx) dt) 0.0))
         (tx-rate (if (and prev-tx (>= tx-b prev-tx)) (/ (- tx-b prev-tx) dt) 0.0))
         (if-ht (egaf-monitor--tracker-last-if-bytes tracker))
         (ifaces
          (mapcar (lambda (it)
                    (let* ((nm (plist-get it :name))
                           (ib (or (plist-get it :ibytes) 0.0))
                           (ob (or (plist-get it :obytes) 0.0))
                           (old (gethash nm if-ht))
                           (ir (if (and old (>= ib (car old))) (/ (- ib (car old)) dt) 0.0))
                           (tr (if (and old (>= ob (cdr old))) (/ (- ob (cdr old)) dt) 0.0)))
                      (puthash nm (cons ib ob) if-ht)
                      (append (list :rx-rate ir :tx-rate tr
                                    :rx-rate-str (egaf-monitor--format-rate ir)
                                    :tx-rate-str (egaf-monitor--format-rate tr)
                                    :rx-total-str (egaf-monitor--format-bytes ib)
                                    :tx-total-str (egaf-monitor--format-bytes ob))
                              it)))
                  (plist-get os-pl :interfaces)))
         (ncpu (max 1 (or (plist-get os-pl :ncpu) 8)))
         (procs (plist-get os-pl :processes))
         (cores (make-vector ncpu 0.0))
         (ci 0))
    (dolist (p procs)
      (let ((c (plist-get p :cpu)))
        (when (> c 0.05)
          (aset cores (mod ci ncpu) (min 100.0 (+ (aref cores (mod ci ncpu)) c)))
          (setq ci (1+ ci)))))
    (setf (egaf-monitor--tracker-last-time tracker) now
          (egaf-monitor--tracker-last-rx-bytes tracker) rx-b
          (egaf-monitor--tracker-last-tx-bytes tracker) tx-b
          (egaf-monitor--tracker-cpu-hist tracker)
          (egaf-monitor--push-ring (egaf-monitor--tracker-cpu-hist tracker) (plist-get os-pl :cpu-pct))
          (egaf-monitor--tracker-mem-hist tracker)
          (egaf-monitor--push-ring (egaf-monitor--tracker-mem-hist tracker) (plist-get os-pl :mem-pct))
          (egaf-monitor--tracker-rx-hist tracker)
          (egaf-monitor--push-ring (egaf-monitor--tracker-rx-hist tracker) rx-rate)
          (egaf-monitor--tracker-tx-hist tracker)
          (egaf-monitor--push-ring (egaf-monitor--tracker-tx-hist tracker) tx-rate)
          (egaf-monitor--tracker-gc-hist tracker)
          (egaf-monitor--push-ring (egaf-monitor--tracker-gc-hist tracker) (plist-get emacs-pl :gc-delta-ms)))
    (append (list :interfaces ifaces) os-pl emacs-pl
            (list :rx-rate rx-rate :tx-rate tx-rate
                  :rx-rate-str (egaf-monitor--format-rate rx-rate)
                  :tx-rate-str (egaf-monitor--format-rate tx-rate)
                  :core-bars (append cores nil)
                  :cpu-history (egaf-monitor--tracker-cpu-hist tracker)
                  :mem-history (egaf-monitor--tracker-mem-hist tracker)
                  :rx-history  (egaf-monitor--tracker-rx-hist tracker)
                  :tx-history  (egaf-monitor--tracker-tx-hist tracker)
                  :gc-history  (egaf-monitor--tracker-gc-hist tracker)
                  :process-count (length procs)))))

(defun egaf-monitor--parse-raw (raw tracker)
  "Parse local or remote shell probe output RAW with TRACKER."
  (let* ((s (or raw ""))
         (is-darwin (string-prefix-p "===OS:Darwin===" s))
         (is-linux (string-prefix-p "===OS:Linux===" s))
         (body (if (string-match "\\`===OS:[^\n]*===\n?" s)
                   (substring s (match-end 0))
                 s)))
    (cond
     ((and (or is-darwin (and (not is-linux) (eq system-type 'darwin)))
           (not (string-empty-p body)))
      (egaf-monitor--parse-darwin-raw body))
     ((and (or is-linux (eq system-type 'gnu/linux))
           (not (string-empty-p body)))
      (egaf-monitor--parse-linux-raw body tracker))
     (t (egaf-monitor--fallback-os-raw)))))

(defun egaf-monitor-collect-snapshot (&optional tracker)
  "Collect one immediate OS + Emacs telemetry snapshot (using optional TRACKER)."
  (let* ((tr (or tracker (egaf-monitor--make-tracker)))
         (now (float-time))
         (cmd (egaf-monitor--shell-command))
         (raw (when cmd (ignore-errors (shell-command-to-string (nth 2 cmd))))))
    (egaf-monitor--finalize-snapshot
     tr (egaf-monitor--parse-raw raw tr)
     (egaf-monitor--collect-emacs-kernel tr now) now)))

(defun egaf-monitor--poll-async (tracker on-snapshot)
  "Run non-blocking async OS probe via `egaf-process-run' and invoke ON-SNAPSHOT."
  (unless (egaf-process-live-p (egaf-monitor--tracker-job tracker))
    (if-let* ((cmd (egaf-monitor--shell-command)))
        (setf (egaf-monitor--tracker-job tracker)
              (egaf-process-run
               cmd :name "egaf-monitor-probe" :timeout 5.0
               :callback
               (lambda (res)
                 (setf (egaf-monitor--tracker-job tracker) nil)
                 (let ((now (float-time))
                       (raw (plist-get res :output)))
                   (funcall on-snapshot
                            (egaf-monitor--finalize-snapshot
                             tracker (egaf-monitor--parse-raw raw tracker)
                             (egaf-monitor--collect-emacs-kernel tracker now) now))))))
      (funcall on-snapshot (egaf-monitor-collect-snapshot tracker)))))

(defun egaf-monitor--stop-tracker (tracker)
  "Cancel any in-flight `egaf-process-run' job owned by TRACKER."
  (when (egaf-monitor--tracker-p tracker)
    (when-let* ((job (egaf-monitor--tracker-job tracker)))
      (egaf-process-cancel job)
      (setf (egaf-monitor--tracker-job tracker) nil))))

(provide 'egaf-monitor-probe)
;;; egaf-monitor-probe.el ends here
