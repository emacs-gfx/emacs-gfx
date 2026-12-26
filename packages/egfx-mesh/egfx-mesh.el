;;; egfx-mesh.el --- Multi-machine P2P persistent terminal, VFS & Agent runtime -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Kinney Zhang

;; Author: Kinney Zhang <vhkdzszh@gmail.com>
;; Maintainer: Kinney Zhang <vhkdzszh@gmail.com>
;; Version: 0.1.23
;; URL: https://github.com/emacs-gfx/emacs-gfx
;; Keywords: processes, terminals, comm, files, tools
;; Package-Requires: ((emacs "29.1") (egfx "0.2.23"))

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Unified multi-machine workspace runtime (`egfx-meshd') connecting local and
;; remote hosts via encrypted UDP P2P hole-punching and SSH zero-port bootstrap.
;; Provides persistent VT100 terminals and CLI AI Agent supervision, zero-freeze
;; local NVMe shadow file editing with Blake2b CAS conflict protection, per-domain
;; multi-node smart routing, CLI-to-GUI projection, Browser Eye frontend
;; diagnostics, and a unified Human-in-the-Loop Attention Inbox.
;;
;; Public API
;;
;; Load this package with (require 'egfx-mesh).  Only the interfaces listed
;; below are supported for external consumers.
;;
;; Variable: egfx-mesh-default-node
;; Default target node (`"local"' or a connected remote host name).
;;
;; Variable: egfx-mesh-oauth-auto-open
;; When non-nil, open CLI OAuth URLs automatically via `egfx-mesh-open-url-function'.
;;
;; Variable: egfx-mesh-open-url-function
;; Function `(URL &optional NODE)' opening OAuth links, ports, and `show' views.
;;
;; Variable: egfx-mesh-focus-tab-function
;; Optional function `(TAB-ID &optional SESSION-ID URL)' focusing a browser tab.
;;
;; Variable: egfx-mesh-close-tab-function
;; Optional function `(TAB-ID &optional SESSION-ID)' closing a browser tab.
;;
;; Hook: egfx-mesh-event-hook
;; Abnormal hook called with `(TOPIC DATA)' for every live Mesh Kernel event.
;;
;; Hook: egfx-mesh-remote-changed-hook
;; Abnormal hook `(ACTION HOST RESULT)' run on global Mesh connect/disconnect.
;;
;; Hook: egfx-mesh-node-changed-hook
;; Abnormal hook `(NODE)' run whenever the active Mesh machine target changes.
;;
;; Variable: egfx-mesh-active-node
;; Explicitly chosen active target node (`"local"' or remote host), or nil.
;;
;; Variable: egfx-mesh-predictive-echo
;; When non-nil, display underlined local predictive echo before remote RTT.
;;
;; Variable: egfx-mesh-term-poll-interval
;; Refresh interval in seconds for visible `egfx-mesh-term-mode' buffers.
;;
;; Variable: egfx-mesh-term-mode-map
;; Keymap active in `egfx-mesh-term-mode' buffers.
;;
;; Variable: egfx-mesh-file-name-regexp
;; Regexp matching `/mesh:<host>:<remote-path>' remote file names.
;;
;; Variable: egfx-mesh-shadow-directory
;; Local cache directory for auto-save and staged local file copies.
;;
;; Variable: egfx-mesh-file-autosync-delay
;; Optional idle seconds before auto-saving remote Mesh buffers.
;;
;; Variable: egfx-mesh-sync-egaf-node
;; When non-nil, switching Mesh target updates open multi-node EGAF tool apps.
;;
;; Variable: egfx-mesh-multi-node-apps
;; EGAF application symbols whose `:node' follows the active Mesh target host.
;;
;; Variable: egfx-mesh-file-mode-map
;; Keymap active in `egfx-mesh-file-mode' shadow buffers.
;;
;; Variable: egfx-mesh-search-mode-map
;; Keymap active in `egfx-mesh-search-mode' buffers.
;;
;; Variable: egfx-mesh-modeline-indicator
;; When non-nil, show `[!Mesh:N]' in `global-mode-string' when tasks wait.
;;
;; Variable: egfx-mesh-inbox-mode-map
;; Keymap active in `egfx-mesh-inbox-mode' buffers.
;;
;; Function: egfx-mesh-cli-path ()
;; Return executable path to `egfx-mesh' CLI (or `egfx-meshd'), or nil.
;;;###autoload (autoload 'egfx-mesh-cli-path "egfx-mesh" nil nil)
;;
;; Function: egfx-mesh-ctl-command (&rest args)
;; Return cross-platform argv list invoking `egfx-meshd ctl ARGS...', or nil.
;;;###autoload (autoload 'egfx-mesh-ctl-command "egfx-mesh" nil nil)
;;
;; Function: egfx-mesh-connected-p ()
;; Return non-nil when connected and authenticated to `egfx-meshd'.
;;;###autoload (autoload 'egfx-mesh-connected-p "egfx-mesh" nil nil)
;;
;; Function: egfx-mesh-ensure-connected (&optional spawn)
;; Ensure socket connection to `egfx-meshd', spawning it when SPAWN is non-nil.
;;;###autoload (autoload 'egfx-mesh-ensure-connected "egfx-mesh" nil nil)
;;
;; Function: egfx-mesh-rpc-async (method params &optional on-ok on-err)
;; Send JSON-RPC 2.0 METHOD with PARAMS asynchronously to `egfx-meshd'.
;;;###autoload (autoload 'egfx-mesh-rpc-async "egfx-mesh" nil nil)
;;
;; Function: egfx-mesh-rpc-sync (method params &optional timeout-sec)
;; Call `egfx-meshd' METHOD synchronously with bounded wait TIMEOUT-SEC.
;;;###autoload (autoload 'egfx-mesh-rpc-sync "egfx-mesh" nil nil)
;;
;; Function: egfx-mesh-read-connect-host ()
;; Prompt for a remote machine address (`name', `user@ip', or `user@ip:port').
;;;###autoload (autoload 'egfx-mesh-read-connect-host "egfx-mesh" nil nil)
;;
;; Function: egfx-mesh-connect (host &optional egress)
;; Connect local Mesh node, browser, and terminals globally to remote HOST.
;;;###autoload (autoload 'egfx-mesh-connect "egfx-mesh" nil t)
;;
;; Function: egfx-mesh-connect-async (host &optional egress on-ok on-err ssh-password)
;; Asynchronously provision and connect remote HOST with one-time password pairing.
;;;###autoload (autoload 'egfx-mesh-connect-async "egfx-mesh" nil nil)
;;
;; Function: egfx-mesh-disconnect (&optional host)
;; Disconnect remote Mesh node HOST globally across terminal, files & browser.
;;;###autoload (autoload 'egfx-mesh-disconnect "egfx-mesh" nil t)
;;
;; Function: egfx-mesh-current-node ()
;; Return the unified active target node (`"local"' or connected remote).
;;;###autoload (autoload 'egfx-mesh-current-node "egfx-mesh" nil nil)
;;
;; Function: egfx-mesh-live-nodes ()
;; Return `("local" ...)' list of active local and connected Mesh hosts.
;;;###autoload (autoload 'egfx-mesh-live-nodes "egfx-mesh" nil nil)
;;
;; Function: egfx-mesh-ssh-config-entries ()
;; Parse concrete `Host' entries from `~/.ssh/config' as plists.
;;;###autoload (autoload 'egfx-mesh-ssh-config-entries "egfx-mesh" nil nil)
;;
;; Function: egfx-mesh-set-active-node (node)
;; Set global active target NODE (`"local"' or remote host) across Mesh.
;;;###autoload (autoload 'egfx-mesh-set-active-node "egfx-mesh" nil nil)
;;
;; Function: egfx-mesh-switch-target (&optional node)
;; Cycle or select the active default target NODE (`local' <-> remote host).
;;;###autoload (autoload 'egfx-mesh-switch-target "egfx-mesh" nil t)
;;
;; Function: egfx-mesh-nodes ()
;; Fetch multi-node cluster telemetry and display summary interactively.
;;;###autoload (autoload 'egfx-mesh-nodes "egfx-mesh" nil t)
;;
;; Function: egfx-mesh-route-add (pattern target-node &optional note)
;; Route domain wildcard, CIDR, or `:port' PATTERN through TARGET-NODE.
;;;###autoload (autoload 'egfx-mesh-route-add "egfx-mesh" nil t)
;;
;; Function: egfx-mesh-route-remove (pattern)
;; Remove multi-node routing rule matching PATTERN or rule ID.
;;;###autoload (autoload 'egfx-mesh-route-remove "egfx-mesh" nil t)
;;
;; Function: egfx-mesh-routes ()
;; Display configured multi-node domain/CIDR/port routing rules.
;;;###autoload (autoload 'egfx-mesh-routes "egfx-mesh" nil t)
;;
;; Function: egfx-mesh-show (target &optional node)
;; Project local or remote file/URL TARGET into a 120 FPS browser view.
;;;###autoload (autoload 'egfx-mesh-show "egfx-mesh" nil t)
;;
;; Function: egfx-mesh-eye (&optional url)
;; Inspect live Browser Eye diagnostics (JS errors, HTTP failures, overflow).
;;;###autoload (autoload 'egfx-mesh-eye "egfx-mesh" nil t)
;;
;; Function: egfx-mesh-mount-port (node port &optional local-port)
;; Mount remote NODE's PORT onto local `127.0.0.1' via P2P tunnel.
;;;###autoload (autoload 'egfx-mesh-mount-port "egfx-mesh" nil t)
;;
;; Function: egfx-mesh-unmount-port (node port)
;; Unmount local P2P port forward for remote NODE's PORT.
;;;###autoload (autoload 'egfx-mesh-unmount-port "egfx-mesh" nil t)
;;
;; Function: egfx-mesh-start-service (&optional node cwd command port)
;; Start a managed web service on NODE in CWD and open it when HTTP-ready.
;;;###autoload (autoload 'egfx-mesh-start-service "egfx-mesh" nil t)
;;
;; Function: egfx-mesh-broadcast (command &optional nodes cwd)
;; Execute COMMAND in parallel across Mesh NODES and show aligned output.
;;;###autoload (autoload 'egfx-mesh-broadcast "egfx-mesh" nil t)
;;
;; Function: egfx-mesh-beam (src-node src-path dst-node &optional dst-path)
;; Beam file SRC-PATH on SRC-NODE directly to DST-NODE via P2P fabric.
;;;###autoload (autoload 'egfx-mesh-beam "egfx-mesh" nil t)
;;
;; Function: egfx-mesh-clip-push (&optional text)
;; Publish TEXT (or Emacs `kill-ring' head) to the shared Mesh clipboard.
;;;###autoload (autoload 'egfx-mesh-clip-push "egfx-mesh" nil t)
;;
;; Function: egfx-mesh-clip-pull ()
;; Pull latest shared Mesh clipboard text into Emacs `kill-ring'.
;;;###autoload (autoload 'egfx-mesh-clip-pull "egfx-mesh" nil t)
;;
;; Function: egfx-mesh-page-to-agent (url &optional node title diagnostic tab-id)
;; Bridge browser page URL or diagnostic report to an active Agent on NODE.
;;;###autoload (autoload 'egfx-mesh-page-to-agent "egfx-mesh" nil t)
;;
;; Function: egfx-mesh-term-mode ()
;; Major mode for persistent local & remote VT-grid Mesh terminals.
;;;###autoload (autoload 'egfx-mesh-term-mode "egfx-mesh" nil t)
;;
;; Function: egfx-mesh-open-pty (node pty-id &optional label command cwd is-agent)
;; Open or attach persistent PTY-ID on NODE via public programmatic API.
;;;###autoload (autoload 'egfx-mesh-open-pty "egfx-mesh" nil nil)
;;
;; Function: egfx-mesh-shell (&optional node name cwd)
;; Open or re-attach persistent shell NAME on NODE (defaults to active host).
;;;###autoload (autoload 'egfx-mesh-shell "egfx-mesh" nil t)
;;
;; Function: egfx-mesh-shell-named (&optional node name)
;; Prompt for a named persistent terminal session NAME on active host NODE.
;;;###autoload (autoload 'egfx-mesh-shell-named "egfx-mesh" nil t)
;;
;; Function: egfx-mesh-agent (command &optional node name cwd)
;; Run or re-attach persistent CLI AI Agent COMMAND on NODE.
;;;###autoload (autoload 'egfx-mesh-agent "egfx-mesh" nil t)
;;
;; Function: egfx-mesh-term-list ()
;; Pick and attach to any running persistent PTY across all connected nodes.
;;;###autoload (autoload 'egfx-mesh-term-list "egfx-mesh" nil t)
;;
;; Function: egfx-mesh-term-send-string (str &optional buffer)
;; Send raw UTF-8 string STR into the persistent PTY of BUFFER.
;;;###autoload (autoload 'egfx-mesh-term-send-string "egfx-mesh" nil nil)
;;
;; Function: egfx-mesh-term-self-insert (&optional n)
;; Forward typed ASCII, Unicode, or IME character directly into active PTY.
;;;###autoload (autoload 'egfx-mesh-term-self-insert "egfx-mesh" nil t)
;;
;; Function: egfx-mesh-term-send-key ()
;; Forward the invoking key sequence to the persistent Mesh PTY.
;;;###autoload (autoload 'egfx-mesh-term-send-key "egfx-mesh" nil t)
;;
;; Function: egfx-mesh-term-send-next-key ()
;; Read any single key and send it literally into the active PTY (`C-q').
;;;###autoload (autoload 'egfx-mesh-term-send-next-key "egfx-mesh" nil t)
;;
;; Function: egfx-mesh-term-open-dired ()
;; Open current terminal working directory in native Emacs `Dired'.
;;;###autoload (autoload 'egfx-mesh-term-open-dired "egfx-mesh" nil t)
;;
;; Function: egfx-mesh-term-select-all ()
;; Select all terminal scrollback and screen text into `kill-ring' (`Cmd+A').
;;;###autoload (autoload 'egfx-mesh-term-select-all "egfx-mesh" nil t)
;;
;; Function: egfx-mesh-term-send-interrupt ()
;; Send `SIGINT' (`C-c') to the active persistent PTY.
;;;###autoload (autoload 'egfx-mesh-term-send-interrupt "egfx-mesh" nil t)
;;
;; Function: egfx-mesh-term-yank ()
;; Paste Emacs `kill-ring' head into the active persistent PTY.
;;;###autoload (autoload 'egfx-mesh-term-yank "egfx-mesh" nil t)
;;
;; Function: egfx-mesh-term-copy ()
;; Copy active GPU terminal or fallback buffer selection into `kill-ring'.
;;;###autoload (autoload 'egfx-mesh-term-copy "egfx-mesh" nil t)
;;
;; Function: egfx-mesh-term-scroll-up (&optional lines)
;; Scroll upward into persistent 10,000-line terminal history.
;;;###autoload (autoload 'egfx-mesh-term-scroll-up "egfx-mesh" nil t)
;;
;; Function: egfx-mesh-term-scroll-down (&optional lines)
;; Scroll downward toward live terminal output and unlock at bottom.
;;;###autoload (autoload 'egfx-mesh-term-scroll-down "egfx-mesh" nil t)
;;
;; Function: egfx-mesh-term-scroll-bottom ()
;; Unlock history scrollback and jump back to the live terminal cursor.
;;;###autoload (autoload 'egfx-mesh-term-scroll-bottom "egfx-mesh" nil t)
;;
;; Function: egfx-mesh-term-search-history ()
;; Project full terminal scrollback + screen into an Emacs buffer (`C-c C-s').
;;;###autoload (autoload 'egfx-mesh-term-search-history "egfx-mesh" nil t)
;;
;; Function: egfx-mesh-term-toggle-copy ()
;; Project full terminal scrollback + screen into an Emacs buffer (`C-c C-s').
;;;###autoload (autoload 'egfx-mesh-term-toggle-copy "egfx-mesh" nil t)
;;
;; Function: egfx-mesh-term-open-oauth ()
;; Open the latest detected CLI OAuth or dev-port URL in 120 FPS browser.
;;;###autoload (autoload 'egfx-mesh-term-open-oauth "egfx-mesh" nil t)
;;
;; Function: egfx-mesh-term-open-at-point ()
;; Open URL or remote `file:line[:col]' under point without TRAMP freeze.
;;;###autoload (autoload 'egfx-mesh-term-open-at-point "egfx-mesh" nil t)
;;
;; Function: egfx-mesh-term-sync-size (&optional window)
;; Resize the remote/local PTY grid to match WINDOW's body dimensions.
;;;###autoload (autoload 'egfx-mesh-term-sync-size "egfx-mesh" nil t)
;;
;; Function: egfx-mesh-term-kill ()
;; Terminate the underlying persistent PTY session and kill this buffer.
;;;###autoload (autoload 'egfx-mesh-term-kill "egfx-mesh" nil t)
;;
;; Function: egfx-mesh-remote-path (node path)
;; Format canonical `/mesh:<node>:<path>' path for NODE (or local PATH).
;;;###autoload (autoload 'egfx-mesh-remote-path "egfx-mesh" nil nil)
;;
;; Function: egfx-mesh-file-name-handler (operation &rest args)
;; Zero-freeze Emacs `file-name-handler-alist' backend for `/mesh:<host>:<path>'.
;;;###autoload (autoload 'egfx-mesh-file-name-handler "egfx-mesh" nil nil)
;;
;; Function: egfx-mesh-dired (&optional node dir)
;; Open native Emacs `Dired' on DIR of local or remote Mesh NODE.
;;;###autoload (autoload 'egfx-mesh-dired "egfx-mesh" nil t)
;;
;; Function: egfx-mesh-file-mode (&optional arg)
;; Compatibility minor mode for remote Mesh file buffers.
;;;###autoload (autoload 'egfx-mesh-file-mode "egfx-mesh" nil t)
;;
;; Function: egfx-mesh-find-file (node path &optional line col)
;; Open remote or local FILE PATH on NODE at 0.00 ms local NVMe shadow speed.
;;;###autoload (autoload 'egfx-mesh-find-file "egfx-mesh" nil t)
;;
;; Function: egfx-mesh-file-push (&optional force)
;; Push current shadow buffer asynchronously to remote node (`CAS' checked).
;;;###autoload (autoload 'egfx-mesh-file-push "egfx-mesh" nil t)
;;
;; Function: egfx-mesh-file-pull ()
;; Refresh current shadow buffer from the remote Mesh node (`C-c C-r').
;;;###autoload (autoload 'egfx-mesh-file-pull "egfx-mesh" nil t)
;;
;; Function: egfx-mesh-fs-flush-queue ()
;; Flush any offline-queued shadow file writes to their remote Mesh nodes.
;;;###autoload (autoload 'egfx-mesh-fs-flush-queue "egfx-mesh" nil t)
;;
;; Function: egfx-mesh-file-show ()
;; Project the current remote or local buffer into 120 FPS in-Emacs browser.
;;;###autoload (autoload 'egfx-mesh-file-show "egfx-mesh" nil t)
;;
;; Function: egfx-mesh-file-beam (&optional dst-node dst-path)
;; P2P transfer current remote or local file directly to DST-NODE.
;;;###autoload (autoload 'egfx-mesh-file-beam "egfx-mesh" nil t)
;;
;; Function: egfx-mesh-open-files (&optional node)
;; Return active and recent remote/local file plists, filtered to NODE.
;;;###autoload (autoload 'egfx-mesh-open-files "egfx-mesh" nil nil)
;;
;; Function: egfx-mesh-search-mode ()
;; Major mode for navigating remote and local Mesh `ripgrep' results.
;;;###autoload (autoload 'egfx-mesh-search-mode "egfx-mesh" nil t)
;;
;; Function: egfx-mesh-search-visit ()
;; Open the search hit at point via `egfx-mesh-find-file' at exact `line:col'.
;;;###autoload (autoload 'egfx-mesh-search-visit "egfx-mesh" nil t)
;;
;; Function: egfx-mesh-rg (query &optional node dir glob)
;; Search QUERY inside DIR on NODE (`ripgrep' + pure-Rust fallback).
;;;###autoload (autoload 'egfx-mesh-rg "egfx-mesh" nil t)
;;
;; Function: egfx-mesh-inbox-mode ()
;; Major mode for triaging multi-machine AI Agent and browser attention items.
;;;###autoload (autoload 'egfx-mesh-inbox-mode "egfx-mesh" nil t)
;;
;; Function: egfx-mesh-inbox ()
;; Open the unified multi-machine Attention Inbox (`*Mesh Inbox*').
;;;###autoload (autoload 'egfx-mesh-inbox "egfx-mesh" nil t)
;;
;; Function: egfx-mesh-inbox-next ()
;; Jump immediately to the top waiting task across all connected Mesh nodes.
;;;###autoload (autoload 'egfx-mesh-inbox-next "egfx-mesh" nil t)
;;
;; Function: egfx-mesh-inbox-refresh ()
;; Fetch latest `inbox.list' snapshot and refresh `*Mesh Inbox*'.
;;;###autoload (autoload 'egfx-mesh-inbox-refresh "egfx-mesh" nil t)
;;
;; Function: egfx-mesh-inbox-visit ()
;; Jump straight to the blocked terminal, OAuth URL, or browser tab at point.
;;;###autoload (autoload 'egfx-mesh-inbox-visit "egfx-mesh" nil t)
;;
;; Function: egfx-mesh-inbox-approve ()
;; Send `y' approval to the blocked local/remote AI Agent PTY at point.
;;;###autoload (autoload 'egfx-mesh-inbox-approve "egfx-mesh" nil t)
;;
;; Function: egfx-mesh-inbox-reject ()
;; Send `n' rejection to the blocked local/remote AI Agent PTY at point.
;;;###autoload (autoload 'egfx-mesh-inbox-reject "egfx-mesh" nil t)
;;
;; Function: egfx-mesh-inbox-continue ()
;; Resume a capacity-interrupted AI Agent PTY at point.
;;;###autoload (autoload 'egfx-mesh-inbox-continue "egfx-mesh" nil t)
;;
;; Function: egfx-mesh-inbox-dismiss ()
;; Dismiss or mark resolved the attention item at point.
;;;###autoload (autoload 'egfx-mesh-inbox-dismiss "egfx-mesh" nil t)
;;
;; Function: egfx-mesh ()
;; Unified single-page workspace hub for Host, Terminal, Files, AI, and Web.
;;;###autoload (autoload 'egfx-mesh "egfx-mesh" nil t)
;;
;; Function: egfx-mesh-open-cockpit ()
;; Open the 120 FPS graphical Mesh Cockpit (`egaf-mesh').
;;;###autoload (autoload 'egfx-mesh-open-cockpit "egfx-mesh" nil t)
;;
;; Function: egfx-mesh-toggle-sidebar ()
;; Toggle the docked 120 FPS Mesh Cockpit sidebar (`egaf-mesh-sidebar').
;;;###autoload (autoload 'egfx-mesh-toggle-sidebar "egfx-mesh" nil t)
;;
;; Function: egfx-mesh-open-web ()
;; Open a webpage or Omnibar in 120 FPS `egfx-browser' synced to active host.
;;;###autoload (autoload 'egfx-mesh-open-web "egfx-mesh" nil t)
;;
;; Function: egfx-mesh-search-memory ()
;; Search full-text memory of previously read web pages (`egfx-browser').
;;;###autoload (autoload 'egfx-mesh-search-memory "egfx-mesh" nil t)
;;
;; Function: egfx-mesh-keep-alive-pages ()
;; Inspect 24/7 cloud Keep-Alive background web pages.
;;;###autoload (autoload 'egfx-mesh-keep-alive-pages "egfx-mesh" nil t)
;;
;; Function: egfx-mesh-watched-pages ()
;; Inspect 24/7 noise-masked watched web pages and change alerts.
;;;###autoload (autoload 'egfx-mesh-watched-pages "egfx-mesh" nil t)
;;
;; Function: egfx-mesh-run-action ()
;; Run a recorded millisecond web quick action (`WebSyscall').
;;;###autoload (autoload 'egfx-mesh-run-action "egfx-mesh" nil t)
;;
;; Function: egfx-mesh-send-context (&optional context)
;; Send active buffer, Dired, browser, or EGAF CONTEXT to a Mesh terminal (`C-c @').
;;;###autoload (autoload 'egfx-mesh-send-context "egfx-mesh" nil t)
;;
;; Function: egfx-mesh-ctl-dispatch (op &rest args)
;; Execute `egfx-ctl' CLI/MCP operation OP with ARGS and return a JSON string.
;;;###autoload (autoload 'egfx-mesh-ctl-dispatch "egfx-mesh" nil nil)

;;; Code:

;;;###autoload
(progn
  (setq file-name-handler-alist
        (cons '("\\`/mesh:" . egfx-mesh-file-name-handler)
              (rassq-delete-all 'egfx-mesh-file-name-handler
                                file-name-handler-alist)))
  (with-eval-after-load 'tramp
    (setq file-name-handler-alist
          (cons '("\\`/mesh:" . egfx-mesh-file-name-handler)
                (rassq-delete-all 'egfx-mesh-file-name-handler
                                  file-name-handler-alist)))))

(eval-and-compile
  (dolist (f (list (bound-and-true-p byte-compile-current-file)
                   (and load-file-name
                        (not (string-suffix-p ".eln" load-file-name))
                        load-file-name)
                   (locate-library "egfx-mesh")
                   buffer-file-name))
    (when-let* ((d (and (stringp f)
                        (expand-file-name "lisp" (file-name-directory f)))))
      (when (file-directory-p d)
        (add-to-list 'load-path d)))))

(require 'egfx-mesh-client)
(require 'egfx-mesh-term)
(require 'egfx-mesh-fs)
(require 'egfx-mesh-inbox)
(require 'egfx-mesh-hub)
(require 'egfx-mesh-bridge)

(provide 'egfx-mesh)
;;; egfx-mesh.el ends here
