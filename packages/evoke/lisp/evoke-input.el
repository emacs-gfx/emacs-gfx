;;; evoke-input.el --- Protocol-driven keyboard & IME routing for Evoke -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Single unified keymap & self-insert router serving Hub, Domain,
;; `completing-read' (with `find-file' path-segment navigation), and
;; `evoke-act' frontdoors:
;; - Single-key mnemonic dispatch inside `C-.' Action Palette and `evoke-act'.
;; - Protocol-driven quick-action key dispatch.
;; - Scope Pill dismissal on empty Backspace; directory-segment delete in
;;   `find-file' mode; `C-RET' raw submission; `M-r' query history cycling.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'egaf)
(require 'evoke-core)
(require 'evoke-session)

(defun evoke--input-run-by-key (session key-str)
  "Run the action matching KEY-STR on SESSION's currently selected item."
  (when-let* ((it (evoke--session-selected-item session))
              (resolved (evoke-actions-for it))
              (all (plist-get resolved :all))
              (act (cl-find key-str all :key #'evoke--action-def-key :test #'equal)))
    (evoke--session-run-action session act)
    t))

(defun evoke--input-self-insert (session ch)
  "Handle printable ASCII or OS IME Unicode character CH in SESSION.
When Action Palette or `act-at-point' is active, single-key mnemonic
shortcuts execute their matching action immediately."
  (if (or (evoke-session-action-menu-p session)
          (eq (evoke-session-mode session) 'act-at-point))
      (let ((kstr (char-to-string ch)))
        (unless (evoke--input-run-by-key session kstr)
          (when-let* ((app (evoke--session-app session)))
            (egaf-ui-notify app (format "No action bound to %s" kstr)
                         :variant 'info :duration 1.0))))
    (when-let* ((app (evoke--session-app session)))
      (egaf-focus app 'evoke-search-input)
      (egaf-editable-type app 'evoke-search-input (char-to-string ch)))))

(defun evoke--input-escape (session)
  "Handle `<escape>' / `C-g': exit Action Palette first, otherwise abort SESSION."
  (if (evoke-session-action-menu-p session)
      (progn
        (setf (evoke-session-action-menu-p session) nil)
        (evoke--session-bump session))
    (egaf-popup-abort (evoke-session-popup session))))

(defun evoke--input-backspace (session)
  "Delete backward, pop Scope Pill on empty query, or delete path segment."
  (let ((q (or (evoke-session-query session) "")))
    (cond
     ((eq (evoke-session-mode session) 'act-at-point) nil)
     ((and (string-empty-p q) (evoke-session-narrow-source session))
      (evoke--session-clear-narrow session))
     ((and (evoke-session-path-mode-p session)
           (functionp (evoke-session-path-up-fn session))
           (funcall (evoke-session-path-up-fn session) session)))
     (t
      (when-let* ((app (evoke--session-app session)))
        (egaf-focus app 'evoke-search-input)
        (egaf-dispatch-key app "DEL"))))))

(defun evoke--input-tab (session delta)
  "Handle TAB: complete path/prefix in `path-mode-p', otherwise cycle sections."
  (cond
   ((and (evoke-session-path-mode-p session)
         (> delta 0)
         (functionp (evoke-session-path-complete-fn session)))
    (funcall (evoke-session-path-complete-fn session) session))
   (t
    (evoke--session-cycle-scope session delta))))

(defun evoke--input-build-keymap (session)
  "Build unified popup keymap for SESSION."
  (let ((km (make-sparse-keymap)))
    ;; Vertical navigation (list, Action Palette, or act-at-point)
    (dolist (k '("<down>" "C-n"))
      (define-key km (kbd k) (lambda () (interactive) (evoke--session-move session 1))))
    (dolist (k '("<up>" "C-p"))
      (define-key km (kbd k) (lambda () (interactive) (evoke--session-move session -1))))
    (dolist (k '("<next>" "C-v"))
      (define-key km (kbd k) (lambda () (interactive) (evoke--session-move session 6))))
    (dolist (k '("<prior>" "M-v"))
      (define-key km (kbd k) (lambda () (interactive) (evoke--session-move session -6))))
    (dolist (k '("M-<" "<home>"))
      (define-key km (kbd k) (lambda () (interactive) (evoke--session-move session 0 t))))
    (dolist (k '("M->" "<end>"))
      (define-key km (kbd k) (lambda () (interactive) (evoke--session-move session 999999 t))))
    ;; Section cycling / path completion
    (dolist (k '("TAB" "<tab>" "M-<right>" "C-<tab>"))
      (define-key km (kbd k) (lambda () (interactive) (evoke--input-tab session 1))))
    (dolist (k '("<backtab>" "S-TAB" "M-<left>" "C-S-<tab>"))
      (define-key km (kbd k) (lambda () (interactive) (evoke--input-tab session -1))))
    ;; Primary submission & forced raw submission (`C-RET' / `M-RET')
    (dolist (k '("RET" "<return>"))
      (define-key km (kbd k) (lambda () (interactive) (evoke--session-submit session nil))))
    (dolist (k '("C-<return>" "M-<return>" "C-M-j"))
      (define-key km (kbd k) (lambda () (interactive) (evoke--session-submit session t))))
    ;; Standard quick-action chords (protocol-dispatched via `evoke-actions-for')
    (dolist (pair '(("C-j" . "C-j") ("M-o" . "C-j")
                    ("M-w" . "M-w")
                    ("M-d" . "M-d") ("C-S-k" . "M-d")
                    ("M-s" . "M-s")))
      (let ((k (car pair))
            (target (cdr pair)))
        (define-key km (kbd k)
                    (lambda () (interactive) (evoke--input-run-by-key session target)))))
    ;; In-place Action Palette (`C-.'), multi-mark (`C-SPC'/`M-m'), Export (`M-e')
    (define-key km (kbd "C-.")
                (lambda () (interactive) (evoke--session-toggle-action-menu session)))
    (dolist (k '("C-SPC" "C-@" "M-m"))
      (define-key km (kbd k) (lambda () (interactive) (evoke--session-toggle-mark session))))
    (define-key km (kbd "M-e")
                (lambda () (interactive) (evoke--session-export session)))
    ;; Query history cycling (`M-r')
    (define-key km (kbd "M-r")
                (lambda () (interactive) (evoke--session-cycle-history session 1)))
    ;; Right preview pane scrolling & narrow preview toggle
    (define-key km (kbd "M-j")
                (lambda () (interactive) (evoke--session-scroll-preview session 96.0)))
    (define-key km (kbd "M-k")
                (lambda () (interactive) (evoke--session-scroll-preview session -96.0)))
    (define-key km (kbd "M-p")
                (lambda ()
                  (interactive)
                  (setf (evoke-session-preview-visible-p session)
                        (not (evoke-session-preview-visible-p session)))
                  (evoke--session-bump session)))
    ;; Context-aware backspace
    (dolist (k '("DEL" "<backspace>"))
      (define-key km (kbd k) (lambda () (interactive) (evoke--input-backspace session))))
    ;; Escape / quit
    (dolist (k '("<escape>" "C-g"))
      (define-key km (kbd k) (lambda () (interactive) (evoke--input-escape session))))
    km))

(provide 'evoke-input)
;;; evoke-input.el ends here
