;;; egaf-market-dom.el --- Semantic Text-DOM reconcilers for `egaf-market' -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Kinney Zhang
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Spatial Text-DOM formatters and `wdired'-style (`C-x C-q') live reconcilers
;; for `egaf-market':
;; - `watchlist': reorder tickers (`C-k' / `C-y'), delete rows (`flush-lines'),
;;   or type new ticker codes / Chinese names on new lines and commit (`C-c C-c').
;; - `plans': delete conditional plan lines (`flush-lines') to batch-cancel plans.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'egaf)
(require 'egaf-market-api)

(defun egaf-market-dom-format-watch (row idx)
  "Format watchlist ROW plist at 0-based IDX as a Spatial Buffer line."
  (let* ((sym (or (plist-get row :symbol) ""))
         (nm (or (plist-get row :name) sym))
         (mkt (or (plist-get row :market) "MKT"))
         (px (plist-get row :last))
         (pct (plist-get row :change_pct))
         (px-s (if (numberp px) (format "%.2f" px) "—"))
         (pct-s (if (numberp pct) (format "%+.2f%%" pct) "—")))
    (concat (propertize (format "%02d" (1+ idx)) 'face 'egaf-dom-muted-face)
            (egaf-dom-align-space 5)
            (propertize sym 'face 'egaf-dom-secondary-face)
            (egaf-dom-align-space 17)
            (propertize nm 'face 'egaf-dom-primary-face)
            (egaf-dom-align-space 35)
            (propertize mkt 'face 'egaf-dom-badge-face)
            (egaf-dom-align-space 44)
            (propertize px-s 'face 'egaf-dom-primary-face)
            (egaf-dom-align-space 56)
            (propertize pct-s 'face 'egaf-dom-secondary-face))))

(defun egaf-market-dom-commit-watch (app diff &optional _rollback)
  "Reconcile Text-DOM DIFF onto Watchlist symbols on APP."
  (let ((symbols nil))
    (dolist (spec (plist-get diff :items))
      (let* ((obj (plist-get spec :object))
             (txt (string-trim (or (plist-get spec :text) ""))))
        (cond
         ((and obj (plist-get obj :symbol))
          (push (plist-get obj :symbol) symbols))
         ((not (string-empty-p txt))
          ;; Extract newly typed ticker token (e.g. "600519", "NVDA", "茅台")
          (let* ((tokens (split-string txt "[ \t]+" t))
                 (cand (if (and (cdr tokens) (string-match-p "\\`[0-9]\\{1,2\\}\\'" (car tokens)))
                           (cadr tokens)
                         (car tokens))))
            (when (and cand (not (string-empty-p cand)))
              (push cand symbols)))))))
    (setq symbols (delete-dups (nreverse symbols)))
    (when symbols
      (let ((client (egaf-untracked (egaf-get app :client))))
        (egaf-market-api-call
         client "watchlist_set" (list :symbols symbols)
         (lambda (ok data err)
           (when (egaf-live-p app)
             (if ok
                 (progn
                   (egaf-set app :watchlist (plist-get data :watchlist))
                   (egaf-ui-notify app (format "自选列表已更新 (%d 个标的)"
                                            (length (plist-get data :watchlist)))
                                :variant 'success :placement 'top-center))
               (egaf-ui-notify app (format "自选同步失败: %s" err)
                            :variant 'danger :placement 'top-center)))))))))

(defun egaf-market-dom-format-plan (row idx)
  "Format conditional plan ROW plist at 0-based IDX for Spatial Buffer."
  (let* ((id (or (plist-get row :id) ""))
         (nm (or (plist-get row :name) (plist-get row :symbol) ""))
         (side (if (equal (plist-get row :side) "short") "SHORT" "LONG"))
         (qty (or (plist-get row :qty) 0))
         (trig (or (plist-get row :trigger) 0.0)))
    (concat (propertize (format "%02d" (1+ idx)) 'face 'egaf-dom-muted-face)
            (egaf-dom-align-space 5)
            (propertize id 'face 'egaf-dom-muted-face)
            (egaf-dom-align-space 21)
            (propertize nm 'face 'egaf-dom-primary-face)
            (egaf-dom-align-space 37)
            (propertize side 'face 'egaf-dom-badge-face)
            (egaf-dom-align-space 45)
            (propertize (format "%g @ %.2f" qty trig) 'face 'egaf-dom-secondary-face))))

(defun egaf-market-dom-commit-plans (app diff &optional _rollback)
  "Reconcile deleted plan lines in DIFF by canceling conditional plans."
  (let ((deleted-ids nil))
    (dolist (d (plist-get diff :deleted))
      (when-let* ((obj (plist-get d :object))
                  (pid (plist-get obj :id)))
        (push pid deleted-ids)))
    (when deleted-ids
      (let ((client (egaf-untracked (egaf-get app :client))))
        (egaf-market-api-call
         client "cancel_plans" (list :ids (nreverse deleted-ids))
         (lambda (ok data err)
           (when (egaf-live-p app)
             (if ok
                 (progn
                   (when-let* ((pf (plist-get data :portfolio)))
                     (egaf-set app :portfolio pf))
                   (egaf-ui-notify app (format "已批量撤销 %d 条条件计划单" (length deleted-ids))
                                :variant 'success :placement 'top-center))
               (egaf-ui-notify app (format "撤单失败: %s" err)
                            :variant 'danger :placement 'top-center)))))))))

(defun egaf-market-dom-format-real-holding (row idx)
  "Format real holding ROW plist at 0-based IDX for Spatial Buffer editing."
  (let* ((sym (or (plist-get row :symbol) ""))
         (nm (or (plist-get row :name) sym))
         (qty (or (plist-get row :qty) 0))
         (cost (or (plist-get row :cost) 0.0))
         (note (or (plist-get row :note) "")))
    (concat (propertize (format "%02d" (1+ idx)) 'face 'egaf-dom-muted-face)
            (egaf-dom-align-space 5)
            (propertize sym 'face 'egaf-dom-secondary-face)
            (egaf-dom-align-space 17)
            (propertize nm 'face 'egaf-dom-primary-face)
            (egaf-dom-align-space 33)
            (propertize (format "%g" qty) 'face 'egaf-dom-primary-face)
            (egaf-dom-align-space 43)
            (propertize (format "%.3f" cost) 'face 'egaf-dom-secondary-face)
            (if (string-empty-p note) ""
              (concat (egaf-dom-align-space 55)
                      (propertize note 'face 'egaf-dom-muted-face))))))

(defun egaf-market-dom-commit-real-holdings (app diff &optional _rollback)
  "Reconcile Spatial Text-DOM DIFF onto isolated real holdings ledger on APP."
  (let ((items nil))
    (dolist (spec (plist-get diff :items))
      (let* ((obj (plist-get spec :object))
             (txt (string-trim (or (plist-get spec :text) ""))))
        (cond
         ((and obj (plist-get obj :symbol) (null (plist-get spec :edited)))
          (push (list :symbol (plist-get obj :symbol)
                      :name (or (plist-get obj :name) "")
                      :qty (plist-get obj :qty)
                      :cost (plist-get obj :cost)
                      :note (or (plist-get obj :note) ""))
                items))
         ((not (string-empty-p txt))
          (let* ((toks (split-string txt "[ \t]+" t))
                 (rest (if (and (cdr toks)
                                (string-match-p "\\`[0-9]\\{1,2\\}\\'" (car toks)))
                           (cdr toks)
                         toks))
                 (sym (car rest))
                 (after-sym (cdr rest))
                 (num-re "\\`[0-9]+\\(?:\\.[0-9]+\\)?\\'")
                 (idx1 nil)
                 (idx2 nil)
                 (qty nil)
                 (cost nil))
            (cl-loop for tok in after-sym for idx from 0 do
                     (when (string-match-p num-re tok)
                       (cond
                        ((null idx1)
                         (setq idx1 idx qty (string-to-number tok)))
                        ((null idx2)
                         (setq idx2 idx cost (string-to-number tok))))))
            (let* ((tail-toks (when idx1
                                (nthcdr (1+ (or idx2 idx1)) after-sym)))
                   (tail-note (if tail-toks (string-join tail-toks " ") ""))
                   (old-note (or (and obj (plist-get obj :note)) ""))
                   (note (if (not (string-empty-p tail-note))
                             tail-note
                           (if (and obj (<= (length rest) 3)) old-note ""))))
              (when (and sym qty (> qty 0))
                (push (list :symbol sym
                            :name (or (and obj (plist-get obj :name)) "")
                            :qty qty
                            :cost (or cost 0.0)
                            :note note)
                      items))))))))
    (egaf-market-api-real-holdings-set app (nreverse items))))

(provide 'egaf-market-dom)
;;; egaf-market-dom.el ends here
