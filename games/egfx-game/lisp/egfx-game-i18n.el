;;; egfx-game-i18n.el --- Bilingual localization helpers for the EGFX game ecosystem -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Lightweight zero-dependency bilingual (English / Simplified Chinese)
;; localization helpers shared across `egfx-game', `egfx-retro', `egfx-doom',
;; `egfx-bevy', and `egfx-arcade'.  Honors `egfx-game-language' (`auto',
;; `en', `zh-cn') with automatic detection from `current-language-environment'
;; and standard POSIX locale environment variables.

;;; Code:

(require 'subr-x)

(defgroup egfx-game nil
  "Universal L1 game development framework for Emacs."
  :group 'games
  :prefix "egfx-game-")

(defcustom egfx-game-language 'auto
  "Display language for the EGFX game ecosystem (`auto', `en', `zh-cn')."
  :type '(choice (const :tag "Auto" auto)
                 (const :tag "English" en)
                 (const :tag "简体中文" zh-cn))
  :group 'egfx-game)

(defun egfx-game-current-language ()
  "Return active display language symbol: `zh-cn' or `en'.
When `egfx-game-language' is `auto', detects Chinese from
`current-language-environment' or `LC_ALL'/`LC_MESSAGES'/`LANG', otherwise `en'."
  (pcase egfx-game-language
    ('zh-cn 'zh-cn)
    ('en 'en)
    (_
     (let* ((env (or (let ((v (getenv "LC_ALL")))
                       (and (stringp v) (not (string-empty-p v)) v))
                     (let ((v (getenv "LC_MESSAGES")))
                       (and (stringp v) (not (string-empty-p v)) v))
                     (let ((v (getenv "LANG")))
                       (and (stringp v) (not (string-empty-p v)) v))
                     ""))
            (cenv (if (stringp current-language-environment)
                      current-language-environment
                    "")))
       (if (or (string-match-p "chinese" (downcase cenv))
               (string-match-p "zh" (downcase env)))
           'zh-cn
         'en)))))

(defun egfx-game-zh-p ()
  "Return non-nil when active display language is Simplified Chinese."
  (eq (egfx-game-current-language) 'zh-cn))

(defun egfx-game-t (en-or-plist &optional zh)
  "Resolve localized text from EN-OR-PLIST and optional ZH string.
When ZH is non-nil, return ZH in Chinese mode and EN-OR-PLIST otherwise.
When EN-OR-PLIST is a plist containing `:en' or `:zh', return the active
language entry with fallback to the other.  Plain strings and nil pass through."
  (cond
   (zh
    (if (egfx-game-zh-p) zh en-or-plist))
   ((and (listp en-or-plist)
         (or (plist-member en-or-plist :en)
             (plist-member en-or-plist :zh)))
    (if (egfx-game-zh-p)
        (or (plist-get en-or-plist :zh) (plist-get en-or-plist :en))
      (or (plist-get en-or-plist :en) (plist-get en-or-plist :zh))))
   (t
    en-or-plist)))

(defun egfx-game-format-duration (seconds)
  "Format integer or float SECONDS as a concise localized duration string."
  (cond
   ((or (null seconds) (<= seconds 0))
    "")
   ((< seconds 60)
    (egfx-game-t "<1m" "<1 分钟"))
   ((< seconds 3600)
    (let ((m (floor (/ seconds 60))))
      (if (egfx-game-zh-p)
          (format "%d 分钟" m)
        (format "%dm" m))))
   (t
    (let* ((h (floor (/ seconds 3600)))
           (m (floor (/ (mod seconds 3600) 60))))
      (if (egfx-game-zh-p)
          (if (> m 0)
              (format "%d 小时 %d 分" h m)
            (format "%d 小时" h))
        (if (> m 0)
            (format "%dh %dm" h m)
          (format "%dh" h)))))))

(provide 'egfx-game-i18n)
;;; egfx-game-i18n.el ends here
