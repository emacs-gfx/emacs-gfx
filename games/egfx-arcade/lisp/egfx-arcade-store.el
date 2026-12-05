;;; egfx-arcade-store.el --- Persistent favorites, recent history & playtime store -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Persists user favorites, last-played timestamps, play counts, and accumulated
;; playtime seconds for `egfx-arcade' as clean JSON under `user-emacs-directory'.

;;; Code:

(require 'cl-lib)
(require 'json)

(defcustom egfx-arcade-data-file
  (expand-file-name "egfx-arcade/library.json" user-emacs-directory)
  "JSON file storing `egfx-arcade' favorites, recents, and playtime metrics."
  :type 'file
  :group 'egfx-arcade)

(defvar egfx-arcade--store-cache nil)

(defun egfx-arcade--store-read ()
  "Load library metadata table from `egfx-arcade-data-file'."
  (or egfx-arcade--store-cache
      (setq egfx-arcade--store-cache
            (if (and (stringp egfx-arcade-data-file)
                     (file-readable-p egfx-arcade-data-file))
                (condition-case nil
                    (let ((json-object-type 'alist)
                          (json-key-type 'string)
                          (json-array-type 'list))
                      (json-read-file egfx-arcade-data-file))
                  (error nil))
              nil))))

(defun egfx-arcade--store-write ()
  "Flush cached library metadata to `egfx-arcade-data-file'."
  (when (stringp egfx-arcade-data-file)
    (make-directory (file-name-directory egfx-arcade-data-file) t)
    (with-temp-file egfx-arcade-data-file
      (insert (json-encode (or egfx-arcade--store-cache '()))))))

(defun egfx-arcade--store-entry (game-id)
  "Return mutable stats alist for GAME-ID."
  (let* ((db (egfx-arcade--store-read))
         (cell (assoc game-id db)))
    (unless cell
      (setq cell (cons game-id '(("favorite" . :json-false)
                                 ("plays" . 0)
                                 ("last_played" . 0)
                                 ("seconds" . 0))))
      (push cell egfx-arcade--store-cache))
    (cdr cell)))

(defun egfx-arcade-game-stats (game-id)
  "Return detached stats plist for GAME-ID.
Contains `:favorite', `:plays', `:last-played', and `:seconds'."
  (let ((al (cdr (assoc game-id (egfx-arcade--store-read)))))
    (list :favorite (eq (cdr (assoc "favorite" al)) t)
          :plays (or (cdr (assoc "plays" al)) 0)
          :last-played (or (cdr (assoc "last_played" al)) 0)
          :seconds (or (cdr (assoc "seconds" al)) 0))))

(defun egfx-arcade-toggle-favorite (game-id)
  "Toggle favorite status of GAME-ID and persist to disk."
  (let* ((al (egfx-arcade--store-entry game-id))
         (cur (eq (cdr (assoc "favorite" al)) t))
         (next (not cur)))
    (setcdr (or (assoc "favorite" al) (car (push (cons "favorite" nil) al)))
            (if next t :json-false))
    (setf (cdr (assoc game-id egfx-arcade--store-cache)) al)
    (egfx-arcade--store-write)
    next))

(defun egfx-arcade-record-launch (game-id &optional elapsed-seconds)
  "Record a launch (and optional ELAPSED-SECONDS) for GAME-ID."
  (let* ((al (egfx-arcade--store-entry game-id))
         (plays (1+ (or (cdr (assoc "plays" al)) 0)))
         (secs (+ (or (cdr (assoc "seconds" al)) 0) (round (or elapsed-seconds 0))))
         (now (floor (float-time))))
    (setf (cdr (assoc game-id egfx-arcade--store-cache))
          `(("favorite" . ,(if (eq (cdr (assoc "favorite" al)) t) t :json-false))
            ("plays" . ,plays)
            ("last_played" . ,now)
            ("seconds" . ,secs)))
    (egfx-arcade--store-write)
    (egfx-arcade-game-stats game-id)))

(provide 'egfx-arcade-store)
;;; egfx-arcade-store.el ends here
