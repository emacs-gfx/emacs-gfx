;;; egfx-webgame.el --- Immersive WebGL, WASM, Godot-Web & PICO-8 game host for Emacs -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Kinney Zhang

;; Author: Kinney Zhang <vhkdzszh@gmail.com>
;; Maintainer: Kinney Zhang <vhkdzszh@gmail.com>
;; Version: 0.1.0
;; URL: https://github.com/emacs-gfx/egfx-webgame
;; Keywords: games, multimedia, web
;; Package-Requires: ((emacs "29.1") (egfx "0.1.0") (egfx-browser "0.6.0"))

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Chromeless immersive game runner for WebGL2, WebGPU, WebAssembly,
;; Godot 4 HTML5, Unity WebGL, PICO-8 Web, and WASM-4 games inside Emacs.
;; Reuses `egfx-browser''s cross-platform native WebView (WKWebView /
;; WebView2 / WebKitGTK) with an isolated save profile, zero-dependency
;; localhost COOP/COEP HTTP server for local game folders, curated
;; ad-free open-source catalog, and global Boss Key mute.
;;
;; Public API
;;
;; Load this package with (require 'egfx-webgame) after adding this repository,
;; `egfx', and `egfx-browser' to `load-path'.
;;
;; --- Configuration & Catalog ---
;;
;; Error: egfx-webgame-error
;; Root error signaled when an `egfx-webgame' operation fails.
;;
;; Variable: egfx-webgame-directory
;; Local directory scanned for unzipped HTML5 / Godot-Web / WASM game bundles.
;;
;; Variable: egfx-webgame-profile-name
;; Isolated `egfx-browser' profile name storing Web/WASM game saves.
;;
;; Variable: egfx-webgame-catalog
;; Curated list of free WebGL / WASM / PICO-8 / HTML5 games.
;;
;; Variable: egfx-webgame-mode-map
;; Keymap active inside `egfx-webgame-mode' buffers.
;;
;; Function: egfx-webgame-discover-local ()
;; Scan `egfx-webgame-directory' for local HTML5/WASM game bundles.
;;;###autoload (autoload 'egfx-webgame-discover-local "egfx-webgame" nil nil)
;;
;; Function: egfx-webgame-catalog-entries ()
;; Return combined list of local bundles and curated online Web/WASM games.
;;;###autoload (autoload 'egfx-webgame-catalog-entries "egfx-webgame" nil nil)
;;
;; --- Launching & Controls ---
;;
;; Function: egfx-webgame-mode (&optional arg)
;; Minor mode marking an `egfx-browser' buffer as a chromeless WebGame viewport.
;;;###autoload (autoload 'egfx-webgame-mode "egfx-webgame" nil t)
;;
;; Function: egfx-webgame-play (&optional game)
;; Play a curated or locally discovered Web/WASM GAME.
;;;###autoload (autoload 'egfx-webgame-play "egfx-webgame" nil t)
;;
;; Function: egfx-webgame-open-url (url &optional title)
;; Launch any online HTML5 / WebGL / WASM game URL in immersive game mode.
;;;###autoload (autoload 'egfx-webgame-open-url "egfx-webgame" nil t)
;;
;; Function: egfx-webgame-open-dir (directory &optional title entry-file)
;; Serve local HTML5 / Godot 4 / itch.io bundle DIRECTORY over localhost HTTP.
;;;###autoload (autoload 'egfx-webgame-open-dir "egfx-webgame" nil t)
;;
;; Function: egfx-webgame-focus ()
;; Focus the WebGame viewport for direct keyboard, mouse, and gamepad play.
;;;###autoload (autoload 'egfx-webgame-focus "egfx-webgame" nil t)
;;
;; Function: egfx-webgame-unfocus ()
;; Return keyboard focus from the WebGame viewport back to Emacs.
;;;###autoload (autoload 'egfx-webgame-unfocus "egfx-webgame" nil t)
;;
;; Function: egfx-webgame-toggle-mute ()
;; Toggle audio mute in the current `egfx-webgame' buffer.
;;;###autoload (autoload 'egfx-webgame-toggle-mute "egfx-webgame" nil t)
;;
;; Function: egfx-webgame-reload ()
;; Reload the current `egfx-webgame' session.
;;;###autoload (autoload 'egfx-webgame-reload "egfx-webgame" nil t)
;;
;; Function: egfx-webgame-screenshot (&optional file)
;; Save a PNG screenshot of the current `egfx-webgame' viewport to FILE.
;;;###autoload (autoload 'egfx-webgame-screenshot "egfx-webgame" nil t)
;;
;; Function: egfx-webgame-boss-key ()
;; Instantly mute all games and switch back to the previous Emacs buffer.
;;;###autoload (autoload 'egfx-webgame-boss-key "egfx-webgame" nil t)
;;
;; Function: egfx-webgame-close ()
;; Close the current `egfx-webgame' buffer and release its server/WebView.
;;;###autoload (autoload 'egfx-webgame-close "egfx-webgame" nil t)
;;
;; Function: egfx-webgame-status (&optional buffer)
;; Return a detached status plist for `egfx-webgame' BUFFER.
;;;###autoload (autoload 'egfx-webgame-status "egfx-webgame" nil nil)

;;; Code:

(eval-and-compile
  (let ((lisp-dir
         (catch 'found
           (dolist (file (list (bound-and-true-p byte-compile-current-file)
                               (and load-file-name
                                    (not (string-suffix-p ".eln" load-file-name))
                                    load-file-name)
                               (locate-library "egfx-webgame")
                               buffer-file-name))
             (when (stringp file)
               (let* ((dir (file-name-directory file))
                      (sub (and dir (expand-file-name "lisp" dir))))
                 (when (and sub
                            (file-directory-p sub)
                            (or (file-exists-p (expand-file-name "egfx-webgame.el" dir))
                                (file-exists-p (expand-file-name "egfx-webgame.elc" dir))))
                   (throw 'found sub))))))))
    (when lisp-dir
      (add-to-list 'load-path lisp-dir))))

(require 'egfx-webgame-server)
(require 'egfx-webgame-catalog)
(require 'egfx-webgame-app)

(provide 'egfx-webgame)
;;; egfx-webgame.el ends here
