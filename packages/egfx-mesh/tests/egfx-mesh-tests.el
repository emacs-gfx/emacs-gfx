;;; egfx-mesh-tests.el --- ERT suite for egfx-mesh -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'cl-lib)
(require 'ert)
(require 'egfx-mesh)

(defmacro egfx-mesh-test--with-daemon (&rest body)
  "Run BODY against an isolated temporary `egfx-meshd' instance."
  (declare (indent 0))
  `(let* ((tmp-root (make-temp-file "egfx-mesh-ert-" t))
          (rdir (expand-file-name "runtime" tmp-root))
          (sdir (expand-file-name "store" tmp-root))
          (vdir (expand-file-name "shadow" tmp-root))
          (egfx-mesh-shadow-directory vdir)
          (process-environment
           (append (list (concat "EGFX_BROWSER_RUNTIME_DIR=" rdir)
                         (concat "EGFX_BROWSER_STORE_DIR=" sdir)
                         "EGFX_BROWSER_WATCHDOG_SEC=0.25")
                   process-environment)))
     (unwind-protect
         (progn
           (when (and (fboundp 'egfx-mesh-connected-p)
                      (egfx-mesh-connected-p))
             (delete-process (get-process "egfx-mesh")))
           ,@body)
       (ignore-errors
         (when-let* ((p (get-process "egfx-mesh")))
           (delete-process p)))
       (ignore-errors
         (let ((bf (expand-file-name "broker.json" rdir)))
           (when (file-exists-p bf)
             (let* ((obj (json-parse-string
                          (with-temp-buffer (insert-file-contents bf) (buffer-string))
                          :object-type 'alist))
                    (pid (alist-get 'pid obj)))
               (delete-file bf)
               (when (integerp pid)
                 (signal-process pid 'TERM))))))
       (dolist (b '("*Mesh Nodes*" "*Mesh Routes*" "*Mesh Browser Eye*"
                    "*Mesh Inbox*" "*Mesh Search*"))
         (when (get-buffer b) (kill-buffer b)))
       (ignore-errors (delete-directory tmp-root t)))))

(ert-deftest egfx-mesh-test-public-commands-and-zero-global-keymap-pollution ()
  "Verify public commands exist and do not bind keys in `global-map'."
  (dolist (cmd '(egfx-mesh-connect
                 egfx-mesh-disconnect
                 egfx-mesh-nodes
                 egfx-mesh-route-add
                 egfx-mesh-route-remove
                 egfx-mesh-routes
                 egfx-mesh-show
                 egfx-mesh-eye
                 egfx-mesh-shell
                 egfx-mesh-agent
                 egfx-mesh-term-list
                 egfx-mesh-find-file
                 egfx-mesh-rg
                 egfx-mesh-inbox
                 egfx-mesh-inbox-next
                 egfx-mesh-mount-port
                 egfx-mesh-unmount-port
                 egfx-mesh-start-service
                 egfx-mesh-broadcast
                 egfx-mesh-beam
                 egfx-mesh-clip-push
                 egfx-mesh-clip-pull
                 egfx-mesh-page-to-agent
                 egfx-mesh-term-scroll-up
                 egfx-mesh-term-scroll-down
                 egfx-mesh-term-scroll-bottom
                 egfx-mesh-file-show
                 egfx-mesh-file-beam
                 egfx-mesh-dired
                 egfx-mesh-term-search-history
                 egfx-mesh-send-context))
    (should (commandp cmd))
    (should-not (where-is-internal cmd (list (current-global-map))))))

(defun egfx-mesh-test--find-python ()
  "Locate a usable Python 3 interpreter, skipping Windows Store stubs."
  (cl-find-if
   (lambda (cand)
     (and cand
          (not (string-match-p "[/\\]WindowsApps[/\\]" cand))
          (ignore-errors (eql 0 (call-process cand nil nil nil "-c" "import sys")))))
   (list (executable-find "python3") (executable-find "python"))))

(defun egfx-mesh-test--py-oneliner (py-code)
  "Build a cross-platform shell command string running PY-CODE via Python 3."
  (let ((py (egfx-mesh-test--find-python))
        (b64 (base64-encode-string (encode-coding-string py-code 'utf-8) t)))
    (unless py
      (ert-skip "Python 3 required for cross-platform PTY command"))
    (format "\"%s\" -u -c \"import base64;exec(base64.b64decode('%s').decode('utf-8'))\" 2>&1"
            (replace-regexp-in-string "\\\\" "/" py)
            b64)))

(ert-deftest egfx-mesh-test-live-kernel-pty-vfs-routes-eye-and-inbox ()
  "Verify end-to-end Emacs <-> Rust `egfx-meshd' PTY, CAS VFS, routes, Eye & Inbox."
  (skip-unless (egfx-mesh-cli-path))
  (egfx-mesh-test--with-daemon
    (should (egfx-mesh-ensure-connected t))
    ;; 1. Multi-node telemetry & smart domain/CIDR routing rules
    (let ((tel (egfx-mesh-nodes)))
      (should (alist-get 'ok tel))
      (should (>= (length (alist-get 'nodes tel)) 1)))
    (let ((rt (egfx-mesh-route-add "10.0.0.0/8" "windows" "SDP Intranet")))
      (should (alist-get 'ok rt))
      (should (string-prefix-p "socks5h://127.0.0.1:" (alist-get 'router_proxy rt))))
    (should (= (alist-get 'count (egfx-mesh-routes)) 1))
    (egfx-mesh-route-remove "10.0.0.0/8")
    (should (= (alist-get 'count (egfx-mesh-routes)) 0))

    ;; 2. Persistent VT-grid PTY + Agent approval -> Inbox approve roundtrip
    (let ((abuf (egfx-mesh-open-pty
                 "local" "ert_agent" "codex"
                 (egfx-mesh-test--py-oneliner
                  "import sys,time\nsys.stdout.write('Allow bash test? [y/n]\\n')\nsys.stdout.flush()\nans=sys.stdin.readline().strip()\nsys.stdout.write('ANS='+ans+'\\n')\nsys.stdout.flush()\ntime.sleep(1)\n")
                 temporary-file-directory t)))
      (unwind-protect
          (progn
            (let ((dl (+ (float-time) 3.0))
                  (blocked nil))
              (while (and (not blocked) (< (float-time) dl))
                (accept-process-output nil 0.04)
                (let ((ib (egfx-mesh-inbox-refresh)))
                  (when (> (or (alist-get 'blocked_count ib) 0) 0)
                    (setq blocked ib)))))
            (let ((ib-buf (egfx-mesh-inbox)))
              (with-current-buffer ib-buf
                (goto-char (point-min))
                (forward-line 2)
                ;; Approve `[y]` directly from the unified Inbox!
                (egfx-mesh-inbox-approve)))
            (let ((dl2 (+ (float-time) 3.0))
                  (confirmed nil))
              (while (and (not confirmed) (< (float-time) dl2))
                (accept-process-output nil 0.04)
                (let* ((sc (egfx-mesh-rpc-sync
                            "pty.screen"
                            '(("node" . "local") ("pty_id" . "ert_agent") ("since_gen" . 0))
                            3.0))
                       (rows (append (alist-get 'dirty_rows (alist-get 'screen sc)) nil)))
                  (when (cl-some (lambda (r) (string-search "ANS=y" (or (alist-get 't r) "")))
                                 rows)
                    (setq confirmed t))))
              (should confirmed)))
        (ignore-errors
          (egfx-mesh-rpc-sync
           "pty.kill" '(("node" . "local") ("pty_id" . "ert_agent") ("remove" . t)) 3.0))
        (when (buffer-live-p abuf) (kill-buffer abuf))))

    ;; 3. Native `/mesh:<host>:<path>' handler (`Dired', `find-file', `save-buffer', `mkdir', `rename', `delete') & `rg'
    (let* ((src-dir (make-temp-file "mesh-vfs-proj-" t))
           (src-f (expand-file-name "demo.el" src-dir))
           (mesh-dir (concat "/mesh:local:" src-dir))
           (mesh-f (concat "/mesh:local:" src-f)))
      (unwind-protect
          (progn
            (write-region ";; line 1\n(defun mesh-v1 () 42)\n" nil src-f nil 'silent)
            (should (file-exists-p mesh-f))
            (should (file-directory-p mesh-dir))
            (should (member "demo.el" (directory-files mesh-dir)))
            ;; Open via `egfx-mesh-find-file' + edit + atomic save via `/mesh:' handler
            (let ((fbuf (find-file-noselect mesh-f)))
              (unwind-protect
                  (with-current-buffer fbuf
                    (should (string-search "mesh-v1" (buffer-string)))
                    (goto-char (point-max))
                    (insert ";; 中文同步测试\n")
                    (save-buffer))
                (when (buffer-live-p fbuf) (kill-buffer fbuf))))
            (should (string-search "中文同步测试"
                                   (with-temp-buffer
                                     (insert-file-contents src-f)
                                     (buffer-string))))
            ;; Native `Dired' + `mkdir' + `rename-file' + `delete-file'
            (let ((dbuf (dired-noselect mesh-dir)))
              (unwind-protect
                  (with-current-buffer dbuf
                    (should (derived-mode-p 'dired-mode))
                    (should (string-search "demo.el" (buffer-string))))
                (when (buffer-live-p dbuf) (kill-buffer dbuf))))
            (let ((sub-d (concat mesh-dir "/sub"))
                  (ren-f (concat mesh-dir "/sub/renamed.el")))
              (make-directory sub-d t)
              (should (file-directory-p sub-d))
              (rename-file mesh-f ren-f t)
              (should (file-exists-p ren-f))
              (delete-file ren-f)
              (should-not (file-exists-p ren-f)))
            (write-region "(defun mesh-v1 () 42)\n" nil src-f nil 'silent)
            (let ((rg-res (egfx-mesh-rg "mesh-v1" "local" src-dir "*.el")))
              (should (= (alist-get 'count rg-res) 1))))
        (ignore-errors (delete-directory src-dir t))))

    ;; 3b. Chinese UTF-8 input in terminal + `C-c @' context bus + `egfx-ctl' JSON RPC
    (let ((cbuf (egfx-mesh-open-pty
                 "local" "ert_cjk" "cjk-test"
                 (egfx-mesh-test--py-oneliner
                  "import sys,time\nline=sys.stdin.buffer.readline()\nsys.stdout.buffer.write(line)\nsys.stdout.buffer.flush()\ntime.sleep(1)\n")
                 temporary-file-directory nil)))
      (unwind-protect
          (with-current-buffer cbuf
            (egfx-mesh-term-send-string "你好Mesh终端\n")
            (let ((dl (+ (float-time) 3.0))
                  (got-cjk nil))
              (while (and (not got-cjk) (< (float-time) dl))
                (sleep-for 0.04)
                (let* ((sc (egfx-mesh-rpc-sync
                            "pty.screen"
                            '(("node" . "local") ("pty_id" . "ert_cjk") ("since_gen" . 0))
                            3.0))
                       (rows (append (alist-get 'dirty_rows (alist-get 'screen sc)) nil)))
                  (when (cl-some (lambda (r)
                                   (string-search "你好Mesh终端" (or (alist-get 't r) "")))
                                 rows)
                    (setq got-cjk t))))
              (should got-cjk))
            ;; Verify `egfx-mesh-ctl-dispatch' JSON workspace introspection
            (let ((ctx-json (json-parse-string (egfx-mesh-ctl-dispatch "context")
                                               :object-type 'alist)))
              (should (eq (alist-get 'ok ctx-json) t))))
        (ignore-errors
          (egfx-mesh-rpc-sync
           "pty.kill" '(("node" . "local") ("pty_id" . "ert_cjk") ("remove" . t)) 3.0))
        (when (buffer-live-p cbuf) (kill-buffer cbuf))))

    ;; 4. Browser Eye report + query roundtrip
    (egfx-mesh-rpc-sync
     "eye.report"
     '(("url" . "http://localhost:5173/app")
       ("title" . "Dev App")
       ("viewport_width" . 900)
       ("scroll_width" . 1180)
       ("console_errors" . [((level . "error") (message . "ReferenceError: foo"))]))
     4.0)
    (let ((eye (egfx-mesh-rpc-sync
                "eye.status" '(("url" . "5173") ("live_audit" . :json-false)) 4.0)))
      (should-not (alist-get 'healthy eye))
      (should (= (alist-get 'console_error_count eye) 1))
      (should (= (alist-get 'layout_issue_count eye) 1)))

    ;; 5. Incremental terminal `scrollback_delta' + scroll-up lock + Broadcast + Beam + Clip
    (let ((sbuf (egfx-mesh-open-pty
                 "local" "ert_scroll" "scroll-test"
                 (egfx-mesh-test--py-oneliner
                  "import sys,time\nfor i in range(1,46):\n sys.stdout.write(f'SBLINE_{i:02d}\\n')\nsys.stdout.flush()\ntime.sleep(1)\n")
                 temporary-file-directory nil)))
      (unwind-protect
          (with-current-buffer sbuf
            (let ((dl (+ (float-time) 3.0))
                  (has-sb nil))
              (while (and (not has-sb) (< (float-time) dl))
                (sleep-for 0.05)
                (let ((res (egfx-mesh-rpc-sync
                            "pty.screen"
                            `(("node" . "local")
                              ("pty_id" . "ert_scroll")
                              ("since_gen" . ,egfx-mesh-term--gen)
                              ("since_scrollback_seq" . ,egfx-mesh-term--sb-seq)
                              ("scrollback_lines" . 0))
                            3.0)))
                  (egfx-mesh-term--apply-screen res)
                  (when (and (string-search "SBLINE_01" (buffer-string))
                             (string-search "SBLINE_45" (buffer-string)))
                    (setq has-sb t))))
              (should has-sb)
              ;; Scrolling up locks viewport and preserves history above grid-marker!
              (egfx-mesh-term-scroll-up 5)
              (should egfx-mesh-term--scroll-locked)
              (egfx-mesh-term-scroll-bottom)
              (should-not egfx-mesh-term--scroll-locked)))
        (ignore-errors
          (egfx-mesh-rpc-sync
           "pty.kill" '(("node" . "local") ("pty_id" . "ert_scroll") ("remove" . t)) 3.0))
        (when (buffer-live-p sbuf) (kill-buffer sbuf))))

    ;; Fleet Broadcast, P2P Beam & Shared Clipboard roundtrips
    (let ((bcast (egfx-mesh-broadcast "echo MESH_BCAST_OK")))
      (should (alist-get 'ok bcast))
      (should (>= (length (alist-get 'results bcast)) 1))
      (should (string-search "MESH_BCAST_OK"
                             (or (alist-get 'stdout (elt (alist-get 'results bcast) 0)) ""))))
    (egfx-mesh-clip-push "shared-mesh-clip-42")
    (should (equal (egfx-mesh-clip-pull) "shared-mesh-clip-42"))
    (let* ((beam-dir (make-temp-file "mesh-beam-" t))
           (src-p (expand-file-name "src.txt" beam-dir))
           (dst-p (expand-file-name "dst.txt" beam-dir)))
      (unwind-protect
          (progn
            (write-region "p2p-beam-blake2b-payload" nil src-p nil 'silent)
            (let ((tr (egfx-mesh-beam "local" src-p "local" dst-p)))
              (should (alist-get 'ok tr))
              (should (file-exists-p dst-p))
              (should (equal (with-temp-buffer
                               (insert-file-contents dst-p)
                               (buffer-string))
                             "p2p-beam-blake2b-payload"))))
        (ignore-errors (delete-directory beam-dir t))))))

(ert-deftest egfx-mesh-test-term-auth-error-refreshes-token ()
  "A `term-auth-error' native event must refresh the broker token on the canvas."
  (let* ((buf (generate-new-buffer " *mesh-term-auth-test*"))
         (fake-cv (egfx-canvas :in 'detached :width 320 :height 200 :backend 'mock))
         (connect-calls nil))
    (unwind-protect
        (with-current-buffer buf
          (setq-local egfx-mesh-term--canvas fake-cv
                      egfx-mesh-term--node "local"
                      egfx-mesh-term--pty-id "sh-1"
                      egfx-mesh-term--connected-key '("/tmp/b.sock" "old-tok" "local" "sh-1"))
          (cl-letf (((symbol-function 'egfx-mesh--read-broker-info)
                     (lambda () '((address . "/tmp/b.sock") (token . "fresh-tok"))))
                    ((symbol-function 'egfx-native-call)
                     (lambda (_cv cmd &rest args)
                       (push (cons cmd args) connect-calls))))
            (egfx-mesh-term--on-native-event buf '(:type term-auth-error))
            (should (equal connect-calls
                           '((connect "/tmp/b.sock" "fresh-tok" "local" "sh-1"))))
            (should (equal egfx-mesh-term--connected-key
                           '("/tmp/b.sock" "fresh-tok" "local" "sh-1")))
            ;; Duplicate auth-error with same fresh token must be a no-op (no reconnect storm).
            (egfx-mesh-term--on-native-event buf '(:type term-auth-error))
            (should (= (length connect-calls) 1))))
      (when (egfx-live-p fake-cv) (egfx-close fake-cv))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest egfx-mesh-test-dired-remote-loads-files-x ()
  "Opening remote `/mesh:<host>:<dir>' in Dired must not fail without `tramp'."
  (should (featurep 'files-x))
  (should (boundp 'connection-local-default-application))
  (should (equal (file-remote-p "/mesh:synology:/tmp/") "/mesh:synology:"))
  (let ((dbuf nil))
    (unwind-protect
        (cl-letf (((symbol-function 'egfx-mesh-ensure-connected)
                   (lambda (&optional _spawn) t))
                  ((symbol-function 'egfx-mesh-rpc-sync)
                   (lambda (method params &optional _timeout)
                     (pcase method
                       ("vfs.stat_batch"
                        (let ((paths (append (alist-get "paths" params nil nil #'equal) nil)))
                          `((items . ,(vconcat
                                       (mapcar (lambda (p)
                                                 `((exists . t)
                                                   (path . ,p)
                                                   (is_dir . ,(equal p "/tmp"))
                                                   (is_symlink . :json-false)
                                                   (mode . ,(if (equal p "/tmp") #o755 #o644))
                                                   (size . 128)
                                                   (mtime . 1700000000.0)))
                                               paths))))))
                       ("vfs.list_dir"
                        (if (equal (alist-get "path" params nil nil #'equal) "~")
                            '((path . "/home/tester") (entries . []))
                          '((path . "/tmp")
                            (entries . [((name . "hello.txt")
                                         (kind . "file")
                                         (mode . #o644)
                                         (size . 12)
                                         (mtime . 1700000000.0))]))))
                       (_ (error "Unexpected RPC in remote Dired test: %s" method))))))
          (setq dbuf (save-window-excursion
                       (egfx-mesh-dired "synology" "/tmp")
                       (current-buffer)))
          (should (buffer-live-p dbuf))
          (with-current-buffer dbuf
            (should (derived-mode-p 'dired-mode))
            (should (equal default-directory "/mesh:synology:/tmp/"))
            (should (string-search "hello.txt" (buffer-string)))))
      (when (buffer-live-p dbuf)
        (kill-buffer dbuf)))))

(ert-deftest egfx-mesh-test-term-font-stack-forwards-fontset-and-rescale ()
  "Verify `egfx-mesh-term--font-stack' forwards CJK/Symbol/Emoji fallbacks and rescale."
  (let ((face-font-rescale-alist '(("LXGW WenKai" . 1.15) ("Symbols Nerd" . 0.9))))
    (cl-letf (((symbol-function 'display-graphic-p) (lambda (&optional _f) t))
              ((symbol-function 'face-attribute)
               (lambda (_face attr &rest _)
                 (if (eq attr :family) "PragmataPro" nil)))
              ((symbol-function 'egfx-mesh-term--probe-font-family)
               (lambda (sample)
                 (pcase sample
                   ("中" "LXGW WenKai Mono")
                   ("✦" "Symbols Nerd Font")
                   ("🚀" "Apple Color Emoji")
                   (_ nil)))))
      (should (equal (egfx-mesh-term--font-stack (selected-frame))
                     "PragmataPro,LXGW WenKai Mono@1.150,Symbols Nerd Font@0.900,Apple Color Emoji")))))

(ert-deftest egfx-mesh-test-vt500-dcs-apc-bce-acsc-rep-and-utf8-osc ()
  "Verify live `egfx-meshd' Paul Williams VT500 state machine, BCE, ACSC, REP, and UTF-8 OSC."
  (skip-unless (egfx-mesh-cli-path))
  (egfx-mesh-test--with-daemon
    (should (egfx-mesh-ensure-connected t))
    (let ((tbuf (egfx-mesh-open-pty
                 "local" "ert_vt500" "vt500-gate"
                 (egfx-mesh-test--py-oneliner
                  "import sys,time\np=(b'\\x1b]0;'+'终端期瑞验收'.encode('utf-8')+b'\\x1b\\\\'+b'\\x1b]7;file://local/tmp/'+'中文目录'.encode('utf-8')+b'\\x07'+b'\\x1b_Gi=31,a=q;AAAA\\x1b\\\\\\x1bPq#0~\\x1b\\\\\\x1b[>4;2m'+b'\\x1b(0lq\\x1b[3bk\\x1b(B\\x1b[48;2;70;71;89m\\x1b[K\\x1b[0m\\r\\n'+b'\\x1b[?1;1002;1006h\\x1b[6 qREADY_VT500\\r\\n')\nsys.stdout.buffer.write(p)\nsys.stdout.buffer.flush()\ntime.sleep(1)\n")
                 temporary-file-directory nil)))
      (unwind-protect
          (let ((dl (+ (float-time) 4.0))
                (sc nil))
            (while (and (not sc) (< (float-time) dl))
              (sleep-for 0.05)
              (let* ((resp (egfx-mesh-rpc-sync
                            "pty.screen"
                            '(("node" . "local") ("pty_id" . "ert_vt500") ("since_gen" . 0))
                            3.0))
                     (scr (alist-get 'screen resp))
                     (rows (append (alist-get 'dirty_rows scr) nil)))
                (when (cl-some (lambda (r) (string-search "READY_VT500" (or (alist-get 't r) "")))
                               rows)
                  (setq sc scr))))
            (should sc)
            ;; 1. UTF-8 OSC 0 title (with 0x9C byte in `期') and UTF-8 OSC 7 cwd decoded without truncation.
            (should (equal (alist-get 'title sc) "终端期瑞验收"))
            (should (equal (alist-get 'cwd sc) "/tmp/中文目录"))
            ;; 2. APC/DCS absorbed with zero screen leak; `ESC ( 0` + `REP` drew `┌────┐' + BCE trailing bg!
            (let* ((rows (append (alist-get 'dirty_rows sc) nil))
                   (r0 (cl-find-if (lambda (r) (= (alist-get 'r r) 0)) rows)))
              (should r0)
              (should (string-prefix-p "┌────┐" (alist-get 't r0)))
              (should-not (string-search "Gi=31" (alist-get 't r0)))
              ;; BCE trailing columns carry non-empty styled background span `[6, cols, 0, #x01464759, 0]'.
              (should (> (length (alist-get 't r0)) 6))
              (should (cl-some (lambda (sp)
                                 (= (aref sp 3) #x01464759))
                               (append (alist-get 's r0) nil))))
            ;; 3. `pty.frame_b64' encodes `2FTM' mode flags (`DECCKM` + `DECSCUSR 6` + SGR mouse).
            (let* ((fresp (egfx-mesh-rpc-sync
                           "pty.frame_b64"
                           '(("node" . "local") ("pty_id" . "ert_vt500") ("since_gen" . 0) ("wait_ms" . 0))
                           3.0))
                   (raw (base64-decode-string (alist-get 'frame_b64 fresp))))
              (should (>= (length raw) 18))
              (should (equal (substring raw 0 4) "2FTM"))
              (should (/= (logand (aref raw 12) #x20) 0))
              (should (= (logand (aref raw 13) #x07) 2))
              (should (= (logand (ash (aref raw 13) -3) #x07) 2))
              (should (/= (logand (aref raw 13) #x40) 0))))
        (ignore-errors
          (egfx-mesh-rpc-sync
           "pty.kill" '(("node" . "local") ("pty_id" . "ert_vt500") ("remove" . t)) 3.0))
        (when (buffer-live-p tbuf) (kill-buffer tbuf))))))

(ert-deftest egfx-mesh-test-handler-dedup-and-hermetic-git-status ()
  "Verify `/mesh:' handler deduplication and lock-free `vfs.git_status'."
  ;; 1. Repeated `egfx-mesh-fs--install-handler' calls never leave duplicate
  ;;    entries and keep `/mesh:' ahead of Tramp.
  (egfx-mesh-fs--install-handler)
  (egfx-mesh-fs--install-handler)
  (should (= 1 (cl-count-if
                (lambda (e) (eq (cdr e) 'egfx-mesh-file-name-handler))
                file-name-handler-alist)))
  (should (eq (find-file-name-handler "/mesh:testhost:/tmp" 'file-exists-p)
              'egfx-mesh-file-name-handler))
  ;; 2. `vfs.git_status' works with `.git/index.lock' held and `color.ui=always'.
  (when (and (executable-find "git") (egfx-mesh-cli-path))
    (egfx-mesh-test--with-daemon
      (should (egfx-mesh-ensure-connected t))
      (let ((repo (make-temp-file "egfx-mesh-git-hermetic-" t)))
        (unwind-protect
            (let ((default-directory (file-name-as-directory repo)))
              (should (zerop (call-process "git" nil nil nil "init" "-q")))
              (should (zerop (call-process "git" nil nil nil "config" "color.ui" "always")))
              (with-temp-file (expand-file-name "hello.txt" repo)
                (insert "hermetic\n"))
              ;; Hold `.git/index.lock' to prove `GIT_OPTIONAL_LOCKS=0' prevents race failure!
              (with-temp-file (expand-file-name ".git/index.lock" repo)
                (insert "locked"))
              (let* ((res (egfx-mesh-rpc-sync
                           "vfs.git_status" `(("node" . "local") ("root" . ,repo)) 5.0))
                     (files (append (alist-get 'files res) nil)))
                (should (eq (alist-get 'ok res) t))
                (should (= (alist-get 'dirty_count res) 1))
                (should (equal (alist-get 'path (car files)) "hello.txt"))
                (should-not (string-search "\x1b" (alist-get 'status (car files))))))
          (ignore-errors (delete-directory repo t)))))))

(ert-deftest egfx-mesh-test-stale-broker-binary-detection ()
  "Verify `egfx-mesh--broker-stale-p' detects outdated daemon binaries and fingerprints."
  (let ((fake-bin (make-temp-file "egfx-meshd-fake-")))
    (unwind-protect
        (progn
          (with-temp-file fake-bin
            (insert "fake-egfx-meshd-v2"))
          (let* ((bfp (egfx-mesh--binary-fingerprint fake-bin))
                 (now (float-time))
                 (fresh `((protocol_rev . 14)
                          (engine . "rust-kernel")
                          (binary_fingerprint . ,bfp)
                          (started_at . ,(+ now 60.0))))
                 (wrong-bfp `((protocol_rev . 14)
                              (engine . "rust-kernel")
                              (binary_fingerprint . "0000000000000000")
                              (started_at . ,(+ now 60.0))))
                 (older-start `((protocol_rev . 14)
                                (engine . "rust-kernel")
                                (started_at . ,(- now 120.0))))
                 (py-fallback `((protocol_rev . 14)
                                (engine . "python-fallback")
                                (started_at . ,(+ now 60.0)))))
            (should (and (stringp bfp) (= (length bfp) 16)))
            (should-not (egfx-mesh--broker-stale-p fresh fake-bin))
            (should (egfx-mesh--broker-stale-p wrong-bfp fake-bin))
            (should (egfx-mesh--broker-stale-p older-start fake-bin))
            (should (egfx-mesh--broker-stale-p py-fallback fake-bin))))
      (ignore-errors (delete-file fake-bin)))))

(provide 'egfx-mesh-tests)
;;; egfx-mesh-tests.el ends here
