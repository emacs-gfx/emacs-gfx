;;; egfx-mesh-bridge.el --- EGAF multi-machine & AI workspace bus -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Kernel-level unification of `egaf', `egfx-mesh', and terminal AI agents:
;;   1. Transparent `:node' execution routing (`egaf-remote-process-runner')
;;      sending `egaf-process-run' over `egfx-meshd' `exec.once' with zero SSH
;;      boilerplate in EGAF apps.
;;   2. Cross-device `:sync-keys' state relay (`egaf-state-sync-function')
;;      backed by `egfx-meshd' `kv.set' / `kv.get' / `kv.updated'.
;;   3. Bidirectional AI Workspace Bus (`C-c @' / `M-x egfx-mesh-send-context'
;;      into 120 FPS Mesh terminals, and `egfx-mesh-ctl-dispatch' powering the
;;      `egfx-ctl' CLI + stdio MCP server).

;;; Code:

(require 'cl-lib)
(require 'dired)
(require 'json)
(require 'subr-x)
(require 'egfx-mesh-client)
(require 'egfx-mesh-term)
(require 'egfx-mesh-fs)

(defvar egaf-remote-process-runner)
(defvar egaf-state-sync-function)
(defvar egaf-send-context-function)

(declare-function egaf-registered-apps "ext:egaf" ())
(declare-function egaf-app-find "ext:egaf" (&optional app-or-name))
(declare-function egaf-app-name "ext:egaf" (cl-x))
(declare-function egaf-app-buffer "ext:egaf" (cl-x))
(declare-function egaf-app-node "ext:egaf" (cl-x))
(declare-function egaf-live-p "ext:egaf" (app))
(declare-function egaf-headless-p "ext:egaf" (app))
(declare-function egaf-set-app-node "ext:egaf" (app-or-name node))
(declare-function egaf-apply-remote-state "ext:egaf" (app-or-name key value))
(declare-function egaf-app-actions "ext:egaf" (&optional app-or-name))
(declare-function egaf-app-queries "ext:egaf" (&optional app-or-name))
(declare-function egaf-app-query "ext:egaf" (app-or-name query &rest args))
(declare-function egaf-app-call "ext:egaf" (app-or-name action &rest args))
(declare-function egaf-buffer-app "ext:egaf" (&optional buffer))
(declare-function egaf-dom-object-at "ext:egaf" (&optional pos buffer))
(declare-function egaf-dom-collection-at "ext:egaf" (&optional pos buffer))

(defcustom egfx-mesh-sync-egaf-node t
  "When non-nil, switching Mesh target updates open multi-node EGAF tool apps."
  :type 'boolean
  :group 'egfx-mesh)

(defcustom egfx-mesh-multi-node-apps '(egaf-monitor egaf-monitor-sidebar)
  "EGAF application symbols whose `:node' follows the active Mesh target host."
  :type '(repeat symbol)
  :group 'egfx-mesh)

;; ---------------------------------------------------------------------------
;; 1. Remote `egaf-process-run' Routing (`exec.once')
;; ---------------------------------------------------------------------------

(defun egfx-mesh--shell-quote-command (command &optional environment)
  "Build POSIX shell command string from COMMAND list and ENVIRONMENT pairs."
  (let* ((quoted
          (if (and (= (length command) 3)
                   (member (file-name-nondirectory (car command))
                           '("sh" "bash" "zsh"))
                   (equal (nth 1 command) "-c"))
              (nth 2 command)
            (mapconcat #'shell-quote-argument command " ")))
         (exports
          (cl-loop for pair in environment
                   when (and (stringp pair)
                             (string-match "\\`\\([A-Za-z_][A-Za-z0-9_]*\\)=\\(.*\\)\\'"
                                           pair))
                   collect (format "%s=%s"
                                   (match-string 1 pair)
                                   (shell-quote-argument (match-string 2 pair))))))
    (if exports
        (concat (mapconcat #'identity exports " ") " " quoted)
      quoted)))

(defun egfx-mesh--clean-remote-cwd (directory)
  "Extract remote localname from DIRECTORY (or `\"~\"' when unset)."
  (cond
   ((or (null directory) (string-empty-p directory)) "~")
   ((string-match "\\`/mesh:[^:/]+:\\(.*\\)\\'" directory)
    (let ((p (match-string 1 directory)))
      (if (string-empty-p p) "~" p)))
   (t directory)))

(cl-defun egfx-mesh--run-remote-process (node command &key environment directory
                                              timeout _name settle)
  "Execute COMMAND on remote Mesh NODE via `exec.once' and call SETTLE."
  (let ((cancelled nil)
        (cmd-str (egfx-mesh--shell-quote-command command environment))
        (cwd-str (egfx-mesh--clean-remote-cwd directory))
        (t-sec (float (or timeout 12.0))))
    (condition-case err
        (progn
          (egfx-mesh-ensure-connected t)
          (egfx-mesh-rpc-async
           "exec.once"
           `(("node" . ,node)
             ("command" . ,cmd-str)
             ("cwd" . ,cwd-str)
             ("timeout_sec" . ,t-sec))
           (lambda (res)
             (unless cancelled
               (let ((code (or (alist-get 'exit_code res) 0))
                     (out (or (alist-get 'stdout res) ""))
                     (err-s (or (alist-get 'stderr res) "")))
                 (funcall settle 'exit code out err-s nil))))
           (lambda (rpc-err)
             (unless cancelled
               (let ((msg (if (stringp rpc-err)
                              rpc-err
                            (or (alist-get 'message rpc-err)
                                (format "%S" rpc-err)))))
                 (funcall settle 'failed -1 "" msg msg))))))
      (error
       (let ((msg (error-message-string err)))
         (run-at-time 0 nil
                      (lambda ()
                        (unless cancelled
                          (funcall settle 'failed -1 "" msg msg)))))))
    (lambda () (setq cancelled t))))

;; ---------------------------------------------------------------------------
;; 2. Cross-Device EGAF `:sync-keys' State Relay (`kv.set' / `kv.get')
;; ---------------------------------------------------------------------------

(defun egfx-mesh--kv-key (app key)
  "Format Mesh KV key for EGAF APP and state keyword KEY."
  (let ((aname (or (and (fboundp 'egaf-app-name) (egaf-app-name app))
                   (and (fboundp 'egaf-app-buffer)
                        (buffer-name (egaf-app-buffer app)))
                   "app")))
    (format "egaf/%s/%s" aname key)))

(defun egfx-mesh--sync-egaf-state (action app key &optional value)
  "Publish or hydrate EGAF `:sync-keys' state KEY for APP via `egfx-meshd'."
  (when (ignore-errors (egfx-mesh-ensure-connected t))
    (let ((kv-k (egfx-mesh--kv-key app key)))
      (pcase action
        ('publish
         (let ((encoded (let ((print-length nil) (print-level nil))
                          (prin1-to-string value))))
           (egfx-mesh-rpc-async
            "kv.set"
            `(("key" . ,kv-k)
              ("value" . ,encoded)
              ("source_node" . ,egfx-mesh--client-id)))))
        ('hydrate
         (egfx-mesh-rpc-async
          "kv.get"
          `(("key" . ,kv-k))
          (lambda (res)
            (let* ((ent (alist-get 'entry res))
                   (raw (and (listp ent) (alist-get 'value ent))))
              (when (and (stringp raw) (fboundp 'egaf-apply-remote-state))
                (condition-case nil
                    (egaf-apply-remote-state app key (car (read-from-string raw)))
                  (error nil)))))))))))

(defun egfx-mesh--on-bridge-event (topic data)
  "Apply incoming `kv.updated' events to live EGAF `:sync-keys' apps."
  (when (and (equal topic "kv.updated")
             (fboundp 'egaf-apply-remote-state))
    (let ((k (alist-get 'key data))
          (src (alist-get 'source_node data))
          (raw (alist-get 'value data)))
      (when (and (stringp k)
                 (stringp raw)
                 (not (equal src egfx-mesh--client-id))
                 (string-match "\\`egaf/\\([^/]+\\)/\\(.+\\)\\'" k))
        (let ((app-sym (intern (match-string 1 k)))
              (key-sym (intern (match-string 2 k))))
          (condition-case nil
              (egaf-apply-remote-state app-sym key-sym
                                       (car (read-from-string raw)))
            (error nil)))))))

(defun egfx-mesh--on-active-node-changed (node)
  "Sync active Mesh target NODE onto open multi-node EGAF tool apps."
  (when (and egfx-mesh-sync-egaf-node
             (fboundp 'egaf-app-find)
             (fboundp 'egaf-set-app-node))
    (dolist (sym egfx-mesh-multi-node-apps)
      (when-let* ((live (egaf-app-find sym)))
        (when (and (fboundp 'egaf-live-p) (egaf-live-p live))
          (ignore-errors (egaf-set-app-node live node)))))))

;; ---------------------------------------------------------------------------
;; 3. Bidirectional AI Workspace Bus (`C-c @' + `egfx-ctl' CLI / MCP)
;; ---------------------------------------------------------------------------

(defun egfx-mesh--extract-buffer-context (&optional explicit-ctx)
  "Extract structured context plist from EXPLICIT-CTX or the active buffer."
  (cond
   (explicit-ctx
    explicit-ctx)
   ((and (derived-mode-p 'egaf-mode) (fboundp 'egaf-buffer-app))
    (let* ((a (egaf-buffer-app))
           (obj (and (fboundp 'egaf-dom-object-at)
                     (ignore-errors (egaf-dom-object-at (point) (current-buffer)))))
           (col (and (fboundp 'egaf-dom-collection-at)
                     (ignore-errors (egaf-dom-collection-at (point) (current-buffer))))))
      (list :kind 'egaf-app
            :app (and a (or (egaf-app-name a) (buffer-name)))
            :node (or (and a (egaf-app-node a)) (egfx-mesh-current-node))
            :collection col
            :object obj)))
   ((derived-mode-p 'dired-mode)
    (let* ((files (or (ignore-errors (dired-get-marked-files))
                      (let ((f (ignore-errors (dired-get-filename nil t))))
                        (and f (list f)))))
           (dir default-directory)
           (node (if (string-match "\\`/mesh:\\([^:/]+\\):" dir)
                     (match-string 1 dir)
                   "local")))
      (list :kind 'dired
            :node node
            :directory dir
            :files files)))
   ((or (eq major-mode 'egfx-browser-mode)
        (string-prefix-p "*Browser" (buffer-name)))
    (let ((url (or (and (boundp 'egfx-browser--url)
                        (symbol-value 'egfx-browser--url))
                   (and (fboundp 'egfx-browser-current-url)
                        (ignore-errors (egfx-browser-current-url)))
                   "")))
      (list :kind 'browser
            :node (egfx-mesh-current-node)
            :title (buffer-name)
            :url url)))
   (t
    (let* ((bf (or buffer-file-name default-directory (buffer-name)))
           (node (if (and (stringp bf)
                          (string-match "\\`/mesh:\\([^:/]+\\):\\(.*\\)\\'" bf))
                     (match-string 1 bf)
                   "local"))
           (clean-path (if (and (stringp bf)
                                (string-match "\\`/mesh:[^:/]+:\\(.*\\)\\'" bf))
                           (match-string 1 bf)
                         bf))
           (has-reg (use-region-p))
           (l1 (line-number-at-pos (if has-reg (region-beginning) (point))))
           (l2 (when has-reg (line-number-at-pos (region-end))))
           (snippet (when has-reg
                      (buffer-substring-no-properties
                       (region-beginning)
                       (min (region-end) (+ (region-beginning) 4000))))))
      (list :kind 'editor
            :node node
            :buffer (buffer-name)
            :path clean-path
            :line-start l1
            :line-end l2
            :snippet snippet)))))

(defun egfx-mesh--format-context-prompt (ctx)
  "Format structured context plist CTX into a clean terminal prompt reference."
  (let ((kind (plist-get ctx :kind))
        (node (or (plist-get ctx :node) "local")))
    (pcase kind
      ('egaf-app
       (let ((app (plist-get ctx :app))
             (col (plist-get ctx :collection))
             (obj (plist-get ctx :object)))
         (if obj
             (format "[@egaf:%s node=%s%s %S] "
                     app node (if col (format " %s" col) "") obj)
           (format "[@egaf:%s node=%s] " app node))))
      ('dired
       (let ((files (mapcar (lambda (f)
                              (if (string-match "\\`/mesh:[^:/]+:\\(.*\\)\\'" f)
                                  (match-string 1 f)
                                f))
                            (plist-get ctx :files))))
         (format "[@files node=%s %s] "
                 node (mapconcat #'identity files " "))))
      ('browser
       (format "[@web %s (%s)] "
               (or (plist-get ctx :url) "")
               (or (plist-get ctx :title) "")))
      (_
       (let ((path (or (plist-get ctx :path) (plist-get ctx :buffer)))
             (l1 (plist-get ctx :line-start))
             (l2 (plist-get ctx :line-end))
             (snip (plist-get ctx :snippet)))
         (if (and (stringp snip) (not (string-empty-p snip)))
             (format "[@%s%s:%d-%d]\n```\n%s\n```\n"
                     (if (equal node "local") "" (concat node ":"))
                     path (or l1 1) (or l2 l1 1)
                     (string-trim-right snip))
           (format "[@%s%s:%d] "
                   (if (equal node "local") "" (concat node ":"))
                   path (or l1 1))))))))

(defun egfx-mesh--find-target-term-buffer (&optional preferred-node)
  "Return the best live `egfx-mesh-term-mode' buffer for PREFERRED-NODE."
  (let ((node (or preferred-node (egfx-mesh-current-node)))
        (last egfx-mesh-term--last-active-buffer)
        (same-node nil)
        (any-term nil))
    (if (and (buffer-live-p last)
             (with-current-buffer last
               (and (derived-mode-p 'egfx-mesh-term-mode)
                    (or (null preferred-node)
                        (equal egfx-mesh-term--node node)))))
        last
      (dolist (b (buffer-list))
        (when (buffer-live-p b)
          (with-current-buffer b
            (when (derived-mode-p 'egfx-mesh-term-mode)
              (unless any-term (setq any-term b))
              (when (and (null same-node) (equal egfx-mesh-term--node node))
                (setq same-node b))))))
      (or same-node
          (and (buffer-live-p last) last)
          any-term))))

(defun egfx-mesh-send-context (&optional context)
  "Send active buffer, Dired, browser, or EGAF CONTEXT to a Mesh terminal."
  (interactive)
  (let* ((ctx (egfx-mesh--extract-buffer-context context))
         (node (or (plist-get ctx :node) (egfx-mesh-current-node)))
         (payload (egfx-mesh--format-context-prompt ctx))
         (tbuf (or (egfx-mesh--find-target-term-buffer node)
                   (save-window-excursion
                     (egfx-mesh-shell node)))))
    (unless (buffer-live-p tbuf)
      (user-error "No Mesh terminal available on `%s'" node))
    (egfx-mesh-term-send-string payload tbuf)
    (let ((win (or (get-buffer-window tbuf t)
                   (display-buffer tbuf))))
      (when (window-live-p win)
        (select-window win)))
    payload))

;; ---------------------------------------------------------------------------
;; 4. JSON Serializer & `egfx-ctl' Dispatcher (`egfx-ctl' CLI + MCP Server)
;; ---------------------------------------------------------------------------

(defun egfx-mesh--plist-like-p (val)
  "Return non-nil when VAL is a non-empty even-length keyword plist."
  (and (consp val)
       (keywordp (car val))
       (let ((p val) (ok t) (n 0))
         (while (and ok (consp p))
           (unless (and (or (keywordp (car p)) (symbolp (car p)))
                        (consp (cdr p)))
             (setq ok nil))
           (setq p (cddr p) n (1+ n)))
         (and ok (null p) (> n 0)))))

(defun egfx-mesh--to-jsonable (val &optional depth)
  "Convert arbitrary Elisp VAL (plist, alist, vector, buffer) for `json-serialize'."
  (let ((d (or depth 0)))
    (cond
     ((> d 8) (format "%S" val))
     ((eq val t) t)
     ((or (null val) (eq val :false) (eq val :json-false)) :false)
     ((or (numberp val) (stringp val)) val)
     ((keywordp val) (substring (symbol-name val) 1))
     ((symbolp val) (symbol-name val))
     ((bufferp val) (if (buffer-live-p val) (buffer-name val) "<dead-buffer>"))
     ((vectorp val)
      (vconcat (mapcar (lambda (x) (egfx-mesh--to-jsonable x (1+ d))) val)))
     ((egfx-mesh--plist-like-p val)
      (let ((ht (make-hash-table :test #'equal))
            (p val))
        (while p
          (let* ((k (car p))
                 (ks (if (keywordp k)
                         (substring (symbol-name k) 1)
                       (symbol-name k))))
            (puthash ks (egfx-mesh--to-jsonable (cadr p) (1+ d)) ht))
          (setq p (cddr p)))
        ht))
     ((and (consp val)
           (cl-every (lambda (e)
                       (and (consp e)
                            (not (egfx-mesh--plist-like-p e))
                            (or (symbolp (car e)) (stringp (car e)))
                            (not (consp (car e)))))
                     val))
      (let ((ht (make-hash-table :test #'equal)))
        (dolist (e val)
          (let* ((k (car e))
                 (ks (cond ((keywordp k) (substring (symbol-name k) 1))
                           ((symbolp k) (symbol-name k))
                           (t (format "%s" k))))
                 (v (if (and (consp (cdr e)) (null (cddr e)))
                        (cadr e)
                      (cdr e))))
            (puthash ks (egfx-mesh--to-jsonable v (1+ d)) ht)))
        ht))
     ((listp val)
      (vconcat (mapcar (lambda (x) (egfx-mesh--to-jsonable x (1+ d))) val)))
     (t (format "%S" val)))))

(defun egfx-mesh--decode-ctl-arg (val)
  "Normalize JSON-parsed argument VAL into idiomatic Elisp symbols/plists."
  (cond
   ((stringp val)
    (if (string-prefix-p ":" val)
        (intern val)
      val))
   ((vectorp val)
    (mapcar #'egfx-mesh--decode-ctl-arg (append val nil)))
   ((hash-table-p val)
    (let ((out nil))
      (maphash (lambda (k v)
                 (setq out (cons (egfx-mesh--decode-ctl-arg v)
                                 (cons (intern (concat ":" k)) out))))
               val)
      (nreverse out)))
   (t val)))

(defun egfx-mesh-ctl-dispatch (op &rest args)
  "Execute `egfx-ctl' operation OP with ARGS and return a JSON string."
  (condition-case err
      (let ((result
             (pcase op
               ("context"
                (let* ((terms nil))
                  (dolist (b (buffer-list))
                    (when (buffer-live-p b)
                      (with-current-buffer b
                        (when (derived-mode-p 'egfx-mesh-term-mode)
                          (push (list :buffer (buffer-name b)
                                      :node egfx-mesh-term--node
                                      :pty-id egfx-mesh-term--pty-id
                                      :cwd egfx-mesh-term--cwd)
                                terms)))))
                  (list :ok t
                        :active-node (egfx-mesh-current-node)
                        :focus (egfx-mesh--extract-buffer-context)
                        :terminals (nreverse terms))))
               ("apps"
                (require 'egaf nil t)
                (let ((apps (and (fboundp 'egaf-registered-apps)
                                 (egaf-registered-apps))))
                  (list :ok t
                        :apps
                        (mapcar
                         (lambda (sym)
                           (let ((live (and (fboundp 'egaf-app-find)
                                            (egaf-app-find sym))))
                             (list :name sym
                                   :live (not (null live))
                                   :headless (and live (fboundp 'egaf-headless-p)
                                                  (egaf-headless-p live))
                                   :node (or (and live (fboundp 'egaf-app-node)
                                                  (egaf-app-node live))
                                             "local")
                                   :actions (vconcat
                                             (and (fboundp 'egaf-app-actions)
                                                  (mapcar #'car (egaf-app-actions sym))))
                                   :queries (vconcat
                                             (and (fboundp 'egaf-app-queries)
                                                  (mapcar #'car (egaf-app-queries sym)))))))
                         apps))))
               ("query"
                (require 'egaf nil t)
                (let* ((app-sym (intern (or (nth 0 args) "")))
                       (qry (or (nth 1 args) ":state"))
                       (raw-args (nth 2 args))
                       (parsed (when (and (stringp raw-args)
                                          (not (string-empty-p raw-args)))
                                 (mapcar #'egfx-mesh--decode-ctl-arg
                                         (append (json-parse-string raw-args) nil)))))
                  (list :ok t
                        :app app-sym
                        :query qry
                        :data (apply #'egaf-app-query app-sym qry parsed))))
               ("call"
                (require 'egaf nil t)
                (let* ((app-sym (intern (or (nth 0 args) "")))
                       (act (or (nth 1 args) ""))
                       (raw-args (nth 2 args))
                       (parsed (when (and (stringp raw-args)
                                          (not (string-empty-p raw-args)))
                                 (mapcar #'egfx-mesh--decode-ctl-arg
                                         (append (json-parse-string raw-args) nil)))))
                  (list :ok t
                        :app app-sym
                        :action act
                        :result (apply #'egaf-app-call app-sym act parsed))))
               (_
                (error "Unknown egfx-ctl op: %s" op)))))
        (json-serialize (egfx-mesh--to-jsonable result)))
    (error
     (json-serialize
      (egfx-mesh--to-jsonable
       (list :ok :false :error (error-message-string err)))))))

;; Wire EGAF hooks immediately upon loading `egfx-mesh'
(setq egaf-remote-process-runner #'egfx-mesh--run-remote-process
      egaf-state-sync-function #'egfx-mesh--sync-egaf-state
      egaf-send-context-function #'egfx-mesh-send-context)

(add-hook 'egfx-mesh-event-hook #'egfx-mesh--on-bridge-event)
(add-hook 'egfx-mesh-node-changed-hook #'egfx-mesh--on-active-node-changed)

(provide 'egfx-mesh-bridge)
;;; egfx-mesh-bridge.el ends here
