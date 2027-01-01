;;; egaf-web.el --- Standalone Web application runtime & self-hosted server for EGAF -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Kinney Zhang

;; Author: Kinney Zhang <vhkdzszh@gmail.com>
;; Maintainer: Kinney Zhang <vhkdzszh@gmail.com>
;; Version: 0.1.0
;; URL: https://github.com/emacs-gfx/egaf-web
;; Keywords: convenience, tools, comm, multimedia, hypermedia, gui
;; Package-Requires: ((emacs "29.1") (egfx "0.2.39") (egaf "0.1.37"))

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Standalone Web application host and headless self-hosted server for EGAF.
;; Projects any `egaf-defapp' application into modern web browsers (`egfx-browser',
;; Chrome, Safari, Firefox, Edge, and mobile PWAs) strictly through `egaf''s
;; public `egaf-remote-*' Host Adapter SPI, keeping `egaf' core 100% pure:
;;
;; - 120 FPS `"EGF1"' binary scene delta bus over loopback TCP + HiDPI `<canvas>'
;;   2D multi-surface window compositor (modals, `?` palettes, `/` omniboxes,
;;   and draggable/resizable floating windows inside the browser tab) + `0 ms'
;;   client-side optimistic wheel scrolling.
;; - Multi-tab & multi-device session view isolation (`sessionStorage' per-tab
;;   IDs with warm F5 reload / Wi-Fi reconnect retention).
;; - Two-tier configuration & persistence: single server `--config-dir'
;;   (`~/.config/egaf' by default, loading optional `init.el' and persisting
;;   Web UI `defcustom' edits atomically to `custom.el') paired with per-device
;;   browser `localStorage' (`theme', `fontPreset', `uiScale').
;; - Full browser capabilities: Virtual `mpv' HTTP Range audio streaming proxy
;;   + WebAudio vocal boost & chimes + `MediaSession' hardware media keys,
;;   Web `Notification' API + unread tab badges, schema-typed `#key=val' URL
;;   deep-link routing with Browser Back/Forward, open-source `@font-face'
;;   WebFont serving, standalone PWA install manifest + Service Worker, and
;;   mobile pinch-to-zoom, long-press context menu & `visualViewport' keyboard
;;   avoidance.
;;
;; Public API
;;
;; Load this package with (require 'egaf-web).  Only the interfaces listed
;; below are supported for external consumers.
;;
;; Variable: egaf-web-default-port
;; Default TCP port used by `egaf-web-serve' when `:port' is omitted (default 8765).
;;
;; Variable: egaf-web-default-host
;; Default bind address used by `egaf-web-serve' when `:host' is omitted.
;;
;; Variable: egaf-web-config-dir
;; Directory storing optional `init.el' and Web-persisted `custom.el'.
;;
;; Variable: egaf-web-session-isolation
;; Non-nil isolates view state per browser tab while sharing backend workers.
;;
;; Variable: egaf-web-session-ttl
;; Seconds to keep an isolated tab session warm across F5 reloads/reconnects.
;;
;; Variable: egaf-web-audio-bridge
;; Non-nil streams `mpv' media and alert tones directly to connected Web browsers.
;;
;; Function: egaf-web-serve (&key app apps port host auth-token config-dir (shared-session 'default) open)
;; Start or update the standalone `egaf-web' application server.
;;;###autoload (autoload 'egaf-web-serve "egaf-web" nil t)
;;
;; Function: egaf-web-stop ()
;; Stop active `egaf-web-serve' gateway, flush settings, and remove advices.
;;;###autoload (autoload 'egaf-web-stop "egaf-web" nil t)
;;
;; Function: egaf-web-status ()
;; Return status plist describing active `egaf-web-serve' Web gateway.
;;;###autoload (autoload 'egaf-web-status "egaf-web" nil nil)
;;
;; Function: egaf-web-load-config (&optional config-dir redirect-user-dir)
;; Initialize `egaf-web' CONFIG-DIR (`init.el' + `custom.el').
;;;###autoload (autoload 'egaf-web-load-config "egaf-web" nil nil)
;;
;; Function: egaf-web-save-custom-now ()
;; Atomically write all customized `egaf-*' / `egfx-*' variables to disk.
;;;###autoload (autoload 'egaf-web-save-custom-now "egaf-web" nil nil)
;;
;; Function: egaf-serve (&key app apps port host auth-token config-dir (shared-session 'default) open)
;; Convenience command alias for `egaf-web-serve'.
;;;###autoload (autoload 'egaf-serve "egaf-web" nil t)
;;
;; Function: egaf-serve-stop ()
;; Convenience command alias for `egaf-web-stop'.
;;;###autoload (autoload 'egaf-serve-stop "egaf-web" nil t)
;;
;; Function: egaf-serve-status ()
;; Convenience function alias for `egaf-web-status'.
;;;###autoload (autoload 'egaf-serve-status "egaf-web" nil nil)

;;; Code:

(defgroup egaf-web nil
  "Standalone Web application projection and self-hosted server for EGAF."
  :group 'applications
  :prefix "egaf-web-")

(eval-and-compile
  (let ((lisp-dir
         (catch 'found
           (dolist (file (list (bound-and-true-p byte-compile-current-file)
                               (and load-file-name
                                    (not (string-suffix-p ".eln" load-file-name))
                                    load-file-name)
                               (locate-library "egaf-web")
                               buffer-file-name))
             (when (stringp file)
               (let* ((dir (file-name-directory file))
                      (sub (and dir (expand-file-name "lisp" dir))))
                 (when (and sub
                            (file-directory-p sub)
                            (or (file-exists-p (expand-file-name "egaf-web.el" dir))
                                (file-exists-p (expand-file-name "egaf-web.elc" dir))))
                   (throw 'found sub))))))))
    (when lisp-dir
      (add-to-list 'load-path lisp-dir))))

(require 'egfx)
(require 'egaf)
(require 'egaf-web-config)
(require 'egaf-web-protocol)
(require 'egaf-web-bridge)
(require 'egaf-web-server)

(provide 'egaf-web)
;;; egaf-web.el ends here
