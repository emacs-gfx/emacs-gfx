;;; egfx-arcade-ui.el --- GPU cover-wall launcher, gamepad navigation & Boss Key -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; GPU-rendered cover-wall game hub for Emacs built atop `egfx''s native
;; retained 2D GPU canvas.  Supports category filtering, instant search,
;; favorites, keyboard + mouse + native Gamepad D-Pad navigation, 1-click
;; install & play, and a global Boss Key that mutes and pauses every live
;; game across all engines in one keypress.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'egfx)
(require 'egfx-arcade-store)
(require 'egfx-arcade-manifest)

(defvar-local egfx-arcade--canvas nil)
(defvar-local egfx-arcade--filter 'all)
(defvar-local egfx-arcade--query "")
(defvar-local egfx-arcade--items nil)
(defvar-local egfx-arcade--selected 0)
(defvar-local egfx-arcade--scroll-y 0.0)
(defvar-local egfx-arcade--cols 4)
(defvar-local egfx-arcade--card-rects nil)
(defvar-local egfx-arcade--hover-idx -1)
(defvar-local egfx-arcade--return-buf nil)

(defconst egfx-arcade--filters
  '((all       . "All")
    (installed . "Installed")
    (favorites . "Favorites")
    (game      . "Emacs Native")
    (retro     . "Retro")
    (webgame   . "Web/WASM")
    (3d        . "Native 3D"))
  "Ordered category filter pills shown in the Arcade `header-line'.")

