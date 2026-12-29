;;; egfx-mesh-client.el --- Async NDJSON-RPC client for egfx-meshd -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Connects Emacs asynchronously to the local `egfx-meshd' Rust Node Kernel
;; over a Unix domain socket (macOS/Linux) or authenticated loopback TCP
;; socket (Windows), sharing the unified runtime directory with `egfx-browser'
;; and `egaf-mesh' so every machine runs a single ~8 MB daemon.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'subr-x)

(defgroup egfx-mesh nil
  "Multi-machine P2P persistent terminal, VFS, routing, and Agent runtime."
  :group 'tools
  :prefix "egfx-mesh-")

(defcustom egfx-mesh-default-node "local"
  "Default target node (`\"local\"' or a remote host like `\"lightos\"')."
  :type 'string
  :group 'egfx-mesh)

(defcustom egfx-mesh-oauth-auto-open t
  "When non-nil, open CLI OAuth URLs automatically in the browser."
  :type 'boolean
  :group 'egfx-mesh)

(defcustom egfx-mesh-open-url-function #'egfx-mesh--default-open-url
  "Function `(URL &optional NODE)' opening OAuth links, ports, and views.
Automatically upgraded by `egfx-browser' when loaded to open at 120 FPS."
  :type 'function
  :group 'egfx-mesh)

(defcustom egfx-mesh-focus-tab-function nil
  "Optional function `(TAB-ID &optional SESSION-ID URL)' focusing a tab."
  :type '(choice (const nil) function)
  :group 'egfx-mesh)

(defcustom egfx-mesh-close-tab-function nil
  "Optional function `(TAB-ID &optional SESSION-ID)' closing a browser tab."
  :type '(choice (const nil) function)
  :group 'egfx-mesh)

(defvar egfx-mesh-event-hook nil
  "Abnormal hook called with `(TOPIC DATA)' for every live Mesh Kernel event.")

(defvar egfx-mesh-remote-changed-hook nil
  "Abnormal hook `(ACTION HOST RESULT)' run on global Mesh connect/disconnect.")

(defvar egfx-mesh-node-changed-hook nil
  "Abnormal hook `(NODE)' run whenever the active Mesh machine target changes.")

(defvar egfx-mesh-active-node nil
  "Explicitly chosen active target node (`\"local\"' or remote host), or nil.")

(defvar egfx-mesh--host-history nil
  "Minibuffer history for remote SSH/P2P host names.")

(defvar egfx-mesh--proc nil
  "Live socket connection to local `egfx-meshd'.")

(defvar egfx-mesh--authed nil
  "Non-nil once `client.hello' succeeded on `egfx-mesh--proc'.")

(defvar egfx-mesh--rx-buf ""
  "Partial line buffer for incoming NDJSON frames.")

(defvar egfx-mesh--seq 0
  "Monotonic JSON-RPC request counter.")

(defvar egfx-mesh--last-event-seq 0
  "Highest event sequence received from `egfx-meshd'.")

(defvar egfx-mesh--pending (make-hash-table :test #'eql)
  "Map of in-flight RPC `id' -> `(ON-OK . ON-ERR)'.")

(defvar egfx-mesh--client-id
  (format "mesh_emacs_%d_%04x" (emacs-pid) (random 65535))
  "Unique client identifier for this Emacs process.")

(defvar egfx-mesh--auto-install-attempted nil
  "Non-nil once on-demand `egfx-install-native' for `egfx-mesh' ran.")

(defvar egfx-mesh--binary-fingerprint-cache nil
  "Cached `(STAMP . HEX16)' for `egfx-mesh--binary-fingerprint'.")

(declare-function egfx-browser-open "egfx-browser" (&optional url other-window))
(declare-function egfx-native-find-module "egfx" (package &optional explicit-file root-dir))
(declare-function egfx-install-native "egfx" (package &optional force expected-sha256))
(declare-function egfx-mesh-open-pty "egfx-mesh-term"
                  (node pty-id &optional label command cwd is-agent))
(declare-function eww "eww" (url &optional arg buffer))

(defun egfx-mesh--default-open-url (url &optional node)
  "Open URL inside Emacs via 120 FPS `egfx-browser' (or built-in `eww').
Never spawns an external OS browser."
  (unless (and (not (eq egfx-mesh-open-url-function #'egfx-mesh--default-open-url))
               (functionp egfx-mesh-open-url-function))
    (require 'egfx-browser nil t))
  (cond
   ((and (not (eq egfx-mesh-open-url-function #'egfx-mesh--default-open-url))
         (functionp egfx-mesh-open-url-function))
    (funcall egfx-mesh-open-url-function url node))
   ((fboundp 'egfx-browser-open)
    (egfx-browser-open url))
   (t
    (eww url))))

(defun egfx-mesh--package-root ()
  "Locate the `packages/egfx-mesh' root directory."
  (let ((f (or (locate-library "egfx-mesh")
               (locate-library "egfx-mesh-client")
               load-file-name
               buffer-file-name)))
    (when (stringp f)
      (let ((d (file-name-directory (file-truename f))))
        (if (string= (file-name-nondirectory (directory-file-name d)) "lisp")
            (file-name-directory (directory-file-name d))
          d)))))

(defun egfx-mesh--daemon-binary ()
  "Return path to `native/egfx-meshd' (cached prebuilt or source-built), or nil."
  (let* ((root (egfx-mesh--package-root))
         (ext (if (eq system-type 'windows-nt) ".exe" ""))
         (prebuilt (and (fboundp 'egfx-native-find-module)
                        (ignore-errors (egfx-native-find-module 'egfx-mesh nil root))))
         (cands
          (delq nil
                (list (and root (expand-file-name (concat "native/egfx-meshd" ext) root))
                      prebuilt
                      (and root (expand-file-name
                                 (concat "../../apps/egfx-browser/native/egfx-browserd" ext)
                                 root))))))
    (or (cl-find-if #'file-executable-p cands)
        (when (and (not noninteractive)
                   (display-graphic-p)
                   (not egfx-mesh--auto-install-attempted)
                   (or (fboundp 'egfx-install-native)
                       (and (require 'egfx nil t)
                            (fboundp 'egfx-install-native)))
                   (bound-and-true-p egfx-install-auto-native)
                   (not (eq (bound-and-true-p egfx-default-backend) 'mock)))
          (setq egfx-mesh--auto-install-attempted t)
          (let ((dl (ignore-errors (egfx-install-native 'egfx-mesh))))
            (and (stringp dl) (file-executable-p dl) dl))))))

(defun egfx-mesh--cli-binary ()
  "Return path to `bin/egfx-mesh' (POSIX) or `egfx-meshd' when daemon exists."
  (when-let* ((daemon (egfx-mesh--daemon-binary)))
    (let* ((root (egfx-mesh--package-root))
           (script (and root (expand-file-name "bin/egfx-mesh" root))))
      (if (and (not (eq system-type 'windows-nt))
               script
               (file-executable-p script))
          script
        daemon))))

(defun egfx-mesh--runtime-dir ()
  "Return the unified `0700' runtime directory shared with `egfx-meshd'."
  (let* ((explicit (getenv "EGFX_BROWSER_RUNTIME_DIR"))
         (dir
          (cond
           ((and explicit (not (string-empty-p explicit)))
            (expand-file-name explicit))
           ((eq system-type 'windows-nt)
            (expand-file-name "egfx-browser"
                              (or (getenv "LOCALAPPDATA") temporary-file-directory)))
           (t
            (let* ((xdg (getenv "XDG_RUNTIME_DIR"))
                   (cand (if (and xdg (file-directory-p xdg))
                             (expand-file-name "egfx-browser" xdg)
                           (expand-file-name ".cache/egfx-browser" "~")))
                   (sock (expand-file-name "broker.sock" cand)))
              (if (>= (string-bytes sock) 96)
                  (expand-file-name (format "egfx-browser-%d" (user-uid))
                                    temporary-file-directory)
                cand))))))
    (ignore-errors
      (make-directory dir t)
      (unless (eq system-type 'windows-nt)
        (set-file-modes dir #o700)))
    dir))

(defun egfx-mesh--store-dir ()
  "Return default SQLite WAL store directory for `egfx-meshd'."
  (let ((explicit (getenv "EGFX_BROWSER_STORE_DIR")))
    (if (and explicit (not (string-empty-p explicit)))
        (expand-file-name explicit)
      (expand-file-name "egfx-browser/profile" user-emacs-directory))))

(defun egfx-mesh--pid-alive-p (pid)
  "Return non-nil when local OS process PID is alive."
  (and (integerp pid)
       (> pid 0)
       (or (= pid (emacs-pid))
           (eq (signal-process pid 0) 0)
           (member pid (list-system-processes)))))

(defun egfx-mesh--read-broker-info (&optional allow-missing-sock)
  "Read `<runtime-dir>/broker.json' if backed by a live local daemon & socket."
  (let ((f (expand-file-name "broker.json" (egfx-mesh--runtime-dir))))
    (when (file-readable-p f)
      (condition-case nil
          (let* ((raw (with-temp-buffer
                        (insert-file-contents f)
                        (buffer-string)))
                 (obj (json-parse-string raw :object-type 'alist))
                 (pid (alist-get 'pid obj))
                 (tr (alist-get 'transport obj))
                 (addr (alist-get 'address obj)))
            (when (and (egfx-mesh--pid-alive-p pid)
                       (or allow-missing-sock
                           (not (equal tr "unix"))
                           (and (stringp addr) (file-exists-p addr))))
              obj))
        (error nil)))))

(defun egfx-mesh--browser-app-root ()
  "Locate installed `egfx-browser' root directory for `code_fingerprint' parity."
  (let ((lib (ignore-errors (locate-library "egfx-browser"))))
    (when (and (stringp lib) (not (string-suffix-p ".eln" lib)))
      (let* ((dir (file-name-directory (file-truename lib)))
             (root (if (string= (file-name-nondirectory (directory-file-name dir)) "lisp")
                       (file-name-directory (directory-file-name dir))
                     dir)))
        (when (file-directory-p root)
          (directory-file-name (expand-file-name root)))))))

(defun egfx-mesh--binary-fingerprint (bin-path)
  "Compute cached 16-hex SHA-256 fingerprint of executable BIN-PATH, or nil."
  (when (and (stringp bin-path) (file-readable-p bin-path))
    (let* ((attrs (file-attributes bin-path))
           (stamp (and attrs
                       (list bin-path
                             (file-attribute-size attrs)
                             (file-attribute-modification-time attrs)))))
      (when stamp
        (if (and egfx-mesh--binary-fingerprint-cache
                 (equal (car egfx-mesh--binary-fingerprint-cache) stamp))
            (cdr egfx-mesh--binary-fingerprint-cache)
          (let ((fp (with-temp-buffer
                      (set-buffer-multibyte nil)
                      (let ((coding-system-for-read 'binary))
                        (insert-file-contents-literally bin-path))
                      (substring (secure-hash 'sha256 (current-buffer)) 0 16))))
            (setq egfx-mesh--binary-fingerprint-cache (cons stamp fp))
            fp))))))

(defun egfx-mesh--broker-stale-p (info &optional bin-path)
  "Return non-nil when running daemon INFO predates current `egfx-meshd' binary."
  (when info
    (let* ((rev (or (alist-get 'protocol_rev info) 0))
           (eng (alist-get 'engine info))
           (bfp (alist-get 'binary_fingerprint info))
           (started (or (alist-get 'started_at info) 0))
           (bin (or bin-path
                    (let ((egfx-mesh--auto-install-attempted t))
                      (egfx-mesh--daemon-binary))))
           (attrs (and (stringp bin) (file-exists-p bin) (file-attributes bin))))
      (or (not (integerp rev))
          (< rev 14)
          (not (equal eng "rust-kernel"))
          (and (stringp bin)
               (stringp bfp)
               (not (string-empty-p bfp))
               (when-let* ((local-bfp (egfx-mesh--binary-fingerprint bin)))
                 (not (equal bfp local-bfp))))
          (and attrs
               (numberp started)
               (> started 0)
               (> (float-time (file-attribute-modification-time attrs))
                  (+ started 0.5)))))))

(defun egfx-mesh--spawn-daemon ()
  "Spawn or hot-upgrade `egfx-meshd' in background and return `broker.json'."
  (when-let* ((bin (egfx-mesh--daemon-binary)))
    (let* ((app-root (egfx-mesh--browser-app-root))
           (default-directory
            (if app-root
                (file-name-as-directory app-root)
              (file-name-as-directory (expand-file-name "~" "/"))))
           (process-environment
            (if app-root
                (cons (concat "EGFX_BROWSER_APP_ROOT=" app-root)
                      process-environment)
              process-environment))
           (rdir (egfx-mesh--runtime-dir))
           (sdir (egfx-mesh--store-dir)))
      (make-directory sdir t)
      (ignore-errors
        (call-process bin nil nil nil
                      "ctl"
                      "--runtime-dir" rdir
                      "--store-dir" sdir
                      "--json"
                      "check"))
      (or (egfx-mesh--read-broker-info)
          (progn
            (when-let* ((stale (egfx-mesh--read-broker-info t))
                        (spid (alist-get 'pid stale)))
              (ignore-errors (signal-process spid 'TERM))
              (sleep-for 0.08))
            (call-process bin nil 0 nil
                          "daemon"
                          "--runtime-dir" rdir
                          "--store-dir" sdir)
            (let ((deadline (+ (float-time) 3.0))
                  (info nil))
              (while (and (null info) (< (float-time) deadline))
                (sleep-for 0.04)
                (setq info (egfx-mesh--read-broker-info)))
              info))))))

(defun egfx-mesh-connected-p ()
  "Return non-nil when connected and authenticated to `egfx-meshd'."
  (and egfx-mesh--proc
       (process-live-p egfx-mesh--proc)
       egfx-mesh--authed
       t))

(defun egfx-mesh--send-json (alist)
  "Serialize ALIST as single-line UTF-8 NDJSON to `egfx-mesh--proc'."
  (when (and egfx-mesh--proc (process-live-p egfx-mesh--proc))
    (let ((json-encoding-pretty-print nil))
      (process-send-string egfx-mesh--proc (concat (json-encode alist) "\n")))))

(defun egfx-mesh-rpc-async (method params &optional on-ok on-err)
  "Send JSON-RPC 2.0 METHOD with PARAMS asynchronously to `egfx-meshd'."
  (let ((id (cl-incf egfx-mesh--seq)))
    (when (or on-ok on-err)
      (puthash id (cons on-ok on-err) egfx-mesh--pending))
    (egfx-mesh--send-json
     `(("jsonrpc" . "2.0")
       ("id" . ,id)
       ("method" . ,method)
       ("params" . ,(or params (make-hash-table :test #'equal)))))
    id))

(defun egfx-mesh--handle-event (ev)
  "Dispatch incoming Mesh event EV (`seq', `topic', `data')."
  (let ((seq (or (alist-get 'seq ev) 0))
        (topic (or (alist-get 'topic ev) ""))
        (data (alist-get 'data ev)))
    (when (> seq egfx-mesh--last-event-seq)
      (setq egfx-mesh--last-event-seq seq))
    (pcase topic
      ("bridge.present"
       (let* ((url (alist-get 'url data))
              (canon (alist-get 'canonical_url data))
              (target-u (if (and (stringp canon) (not (string-empty-p canon)))
                            canon
                          url))
              (node (alist-get 'node data)))
         (when (and (stringp target-u) (not (string-empty-p target-u)))
           (run-at-time
            0 nil
            (lambda ()
              (funcall egfx-mesh-open-url-function target-u node))))))
      ("clip.updated"
       (let ((txt (alist-get 'text data))
             (src (alist-get 'source_node data)))
         (when (and (stringp txt)
                    (not (string-empty-p txt))
                    (not (equal txt (ignore-errors (current-kill 0 t)))))
           (kill-new txt)
           (unless noninteractive
             (message "Mesh clipboard synced from %s (%d chars)"
                      (or src "peer") (length txt))))))
      ("pty.oauth"
       (let ((url (alist-get 'url data))
             (node (alist-get 'node data)))
         (when (and (stringp url) (not (string-empty-p url)))
           (if (and egfx-mesh-oauth-auto-open (not noninteractive))
               (run-at-time
                0 nil
                (lambda ()
                  (message "Mesh [%s]: opening CLI login URL in browser..."
                           (or node "local"))
                  (funcall egfx-mesh-open-url-function url node)))
             (message "Mesh [%s] login URL ready: %s" (or node "local") url))))))
    (run-hook-with-args 'egfx-mesh-event-hook topic data)))

(defun egfx-mesh--filter (_proc chunk)
  "Consume incoming NDJSON CHUNK from `egfx-meshd'."
  (setq egfx-mesh--rx-buf (concat egfx-mesh--rx-buf chunk))
  (let ((pos nil))
    (while (setq pos (string-search "\n" egfx-mesh--rx-buf))
      (let ((line (string-trim (substring egfx-mesh--rx-buf 0 pos))))
        (setq egfx-mesh--rx-buf (substring egfx-mesh--rx-buf (1+ pos)))
        (when (not (string-empty-p line))
          (when-let* ((msg (ignore-errors
                             (json-parse-string line
                                                :object-type 'alist
                                                :false-object nil
                                                :null-object nil))))
            (let ((id (alist-get 'id msg))
                  (method (alist-get 'method msg)))
              (cond
               ((equal method "event")
                (egfx-mesh--handle-event (alist-get 'params msg)))
               ((integerp id)
                (when-let* ((cbs (gethash id egfx-mesh--pending)))
                  (remhash id egfx-mesh--pending)
                  (if-let* ((err (alist-get 'error msg)))
                      (when (cdr cbs) (funcall (cdr cbs) err))
                    (when (car cbs) (funcall (car cbs) (alist-get 'result msg))))))))))))))

(defun egfx-mesh--sentinel (_proc _event)
  "Clean up socket state when `egfx-meshd' disconnects."
  (setq egfx-mesh--proc nil
        egfx-mesh--authed nil
        egfx-mesh--rx-buf "")
  (let ((pending nil))
    (maphash (lambda (_k v) (push v pending)) egfx-mesh--pending)
    (clrhash egfx-mesh--pending)
    (dolist (cbs pending)
      (when (cdr cbs)
        (ignore-errors
          (funcall (cdr cbs) '((message . "Mesh daemon disconnected"))))))))

(defun egfx-mesh-ensure-connected (&optional spawn)
  "Ensure socket connection to `egfx-meshd', spawning it when SPAWN is non-nil.
Automatically hot-upgrades a running `egfx-meshd' when the on-disk daemon
binary has been updated."
  (if (egfx-mesh-connected-p)
      t
    (let* ((default-directory (file-name-as-directory (expand-file-name "~" "/")))
           (raw (egfx-mesh--read-broker-info))
           (stale-p (and raw (egfx-mesh--broker-stale-p raw)))
           (info (cond
                  ((and raw (not stale-p)) raw)
                  ((or spawn
                       (and stale-p
                            (let ((egfx-mesh--auto-install-attempted t))
                              (egfx-mesh--daemon-binary))))
                   (or (egfx-mesh--spawn-daemon) raw))
                  (raw raw)
                  (t nil))))
      (when info
        (condition-case nil
            (let* ((tr (alist-get 'transport info))
                   (addr (alist-get 'address info))
                   (tok (alist-get 'token info))
                   (proc (if (equal tr "tcp")
                             (let* ((ps (split-string addr ":"))
                                    (h (car ps))
                                    (p (string-to-number (cadr ps))))
                               (make-network-process
                                :name "egfx-mesh"
                                :host h :service p
                                :coding 'utf-8-unix :noquery t
                                :filter #'egfx-mesh--filter
                                :sentinel #'egfx-mesh--sentinel))
                           (make-network-process
                            :name "egfx-mesh"
                            :family 'local :service addr
                            :coding 'utf-8-unix :noquery t
                            :filter #'egfx-mesh--filter
                            :sentinel #'egfx-mesh--sentinel))))
              (setq egfx-mesh--proc proc
                    egfx-mesh--rx-buf ""
                    egfx-mesh--authed nil)
              (let ((done nil))
                (egfx-mesh-rpc-async
                 "client.hello"
                 `(("token" . ,tok)
                   ("client_id" . ,egfx-mesh--client-id)
                   ("label" . "emacs-mesh")
                   ("kind" . "mesh")
                   ("pid" . ,(emacs-pid))
                   ("session_id" . "default"))
                 (lambda (res)
                   (setq egfx-mesh--authed t
                         egfx-mesh--last-event-seq (or (alist-get 'latest_seq res) 0))
                   (egfx-mesh-rpc-async
                    "events.subscribe"
                    `(("since_seq" . ,egfx-mesh--last-event-seq))
                    (lambda (_) (setq done t))
                    (lambda (_) (setq done t))))
                 (lambda (_) (setq done t)))
                (let ((dl (+ (float-time) 1.5)))
                  (while (and (not done) (< (float-time) dl) (process-live-p proc))
                    (accept-process-output proc 0.02)))
                (egfx-mesh-connected-p)))
          (error
           (when (and egfx-mesh--proc (process-live-p egfx-mesh--proc))
             (delete-process egfx-mesh--proc))
           (setq egfx-mesh--proc nil egfx-mesh--authed nil)
           nil))))))

(defun egfx-mesh--rpc-sync-raw (method params &optional timeout-sec)
  "Call `egfx-meshd' METHOD synchronously, returning `(OK-P . RESULT-OR-ERR)'."
  (unless (egfx-mesh-ensure-connected t)
    (error "Could not connect to egfx-meshd"))
  (let ((done nil)
        (res nil)
        (err nil)
        (proc egfx-mesh--proc)
        (dl (+ (float-time) (or timeout-sec 6.0))))
    (egfx-mesh-rpc-async
     method params
     (lambda (r) (setq res r done t))
     (lambda (e) (setq err e done t)))
    (while (and (not done) (< (float-time) dl) proc (process-live-p proc))
      (accept-process-output proc 0.02))
    (cond
     (err (cons nil err))
     ((not done) (error "Mesh RPC `%s' timed out" method))
     (t (cons t res)))))

(defun egfx-mesh-rpc-sync (method params &optional timeout-sec)
  "Call `egfx-meshd' METHOD synchronously with bounded wait TIMEOUT-SEC."
  (let ((pair (egfx-mesh--rpc-sync-raw method params timeout-sec)))
    (if (car pair)
        (cdr pair)
      (error "%s" (or (alist-get 'message (cdr pair)) "Mesh RPC error")))))

(defun egfx-mesh--live-remotes-alist ()
  "Return list of live remote gateway alists from `<runtime-dir>/remotes.json'."
  (let ((out nil)
        (f (expand-file-name "remotes.json" (egfx-mesh--runtime-dir))))
    (when (file-readable-p f)
      (ignore-errors
        (let* ((obj (json-parse-string
                     (with-temp-buffer (insert-file-contents f) (buffer-string))
                     :object-type 'alist))
               (rems (alist-get 'remotes obj)))
          (dolist (kv rems)
            (let* ((it (cdr kv))
                   (h (alist-get 'host it))
                   (pid (or (alist-get 'gateway_pid it)
                            (alist-get 'ssh_pid it))))
              (when (and (stringp h) (not (string-empty-p h))
                         (egfx-mesh--pid-alive-p pid))
                (push it out)))))))
    (nreverse out)))

(defun egfx-mesh--live-node-names ()
  "Return list of `\"local\"' plus active connected remote host names."
  (let ((names (list "local")))
    (dolist (it (egfx-mesh--live-remotes-alist))
      (when-let* ((h (alist-get 'host it)))
        (cl-pushnew h names :test #'equal)))
    (nreverse names)))

(defun egfx-mesh-live-nodes ()
  "Return `(\"local\" ...)' list of active local and connected Mesh hosts."
  (egfx-mesh--live-node-names))

(defun egfx-mesh-ssh-config-entries ()
  "Parse concrete `Host' entries from `~/.ssh/config' as plists.
Each entry has `:alias', `:hostname', `:user', and `:port'."
  (let ((cfg (expand-file-name "~/.ssh/config"))
        (entries nil)
        (seen (make-hash-table :test #'equal))
        (cur-aliases nil)
        (cur-hn nil)
        (cur-user nil)
        (cur-port nil))
    (cl-flet ((flush ()
                (dolist (al (nreverse cur-aliases))
                  (unless (gethash al seen)
                    (puthash al t seen)
                    (push (list :alias al
                                :hostname (or cur-hn "")
                                :user (or cur-user "")
                                :port (or cur-port "22"))
                          entries)))
                (setq cur-aliases nil cur-hn nil cur-user nil cur-port nil)))
      (when (file-readable-p cfg)
        (with-temp-buffer
          (insert-file-contents cfg)
          (goto-char (point-min))
          (while (not (eobp))
            (let ((ln (string-trim
                       (replace-regexp-in-string
                        "#.*\\'" ""
                        (buffer-substring-no-properties
                         (line-beginning-position) (line-end-position))))))
              (cond
               ((string-empty-p ln) nil)
               ((let ((case-fold-search t))
                  (string-match "\\`Host[ \t=]+\\(.+\\)\\'" ln))
                (flush)
                (dolist (tok (split-string (match-string 1 ln) "[ \t]+" t))
                  (unless (or (string-match-p "[*?]" tok)
                              (string-prefix-p "!" tok))
                    (push tok cur-aliases))))
               ((and cur-aliases
                     (let ((case-fold-search t))
                       (string-match "\\`HostName[ \t=]+\\([^ \t]+\\)" ln)))
                (setq cur-hn (match-string 1 ln)))
               ((and cur-aliases
                     (let ((case-fold-search t))
                       (string-match "\\`User[ \t=]+\\([^ \t]+\\)" ln)))
                (setq cur-user (match-string 1 ln)))
               ((and cur-aliases
                     (let ((case-fold-search t))
                       (string-match "\\`Port[ \t=]+\\([0-9]+\\)" ln)))
                (setq cur-port (match-string 1 ln)))))
            (forward-line 1))
          (flush))))
    (nreverse entries)))

(defun egfx-mesh--ssh-config-hosts ()
  "Extract concrete `Host' aliases from `~/.ssh/config' for completion."
  (mapcar (lambda (e) (plist-get e :alias))
          (egfx-mesh-ssh-config-entries)))

(defun egfx-mesh-current-node ()
  "Return the unified active target node (`\"local\"' or connected remote)."
  (let* ((live (egfx-mesh--live-node-names))
         (remotes (remove "local" live)))
    (cond
     ((and (stringp egfx-mesh-active-node)
           (not (string-empty-p egfx-mesh-active-node)))
      egfx-mesh-active-node)
     (remotes (car remotes))
     (t (or egfx-mesh-default-node "local")))))

(defun egfx-mesh-set-active-node (node)
  "Set global active target NODE (`\"local\"' or remote host) across Mesh."
  (let ((norm (if (or (null node) (string-empty-p node)) nil node)))
    (unless (equal egfx-mesh-active-node norm)
      (setq egfx-mesh-active-node norm)
      (run-hook-with-args 'egfx-mesh-node-changed-hook (or norm "local")))
    egfx-mesh-active-node))

(defun egfx-mesh-switch-target (&optional node)
  "Cycle or select the active default target NODE (`local' <-> remote host)."
  (interactive)
  (let* ((live (egfx-mesh--live-node-names))
         (cur (egfx-mesh-current-node))
         (next
          (cond
           ((and (stringp node) (not (string-empty-p node))) node)
           ((<= (length live) 1) "local")
           ((= (length live) 2)
            (if (equal cur (car live)) (cadr live) (car live)))
           (t
            (completing-read (format "Switch active target [%s]: " cur)
                             live nil t nil nil cur)))))
    (egfx-mesh-set-active-node next)
    (when (called-interactively-p 'any)
      (message "Mesh active target -> %s" next))
    next))

(defun egfx-mesh--read-node (prompt &optional default)
  "Prompt for a target Mesh node using PROMPT and optional DEFAULT."
  (let* ((cands (egfx-mesh--live-node-names))
         (def (or default (egfx-mesh-current-node))))
    (completing-read (format "%s [%s]: " prompt def) cands nil nil nil nil def)))

(defun egfx-mesh--target-node (prompt &optional force-prompt)
  "Return `(egfx-mesh-current-node)', prompting only on `C-u' or FORCE-PROMPT."
  (if (or force-prompt current-prefix-arg)
      (egfx-mesh--read-node prompt)
    (egfx-mesh-current-node)))

(defun egfx-mesh--show-report (buf-name lines)
  "Display LINES in a read-only `special-mode' buffer BUF-NAME."
  (let ((buf (get-buffer-create buf-name)))
    (with-current-buffer buf
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert (mapconcat #'identity lines "\n") "\n"))
      (special-mode)
      (goto-char (point-min)))
    (pop-to-buffer buf)
    buf))

;; ---------------------------------------------------------------------------
;; Public Node, Route, Projection & Browser Eye Commands
;; ---------------------------------------------------------------------------

(defun egfx-mesh--auth-required-p (err)
  "Return non-nil when JSON-RPC error alist ERR requests one-time SSH password."
  (let ((data (alist-get 'data err)))
    (or (equal (alist-get 'error data) "auth_required")
        (equal (alist-get 'need data) "ssh_password"))))

(defun egfx-mesh--wipe-secret (s)
  "Overwrite password string S in memory after transmission."
  (when (stringp s)
    (ignore-errors (fillarray s 0))))

(defun egfx-mesh-read-connect-host ()
  "Prompt for a remote machine address (`name', `user@ip', or `user@ip:port')."
  (let* ((live (remove "local" (egfx-mesh--live-node-names)))
         (ssh-hosts (egfx-mesh--ssh-config-hosts))
         (cands (delete-dups (append live egfx-mesh--host-history ssh-hosts)))
         (def (or (car egfx-mesh--host-history) (car live) (car cands)))
         (prompt (if def
                     (format "Connect machine (name or user@ip[:port]) [%s]: " def)
                   "Connect machine (e.g. dgx or ubuntu@192.168.1.50[:2222]): "))
         (picked (string-trim
                  (completing-read prompt cands nil nil nil
                                   'egfx-mesh--host-history def))))
    (when (string-empty-p picked)
      (user-error "Machine address cannot be empty"))
    picked))

(defun egfx-mesh--finish-connect (clean-host res interactive-p)
  "Activate connected remote HOST from `remote.connect' RES and notify hooks."
  (let* ((rem (alist-get 'remote res))
         (real-host (or (alist-get 'host rem) clean-host)))
    (setq egfx-mesh-active-node real-host)
    (run-hook-with-args 'egfx-mesh-remote-changed-hook
                        'connect real-host res)
    (when interactive-p
      (message "Connected to %s [%s, %sms] — remote service ready"
               real-host
               (or (alist-get 'active_path rem)
                   (alist-get 'transport rem)
                   "p2p")
               (or (alist-get 'rtt_ms rem) "-")))
    res))

(defun egfx-mesh-connect-async (host &optional egress on-ok on-err ssh-password)
  "Asynchronously provision and connect remote HOST with one-time password pairing."
  (let ((clean-host (string-trim (or host "")))
        (eff-egress (or egress "split")))
    (when (string-empty-p clean-host)
      (user-error "Machine address cannot be empty"))
    (if (not (egfx-mesh-ensure-connected t))
        (progn
          (when (functionp on-err)
            (funcall on-err "Could not start local egfx-meshd daemon"))
          nil)
      (let ((params `(("host" . ,clean-host)
                      ("egress_mode" . ,eff-egress)
                      ("transport" . "auto")
                      ("activate" . t))))
        (when (and (stringp ssh-password) (not (string-empty-p ssh-password)))
          (push (cons "ssh_password" ssh-password) params))
        (prog1
            (egfx-mesh-rpc-async
             "remote.connect"
             params
             (lambda (res)
               (let* ((rem (alist-get 'remote res))
                      (real-host (or (alist-get 'host rem) clean-host)))
                 (egfx-mesh--finish-connect clean-host res nil)
                 (when (functionp on-ok)
                   (funcall on-ok real-host res))))
             (lambda (err)
               (if (and (null ssh-password)
                        (not noninteractive)
                        (egfx-mesh--auth-required-p err))
                   (run-at-time
                    0 nil
                    (lambda ()
                      (condition-case nil
                          (let ((pw (read-passwd
                                     (format "SSH password for %s (one-time setup, auto-installs SSH key & service): "
                                             clean-host))))
                            (if (string-empty-p pw)
                                (when (functionp on-err)
                                  (funcall on-err "SSH password authentication canceled"))
                              (egfx-mesh-connect-async
                               clean-host eff-egress on-ok on-err pw)))
                        (quit
                         (when (functionp on-err)
                           (funcall on-err "Connection canceled"))))))
                 (when (functionp on-err)
                   (funcall on-err (or (alist-get 'message err)
                                       "Remote connection failed"))))))
          (egfx-mesh--wipe-secret ssh-password))))))

(defun egfx-mesh-connect (host &optional egress)
  "Connect local Mesh node, browser, and terminals globally to remote HOST.
Zero-preinstall: accepts `alias', `ip', `user@ip', or `user@ip:port',
automatically deploys and starts the remote Mesh service, and if the server
has no SSH public key configured yet, asks for your SSH password once to
install your SSH key automatically."
  (interactive
   (list (egfx-mesh-read-connect-host)
         (if current-prefix-arg
             (completing-read "Network route: " '("split" "full")
                              nil t nil nil "split")
           "split")))
  (let* ((clean-host (string-trim (or host "")))
         (eff-egress (or egress "split")))
    (when (string-empty-p clean-host)
      (user-error "Machine address cannot be empty"))
    (let ((pair (egfx-mesh--rpc-sync-raw
                 "remote.connect"
                 `(("host" . ,clean-host)
                   ("egress_mode" . ,eff-egress)
                   ("transport" . "auto")
                   ("activate" . t))
                 22.0)))
      (when (and (not (car pair))
                 (not noninteractive)
                 (egfx-mesh--auth-required-p (cdr pair)))
        (let ((pw (read-passwd
                   (format "SSH password for %s (one-time setup, auto-installs SSH key & service): "
                           clean-host))))
          (when (string-empty-p pw)
            (user-error "SSH password cannot be empty"))
          (unwind-protect
              (setq pair
                    (egfx-mesh--rpc-sync-raw
                     "remote.connect"
                     `(("host" . ,clean-host)
                       ("ssh_password" . ,pw)
                       ("egress_mode" . ,eff-egress)
                       ("transport" . "auto")
                       ("activate" . t))
                     25.0))
            (egfx-mesh--wipe-secret pw))))
      (unless (car pair)
        (error "%s" (or (alist-get 'message (cdr pair))
                        "Remote connection failed")))
      (egfx-mesh--finish-connect
       clean-host (cdr pair) (called-interactively-p 'any)))))

(defun egfx-mesh-disconnect (&optional host)
  "Disconnect remote Mesh node HOST globally across terminal, files & browser."
  (interactive
   (let ((remotes (remove "local" (egfx-mesh--live-node-names))))
     (unless remotes
       (user-error "No connected remote hosts"))
     (list (if (= (length remotes) 1)
               (car remotes)
             (completing-read "Disconnect remote host: "
                              (append remotes '("all")) nil t)))))
  (let* ((target (or host "all"))
         (res (egfx-mesh-rpc-sync
               "remote.disconnect"
               `(("host" . ,target))
               8.0))
         (rem-after (remove "local" (egfx-mesh--live-node-names))))
    (when (or (equal target "all")
              (equal target egfx-mesh-active-node))
      (setq egfx-mesh-active-node (car rem-after)))
    (run-hook-with-args 'egfx-mesh-remote-changed-hook
                        'disconnect target res)
    (when (called-interactively-p 'any)
      (message "Disconnected %s (active target -> %s)"
               target (egfx-mesh-current-node)))
    res))

(defun egfx-mesh-nodes ()
  "Fetch multi-node cluster telemetry and display summary interactively."
  (interactive)
  (let* ((res (egfx-mesh-rpc-sync "mesh.telemetry" nil 6.0))
         (nodes (append (alist-get 'nodes res) nil))
         (ptys (append (alist-get 'ptys res) nil))
         (routes (append (alist-get 'routes res) nil)))
    (when (called-interactively-p 'any)
      (let ((lines
             (list (format "Emacs Mesh Cluster  [Nodes: %d | Persistent PTYs: %d | Routes: %d]"
                           (length nodes) (length ptys) (length routes))
                   (format "Smart Router Proxy: %s"
                           (or (alist-get 'router_proxy res) "(none)"))
                   (make-string 82 ?=)
                   (format "%-16s %-10s %-8s %-10s %-18s %s"
                           "NODE" "LINK" "RTT" "CPU" "MEMORY" "PORTS")
                   (make-string 82 ?-))))
        (dolist (n nodes)
          (let* ((ports (append (alist-get 'dev_ports n) nil))
                 (pstr (if ports
                           (mapconcat (lambda (p) (format ":%s" (alist-get 'port p)))
                                      ports ",")
                         "-")))
            (setq lines
                  (append lines
                          (list (format "%-16s %-10s %-8s %-10s %-18s %s"
                                        (or (alist-get 'node n) "local")
                                        (or (alist-get 'transport n) "local")
                                        (format "%sms" (or (alist-get 'rtt_ms n) 0))
                                        (format "%s%%" (or (alist-get 'cpu_pct n) 0))
                                        (format "%s/%s MB"
                                                (or (alist-get 'mem_used_mb n) 0)
                                                (or (alist-get 'mem_total_mb n) 0))
                                        pstr))))))
        (egfx-mesh--show-report "*Mesh Nodes*" lines)))
    res))

(defun egfx-mesh-route-add (pattern target-node &optional note)
  "Route domain wildcard, CIDR, or `:port' PATTERN through TARGET-NODE."
  (interactive
   (list (read-string "Domain, CIDR, or :port (e.g. 10.0.0.0/8 or *.internal): ")
         (egfx-mesh--read-node "Route via node")
         (read-string "Note (optional): ")))
  (let ((res (egfx-mesh-rpc-sync
              "route.add"
              `(("pattern" . ,pattern)
                ("target_node" . ,target-node)
                ("note" . ,(or note "")))
              4.0)))
    (when (called-interactively-p 'any)
      (message "Routed `%s' -> %s (proxy %s)"
               pattern target-node (or (alist-get 'router_proxy res) "")))
    res))

(defun egfx-mesh-route-remove (pattern)
  "Remove multi-node routing rule matching PATTERN or rule ID."
  (interactive
   (let* ((res (egfx-mesh-rpc-sync "route.list" nil 4.0))
          (rules (append (alist-get 'rules res) nil))
          (pats (mapcar (lambda (r) (alist-get 'pattern r)) rules)))
     (unless pats
       (user-error "No routing rules configured"))
     (list (completing-read "Remove route rule: " pats nil t))))
  (let ((res (egfx-mesh-rpc-sync "route.remove" `(("pattern" . ,pattern)) 4.0)))
    (when (called-interactively-p 'any)
      (message "Removed route rule `%s'" pattern))
    res))

(defun egfx-mesh-routes ()
  "Display configured multi-node domain/CIDR/port routing rules."
  (interactive)
  (let* ((res (egfx-mesh-rpc-sync "route.list" nil 4.0))
         (rules (append (alist-get 'rules res) nil)))
    (when (called-interactively-p 'any)
      (let ((lines
             (list (format "Mesh Smart Domain & CIDR Routes  [Proxy: %s]"
                           (or (alist-get 'router_proxy res) "-"))
                   (make-string 74 ?=))))
        (if (null rules)
            (setq lines (append lines '("  (no custom routes — use M-x egfx-mesh-route-add)")))
          (dolist (r rules)
            (setq lines
                  (append lines
                          (list (format "  %-26s -> %-14s %s"
                                        (or (alist-get 'pattern r) "")
                                        (or (alist-get 'target_node r) "")
                                        (or (alist-get 'note r) "")))))))
        (egfx-mesh--show-report "*Mesh Routes*" lines)))
    res))

(defun egfx-mesh-show (target &optional node)
  "Project local or remote file/URL TARGET into a 120 FPS browser view."
  (interactive
   (let ((nd (egfx-mesh--read-node "Show from node")))
     (list (read-string (format "File or URL on %s: " nd)) nd)))
  (egfx-mesh-rpc-sync
   "bridge.show"
   `(("node" . ,(or node "local"))
     ("target" . ,target)
     ("title" . ,target))
   10.0))

(defun egfx-mesh-eye (&optional url)
  "Inspect live Browser Eye diagnostics (JS errors, HTTP failures, overflow)."
  (interactive
   (list (string-trim (read-string "Filter URL (RET for all open dev pages): "))))
  (let* ((res (egfx-mesh-rpc-sync
               "eye.status"
               `(("url" . ,(or url ""))
                 ("live_audit" . t))
               6.0))
         (pages (append (alist-get 'pages res) nil)))
    (when (called-interactively-p 'any)
      (let ((lines
             (list (format "Browser Eye Diagnostics  [Healthy: %s | Console Errors: %s | Layout Issues: %s]"
                           (if (alist-get 'healthy res) "YES" "NO")
                           (or (alist-get 'console_error_count res) 0)
                           (or (alist-get 'layout_issue_count res) 0))
                   (make-string 82 ?=))))
        (if (null pages)
            (setq lines (append lines '("  (no browser pages audited yet)")))
          (dolist (pg pages)
            (setq lines
                  (append lines
                          (list (format "[%s] %s  (%s)"
                                        (if (alist-get 'healthy pg) "OK" "ISSUE")
                                        (or (alist-get 'title pg) "(Untitled)")
                                        (or (alist-get 'url pg) "")))))
            (dolist (ce (append (alist-get 'console_errors pg) nil))
              (setq lines (append lines (list (format "  ! JS Error: %s"
                                                      (or (alist-get 'message ce) ce))))))
            (dolist (nf (append (alist-get 'network_failures pg) nil))
              (setq lines (append lines (list (format "  ! HTTP %s: %s"
                                                      (or (alist-get 'status nf) "ERR")
                                                      (or (alist-get 'url nf) ""))))))
            (dolist (li (append (alist-get 'layout_issues pg) nil))
              (setq lines (append lines (list (format "  ! Layout [%s]: %s"
                                                      (or (alist-get 'kind li) "")
                                                      (or (alist-get 'detail li) ""))))))))
        (egfx-mesh--show-report "*Mesh Browser Eye*" lines)))
    res))

(defun egfx-mesh-mount-port (node port &optional local-port)
  "Mount remote NODE's PORT onto local `127.0.0.1' via P2P tunnel."
  (interactive
   (let* ((rems (remove "local" (egfx-mesh--live-node-names)))
          (nd (if rems
                  (completing-read "Mount port from remote machine: "
                                   rems nil t nil nil (car rems))
                (user-error "No connected remote machines")))
          (rp (read-number (format "Remote port on %s: " nd) 8000)))
     (list nd rp nil)))
  (let* ((params (append `(("host" . ,node) ("remote_port" . ,port))
                         (when (and (integerp local-port) (> local-port 0))
                           `(("local_port" . ,local-port)))))
         (res (egfx-mesh-rpc-sync "remote.mount_port" params 6.0)))
    (when (called-interactively-p 'any)
      (message "Mounted %s:%d -> http://127.0.0.1:%s"
               node port (alist-get 'local_port res)))
    res))

(defun egfx-mesh-unmount-port (node port)
  "Unmount local P2P port forward for remote NODE's PORT."
  (interactive
   (let* ((rems (remove "local" (egfx-mesh--live-node-names)))
          (nd (if rems
                  (completing-read "Unmount port from machine: "
                                   rems nil t nil nil (car rems))
                (user-error "No connected remote machines")))
          (rp (read-number (format "Remote port on %s to unmount: " nd) 8000)))
     (list nd rp)))
  (let ((res (egfx-mesh-rpc-sync
              "remote.unmount_port"
              `(("host" . ,node) ("remote_port" . ,port))
              6.0)))
    (when (called-interactively-p 'any)
      (message "Unmounted %s:%d" node port))
    res))

(defun egfx-mesh-start-service (&optional node cwd command port)
  "Start a managed web service on NODE in CWD and open it when HTTP-ready."
  (interactive
   (let* ((nd (egfx-mesh--target-node "Start web service on machine"))
          (dir (read-string (format "Project directory on %s [~]: " nd)
                            nil nil "~"))
          (cmd (string-trim
                (read-string
                 (format "Start command on %s (RET for auto npm/http.server): "
                         nd)))))
     (list nd dir cmd nil)))
  (let* ((eff-node (or node (egfx-mesh-current-node)))
         (res (egfx-mesh-rpc-sync
               "service.start"
               `(("node" . ,eff-node)
                 ("cwd" . ,(or cwd "~"))
                 ("command" . ,(or command ""))
                 ("port" . ,(or port 0)))
               15.0))
         (url (alist-get 'url res)))
    (when (and (stringp url) (not (string-empty-p url)))
      (funcall egfx-mesh-open-url-function url eff-node))
    res))

(defun egfx-mesh-broadcast (command &optional nodes cwd)
  "Execute COMMAND in parallel across Mesh NODES and show aligned output."
  (interactive
   (list (string-trim
          (read-string "Broadcast shell command across Mesh machines: "))
         nil "~"))
  (when (string-empty-p (string-trim (or command "")))
    (user-error "Broadcast command cannot be empty"))
  (let* ((res (egfx-mesh-rpc-sync
               "fleet.broadcast"
               `(("command" . ,command)
                 ("cwd" . ,(or cwd "~"))
                 ("nodes" . ,(vconcat (or nodes nil))))
               20.0))
         (items (append (alist-get 'results res) nil)))
    (when (called-interactively-p 'any)
      (let ((lines
             (list (format "Mesh Fleet Broadcast: `%s'  (%d machines, %sms)"
                           command (length items)
                           (or (alist-get 'duration_ms res) 0))
                   (make-string 78 ?=))))
        (dolist (it items)
          (let ((nd (or (alist-get 'node it) "node"))
                (ok (alist-get 'ok it))
                (ms (or (alist-get 'duration_ms it) 0))
                (out (string-trim
                      (concat (or (alist-get 'stdout it) "")
                              (let ((er (or (alist-get 'stderr it) "")))
                                (if (string-empty-p er) "" (concat "\n" er)))))))
            (setq lines
                  (append lines
                          (list (format "[%s] %s (%sms)"
                                        nd (if ok "OK" "ERR") ms)
                                (if (string-empty-p out) "  (no output)"
                                  (concat "  "
                                          (replace-regexp-in-string
                                           "\n" "\n  " out)))
                                "")))))
        (egfx-mesh--show-report "*Mesh Broadcast*" lines)))
    res))

(defun egfx-mesh-beam (src-node src-path dst-node &optional dst-path)
  "Beam file SRC-PATH on SRC-NODE directly to DST-NODE via P2P fabric."
  (interactive
   (let* ((all (egfx-mesh--live-node-names))
          (sn (completing-read "Beam source machine: "
                               all nil t nil nil (egfx-mesh-current-node)))
          (sp (if (equal sn "local")
                  (read-file-name "Local file to beam: " nil nil t)
                (read-string (format "File path on %s: " sn))))
          (others (or (remove sn all) all))
          (dn (completing-read "Destination machine: "
                               others nil t nil nil (car others)))
          (dp (read-string
               (format "Destination path on %s [~/%s]: "
                       dn (file-name-nondirectory sp)))))
     (list sn sp dn dp)))
  (let ((res (egfx-mesh-rpc-sync
              "fleet.transfer"
              `(("src_node" . ,(or src-node "local"))
                ("src_path" . ,src-path)
                ("dst_node" . ,(or dst-node "local"))
                ("dst_path" . ,(or dst-path "")))
              60.0)))
    (when (called-interactively-p 'any)
      (message "Beamed %s (%s -> %s:%s, %s MB/s)"
               (or (alist-get 'file_name res) src-path)
               src-node dst-node
               (or (alist-get 'dst_path res) dst-path)
               (or (alist-get 'mb_per_sec res) "-")))
    res))

(defun egfx-mesh-clip-push (&optional text)
  "Publish TEXT (or Emacs `kill-ring' head) to the shared Mesh clipboard."
  (interactive)
  (let ((payload (or text (current-kill 0 t) "")))
    (when (string-empty-p payload)
      (user-error "Clipboard is empty"))
    (let ((res (egfx-mesh-rpc-sync
                "clip.set"
                `(("text" . ,payload)
                  ("source_node" . ,(system-name)))
                4.0)))
      (when (called-interactively-p 'any)
        (message "Published %d chars to shared Mesh clipboard"
                 (length payload)))
      res)))

(defun egfx-mesh-clip-pull ()
  "Pull latest shared Mesh clipboard text into Emacs `kill-ring'."
  (interactive)
  (let* ((res (egfx-mesh-rpc-sync "clip.get" nil 4.0))
         (clip (alist-get 'clipboard res))
         (txt (or (alist-get 'text clip) ""))
         (src (or (alist-get 'source_node clip) "peer")))
    (when (not (string-empty-p txt))
      (kill-new txt))
    (when (called-interactively-p 'any)
      (if (string-empty-p txt)
          (message "Shared Mesh clipboard is currently empty")
        (message "Pulled %d chars from %s into kill-ring" (length txt) src)))
    txt))

(defun egfx-mesh-page-to-agent (url &optional node title diagnostic tab-id)
  "Bridge browser page URL (or DIAGNOSTIC report) to an active Agent on NODE.
Stages structured Markdown context into `/tmp/mesh-page-context.md' on NODE
and attaches the supervised Agent terminal with a clean `@file' reference."
  (interactive
   (list (read-string "Page URL to send to Agent: ")
         (egfx-mesh-current-node) nil nil nil))
  (let* ((eff-node (if (or (null node) (string-empty-p node)) "local" node))
         (ptys (append (alist-get 'sessions
                                  (ignore-errors
                                    (egfx-mesh-rpc-sync
                                     "pty.list" `(("node" . ,eff-node)) 4.0)))
                       nil))
         (live-ag (cl-find-if
                   (lambda (s)
                     (and (alist-get 'alive s) (alist-get 'is_agent s)))
                   ptys))
         (ag-id (if live-ag
                    (alist-get 'pty_id live-ag)
                  (let* ((preset (completing-read
                                  (format "Start supervised Agent on %s: " eff-node)
                                  '("claude" "codex" "pi") nil nil nil nil "claude"))
                         (clean-cmd (if (string-empty-p (string-trim preset))
                                        "claude"
                                      (string-trim preset)))
                         (aid (concat "agent-" (car (split-string clean-cmd)))))
                    (egfx-mesh-open-pty eff-node aid aid clean-cmd "~" t)
                    aid)))
         (doc-md
          (when (and (stringp tab-id) (not (string-empty-p tab-id)))
            (let ((doc (ignore-errors
                         (egfx-mesh-rpc-sync
                          "io.doc_out" `(("tab_id" . ,tab-id)) 3.0))))
              (or (alist-get 'markdown doc) ""))))
         (ctx-path "/tmp/mesh-page-context.md")
         (md-body
          (concat "# Browser Context for Mesh Agent\n\n"
                  (format "- Machine: `%s`\n" eff-node)
                  (format "- Title: %s\n" (or title url))
                  (format "- URL: %s\n" url)
                  (if (and (stringp diagnostic) (not (string-empty-p diagnostic)))
                      (concat "\n## Browser Eye Diagnostics\n\n" diagnostic "\n")
                    "")
                  (if (and (stringp doc-md) (not (string-empty-p doc-md)))
                      (concat "\n## Extracted Page Content\n\n"
                              (if (> (length doc-md) 12000)
                                  (substring doc-md 0 12000)
                                doc-md)
                              "\n")
                    "")))
         (prompt-line
          (if (and (stringp diagnostic) (not (string-empty-p diagnostic)))
              (format "Inspect Browser Eye errors in %s (%s) and fix the root cause."
                      ctx-path (or title url))
            (format "Read %s (%s) for context: " ctx-path (or title url)))))
    (ignore-errors
      (egfx-mesh-rpc-sync
       "vfs.write_atomic"
       `(("node" . ,eff-node)
         ("path" . ,ctx-path)
         ("text" . ,md-body)
         ("force" . t))
       6.0))
    (when live-ag
      (egfx-mesh-open-pty eff-node ag-id
                          (alist-get 'label live-ag) nil
                          (alist-get 'cwd live-ag) t))
    (ignore-errors
      (egfx-mesh-rpc-async
       "pty.input"
       `(("node" . ,eff-node)
         ("pty_id" . ,ag-id)
         ("data" . ,prompt-line))))
    (kill-new prompt-line)
    (message "Delivered page context to [%s] %s (%s)"
             eff-node ag-id ctx-path)
    ag-id))

(defun egfx-mesh-cli-path ()
  "Return executable path to `egfx-mesh' CLI (or `egfx-meshd'), or nil."
  (egfx-mesh--cli-binary))

(defun egfx-mesh-ctl-command (&rest args)
  "Return cross-platform argv list invoking `egfx-meshd ctl ARGS...', or nil.
Invokes the compiled `egfx-meshd' binary directly with `\"ctl\"' so Windows
never attempts to execute a `/bin/sh' wrapper and leading flags such as
`--json' always dispatch to `ctl' mode."
  (if-let* ((daemon (egfx-mesh--daemon-binary)))
      (cons daemon (cons "ctl" args))
    (when-let* ((cli (egfx-mesh-cli-path)))
      (if (string-match-p "\\`egfx-mesh\\(?:\\.exe\\)?\\'"
                          (file-name-nondirectory cli))
          (cons cli args)
        (cons cli (cons "ctl" args))))))

(provide 'egfx-mesh-client)
;;; egfx-mesh-client.el ends here
