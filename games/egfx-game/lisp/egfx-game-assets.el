;;; egfx-game-assets.el --- Sprite atlases, animations, Tiled .tmj maps & saves -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Asset pipeline for `egfx-game': GPU PNG sprite-atlas slicing with flip UVs,
;; frame animation evaluation, official Tiled JSON (`.tmj') tilemap & object
;; layer parsing, and persistent JSON save-slot storage.

;;; Code:

(require 'cl-lib)
(require 'json)

(declare-function egfx-wgpu-load-texture "egfx-wgpu" (canvas path &optional filter))

(cl-defstruct (egfx-game-atlas (:constructor egfx-game-atlas--create))
  "GPU-resident sprite atlas metadata with precomputed UV lookup table."
  tex-id width height tile-w tile-h cols rows margin spacing path uv-table)

(defun egfx-game--build-uv-table (w h tile-w tile-h cols rows margin spacing)
  "Precompute flat float vector of `(u0 v0 u1 v1)' per tile for zero-alloc draw."
  (let* ((total (* cols rows))
         (tbl (make-vector (* total 4) 0.0))
         (aw (float (max 1 w)))
         (ah (float (max 1 h)))
         (tw (float tile-w))
         (th (float tile-h))
         (eps-u (/ 0.02 aw))
         (eps-v (/ 0.02 ah)))
    (dotimes (idx total)
      (let* ((col (mod idx cols))
             (row (/ idx cols))
             (x0 (+ margin (* col (+ tw spacing))))
             (y0 (+ margin (* row (+ th spacing))))
             (base (* idx 4)))
        (aset tbl base       (+ (/ x0 aw) eps-u))
        (aset tbl (+ base 1) (+ (/ y0 ah) eps-v))
        (aset tbl (+ base 2) (- (/ (+ x0 tw) aw) eps-u))
        (aset tbl (+ base 3) (- (/ (+ y0 th) ah) eps-v))))
    tbl))

(defun egfx-game-atlas-load (canvas png-path tile-w tile-h &optional filter margin spacing)
  "Load PNG-PATH onto CANVAS GPU as a TILE-W x TILE-H grid atlas.
Optional FILTER is `nearest' (default) or `linear'; MARGIN and SPACING
default to 0."
  (require 'egfx-wgpu)
  (let* ((info (egfx-wgpu-load-texture canvas png-path (or filter 'nearest)))
         (w (max 1 (plist-get info :width)))
         (h (max 1 (plist-get info :height)))
         (m (or margin 0))
         (sp (or spacing 0))
         (cols (max 1 (/ (+ (- w (* 2 m)) sp) (+ tile-w sp))))
         (rows (max 1 (/ (+ (- h (* 2 m)) sp) (+ tile-h sp)))))
    (egfx-game-atlas--create
     :tex-id (plist-get info :id)
     :width w
     :height h
     :tile-w tile-w
     :tile-h tile-h
     :cols cols
     :rows rows
     :margin m
     :spacing sp
     :path (expand-file-name png-path)
     :uv-table (egfx-game--build-uv-table w h tile-w tile-h cols rows m sp))))

(defun egfx-game-atlas-uv (atlas index &optional flip-x flip-y)
  "Return normalized UV list `(u0 v0 u1 v1)' for 0-based tile INDEX in ATLAS.
When FLIP-X or FLIP-Y is non-nil, swap horizontal or vertical UVs."
  (let* ((cols (max 1 (egfx-game-atlas-cols atlas)))
         (col (mod index cols))
         (row (/ index cols))
         (m (egfx-game-atlas-margin atlas))
         (sp (egfx-game-atlas-spacing atlas))
         (tw (float (egfx-game-atlas-tile-w atlas)))
         (th (float (egfx-game-atlas-tile-h atlas)))
         (aw (float (max 1 (egfx-game-atlas-width atlas))))
         (ah (float (max 1 (egfx-game-atlas-height atlas))))
         ;; Inset by 0.001 texels to avoid atlas edge bleeding
         (eps-u (/ 0.02 aw))
         (eps-v (/ 0.02 ah))
         (x0 (+ m (* col (+ tw sp))))
         (y0 (+ m (* row (+ th sp))))
         (u0 (+ (/ x0 aw) eps-u))
         (v0 (+ (/ y0 ah) eps-v))
         (u1 (- (/ (+ x0 tw) aw) eps-u))
         (v1 (- (/ (+ y0 th) ah) eps-v)))
    (list (if flip-x u1 u0)
          (if flip-y v1 v0)
          (if flip-x u0 u1)
          (if flip-y v0 v1))))

(defun egfx-game-anim-frame (frames fps elapsed &rest args)
  "Return the active frame element from sequence FRAMES at FPS and ELAPSED sec.
Optional ARGS may be omitted (defaults to looping), `:loop BOOL', or a single
boolean LOOP argument.  When looping is nil, clamp at the final frame."
  (let* ((should-loop (cond
                       ((null args) t)
                       ((plist-member args :loop) (plist-get args :loop))
                       (t (car args))))
         (n (length frames))
         (idx (if (<= n 1)
                  0
                (let ((raw (floor (* (max 0.0 elapsed) (max 0.1 fps)))))
                  (if should-loop
                      (mod raw n)
                    (min (1- n) raw))))))
    (elt frames idx)))

;; ---------------------------------------------------------------------------
;; Tiled JSON (`.tmj') Tilemap Parser
;; ---------------------------------------------------------------------------

(cl-defstruct (egfx-game-tilemap (:constructor egfx-game-tilemap--create))
  "Parsed Tiled `.tmj' tilemap with tile layers, solid mask, and object spawns."
  width height tile-w tile-h layers solid-layer objects properties)

(defconst egfx-game--tiled-flip-h #x80000000)
(defconst egfx-game--tiled-flip-v #x40000000)
(defconst egfx-game--tiled-gid-mask #x1FFFFFFF)

(defun egfx-game-tilemap-load (tmj-path &optional solid-layer-name)
  "Parse Tiled JSON `.tmj' map at TMJ-PATH into an `egfx-game-tilemap'.
Optional SOLID-LAYER-NAME selects the collision layer (default `\"solid\"' or
first tilelayer)."
  (let* ((json-object-type 'plist)
         (json-array-type 'vector)
         (json-key-type 'keyword)
         (raw (json-read-file (expand-file-name tmj-path)))
         (w (plist-get raw :width))
         (h (plist-get raw :height))
         (tw (plist-get raw :tilewidth))
         (th (plist-get raw :tileheight))
         (tile-layers nil)
         (objects nil)
         (solid-name (or solid-layer-name "solid"))
         (solid-vec nil))
    (seq-doseq (layer (plist-get raw :layers))
      (let ((ltype (plist-get layer :type))
            (lname (plist-get layer :name)))
        (cond
         ((equal ltype "tilelayer")
          (let ((data (plist-get layer :data)))
            (push (list :name lname :data data
                        :visible (not (eq (plist-get layer :visible) :json-false)))
                  tile-layers)
            (when (equal lname solid-name)
              (setq solid-vec data))))
         ((equal ltype "objectgroup")
          (seq-doseq (obj (plist-get layer :objects))
            (push (list :layer lname
                        :name (plist-get obj :name)
                        :type (or (plist-get obj :type) (plist-get obj :class))
                        :x (float (or (plist-get obj :x) 0.0))
                        :y (float (or (plist-get obj :y) 0.0))
                        :w (float (or (plist-get obj :width) 0.0))
                        :h (float (or (plist-get obj :height) 0.0)))
                  objects))))))
    (setq tile-layers (nreverse tile-layers))
    (unless solid-vec
      (setq solid-vec (plist-get (car tile-layers) :data)))
    (egfx-game-tilemap--create
     :width w
     :height h
     :tile-w tw
     :tile-h th
     :layers tile-layers
     :solid-layer solid-vec
     :objects (nreverse objects)
     :properties (plist-get raw :properties))))

(defun egfx-game-tilemap-gid-at (tmap tx ty &optional layer-data)
  "Return raw tile GID at integer cell (TX, TY) in TMAP, or 0 if out of bounds."
  (let ((w (egfx-game-tilemap-width tmap))
        (h (egfx-game-tilemap-height tmap))
        (vec (or layer-data (egfx-game-tilemap-solid-layer tmap))))
    (if (and vec (<= 0 tx) (< tx w) (<= 0 ty) (< ty h))
        (logand (aref vec (+ tx (* ty w))) egfx-game--tiled-gid-mask)
      0)))

(defun egfx-game-tilemap-solid-p (tmap tx ty)
  "Return non-nil if integer cell (TX, TY) in TMAP is solid."
  (> (egfx-game-tilemap-gid-at tmap tx ty) 0))

;; ---------------------------------------------------------------------------
;; Persistent JSON Save Data
;; ---------------------------------------------------------------------------

(defun egfx-game--save-file (game-id slot)
  "Return save JSON path for GAME-ID and SLOT under `user-emacs-directory'."
  (let ((safe (replace-regexp-in-string "[^A-Za-z0-9._-]+" "_" (format "%s" game-id))))
    (expand-file-name
     (format "egfx-game/saves/%s-slot%s.json" safe (or slot 1))
     user-emacs-directory)))

(defun egfx-game-save-data (game-id data &optional slot)
  "Persist plist or alist DATA as JSON for GAME-ID in SLOT (default 1)."
  (let ((path (egfx-game--save-file game-id slot)))
    (make-directory (file-name-directory path) t)
    (with-temp-file path
      (insert (json-encode data)))
    path))

(defun egfx-game-load-data (game-id &optional slot)
  "Load persisted JSON save data for GAME-ID from SLOT (default 1), or nil."
  (let ((path (egfx-game--save-file game-id slot)))
    (when (file-readable-p path)
      (let ((json-object-type 'plist)
            (json-array-type 'list)
            (json-key-type 'keyword))
        (json-read-file path)))))

(provide 'egfx-game-assets)
;;; egfx-game-assets.el ends here