(defun egfx-arcade--ensure-buffer ()
  "Signal `user-error' unless current buffer is a live `egfx-arcade' hub."
  (unless (derived-mode-p 'egfx-arcade-mode)
    (user-error "Not in an `egfx-arcade' buffer")))

(defun egfx-arcade--filtered-items ()
  "Compute currently filtered and sorted game manifests for this hub buffer."
  (let* ((all (egfx-arcade-catalog))
         (q (downcase (string-trim (or egfx-arcade--query ""))))
         (flt egfx-arcade--filter)
         (kept
          (cl-remove-if-not
           (lambda (g)
             (let* ((eng (plist-get g :engine))
                    (st (egfx-arcade-game-stats (plist-get g :id)))
                    (ok-flt
                     (pcase flt
                       ('all t)
                       ('installed (plist-get g :installed))
                       ('favorites (plist-get st :favorite))
                       ('3d (memq eng '(doom bevy wgpu)))
                       (_ (eq eng flt))))
                    (ok-q
                     (or (string-empty-p q)
                         (string-match-p (regexp-quote q)
                                         (downcase (concat (plist-get g :title) " "
                                                           (or (plist-get g :genre) "") " "
                                                           (or (plist-get g :badge) "") " "
                                                           (or (plist-get g :summary) "")))))))
               (and ok-flt ok-q)))
           all)))
    kept))

;; ---------------------------------------------------------------------------
;; GPU Cover-Wall Rendering
;; ---------------------------------------------------------------------------

(defun egfx-arcade--truncate (text max-chars)
  "Truncate TEXT cleanly to MAX-CHARS with ellipsis if longer."
  (if (and (stringp text) (> (length text) max-chars))
      (concat (substring text 0 (max 1 (- max-chars 1))) "…")
    (or text "")))

(defun egfx-arcade--redraw ()
  "Redraw the GPU cover-wall poster grid onto `egfx-arcade--canvas'."
  (when (and egfx-arcade--canvas (egfx-live-p egfx-arcade--canvas))
    (let* ((cv egfx-arcade--canvas)
           (sz (or (egfx-canvas-size cv) '(960 . 600)))
           (vw (float (max 420 (or (car-safe sz) 960))))
           (vh (float (max 300 (or (cdr-safe sz) 600))))
           (pad 24.0)
           (gap 18.0)
           (cols (max 2 (min 5 (floor (/ (+ (- vw (* 2.0 pad)) gap) 236.0)))))
           (card-w (/ (- vw (* 2.0 pad) (* (1- cols) gap)) (float cols)))
           (card-h 194.0)
           (items egfx-arcade--items)
           (n (length items))
           (sel (if (> n 0) (max 0 (min (1- n) egfx-arcade--selected)) -1))
           (rects nil)
           (cmds nil))
      (setq egfx-arcade--cols cols
            egfx-arcade--selected (max 0 sel))
      ;; Keep selected card comfortably inside scroll viewport
      (when (>= sel 0)
        (let* ((sel-row (/ sel cols))
               (top-y (+ 76.0 (* sel-row (+ card-h gap))))
               (bot-y (+ top-y card-h 24.0)))
          (when (< (- top-y egfx-arcade--scroll-y) 68.0)
            (setq egfx-arcade--scroll-y (max 0.0 (- top-y 76.0))))
          (when (> (- bot-y egfx-arcade--scroll-y) vh)
            (setq egfx-arcade--scroll-y (max 0.0 (- bot-y vh))))))
      (push `(clear :color "#080c17") cmds)
      ;; Poster grid (drawn first, clipped visually beneath hero bar)
      (cl-loop for idx from 0 below n
               for g in items do
               (let* ((col (mod idx cols))
                      (row (/ idx cols))
                      (x (+ pad (* col (+ card-w gap))))
                      (y (- (+ 76.0 (* row (+ card-h gap))) egfx-arcade--scroll-y))
                      (selected (= idx sel))
                      (hovered (= idx egfx-arcade--hover-idx))
                      (accent (or (plist-get g :accent) "#38bdf8"))
                      (accent2 (or (plist-get g :accent2) "#0f172a"))
                      (badge (or (plist-get g :badge) "GAME"))
                      (title (egfx-arcade--truncate (plist-get g :title) 24))
                      (summary (egfx-arcade--truncate (plist-get g :summary) 34))
                      (inst (plist-get g :installed))
                      (st (egfx-arcade-game-stats (plist-get g :id)))
                      (fav (plist-get st :favorite))
                      (plays (plist-get st :plays)))
                 (push (list idx x y card-w card-h) rects)
                 (when (and (> (+ y card-h) 54.0) (< y (+ vh 20.0)))
                   (push `(rrect :x ,x :y ,y :w ,card-w :h ,card-h :radius 12
                                 :fill "#111827"
                                 :stroke ,(cond (selected accent)
                                                (hovered "#475569")
                                                (t "#1f2937"))
                                 :line-width ,(if selected 2.5 1.0))
                         cmds)
                   (push `(rrect :x ,(+ x 6) :y ,(+ y 6) :w ,(- card-w 12) :h 96 :radius 8
                                 :fill ,accent2
                                 :gradient (:linear (,(+ x 6) ,(+ y 6) ,(+ x card-w -6) ,(+ y 102))
                                                    :to ,accent))
                         cmds)
                   (push `(circle :cx ,(+ x (- card-w 34)) :cy ,(+ y 36) :r 24
                                  :fill "#ffffff" :opacity 0.14)
                         cmds)
                   (push `(circle :cx ,(+ x (- card-w 58)) :cy ,(+ y 74) :r 14
                                  :fill "#000000" :opacity 0.18)
                         cmds)
                   (push `(rrect :x ,(+ x 14) :y ,(+ y 14) :w 122 :h 20 :radius 6
                                 :fill "#020617" :opacity 0.68)
                         cmds)
                   (push `(text :x ,(+ x 20) :y ,(+ y 18) :text ,(egfx-arcade--truncate badge 16)
                                :color "#f8fafc" :size 10 :weight bold)
                         cmds)
                   (when fav
                     (push `(text :x ,(+ x (- card-w 28)) :y ,(+ y 15) :text "★"
                                  :color "#fde047" :size 14 :weight bold)
                           cmds))
                   (push `(rrect :x ,(+ x 14) :y ,(+ y 74) :w ,(if inst 60 92) :h 19 :radius 6
                                 :fill ,(if inst "#064e3b" "#1e293b") :opacity 0.9)
                         cmds)
                   (push `(text :x ,(+ x 21) :y ,(+ y 78) :text ,(if inst "READY" "1-CLICK GET")
                                :color ,(if inst "#6ee7b7" "#fde68a") :size 9 :weight bold)
                         cmds)
                   (push `(text :x ,(+ x 12) :y ,(+ y 112) :text ,title
                                :color "#f8fafc" :size 13 :weight bold)
                         cmds)
                   (push `(text :x ,(+ x 12) :y ,(+ y 134) :text ,summary
                                :color "#94a3b8" :size 10)
                         cmds)
                   (push `(text :x ,(+ x 12) :y ,(+ y 164)
                                :text ,(format "%s%s"
                                               (or (plist-get g :genre) "")
                                               (if (> plays 0) (format "  ·  Played %d×" plays) ""))
                                :color "#64748b" :size 10)
                         cmds))))
      ;; Hero banner header strip on top so scrolled cards slide smoothly underneath
      (push `(rect :x 0 :y 0 :w ,vw :h 60 :fill "#0d1324") cmds)
      (push `(rect :x 0 :y 59 :w ,vw :h 1 :fill "#1e293b") cmds)
      (push `(text :x ,pad :y 18 :text "EMACS GFX ARCADE"
                   :color "#f8fafc" :size 16 :weight bold)
            cmds)
      (push `(text :x ,(+ pad 206) :y 21
                   :text ,(format "%d games  ·  Enter / Click to Play  ·  f Favorite  ·  / Search  ·  B Boss Key" n)
                   :color "#94a3b8" :size 11)
            cmds)
      (when (= n 0)
        (push `(text :x ,pad :y 110
                     :text "No games match the current filter.  Press `a' for All or `/' to clear search."
                     :color "#94a3b8" :size 14)
              cmds))
      (setq egfx-arcade--card-rects (nreverse rects))
      (egfx-draw cv (nreverse cmds)))))

;; ---------------------------------------------------------------------------
;; Interaction, Header-Line & Gamepad Navigation
;; ---------------------------------------------------------------------------

(defun egfx-arcade--hl-btn (label help fn &optional active)
  "Build header-line filter button LABEL running FN with tooltip HELP.
Highlight when ACTIVE is non-nil."
  (let ((map (make-sparse-keymap)))
    (define-key map [header-line mouse-1]
                (lambda (ev)
                  (interactive "e")
                  (let ((win (posn-window (event-start ev))))
                    (when (window-live-p win)
                      (with-selected-window win (funcall fn))))))
    (propertize label
                'face (if active '(:weight bold :foreground "#38bdf8") 'default)
                'mouse-face 'highlight
                'help-echo help
                'local-map map)))

(defun egfx-arcade--render-header-line ()
  "Render clickable filter & Boss Key bar in `header-line'."
  (let ((sep (propertize "  │  " 'face 'shadow)))
    (concat
     "  "
     (mapconcat
      (lambda (pair)
        (let ((sym (car pair))
              (lbl (cdr pair)))
          (egfx-arcade--hl-btn lbl (format "Filter: %s" lbl)
                               (lambda () (egfx-arcade-set-filter sym))
                               (eq egfx-arcade--filter sym))))
      egfx-arcade--filters
      "  ")
     sep
     (egfx-arcade--hl-btn
      (if (string-empty-p egfx-arcade--query) "Search (/)" (format "Filter: %s" egfx-arcade--query))
      "Search games (/)" #'egfx-arcade-search (not (string-empty-p egfx-arcade--query)))
     "  "
     (egfx-arcade--hl-btn "Boss Key (B)" "Mute and pause all active games" #'egfx-arcade-boss-key nil))))

(defun egfx-arcade--hit-card (x y)
  "Return index of card containing canvas point (X, Y), or -1."
  (or (cl-loop for rect in egfx-arcade--card-rects
               for idx = (nth 0 rect)
               for rx = (nth 1 rect)
               for ry = (nth 2 rect)
               for rw = (nth 3 rect)
               for rh = (nth 4 rect)
               when (and (>= x rx) (<= x (+ rx rw))
                         (>= y ry) (<= y (+ ry rh)))
               return idx)
      -1))

(defun egfx-arcade--refresh ()
  "Recompute filtered manifest list and redraw the GPU cover-wall."
  (setq egfx-arcade--items (egfx-arcade--filtered-items))
  (force-mode-line-update)
  (egfx-arcade--redraw))

(defun egfx-arcade-set-filter (filter)
  "Set active category FILTER for the `egfx-arcade' cover-wall.
Valid values are `all', `installed', `favorites', `game', `retro',
`webgame', and `3d'."
  (interactive
   (list (intern (completing-read "Arcade filter: "
                                  (mapcar (lambda (p) (symbol-name (car p))) egfx-arcade--filters)
                                  nil t))))
  (egfx-arcade--ensure-buffer)
  (setq egfx-arcade--filter filter
        egfx-arcade--selected 0
        egfx-arcade--scroll-y 0.0)
  (egfx-arcade--refresh)
  filter)

(defun egfx-arcade-search (query)
  "Filter `egfx-arcade' cover-wall by substring QUERY (empty clears search)."
  (interactive "sSearch games (empty to clear): ")
  (egfx-arcade--ensure-buffer)
  (setq egfx-arcade--query (or query "")
        egfx-arcade--selected 0
        egfx-arcade--scroll-y 0.0)
  (egfx-arcade--refresh)
  egfx-arcade--query)

(defun egfx-arcade-move (delta)
  "Move selected poster cursor by DELTA cards."
  (egfx-arcade--ensure-buffer)
  (let ((n (length egfx-arcade--items)))
    (when (> n 0)
      (setq egfx-arcade--selected (max 0 (min (1- n) (+ egfx-arcade--selected delta))))
      (egfx-arcade--redraw)))
  egfx-arcade--selected)

(defun egfx-arcade-launch-selected ()
  "Launch (installing first if needed) the currently selected game poster."
  (interactive)
  (egfx-arcade--ensure-buffer)
  (let ((game (nth egfx-arcade--selected egfx-arcade--items)))
    (unless game
      (user-error "No game selected"))
    (let ((id (plist-get game :id))
          (fn (plist-get game :launch-fn)))
      (egfx-arcade-record-launch id)
      (funcall fn))))

(defun egfx-arcade-favorite-selected ()
  "Toggle favorite star on the currently selected game poster."
  (interactive)
  (egfx-arcade--ensure-buffer)
  (when-let* ((game (nth egfx-arcade--selected egfx-arcade--items)))
    (let ((fav (egfx-arcade-toggle-favorite (plist-get game :id))))
      (egfx-arcade--refresh)
      (message "egfx-arcade: %s %s"
               (plist-get game :title)
               (if fav "added to Favorites" "removed from Favorites"))
      fav)))

(defun egfx-arcade-boss-key ()
  "Globally mute all audio, pause all active games, and switch back to code."
  (interactive)
  (when (fboundp 'egfx-audio-set-mute)
    (ignore-errors (egfx-audio-set-mute t t)))
  (let ((paused 0))
    (dolist (buf (buffer-list))
      (when (buffer-live-p buf)
        (with-current-buffer buf
          (cond
           ((and (derived-mode-p 'egfx-retro-mode) (fboundp 'egfx-retro-pause))
            (ignore-errors (egfx-retro-pause t))
            (setq paused (1+ paused)))
           ((and (derived-mode-p 'egfx-doom-mode) (fboundp 'egfx-doom-pause))
            (ignore-errors (egfx-doom-pause t))
            (setq paused (1+ paused)))
           ((and (derived-mode-p 'egfx-game-mode) (fboundp 'egfx-game-toggle-pause))
            (ignore-errors (egfx-game-toggle-pause t))
            (setq paused (1+ paused)))
           ((and (derived-mode-p 'egfx-bevy-mode) (fboundp 'egfx-bevy-pause))
            (ignore-errors (egfx-bevy-pause t))
            (setq paused (1+ paused)))
           ((and (derived-mode-p 'egfx-wgpu-mode) (fboundp 'egfx-wgpu-pause))
            (ignore-errors (egfx-wgpu-pause t))
            (setq paused (1+ paused)))
           ((and (bound-and-true-p egfx-webgame-mode) (fboundp 'egfx-webgame-boss-key))
            (ignore-errors (egfx-webgame-boss-key))
            (setq paused (1+ paused)))))))
    (let ((target (cl-find-if
                   (lambda (b)
                     (and (buffer-live-p b)
                          (not (string-prefix-p " " (buffer-name b)))
                          (with-current-buffer b
                            (not (or (derived-mode-p 'egfx-arcade-mode)
                                     (derived-mode-p 'egfx-retro-mode)
                                     (derived-mode-p 'egfx-doom-mode)
                                     (derived-mode-p 'egfx-game-mode)
                                     (derived-mode-p 'egfx-bevy-mode)
                                     (derived-mode-p 'egfx-wgpu-mode)
                                     (bound-and-true-p egfx-webgame-mode))))))
                   (buffer-list))))
      (when target
        (switch-to-buffer target)))
    (message "egfx-arcade Boss Key: muted all audio, paused %d session(s)" paused)
    paused))

(defun egfx-arcade--handle-gamepad (buf ev)
  "Handle native Gamepad D-Pad & South button inside `egfx-arcade' BUF."
  (when (and (buffer-live-p buf) (eq (plist-get ev :type) 'gamepad-button) (plist-get ev :down))
    (with-current-buffer buf
      (pcase (plist-get ev :button)
        ('dpad-left  (egfx-arcade-move -1))
        ('dpad-right (egfx-arcade-move 1))
        ('dpad-up    (egfx-arcade-move (- egfx-arcade--cols)))
        ('dpad-down  (egfx-arcade-move egfx-arcade--cols))
        ((or 'south 'start) (egfx-arcade-launch-selected))
        ('north      (egfx-arcade-favorite-selected))))))

(defun egfx-arcade--cleanup-buffer ()
  "Close live GPU canvas when `egfx-arcade' buffer is killed."
  (when (and egfx-arcade--canvas (egfx-live-p egfx-arcade--canvas))
    (ignore-errors (egfx-close egfx-arcade--canvas)))
  (setq egfx-arcade--canvas nil))

(defvar-keymap egfx-arcade-mode-map
  :doc "Keymap for `egfx-arcade-mode' cover-wall launcher."
  "RET"     #'egfx-arcade-launch-selected
  "SPC"     #'egfx-arcade-launch-selected
  "f"       #'egfx-arcade-favorite-selected
  "/"       #'egfx-arcade-search
  "B"       #'egfx-arcade-boss-key
  "g"       (lambda () (interactive) (egfx-arcade--refresh))
  "a"       (lambda () (interactive) (egfx-arcade-set-filter 'all))
  "<right>" (lambda () (interactive) (egfx-arcade-move 1))
  "l"       (lambda () (interactive) (egfx-arcade-move 1))
  "<left>"  (lambda () (interactive) (egfx-arcade-move -1))
  "h"       (lambda () (interactive) (egfx-arcade-move -1))
  "<down>"  (lambda () (interactive) (egfx-arcade-move egfx-arcade--cols))
  "j"       (lambda () (interactive) (egfx-arcade-move egfx-arcade--cols))
  "<up>"    (lambda () (interactive) (egfx-arcade-move (- egfx-arcade--cols)))
  "k"       (lambda () (interactive) (egfx-arcade-move (- egfx-arcade--cols)))
  "q"       #'quit-window
  "Q"       #'kill-current-buffer)

(define-derived-mode egfx-arcade-mode special-mode "Arcade"
  "Major mode hosting the `egfx-arcade' GPU cover-wall game launcher."
  :group 'egfx-arcade
  (setq-local buffer-read-only t
              cursor-type nil
              truncate-lines t
              show-trailing-whitespace nil
              header-line-format '(:eval (egfx-arcade--render-header-line)))
  (add-hook 'kill-buffer-hook #'egfx-arcade--cleanup-buffer nil t))

(defun egfx-arcade ()
  "Open the unified `egfx-arcade' GPU cover-wall game hub."
  (interactive)
  (let* ((prev (current-buffer))
         (buf (get-buffer-create "*egfx-arcade*"))
         (win (progn (pop-to-buffer-same-window buf) (selected-window)))
         (use-mock (eq egfx-default-backend 'mock)))
    (with-current-buffer buf
      (when (and egfx-arcade--canvas (egfx-live-p egfx-arcade--canvas))
        (egfx-close egfx-arcade--canvas))
      (egfx-arcade-mode)
      (setq egfx-arcade--return-buf (and (buffer-live-p prev) prev)
            egfx-arcade--filter 'all
            egfx-arcade--query ""
            egfx-arcade--selected 0
            egfx-arcade--scroll-y 0.0
            egfx-arcade--hover-idx -1
            egfx-arcade--canvas
            (egfx-canvas
             :in win
             :backend (if use-mock 'mock 'native-gpu)
             :fallback (if use-mock '(mock) '(ascii))
             :background "#080c17"
             :multi-window 'active-only
             :on-click (lambda (ev)
                         (when (buffer-live-p buf)
                           (with-current-buffer buf
                             (let ((hit (egfx-arcade--hit-card
                                         (float (or (plist-get ev :x) -1))
                                         (float (or (plist-get ev :y) -1)))))
                               (when (>= hit 0)
                                 (setq egfx-arcade--selected hit)
                                 (egfx-arcade--redraw)
                                 (egfx-arcade-launch-selected))))))
             :on-hover (lambda (ev)
                         (when (buffer-live-p buf)
                           (with-current-buffer buf
                             (let ((hit (egfx-arcade--hit-card
                                         (float (or (plist-get ev :x) -1))
                                         (float (or (plist-get ev :y) -1)))))
                               (unless (= hit egfx-arcade--hover-idx)
                                 (setq egfx-arcade--hover-idx hit)
                                 (egfx-arcade--redraw))))))
             :on-wheel (lambda (ev)
                         (when (buffer-live-p buf)
                           (with-current-buffer buf
                             (let ((dy (float (or (plist-get ev :dy) 0.0))))
                               (setq egfx-arcade--scroll-y
                                     (max 0.0 (+ egfx-arcade--scroll-y (* dy 28.0))))
                               (egfx-arcade--redraw)))))
             :on-resize (lambda (_ev)
                          (when (buffer-live-p buf)
                            (with-current-buffer buf (egfx-arcade--redraw))))
             :on-gamepad (lambda (ev) (egfx-arcade--handle-gamepad buf ev))))
      (egfx-arcade--refresh))
    buf))

(provide 'egfx-arcade-ui)
;;; egfx-arcade-ui.el ends here
