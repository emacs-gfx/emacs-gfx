;;; egfx-webgame-app.el --- Chromeless immersive WebGL/WASM game runner -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Wraps `egfx-browser''s public API in a distraction-free game viewport:
;; isolated save profile, disabled dark-mode distortion so original WebGL/2D
;; art stays crisp, sleek game header-line, localhost COOP/COEP server for
;; local bundles, and global Boss Key mute integration with `egfx-audio'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'egfx-browser)
(require 'egfx-webgame-server)
(require 'egfx-webgame-catalog)

(define-error 'egfx-webgame-error "EGFX WebGame error")

(defvar-local egfx-webgame--title nil)
(defvar-local egfx-webgame--engine nil)
(defvar-local egfx-webgame--server-root nil)
(defvar-local egfx-webgame--muted nil)
(defvar-local egfx-webgame--boss-return-buffer nil)

(defvar egfx-webgame--boss-active nil
  "Non-nil while `egfx-webgame-boss-key' has hidden active game buffers.")

(defvar egfx-webgame-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "C-c g f") #'egfx-webgame-focus)
    (define-key map (kbd "C-c g e") #'egfx-webgame-unfocus)
    (define-key map (kbd "C-c g m") #'egfx-webgame-toggle-mute)
    (define-key map (kbd "C-c g r") #'egfx-webgame-reload)
    (define-key map (kbd "C-c g s") #'egfx-webgame-screenshot)
    (define-key map (kbd "C-c g b") #'egfx-webgame-boss-key)
    (define-key map (kbd "C-c g q") #'egfx-webgame-close)
    map)
  "Keymap active inside `egfx-webgame-mode' buffers.")

(defun egfx-webgame--header-btn (label cmd help)
  "Build clickable header-line button LABEL running CMD with tooltip HELP."
  (let ((map (make-sparse-keymap)))
    (define-key map [header-line mouse-1] cmd)
    (propertize label
                'face '(:weight medium)
                'mouse-face 'highlight
                'help-echo help
                'local-map map)))

(defun egfx-webgame--header-line ()
  "Render minimal distraction-free game HUD header-line."
  (let ((title (or egfx-webgame--title "WebGame"))
        (eng (if egfx-webgame--engine
                 (upcase (symbol-name egfx-webgame--engine))
               "WEB"))
        (mute-label (if egfx-webgame--muted "Unmute" "Mute")))
    (concat
     " "
     (propertize "webgame" 'face '(:weight bold :foreground "#38bdf8"))
     (propertize " · " 'face 'shadow)
     (propertize title 'face '(:weight semi-bold))
     (propertize (format " [%s]" eng) 'face 'shadow)
     (propertize "   │   " 'face 'shadow)
     (egfx-webgame--header-btn "Play/Focus" #'egfx-webgame-focus
                               "Focus WebView for keyboard/mouse play (ESC returns to Emacs)")
     "  "
     (egfx-webgame--header-btn mute-label #'egfx-webgame-toggle-mute
                               "Toggle audio mute")
     "  "
     (egfx-webgame--header-btn "Reload" #'egfx-webgame-reload
                               "Reload game")
     "  "
     (egfx-webgame--header-btn "Boss Key" #'egfx-webgame-boss-key
                               "Mute and switch back to code buffer")
     "  "
     (egfx-webgame--header-btn "Quit" #'egfx-webgame-close
                               "Close game buffer")
     (propertize "   │   ESC returns to Emacs" 'face 'shadow))))

(defun egfx-webgame--cleanup-buffer ()
  "Release localhost static server when a local webgame buffer is killed."
  (when egfx-webgame--server-root
    (egfx-webgame--server-release egfx-webgame--server-root)
    (setq egfx-webgame--server-root nil)))

(define-minor-mode egfx-webgame-mode
  "Minor mode marking an `egfx-browser' buffer as a chromeless WebGame viewport."
  :lighter " WebGame"
  :keymap egfx-webgame-mode-map
  (if egfx-webgame-mode
      (progn
        (setq-local header-line-format '(:eval (egfx-webgame--header-line)))
        (add-hook 'kill-buffer-hook #'egfx-webgame--cleanup-buffer nil t)
        (force-mode-line-update))
    (remove-hook 'kill-buffer-hook #'egfx-webgame--cleanup-buffer t)))

(defun egfx-webgame--ensure-buffer ()
  "Ensure current buffer is an active `egfx-webgame-mode' buffer."
  (unless egfx-webgame-mode
    (user-error "Not in an `egfx-webgame' buffer")))

(defun egfx-webgame--sync-browser-mute (muted)
  "Apply MUTED state to current `egfx-webgame' buffer via `egfx-browser'."
  (let* ((st (ignore-errors (egfx-browser-state (current-buffer))))
         (cur (and (plist-get st :muted) t))
         (want (and muted t)))
    (unless (eq cur want)
      (ignore-errors (egfx-browser-toggle-mute)))
    (setq egfx-webgame--muted want)
    (force-mode-line-update)
    want))

(defun egfx-webgame--on-global-mute (muted)
  "Apply global Boss Key MUTED state to all open `egfx-webgame' buffers."
  (dolist (buf (buffer-list))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (when egfx-webgame-mode
          (egfx-webgame--sync-browser-mute muted))))))

(with-eval-after-load 'egfx-audio
  (add-hook 'egfx-audio-mute-hook #'egfx-webgame--on-global-mute))

(defun egfx-webgame--launch (url title engine &optional server-root)
  "Open URL titled TITLE for ENGINE in a chromeless `egfx-webgame' buffer.
Optional SERVER-ROOT identifies a local HTTP server held by the buffer."
  (let* ((prev-buf (current-buffer))
         ;; Disable dark-mode rewriting and tab chrome so game visuals stay pure.
         (egfx-browser-tab-style 'none)
         (egfx-browser-dark-mode 'never)
         (egfx-browser-font-override 'never)
         (buf (egfx-browser-open-in-profile egfx-webgame-profile-name url)))
    (with-current-buffer buf
      (rename-buffer (generate-new-buffer-name (format "*egfx-webgame: %s*" title)))
      (setq egfx-webgame--title title
            egfx-webgame--engine engine
            egfx-webgame--server-root server-root
            egfx-webgame--muted nil
            egfx-webgame--boss-return-buffer (and (buffer-live-p prev-buf) prev-buf))
      (egfx-webgame-mode 1)
      ;; Auto-focus WebView in interactive GUI so keyboard/mouse work immediately.
      (unless noninteractive
        (ignore-errors (egfx-browser-focus-web))))
    buf))

(defun egfx-webgame-open-url (url &optional title)
  "Launch HTML5 / WebGL / WASM game URL with optional display TITLE."
  (interactive "sWebGame URL: ")
  (unless (and (stringp url) (not (string-empty-p (string-trim url))))
    (user-error "WebGame URL must be non-empty"))
  (let* ((u (string-trim url))
         (label (or title
                    (replace-regexp-in-string "\\`https?://\\([^/]+\\).*\\'" "\\1" u))))
    (egfx-webgame--launch u label 'web)))

(defun egfx-webgame-open-dir (directory &optional title entry-file)
  "Serve local HTML5 / Godot 4 / itch.io bundle DIRECTORY over localhost HTTP.
Optional TITLE sets the buffer title; ENTRY-FILE defaults to `index.html'.
Returns the created `egfx-webgame' buffer."
  (interactive "DLocal WebGame directory: ")
  (let ((dir (expand-file-name directory)))
    (unless (file-directory-p dir)
      (signal 'egfx-webgame-error (list (format "Directory not found: %s" dir))))
    (let* ((entry (or entry-file "index.html"))
           (idx (expand-file-name entry dir)))
      (unless (file-readable-p idx)
        (signal 'egfx-webgame-error
                (list (format "Missing %s in %s" entry dir))))
      (let* ((srv (egfx-webgame--server-acquire dir entry))
             (root (car srv))
             (url (cdr srv))
             (label (or title (file-name-nondirectory (directory-file-name dir)))))
        (condition-case err
            (egfx-webgame--launch url label 'local-web root)
          (error
           (egfx-webgame--server-release root)
           (signal (car err) (cdr err))))))))

(defun egfx-webgame-play (&optional game)
  "Play a curated or locally discovered Web/WASM GAME.
GAME may be a catalog ID, title, or nil to prompt interactively."
  (interactive)
  (let* ((entries (egfx-webgame-catalog-entries))
         (choice
          (if game
              (or (egfx-webgame--find-entry game)
                  (user-error "Unknown WebGame: %s" game))
            (let* ((labels
                    (mapcar (lambda (g)
                              (cons (format "%-26s [%s · %s]  %s"
                                            (plist-get g :title)
                                            (upcase (symbol-name (plist-get g :engine)))
                                            (plist-get g :genre)
                                            (plist-get g :summary))
                                    g))
                            entries))
                   (picked (completing-read "Play WebGame: " labels nil t)))
              (cdr (assoc picked labels))))))
    (if-let* ((dir (plist-get choice :dir)))
        (egfx-webgame-open-dir dir (plist-get choice :title))
      (egfx-webgame--launch (plist-get choice :url)
                            (plist-get choice :title)
                            (plist-get choice :engine)))))

(defun egfx-webgame-focus ()
  "Focus the WebGame viewport for direct keyboard, mouse, and gamepad play."
  (interactive)
  (egfx-webgame--ensure-buffer)
  (egfx-browser-focus-web))

(defun egfx-webgame-unfocus ()
  "Return keyboard focus from the WebGame viewport back to Emacs."
  (interactive)
  (egfx-webgame--ensure-buffer)
  (egfx-browser-focus-emacs))

(defun egfx-webgame-toggle-mute ()
  "Toggle audio mute in the current `egfx-webgame' buffer."
  (interactive)
  (egfx-webgame--ensure-buffer)
  (egfx-webgame--sync-browser-mute (not egfx-webgame--muted)))

(defun egfx-webgame-reload ()
  "Reload the current `egfx-webgame' session."
  (interactive)
  (egfx-webgame--ensure-buffer)
  (egfx-browser-reload t))

(defun egfx-webgame-screenshot (&optional file)
  "Save a PNG screenshot of the current `egfx-webgame' viewport to FILE."
  (interactive (list (read-file-name "Save WebGame screenshot PNG: " nil nil nil
                                     "egfx-webgame.png")))
  (egfx-webgame--ensure-buffer)
  (egfx-browser-screenshot file))

(defun egfx-webgame-boss-key ()
  "Instantly mute all games and switch back to the previous Emacs buffer."
  (interactive)
  (when (fboundp 'egfx-audio-set-mute)
    (ignore-errors (egfx-audio-set-mute t t)))
  (egfx-webgame--on-global-mute t)
  (setq egfx-webgame--boss-active t)
  (when egfx-webgame-mode
    (ignore-errors (egfx-browser-focus-emacs))
    (let ((target (and (buffer-live-p egfx-webgame--boss-return-buffer)
                       egfx-webgame--boss-return-buffer)))
      (if target
          (switch-to-buffer target)
        (bury-buffer))))
  t)

(defun egfx-webgame-close ()
  "Close the current `egfx-webgame' buffer and release its server/WebView."
  (interactive)
  (egfx-webgame--ensure-buffer)
  (egfx-browser-close))

(defun egfx-webgame-status (&optional buffer)
  "Return a detached status plist for `egfx-webgame' BUFFER."
  (with-current-buffer (or buffer (current-buffer))
    (list :mode (and egfx-webgame-mode t)
          :title egfx-webgame--title
          :engine egfx-webgame--engine
          :muted (and egfx-webgame--muted t)
          :local-server (and egfx-webgame--server-root t)
          :browser (ignore-errors (egfx-browser-state (current-buffer))))))

(provide 'egfx-webgame-app)
;;; egfx-webgame-app.el ends here
