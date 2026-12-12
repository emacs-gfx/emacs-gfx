;;; egfx-mesh-hub.el --- Unified single-page command hub (`M-x egfx-mesh') -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Magit-style single-page command hub (`M-x egfx-mesh') unifying remote host
;; connection, persistent terminals, CLI AI Agents, Anti-TRAMP file editing,
;; 120 FPS browser pages/memory/automation, Attention Inbox, and the 120 FPS
;; GPU Cockpit behind one coherent entry point.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'transient)
(require 'egfx-mesh-client)
(require 'egfx-mesh-term)
(require 'egfx-mesh-fs)
(require 'egfx-mesh-inbox)

(declare-function egaf-mesh "egaf-mesh" ())
(declare-function egaf-mesh-sidebar "egaf-mesh" ())
(declare-function egfx-browser-open "egfx-browser" (&optional url))
(declare-function egfx-browser-remote-connect "egfx-browser"
                  (host &optional url remote-session))
(declare-function egfx-browser-memory-search "egfx-browser"
                  (&optional query offline))
(declare-function egfx-browser-process-list "egfx-browser" ())
(declare-function egfx-browser-watch-list "egfx-browser" ())
(declare-function egfx-browser-syscall-run "egfx-browser" (&optional name))
(declare-function egfx-browser--menu-setup "egfx-browser-menu" (prefix))

(defun egfx-mesh--hub-primary-remote ()
  "Return the primary connected remote alist (matching target if remote)."
  (let* ((rems (egfx-mesh--live-remotes-alist))
         (cur (egfx-mesh-current-node)))
    (or (cl-find-if (lambda (r) (equal (alist-get 'host r) cur)) rems)
        (car rems))))

(defun egfx-mesh--hub-remote-connected-p ()
  "Return non-nil when at least one remote host is connected."
  (not (null (egfx-mesh--live-remotes-alist))))

(defun egfx-mesh--hub-waiting-count ()
  "Return number of items currently waiting in `AttentionInbox'."
  (length egfx-mesh-inbox--cached-items))

(defun egfx-mesh--hub-has-waiting-p ()
  "Return non-nil when at least one task is waiting in `AttentionInbox'."
  (> (egfx-mesh--hub-waiting-count) 0))

(defun egfx-mesh--hub-banner ()
  "Render top status banner for `M-x egfx-mesh'."
  (let* ((rem (egfx-mesh--hub-primary-remote))
         (cur (egfx-mesh-current-node))
         (wait (egfx-mesh--hub-waiting-count))
         (link-str
          (if rem
              (let ((h (alist-get 'host rem))
                    (tr (upcase (or (alist-get 'active_path rem)
                                    (alist-get 'transport rem)
                                    "p2p")))
                    (rtt (alist-get 'rtt_ms rem)))
                (format "%s (%s%s)"
                        h tr
                        (if (and (numberp rtt) (> rtt 0))
                            (format " %.0fms" rtt)
                          "")))
            "local only"))
         (wait-str
          (if (> wait 0)
              (propertize (format "! %d waiting" wait) 'face 'warning)
            (propertize "all clear" 'face 'shadow))))
    (concat
     (propertize "Emacs Mesh" 'face 'bold)
     "  "
     (propertize (format "[Link: %s  ·  Target: %s  ·  Inbox: "
                         link-str cur)
                 'face 'font-lock-constant-face)
     wait-str
     (propertize "]" 'face 'font-lock-constant-face))))

(defun egfx-mesh--hub-connect-label ()
  "Dynamic label for `c' Connect / Switch host."
  (if-let* ((rem (egfx-mesh--hub-primary-remote)))
      (let ((h (or (alist-get 'host rem) "remote"))
            (rtt (alist-get 'rtt_ms rem)))
        (if (and (numberp rtt) (> rtt 0))
            (format "Connect host [%s, %.0fms]" h rtt)
          (format "Connect host [%s]" h)))
    "Connect remote host..."))

(defun egfx-mesh--hub-target-label ()
  "Dynamic label for `n' active target switcher."
  (format "Target host [%s]" (egfx-mesh-current-node)))

(defun egfx-mesh--hub-inbox-label ()
  "Dynamic label for `i' Attention Inbox."
  (let ((n (egfx-mesh--hub-waiting-count)))
    (if (> n 0)
        (propertize (format "Inbox [! %d waiting]" n) 'face 'warning)
      "Attention Inbox [0]")))

(defun egfx-mesh--hub-term-label ()
  "Dynamic label for `t' instant persistent terminal."
  (format "Terminal on %s" (egfx-mesh-current-node)))

(defun egfx-mesh--hub-file-label ()
  "Dynamic label for `f' zero-lag file open."
  (format "Open file on %s..." (egfx-mesh-current-node)))

(defun egfx-mesh--hub-search-label ()
  "Dynamic label for `s' fast code search."
  (format "Search code on %s..." (egfx-mesh-current-node)))

;;;###autoload
(defun egfx-mesh-open-cockpit ()
  "Open the 120 FPS graphical Mesh Cockpit (`egaf-mesh')."
  (interactive)
  (unless (fboundp 'egaf-mesh)
    (require 'egaf-mesh nil t))
  (if (fboundp 'egaf-mesh)
      (call-interactively #'egaf-mesh)
    (egfx-mesh-nodes)))

;;;###autoload
(defun egfx-mesh-toggle-sidebar ()
  "Toggle the docked 120 FPS Mesh Cockpit sidebar (`egaf-mesh-sidebar')."
  (interactive)
  (unless (fboundp 'egaf-mesh-sidebar)
    (require 'egaf-mesh nil t))
  (if (fboundp 'egaf-mesh-sidebar)
      (call-interactively #'egaf-mesh-sidebar)
    (user-error "Package `egaf-mesh' is not installed")))

;;;###autoload
(defun egfx-mesh-open-web ()
  "Open a webpage or Omnibar in 120 FPS `egfx-browser' synced to active host."
  (interactive)
  (unless (fboundp 'egfx-browser-open)
    (require 'egfx-browser nil t))
  (if (fboundp 'egfx-browser-open)
      (call-interactively #'egfx-browser-open)
    (let ((u (read-string "Open URL: ")))
      (funcall egfx-mesh-open-url-function u (egfx-mesh-current-node)))))

;;;###autoload
(defun egfx-mesh-search-memory ()
  "Search full-text memory of previously read web pages (`egfx-browser')."
  (interactive)
  (unless (fboundp 'egfx-browser-memory-search)
    (require 'egfx-browser nil t))
  (if (fboundp 'egfx-browser-memory-search)
      (call-interactively #'egfx-browser-memory-search)
    (user-error "Package `egfx-browser' is not installed")))

;;;###autoload
(defun egfx-mesh-keep-alive-pages ()
  "Inspect 24/7 cloud Keep-Alive background web pages."
  (interactive)
  (unless (fboundp 'egfx-browser-process-list)
    (require 'egfx-browser nil t))
  (if (fboundp 'egfx-browser-process-list)
      (call-interactively #'egfx-browser-process-list)
    (user-error "Package `egfx-browser' is not installed")))

;;;###autoload
(defun egfx-mesh-watched-pages ()
  "Inspect 24/7 noise-masked watched web pages and change alerts."
  (interactive)
  (unless (fboundp 'egfx-browser-watch-list)
    (require 'egfx-browser nil t))
  (if (fboundp 'egfx-browser-watch-list)
      (call-interactively #'egfx-browser-watch-list)
    (user-error "Package `egfx-browser' is not installed")))

;;;###autoload
(defun egfx-mesh-run-action ()
  "Run a recorded millisecond web quick action (`WebSyscall')."
  (interactive)
  (unless (fboundp 'egfx-browser-syscall-run)
    (require 'egfx-browser nil t))
  (if (fboundp 'egfx-browser-syscall-run)
      (call-interactively #'egfx-browser-syscall-run)
    (user-error "Package `egfx-browser' is not installed")))

;;;###autoload (autoload 'egfx-mesh "egfx-mesh" nil t)
(transient-define-prefix egfx-mesh ()
  "Unified single-page workspace hub for Host, Terminal, Files, AI, and Web."
  [:description egfx-mesh--hub-banner
   ["Host & Global Views"
    ("c" egfx-mesh-connect
     :description egfx-mesh--hub-connect-label)
    ("n" egfx-mesh-switch-target
     :description egfx-mesh--hub-target-label
     :transient t)
    ("x" "Disconnect remote" egfx-mesh-disconnect
     :if egfx-mesh--hub-remote-connected-p)
    ("i" egfx-mesh-inbox
     :description egfx-mesh--hub-inbox-label)
    ("I" "Jump to waiting task" egfx-mesh-inbox-next
     :if egfx-mesh--hub-has-waiting-p)
    ("d" "Mesh Workbench" egfx-mesh-open-cockpit)
    ("D" "Mesh Sidebar (L/R)" egfx-mesh-toggle-sidebar)]
   ["Terminal, AI & Files (C-u pick host)"
    ("t" egfx-mesh-shell
     :description egfx-mesh--hub-term-label)
    ("T" "Named terminal..." egfx-mesh-shell-named)
    ("a" "Run AI agent..." egfx-mesh-agent)
    ("l" "All terminals" egfx-mesh-term-list)
    ("f" egfx-mesh-find-file
     :description egfx-mesh--hub-file-label)
    ("s" egfx-mesh-rg
     :description egfx-mesh--hub-search-label)
    ("b" "Broadcast cmd..." egfx-mesh-broadcast)
    ("B" "Beam file P2P..." egfx-mesh-beam)
    ("M" "Mount remote port..." egfx-mesh-mount-port)
    ("r" "Network routes" egfx-mesh-routes)]
   ["Web, Services & Automation"
    ("w" "Open web / Omnibar" egfx-mesh-open-web)
    ("S" "Start web service..." egfx-mesh-start-service)
    ("/" "Search read memory" egfx-mesh-search-memory)
    ("P" "24/7 Keep-alive pages" egfx-mesh-keep-alive-pages)
    ("W" "Watched pages" egfx-mesh-watched-pages)
    ("A" "Run quick action" egfx-mesh-run-action)
    ("e" "Frontend health (Eye)" egfx-mesh-eye)]]
  (interactive)
  (when (egfx-mesh-connected-p)
    (egfx-mesh-rpc-async
     "inbox.list" nil
     (lambda (snap) (egfx-mesh-inbox--update-badge snap))))
  (if (fboundp 'egfx-browser--menu-setup)
      (egfx-browser--menu-setup 'egfx-mesh)
    (transient-setup 'egfx-mesh)))

(provide 'egfx-mesh-hub)
;;; egfx-mesh-hub.el ends here
