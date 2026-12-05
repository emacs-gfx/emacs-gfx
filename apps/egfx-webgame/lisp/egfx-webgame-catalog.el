;;; egfx-webgame-catalog.el --- Curated WebGL/WASM/PICO-8 game catalog -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Curated catalog of free, ad-free open-source and indie WebGL/WASM/PICO-8
;; games plus automatic discovery of local HTML5 / Godot 4 / itch.io bundles.

;;; Code:

(require 'cl-lib)
(require 'subr-x)

(defgroup egfx-webgame nil
  "Immersive WebGL, WASM, Godot-Web, and PICO-8 game runner for Emacs."
  :group 'games
  :prefix "egfx-webgame-")

(defcustom egfx-webgame-directory
  (expand-file-name "egfx-webgame/games" user-emacs-directory)
  "Local directory scanned for unzipped HTML5 / Godot-Web / WASM game bundles.
Each subdirectory containing an `index.html' is discovered automatically."
  :type 'directory
  :group 'egfx-webgame)

(defcustom egfx-webgame-profile-name "webgames"
  "Isolated `egfx-browser' profile name storing Web/WASM game saves."
  :type 'string
  :group 'egfx-webgame)

(defcustom egfx-webgame-catalog
  '((:id "slowroads"
     :title "Slow Roads"
     :engine webgl
     :genre "3D Driving"
     :url "https://slowroads.io/"
     :summary "Endless procedural 3D WebGL scenic driving zen game")
    (:id "hexgl"
     :title "HexGL"
     :engine webgl
     :genre "3D Racing"
     :url "https://hexgl.bkcore.com/play/"
     :summary "Open-source Wipeout-style futuristic 3D WebGL racer")
    (:id "celeste-pico8"
     :title "Celeste Classic (PICO-8)"
     :engine pico8
     :genre "Platformer"
     :url "https://www.lexaloffle.com/bbs/widget.php?pid=15133"
     :summary "Official PICO-8 web player of the original Celeste Classic")
    (:id "hextris"
     :title "Hextris"
     :engine html5
     :genre "Puzzle"
     :url "https://hextris.io/"
     :summary "Fast-paced open-source hexagonal Tetris-inspired puzzle")
    (:id "2048"
     :title "2048"
     :engine html5
     :genre "Puzzle"
     :url "https://play2048.co/"
     :summary "Minimalist sliding-tile numbers puzzle")
    (:id "diablo-web"
     :title "Diablo I (DevilutionX Web)"
     :engine wasm
     :genre "Action RPG"
     :url "https://d07riv.github.io/diabloweb/"
     :summary "Open-source WebAssembly port of Diablo I (free Shareware included)")
    (:id "wasm4"
     :title "WASM-4 Games Showcase"
     :engine wasm4
     :genre "Fantasy Console"
     :url "https://wasm4.org/play"
     :summary "Open-source 64KB WebAssembly fantasy console game collection")
    (:id "lichess"
     :title "Lichess"
     :engine html5
     :genre "Strategy"
     :url "https://lichess.org/"
     :summary "Free, ad-free open-source chess server and Stockfish AI"))
  "Curated list of free WebGL / WASM / PICO-8 / HTML5 games.
Each entry is a plist with `:id', `:title', `:engine', `:genre', `:url' (or
`:dir'), and `:summary'."
  :type '(repeat plist)
  :group 'egfx-webgame)

(defun egfx-webgame-discover-local ()
  "Scan `egfx-webgame-directory' for local HTML5/WASM game bundles.
Return a list of game plists compatible with `egfx-webgame-catalog'."
  (let ((root (and (stringp egfx-webgame-directory)
                   (expand-file-name egfx-webgame-directory)))
        (found nil))
    (when (and root (file-directory-p root))
      (dolist (entry (directory-files root t "\\`[^.]"))
        (when (and (file-directory-p entry)
                   (file-readable-p (expand-file-name "index.html" entry)))
          (let ((name (file-name-nondirectory entry)))
            (push (list :id (concat "local/" name)
                        :title name
                        :engine 'local-web
                        :genre "Local Bundle"
                        :dir entry
                        :summary (format "Local HTML5/WASM bundle in %s" entry))
                  found)))))
    (nreverse found)))

(defun egfx-webgame-catalog-entries ()
  "Return combined list of local bundles and curated online Web/WASM games."
  (append (egfx-webgame-discover-local)
          (copy-sequence egfx-webgame-catalog)))

(defun egfx-webgame--find-entry (id-or-title)
  "Find catalog entry matching ID-OR-TITLE string, or return nil."
  (cl-find-if (lambda (g)
                (or (equal (plist-get g :id) id-or-title)
                    (equal (plist-get g :title) id-or-title)))
              (egfx-webgame-catalog-entries)))

(provide 'egfx-webgame-catalog)
;;; egfx-webgame-catalog.el ends here
