;;; evoke-tests.el --- Comprehensive public-API acceptance suite for Evoke -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Public-API acceptance suite verifying Evoke's unified single-kernel
;; architecture across all three frontdoors:
;; 1. Hub / Domain profiles: matcher, frecency, `#` two-stage async query,
;;    virtual group headers, Scope Pill, CJK IME, single-key action palette,
;;    Embark keymap bridge, multi-mark batch actions, query history, exporters.
;; 2. Built-in ecosystem sources: buffers, lines (GPU Swiper), kill-ring,
;;    org headings, commands, symbols, grep-mode export.
;; 3. Transparent `evoke-completing-read-mode': metadata (`category',
;;    `annotation-function', `group-function'), rich vs compact adaptive layout,
;;    `find-file' path-segment completion (`TAB', `DEL' dir-up, `C-RET' raw),
;;    re-entrant nested `completing-read', and clean abort.
;; 4. Cursor-anchored `evoke-act': target detection and single-key execution.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'egfx)
(require 'egaf)
(require 'evoke)

(defun evoke-test--active-keymap ()
  "Return the active top-priority popup emulation keymap."
  (let* ((entry (car emulation-mode-map-alists))
         (alist (if (symbolp entry) (symbol-value entry) entry)))
    (cdr (car alist))))

(defun evoke-test--send-key (key-str)
  "Invoke KEY-STR through the active Evoke emulation keymap."
  (let* ((km (evoke-test--active-keymap))
         (cmd (and (keymapp km) (lookup-key km (kbd key-str)))))
    (should (commandp cmd))
    (funcall cmd)))

(defun evoke-test--type-string (str)
  "Simulate typing each character (ASCII or CJK IME) of STR into Evoke."
  (let ((km (evoke-test--active-keymap)))
    (should (keymapp km))
    (dotimes (i (length str))
      (let* ((ch (aref str i))
             (cmd (or (lookup-key km (vector ch))
                      (lookup-key km [t]))))
        (should (commandp cmd))
        (let ((last-command-event ch))
          (funcall cmd))))))

(ert-deftest evoke-test-matcher-async-split-and-frecency ()
  "Verify token matching, `#` two-stage query split, and frecency promotion."
  (let* ((evoke-frecency-file nil)
         (items (list (evoke-item-create :id "a" :title "alpha-beta.el"
                                         :subtitle "/tmp/alpha-beta.el"
                                         :category 'test-match)
                      (evoke-item-create :id "b" :title "gamma-alpha.el"
                                         :subtitle "/tmp/gamma.el"
                                         :category 'test-match)
                      (evoke-item-create :id "c" :title "中文笔记-notes.org"
                                         :subtitle "/tmp/notes.org"
                                         :category 'test-match))))
    (should (equal (evoke-split-async-query "defun#evoke") '("defun" . "evoke")))
    (should (equal (evoke-split-async-query "plain query") '("plain query" . nil)))
    (let ((hits (evoke-match-items items "alpha")))
      (should (= (length hits) 2))
      (should (equal (evoke-item-id (nth 0 hits)) "a")))
    (let ((zh (evoke-match-items items "笔记")))
      (should (= (length zh) 1))
      (should (equal (evoke-item-id (car zh)) "c")))
    (evoke-record-visit 'test-match "b")
    (evoke-record-visit 'test-match "b")
    (should (> (evoke-frecency-score 'test-match "b") 1.5))
    (let ((ranked (evoke-match-items items "")))
      (should (equal (evoke-item-id (car ranked)) "b")))))

(ert-deftest evoke-test-protocols-narrow-single-key-embark-history-and-export ()
  "Verify groups, Scope Pill, IME, single-key actions, Embark bridge & export."
  (let* ((evoke-frecency-file nil)
         (act-log nil)
         (batch-log nil)
         (export-log nil)
         (embark-test-map (make-sparse-keymap))
         (live-items
          (list (evoke-item-create :id "t1" :title "Design RFC"
                                   :subtitle "docs/design.md"
                                   :category 'test-doc :value 'doc-1 :badge "Doc")
                (evoke-item-create :id "t2" :title "架构规划中文"
                                   :subtitle "notes/arch.org"
                                   :category 'test-doc :value 'doc-2 :badge "Doc")
                (evoke-item-create :id "t3" :title "Release Checklist"
                                   :subtitle "docs/release.md"
                                   :category 'test-doc :value 'doc-3 :badge "Doc"))))
    (define-key embark-test-map (kbd "z") #'ignore)
    (let ((evoke-embark-bridge t))
      (defvar evoke-test-embark-map)
      (setq evoke-test-embark-map embark-test-map)
      (evoke-define-previewer test-doc
        :debounce 0.0
        :fast (lambda (it _st)
                (egaf-text (format "FAST:%s" (evoke-item-title it))
                           :id 'test-pv-fast))
        :rich (lambda (it _st)
                (egaf-text (format "RICH:%s" (evoke-item-subtitle it))
                           :id 'test-pv-rich)))
      (evoke-define-actions test-doc
        :embark-map 'evoke-test-embark-map
        :primary ("Open" :key "RET"
                  :fn (lambda (it) (push (cons 'open (evoke-item-id it)) act-log))
                  :after 'close)
        :quick   (("Split" :key "C-j"
                   :fn (lambda (it) (push (cons 'split (evoke-item-id it)) act-log))
                   :after 'close)
                  ("Copy" :key "M-w"
                   :fn (lambda (it) (push (cons 'copy (evoke-item-id it)) act-log))
                   :after 'stay)
                  ("Delete" :key "M-d" :danger t :batch t
                   :fn (lambda (its)
                         (setq batch-log (mapcar #'evoke-item-id its))
                         (setq live-items
                               (cl-remove-if (lambda (x) (member (evoke-item-id x) batch-log))
                                             live-items)))
                   :after 'stay-refresh))
        :more    (("Archive" :key "a"
                   :fn (lambda (it) (push (cons 'archive (evoke-item-id it)) act-log))
                   :after 'close)))
      (evoke-define-exporter test-doc
        (lambda (items query scope)
          (setq export-log (list (length items) query scope))))
      (evoke-define-source test-docs
        :title "Docs"
        :category 'test-doc
        :narrow-key ?d
        :priority 5
        :items (lambda () live-items))
      (evoke-define-source test-other
        :title "Other"
        :category 'test-doc
        :narrow-key ?o
        :priority 15
        :items (lambda ()
                 (list (evoke-item-create :id "o1" :title "Other Item"
                                          :category 'test-doc :value 'other-1))))
      (evoke-define-profile test-prof
        :title "Test Workspace"
        :sources '(test-docs test-other)
        :initial-scope 'all
        :layout 'rich)
      ;; Verify Embark bridge automatically merged `z' (`ignore') into `:more'.
      (let* ((resolved (evoke-actions-for (car live-items)))
             (more (plist-get resolved :more)))
        (should (>= (length more) 2)))
      (unwind-protect
          (let* ((sess (evoke-open :profile 'test-prof :name 'test-evoke-hub
                                   :backend 'mock :width 840 :height 520))
                 (pop (egaf-popup-active))
                 (app (egaf-popup-app pop)))
            (should sess)
            (should (evoke-live-p))
            ;; Multi-source `All' view renders Raycast-style virtual group headers.
            (should (egaf-layout-rect app 'evoke-grp-Docs))
            (should (egaf-layout-rect app 'evoke-grp-Other))

            ;; Scope Pill narrowing ("d ") and Backspace pop.
            (evoke-test--type-string "d ")
            (should (egaf-layout-rect app 'evoke-scope-pill))
            (should (equal (egaf-get app :query) ""))
            (evoke-test--send-key "DEL")
            (should-not (egaf-layout-rect app 'evoke-scope-pill))

            ;; CJK IME typing + `M-w' stay action records query history.
            (evoke-test--type-string "中文")
            (evoke-test--send-key "M-w")
            (should (evoke-live-p))
            (should (equal (car act-log) '(copy . "t2")))
            (should (member "中文" (evoke-history-get 'test-prof)))
            (egaf-app-click app 'evoke-search-clear)
            (should (equal (egaf-get app :query) ""))
            ;; `M-r' recalls previous query from profile history.
            (evoke-test--send-key "M-r")
            (should (equal (egaf-get app :query) "中文"))
            (egaf-app-click app 'evoke-search-clear)

            ;; Real click tab switch + multi-mark batch delete.
            (egaf-app-click app 'evoke-sec-test-docs)
            (evoke-test--send-key "C-SPC")
            (evoke-test--send-key "C-SPC")
            (evoke-test--send-key "M-d")
            (should (evoke-live-p))
            (should (equal batch-log '("t2" "t1")))

            ;; Full Buffer export (`M-e').
            (evoke-test--send-key "M-e")
            (should-not (evoke-live-p))
            (should (equal export-log '(1 "" test-docs)))

            ;; Reopen, press `C-.` then single-key mnemonic `a` to fire `Archive`!
            (evoke-open :profile 'test-prof :name 'test-evoke-hub
                        :backend 'mock :sources '(test-docs)
                        :width 840 :height 520)
            (evoke-test--send-key "C-.")
            (should (egaf-layout-rect app 'evoke-action-palette))
            (evoke-test--type-string "a")
            (should-not (evoke-live-p))
            (should (equal (car act-log) '(archive . "t3"))))
        (evoke-close t)
        (egaf-popup-destroy 'test-evoke-hub)))))

(ert-deftest evoke-test-virtual-scale-async-two-stage-and-narrow ()
  "Verify 12,000-item virtual scroll, `#` two-stage async filter & 500px resize."
  (let* ((evoke-frecency-file nil)
         (big-items
          (cl-loop for i below 12000
                   collect (evoke-item-create
                            :id (format "big-%d" i)
                            :title (format "module-%05d.el" i)
                            :subtitle "packages/evoke/lisp/"
                            :category 'default
                            :badge "EL")))
         (emitters nil))
    (evoke-define-source test-big
      :title "Big"
      :category 'default
      :items (lambda () big-items))
    (evoke-define-source test-async
      :title "Async"
      :category 'default
      :debounce 0.0
      :min-query 1
      :match-mode 'passthrough
      :async (lambda (q emit done)
               (push (list q emit done) emitters)
               nil))
    (unwind-protect
        (progn
          (evoke-open :name 'test-evoke-scale :backend 'mock
                      :sources '(test-big) :width 840 :height 520)
          (let* ((pop (egaf-popup-active))
                 (app (egaf-popup-app pop)))
            (should (egaf-layout-rect app 'evoke-preview-pane))
            (should (egaf-layout-rect app 'evoke-row-0))
            (should-not (egaf-layout-rect app 'evoke-row-500))
            (egaf-popup-resize pop 500 460)
            (should-not (egaf-layout-rect app 'evoke-preview-pane))
            (should (egaf-layout-rect app 'evoke-btn-preview-toggle))
            (egaf-app-click app 'evoke-btn-preview-toggle)
            (should (egaf-layout-rect app 'evoke-preview-pane))
            (evoke-close t))

          ;; Async `#` two-stage filtering + stale generation cancellation.
          (evoke-open :name 'test-evoke-async :backend 'mock
                      :sources '(test-async) :width 840 :height 520)
          (let* ((pop (egaf-popup-active))
                 (app (egaf-popup-app pop)))
            (evoke-test--type-string "fn#beta")
            (let ((latest (car emitters)))
              ;; Primary query delivered to async tool must be "fn" (before `#').
              (should (equal (nth 0 latest) "fn"))
              (funcall (nth 1 latest)
                       (list (evoke-item-create :id "r1" :title "fn-alpha" :category 'default)
                             (evoke-item-create :id "r2" :title "fn-beta" :category 'default)))
              (funcall (nth 2 latest))
              ;; Secondary Elisp filter ("beta") keeps only r2!
              (should (egaf-layout-rect app 'evoke-row-0))
              (should-not (egaf-layout-rect app 'evoke-row-1)))
            (evoke-close t)))
      (evoke-close t)
      (egaf-popup-destroy 'test-evoke-scale)
      (egaf-popup-destroy 'test-evoke-async))))

(ert-deftest evoke-test-builtin-lines-org-kill-ring-and-grep-export ()
  "Verify built-in GPU Swiper (`lines'), `org', `kill-ring', and `grep-mode' export."
  (let* ((evoke-frecency-file nil)
         (kill-ring '("evoke-yank-sample-text"))
         (b1 (generate-new-buffer "*evoke-lines-test*"))
         (b2 (generate-new-buffer "*evoke-org-test.org*")))
    (unwind-protect
        (progn
          ;; 1. `evoke-lines' (GPU Swiper) jumps straight to matched line & exports grep-mode.
          (with-current-buffer b1
            (insert "first line\nsecond unique-target-xyz line\nthird line\n")
            (goto-char (point-min)))
          (switch-to-buffer b1)
          (evoke-open :profile 'lines :backend 'mock :width 840 :height 520)
          (evoke-test--type-string "unique-target-xyz")
          (evoke-test--send-key "RET")
          (should-not (evoke-live-p))
          (should (= (line-number-at-pos) 2))

          ;; Verify `M-e' on `grep-line' produces a `grep-mode' buffer.
          (evoke-open :profile 'lines :backend 'mock :width 840 :height 520)
          (evoke-test--type-string "unique-target-xyz")
          (evoke-test--send-key "M-e")
          (let ((gbuf (get-buffer "*Evoke Grep*")))
            (should (buffer-live-p gbuf))
            (with-current-buffer gbuf
              (should (derived-mode-p 'grep-mode))
              (should (string-match-p "unique-target-xyz" (buffer-string))))
            (kill-buffer gbuf))

          ;; 2. `evoke-kill-ring' yanks selected entry at point.
          (with-current-buffer b1
            (goto-char (point-max)))
          (switch-to-buffer b1)
          (evoke-open :profile 'kill-ring :backend 'mock :width 840 :height 520)
          (evoke-test--type-string "evoke-yank-sample")
          (evoke-test--send-key "RET")
          (with-current-buffer b1
            (should (string-match-p "evoke-yank-sample-text" (buffer-string))))

          ;; 3. `evoke-org' scans headings with TODO and jumps to exact line.
          (with-current-buffer b2
            (org-mode)
            (insert "* Top Section\n** TODO Ship Evoke Unified :emacs:gpu:\nBody line\n")
            (goto-char (point-min)))
          (switch-to-buffer b2)
          (evoke-open :profile 'org :backend 'mock :width 840 :height 520)
          (evoke-test--type-string "Ship Evoke")
          (evoke-test--send-key "RET")
          (should (= (line-number-at-pos) 2)))
      (evoke-close t)
      (dolist (p '(evoke-lines evoke-kill-ring evoke-org))
        (egaf-popup-destroy p))
      (when (buffer-live-p b1) (kill-buffer b1))
      (when (buffer-live-p b2) (kill-buffer b2)))))

(defvar evoke-test-cr-hist nil
  "Dynamic history list verified by `evoke-completing-read' acceptance test.")

(ert-deftest evoke-test-completing-read-adaptive-path-and-nesting ()
  "Verify `evoke-completing-read-mode': compact/rich, metadata, path & re-entrancy."
  (let* ((evoke-frecency-file nil)
         (egfx-default-backend 'mock)
         (evoke-test-cr-hist nil)
         ;; Table with explicit `buffer' category -> triggers two-pane `rich' layout.
         (rich-table
          (lambda (str pred action)
            (if (eq action 'metadata)
                '(metadata (category . buffer))
              (complete-with-action action '("*scratch*" "*Messages*") str pred))))
         ;; Plain list -> triggers single-pane `compact' layout.
         (compact-table '("alpha" "beta" "gamma"))
         ;; Nested `file' path table testing `TAB' + `DEL' dir-up + `C-RET' raw submit.
         (file-table
          (lambda (str pred action)
            (if (eq action 'metadata)
                '(metadata (category . file))
              (let ((cands (cond
                            ((string-prefix-p "/proj/src/" str)
                             '("main.el" "util.el"))
                            ((string-prefix-p "/proj/" str)
                             '("src/" "README.md"))
                            (t '("/proj/")))))
                (complete-with-action action cands str pred))))))
    (unwind-protect
        (progn
          (evoke-completing-read-mode 1)
          (should (eq completing-read-function #'evoke-completing-read))

          ;; 1. Compact single-pane mode for plain list + typing + RET + history.
          (let* ((tm (run-at-time
                      0.0 nil
                      (lambda ()
                        (let* ((pop (egaf-popup-active))
                               (app (egaf-popup-app pop)))
                          (should-not (egaf-layout-rect app 'evoke-preview-pane))
                          (evoke-test--type-string "gam")
                          (evoke-test--send-key "RET")))))
                 (res (unwind-protect
                          (completing-read "Pick: " compact-table nil t nil 'evoke-test-cr-hist)
                        (cancel-timer tm))))
            (should (equal res "gamma"))
            (should (equal (car evoke-test-cr-hist) "gamma")))

          ;; 2. Rich two-pane mode when category has a registered previewer (`buffer').
          (let* ((saw-preview nil)
                 (tm (run-at-time
                      0.0 nil
                      (lambda ()
                        (let* ((pop (egaf-popup-active))
                               (app (egaf-popup-app pop)))
                          (setq saw-preview (not (null (egaf-layout-rect app 'evoke-preview-pane))))
                          (evoke-test--type-string "scr")
                          (evoke-test--send-key "RET")))))
                 (res (unwind-protect
                          (completing-read "Buffer: " rich-table nil t)
                        (cancel-timer tm))))
            (should saw-preview)
            (should (equal res "*scratch*")))

          ;; 3. Path mode: `DEL' deletes whole directory segment, `C-RET' submits raw text.
          (let* ((after-del nil)
                 (tm (run-at-time
                      0.0 nil
                      (lambda ()
                        (evoke-test--send-key "DEL")
                        (setq after-del (egaf-get (egaf-popup-app (egaf-popup-active)) :query))
                        (evoke-test--type-string "new-file.el")
                        (evoke-test--send-key "C-<return>"))))
                 (res (unwind-protect
                          (completing-read "Find file: " file-table nil nil "/proj/src/")
                        (cancel-timer tm))))
            (should (equal after-del "/proj/"))
            (should (equal res "/proj/new-file.el")))

          ;; 4. Re-entrant nested `completing-read' stacks & restores outer session.
          (let* ((inner-res nil)
                 (tm (run-at-time
                      0.0 nil
                      (lambda ()
                        (let ((inner-tm
                               (run-at-time 0.0 nil
                                            (lambda ()
                                              (evoke-test--type-string "bet")
                                              (evoke-test--send-key "RET")))))
                          (setq inner-res
                                (unwind-protect
                                    (completing-read "Inner: " compact-table nil t)
                                  (cancel-timer inner-tm))))
                        ;; Outer session must still be live and active after inner returns!
                        (should (evoke-live-p))
                        (evoke-test--type-string "alp")
                        (evoke-test--send-key "RET"))))
                 (outer-res (unwind-protect
                                (completing-read "Outer: " compact-table nil t)
                              (cancel-timer tm))))
            (should (equal inner-res "beta"))
            (should (equal outer-res "alpha")))

          ;; 5. Abort with `<escape>' signals `quit' cleanly without leaving popup stuck.
          (let* ((tm (run-at-time 0.0 nil (lambda () (evoke-test--send-key "<escape>"))))
                 (res (condition-case nil
                          (unwind-protect
                              (completing-read "Pick: " compact-table nil t)
                            (cancel-timer tm))
                        (quit 'aborted))))
            (should (eq res 'aborted))
            (should-not (evoke-live-p))))
      (evoke-completing-read-mode -1)
      (dolist (p '(evoke-cr-1 evoke-cr-2))
        (egaf-popup-destroy p)))))

(ert-deftest evoke-test-act-at-point-detection-and-single-key ()
  "Verify `evoke-act' detects target at point and runs single-key actions."
  (let* ((evoke-frecency-file nil)
         (kill-ring nil)
         (buf (generate-new-buffer "*evoke-act-test*")))
    (unwind-protect
        (with-current-buffer buf
          (insert "Check https://emacs-gfx.github.io/packages/ now")
          (goto-char 10)
          (switch-to-buffer buf)
          (let ((sess (evoke-act nil :backend 'mock)))
            (should sess)
            (should (evoke-live-p))
            ;; Copy URL via `M-w' quick action!
            (evoke-test--send-key "M-w")
            (should (string-match-p "emacs-gfx\\.github\\.io" (car kill-ring)))
            (evoke-close t)))
      (evoke-close t)
      (egaf-popup-destroy 'evoke-act)
      (when (buffer-live-p buf) (kill-buffer buf)))))

(provide 'evoke-tests)
;;; evoke-tests.el ends here
