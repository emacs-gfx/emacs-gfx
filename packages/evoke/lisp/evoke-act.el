;;; evoke-act.el --- Cursor-anchored GPU Embark-style actions at point -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Third frontdoor onto Evoke's single unified kernel: `M-x evoke-act'.
;; Detects the semantic target at point (active region, URL, existing file path,
;; command/symbol, or current buffer) and opens a compact cursor-anchored
;; preview + single-key action card (`egaf-popup' `:placement \\='at-point')
;; reusing Evoke's Previewer, Action, and Embark-bridge registries.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'thingatpt)
(require 'egaf)
(require 'evoke-core)
(require 'evoke-session)
(require 'evoke-ui)
(require 'evoke-input)

(defun evoke--detect-target-at-point ()
  "Detect the highest-priority semantic `evoke-item' at point."
  (cond
   ;; 1. Active region text
   ((use-region-p)
    (let* ((txt (buffer-substring-no-properties (region-beginning) (region-end)))
           (first (car (split-string (string-trim txt) "\n"))))
      (evoke-item-create
       :id "point:region"
       :title (if (> (length first) 48) (concat (substring first 0 47) "…") first)
       :subtitle (format "Active region · %d chars" (length txt))
       :category 'kill-ring
       :value txt
       :icon 'sparkles
       :badge "Region")))
   ;; 2. URL at point
   ((when-let* ((u (thing-at-point 'url t)))
      (evoke-item-create
       :id (format "point:url:%s" u)
       :title u
       :subtitle "URL at point"
       :category 'url
       :value u
       :icon 'radio
       :badge "URL")))
   ;; 3. Existing file path at point
   ((when-let* ((raw (thing-at-point 'filename t))
                (exp (and (stringp raw) (not (string-empty-p raw))
                          (ignore-errors (expand-file-name raw))))
                (_ (and exp (file-exists-p exp))))
      (evoke-item-create
       :id (format "point:file:%s" exp)
       :title (file-name-nondirectory (directory-file-name exp))
       :subtitle (abbreviate-file-name exp)
       :category 'file
       :value exp
       :icon (if (file-directory-p exp) 'folder 'code)
       :badge (if (file-directory-p exp) "Dir" "File"))))
   ;; 4. Command or symbol at point
   ((when-let* ((sym (symbol-at-point)))
      (let ((is-cmd (commandp sym))
            (name (symbol-name sym)))
        (evoke-item-create
         :id (format "point:sym:%s" name)
         :title name
         :subtitle (cond (is-cmd "Command at point")
                         ((fboundp sym) "Function at point")
                         ((boundp sym) "Variable at point")
                         (t "Symbol at point"))
         :category (if is-cmd 'command 'symbol)
         :value sym
         :icon (if is-cmd 'terminal 'info)
         :badge (if is-cmd "Cmd" "Symbol")))))
   ;; 5. Current buffer fallback
   (t
    (let ((buf (current-buffer)))
      (evoke-item-create
       :id (format "point:buf:%s" (buffer-name buf))
       :title (buffer-name buf)
       :subtitle (abbreviate-file-name (or (buffer-file-name buf) default-directory))
       :category 'buffer
       :value buf
       :icon 'layers
       :badge "Buffer")))))

(cl-defun evoke-act (&optional target &key backend headless)
  "Open a cursor-anchored Evoke action card for TARGET (or thing at point).
Press any displayed single-key mnemonic, `↑/↓' + `RET', or `ESC' to close."
  (interactive)
  (let* ((item (if (evoke-item-p target) target (evoke--detect-target-at-point)))
         (win (selected-window))
         (buf (window-buffer win))
         (parent (window-frame win))
         (session (evoke--session-make
                   :id (cl-incf evoke--session-seq)
                   :name 'evoke-act
                   :profile 'evoke-act
                   :mode 'act-at-point
                   :outcome 'act
                   :caller-buffer buf
                   :caller-window win
                   :parent-frame parent
                   :items (list item)
                   :selected-idx 0
                   :action-menu-p nil
                   :action-idx 0
                   :layout-mode 'compact)))
    (let* ((acts (plist-get (evoke-actions-for item) :all))
           (fit-h (min 380 (max 190 (+ 114 (* 33 (length acts))))))
           (popup
            (egaf-popup-open
             :name 'evoke-act
             :parent-frame parent
             :anchor-window win
             :width 340
             :height fit-h
            :placement 'at-point
            :palette evoke-default-palette
            :backend backend
            :headless headless
            :state (list :rev 0 :query "")
            :on-self-insert (lambda (ch) (evoke--input-self-insert session ch))
            :keymap (lambda (_app _pop) (evoke--input-build-keymap session))
            :render (lambda (app st vw vh)
                      (evoke--ui-render session app st vw vh))
            :on-close (lambda (_pop _aborted)
                        (evoke--session-cleanup session)))))
      (setf (evoke-session-popup session) popup)
      (push session evoke--session-stack)
      (evoke--session-bump session)
      session)))

(provide 'evoke-act)
;;; evoke-act.el ends here
