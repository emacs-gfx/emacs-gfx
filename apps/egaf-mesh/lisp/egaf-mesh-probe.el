;;; egaf-mesh-probe.el --- Non-blocking telemetry collector for egaf-mesh -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Asynchronous telemetry & action bridge between `egaf-mesh' and `egfx-meshd'
;; using `egaf-process-run' (zero synchronous `call-process' inside timers).

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'seq)
(require 'subr-x)
(require 'egaf)
(require 'egfx-mesh)

(cl-defstruct (egaf-mesh-tracker (:constructor egaf-mesh--make-tracker-raw))
  job)

(defun egaf-mesh--make-tracker ()
  "Create a fresh `egaf-mesh-tracker'."
  (egaf-mesh--make-tracker-raw :job nil))

(defun egaf-mesh--stop-tracker (tracker)
  "Cancel any in-flight `egaf-process-run' job owned by TRACKER."
  (when (and tracker (egaf-process-live-p (egaf-mesh-tracker-job tracker)))
    (egaf-process-cancel (egaf-mesh-tracker-job tracker)))
  (when tracker
    (setf (egaf-mesh-tracker-job tracker) nil)))

(defun egaf-mesh--fallback-snapshot (&optional _tracker)
  "Return instant local baseline snapshot before first async daemon tick."
  (let ((host (or (system-name) "local")))
    (list :nodes (list (list :id host
                             :name host
                             :slug "local"
                             :role "local"
                             :os "macos"
                             :cores 8
                             :link "local"
                             :link-label "Local"
                             :link-state "connected"
                             :online-p t
                             :last-error ""
                             :rtt 0.0
                             :rtt-str "local"
                             :cpu 4.0
                             :mem-pct 32.0
                             :mem-str "Local"
                             :disk-str "-"
                             :ports nil))
          :ptys nil
          :web-tabs nil
          :inbox nil
          :node-count 1
          :pty-count 0
          :blocked-count 0)))

(defun egaf-mesh--normalize-payload (raw &optional _tracker)
  "Transform `mesh.telemetry' alist RAW into minimalist v5 UI snapshot plist."
  (let* ((raw-nodes (append (alist-get 'nodes raw) nil))
         (raw-ptys (append (alist-get 'ptys raw) nil))
         (ib-obj (alist-get 'inbox raw))
         (raw-inbox (append (alist-get 'items ib-obj) nil))
         (raw-web (append (alist-get 'web_tabs raw) nil))
         (nodes nil)
         (local-node-name nil)
         (ptys nil)
         (web-tabs nil)
         (inbox nil))
    (dolist (n raw-nodes)
      (let* ((nm (or (alist-get 'node n) "local"))
             (role (or (alist-get 'role n) "local"))
             (os-raw (or (alist-get 'os n) "unix"))
             (arch-raw (or (alist-get 'arch n) ""))
             (os-str (if (string-empty-p arch-raw)
                         os-raw
                       (format "%s/%s" os-raw arch-raw)))
             (cores (or (alist-get 'cores n) 0))
             (cpu (float (or (alist-get 'cpu_pct n) 0.0)))
             (mpct (float (or (alist-get 'mem_pct n) 0.0)))
             (mu (or (alist-get 'mem_used_mb n) 0))
             (mt (or (alist-get 'mem_total_mb n) 0))
             (rtt (float (or (alist-get 'rtt_ms n) 0.0)))
             (link-st (or (alist-get 'link_state n) "connected"))
             (online-p (or (equal role "local")
                           (equal link-st "connected")))
             (last-err (or (alist-get 'last_error n) ""))
             (tr (or (alist-get 'active_path n)
                     (alist-get 'transport n)
                     "local"))
             (link-lbl (pcase tr
                         ("local" "Local")
                         ("lan-p2p" "P2P")
                         ("p2p" "P2P")
                         ((or "ssh-mux" "ssh") "SSH")
                         (_ (upcase tr))))
             (ports (append (alist-get 'dev_ports n) nil))
             (dfree (or (alist-get 'disk_free_gb n) 0.0)))
        (when (equal role "local")
          (setq local-node-name nm))
        (push (list :id nm
                    :name nm
                    :slug (if (equal role "local")
                              "local"
                            (or (alist-get 'slug n) nm))
                    :role role
                    :os os-str
                    :cores cores
                    :link tr
                    :link-label link-lbl
                    :link-state link-st
                    :online-p online-p
                    :last-error last-err
                    :rtt rtt
                    :rtt-str (cond ((not online-p) "offline")
                                   ((equal tr "local") "local")
                                   (t (format "%.0fms" rtt)))
                    :cpu cpu
                    :mem-pct mpct
                    :mem-str (if (> mt 0)
                                 (format "%.1f/%.0f GB" (/ mu 1024.0) (/ mt 1024.0))
                               (format "%.0f%%" mpct))
                    :disk-str (if (> dfree 0.0)
                                  (format "%.0f GB" dfree)
                                "")
                    :ports ports)
              nodes)))
    (setq nodes (nreverse nodes))

    (dolist (p raw-ptys)
      (let* ((raw-nd (or (alist-get 'node p) "local"))
             (nd (if (or (string-empty-p raw-nd)
                         (and local-node-name (equal raw-nd local-node-name)))
                     "local"
                   raw-nd))
             (pid-id (or (alist-get 'pty_id p) ""))
             (lbl (or (alist-get 'label p) pid-id))
             (fg (or (alist-get 'fg_process p) ""))
             (alive (not (null (alist-get 'alive p))))
             (is-ag (not (null (alist-get 'is_agent p))))
             (att (alist-get 'attention p))
             (wait (and att (not (null (alist-get 'need_human att))))))
        (push (list :id (format "%s:%s" nd pid-id)
                    :pty-id pid-id
                    :node nd
                    :label lbl
                    :fg-process fg
                    :is-agent is-ag
                    :alive alive
                    :waiting wait
                    :summary (or (and att (alist-get 'summary att)) "")
                    :oauth-url (alist-get 'oauth_url p)
                    :cwd (or (alist-get 'cwd p) "~")
                    :command (or (alist-get 'command p) ""))
              ptys)))
    (setq ptys (nreverse ptys))

    (dolist (it raw-inbox)
      (let* ((raw-nd (or (alist-get 'node it) "local"))
             (nd (if (or (string-empty-p raw-nd)
                         (and local-node-name (equal raw-nd local-node-name)))
                     "local"
                   raw-nd)))
        (push (list :id (or (alist-get 'item_id it) "")
                    :surface (upcase (or (alist-get 'surface it) "PTY"))
                    :node nd
                    :target-id (or (alist-get 'target_id it) "")
                    :kind (or (alist-get 'kind it) "attention")
                    :title (or (alist-get 'title it) "")
                    :summary (or (alist-get 'summary it) "")
                    :url (or (alist-get 'oauth_url it) (alist-get 'url it)))
              inbox)))
    (setq inbox (nreverse inbox))

    (dolist (wt raw-web)
      (let* ((url (or (alist-get 'url wt) ""))
             (ttl (or (alist-get 'title wt) ""))
             (sid (or (alist-get 'session_id wt) "default")))
        (unless (or (string-empty-p url)
                    (string-prefix-p "scratch-" sid))
          (push (list :id (or (alist-get 'tab_id wt) url)
                      :tab-id (alist-get 'tab_id wt)
                      :session-id sid
                      :title (if (string-empty-p ttl) url ttl)
                      :url url
                      :workspace sid)
                web-tabs))))
    (setq web-tabs (nreverse web-tabs))

    (list :nodes (or nodes (plist-get (egaf-mesh--fallback-snapshot) :nodes))
          :ptys ptys
          :web-tabs web-tabs
          :inbox inbox
          :node-count (length nodes)
          :pty-count (length ptys)
          :blocked-count (or (alist-get 'blocked_count ib-obj) 0))))

(defun egaf-mesh--poll-async (tracker done)
  "Poll `egfx-meshd ctl --json telemetry' asynchronously via `egaf-process-run'."
  (when-let* ((cmd (egfx-mesh-ctl-command "--json" "telemetry")))
    (egaf-mesh--stop-tracker tracker)
    (setf (egaf-mesh-tracker-job tracker)
          (egaf-process-run
           cmd
           :timeout 4.5
           :output 'string
           :callback
           (lambda (res)
             (setf (egaf-mesh-tracker-job tracker) nil)
             (when (and (eq (plist-get res :status) 'exit)
                        (= (or (plist-get res :exit) -1) 0))
               (when-let* ((parsed (ignore-errors
                                     (json-parse-string
                                      (or (plist-get res :output) "")
                                      :object-type 'alist
                                      :false-object nil
                                      :null-object nil))))
                 (funcall done (egaf-mesh--normalize-payload parsed tracker)))))))))

(defun egaf-mesh--run-inbox-action-async (item-id action on-done)
  "Execute `egfx-meshd ctl inbox ACTION ITEM-ID' asynchronously and call ON-DONE."
  (when-let* ((cmd (egfx-mesh-ctl-command "--json" "inbox" action item-id)))
    (egaf-process-run
     cmd
     :timeout 5.0
     :output 'string
     :callback
     (lambda (res)
       (when (and (functionp on-done)
                  (eq (plist-get res :status) 'exit)
                  (= (or (plist-get res :exit) -1) 0))
         (funcall on-done))))))

(defun egaf-mesh--kill-pty-async (node pty-id on-done)
  "Terminate persistent PTY-ID on NODE asynchronously and call ON-DONE."
  (when-let* ((cmd (egfx-mesh-ctl-command "--json" "pty" "kill" pty-id
                                          "--node" (or node "local"))))
    (egaf-process-run
     cmd
     :timeout 5.0
     :output 'string
     :callback
     (lambda (_res)
       (when (functionp on-done)
         (funcall on-done))))))

(defun egaf-mesh--toggle-mount-port-async (host port unmount-p on-done on-err)
  "Mount or unmount remote HOST:PORT onto local `127.0.0.1' asynchronously."
  (when-let* ((cmd (egfx-mesh-ctl-command "--json"
                                          (if unmount-p "unmount" "mount")
                                          host (number-to-string port))))
    (egaf-process-run
     cmd
     :timeout 6.0
     :output 'string
     :callback
     (lambda (res)
       (let* ((out (string-trim (or (plist-get res :output) "")))
              (parsed (ignore-errors
                        (json-parse-string out :object-type 'alist
                                           :false-object nil :null-object nil))))
         (if (and (eq (plist-get res :status) 'exit)
                  (= (or (plist-get res :exit) -1) 0)
                  (alist-get 'ok parsed))
             (when (functionp on-done) (funcall on-done parsed))
           (when (functionp on-err)
             (funcall on-err (or (alist-get 'error parsed) out "Mount failed")))))))))

(provide 'egaf-mesh-probe)
;;; egaf-mesh-probe.el ends here
