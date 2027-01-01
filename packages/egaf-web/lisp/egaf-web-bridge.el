;;; egaf-web-bridge.el --- On-demand Web host, audio & notification bridges -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Kinney Zhang
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Session-scoped Web Host Capability, Audio Stream, and Notification bridges.
;; Strictly activated only while `egaf-web-serve' is running, and cleanly
;; removed (`advice-remove' + original `mpv' binary restoration) on
;; `egaf-web-stop', imposing zero global advices when inactive.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'browse-url)
(require 'egfx)
(require 'egaf)

(defcustom egaf-web-audio-bridge t
  "When non-nil, stream `mpv' media and alert tones to connected Web browsers."
  :type 'boolean
  :group 'egaf-web)

(defvar egaf-web--resolve-session-client-fn nil
  "Bound by `egaf-web-server' to `(lambda (SESS-ID) -> CLIENT-PLIST)'.")
(defvar egaf-web--state)
(defvar egaf-web--loading-config-p)
(defvar egaf-web--send-host-fn nil
  "Bound by `egaf-web-server' to `(lambda (CID MSG-ALIST &optional APP-SLUG))'.")
(defvar egaf-web--flush-client-fn nil
  "Bound by `egaf-web-server' to `(lambda (CLIENT))'.")
(defvar egaf-web--download-client-fn nil
  "Bound by `egaf-web-server' to `(lambda (CID FILE-PATH FILENAME))'.")

(defvar egaf-web--bridges-installed-p nil
  "Non-nil while `egaf-web' runtime advices are actively installed.")

(defvar egaf-web--saved-mpv-vars nil
  "Alist of `(SYM . (BOUND-P . ORIG-VAL))' saved before activating Web MPV.")

(defvar egaf-web--saved-env nil
  "Saved `(EGAF_IPC_PORT EGAF_IPC_SECRET EGAF_NODE_BIN)' values.")

(defvar egaf-web--file-req-seq 0
  "Monotonic counter for pending browser `<input type=\"file\">' uploads.")

(defvar egaf-web--file-waiters (make-hash-table :test #'eql)
  "Map upload REQ-ID to waiter plist `(:cid CID :status S :path PATH)'.")

(defvar egaf-web--export-dir nil
  "Temporary directory staging files exported to browser downloads.")

(defvar egaf-web--last-notify-dedup nil
  "Cons `(TIMESTAMP . BODY)' deduplicating simultaneous OS + UI alert toasts.")

(defvar egaf-web--clients)

(defun egaf-web--active-client ()
  "Return live Web client plist for active `(web . ID)' remote session."
  (let ((sess (egaf-remote-active-session)))
    (when (and (consp sess) (eq (car sess) 'web))
      (cond
       ((functionp egaf-web--resolve-session-client-fn)
        (funcall egaf-web--resolve-session-client-fn (cdr sess)))
       ((and (integerp (cdr sess)) (hash-table-p egaf-web--clients))
        (gethash (cdr sess) egaf-web--clients))))))

(defun egaf-web--emit-host (cid msg-alist &optional app-slug)
  "Send host-capability MSG-ALIST to CID (`0' = broadcast to APP-SLUG)."
  (when (functionp egaf-web--send-host-fn)
    (funcall egaf-web--send-host-fn cid msg-alist app-slug)))

;;;; Export Staging & Minibuffer / Reader GPU Modals

(defun egaf-web--ensure-export-dir ()
  "Return `0700' staging directory for files exported to browser clients."
  (unless (and egaf-web--export-dir (file-directory-p egaf-web--export-dir))
    (setq egaf-web--export-dir (make-temp-file "egaf-web-exports-" t))
    (ignore-errors (set-file-modes egaf-web--export-dir #o700)))
  egaf-web--export-dir)

(defun egaf-web--watch-export-file (cid file-path suggested-name)
  "Watch FILE-PATH written by sync/async exporter and download it to CID."
  (let ((ticks 0)
        (prev-size -1)
        (tm nil))
    (setq tm
          (run-at-time
           0.04 0.05
           (lambda ()
             (setq ticks (1+ ticks))
             (cond
              ((or (> ticks 400)
                   (not (hash-table-p egaf-web--clients))
                   (null (gethash cid egaf-web--clients)))
               (when (timerp tm) (cancel-timer tm)))
              ((file-readable-p file-path)
               (let ((sz (or (file-attribute-size (file-attributes file-path)) 0)))
                 (when (and (> sz 0) (= sz prev-size))
                   (when (timerp tm) (cancel-timer tm))
                   (when (functionp egaf-web--download-client-fn)
                     (funcall egaf-web--download-client-fn
                              cid file-path suggested-name)))
                 (setq prev-size sz)))))))))

(defun egaf-web--run-remote-minibuffer (sess _app fn)
  "Run minibuffer callback FN asynchronously inside remote Web session SESS."
  (run-at-time
   0 nil
   (lambda ()
     (let ((inhibit-quit nil))
       (egaf-remote-with-session
        sess
        (lambda ()
          (condition-case nil
              (funcall fn)
            (quit nil))))))))

(defun egaf-web--prompt-string (prompt &optional initial-input default-val)
  "Read a text string inside active Web session via GPU `egaf-popup-read'."
  (let* ((init (cond ((stringp initial-input) initial-input)
                     ((consp initial-input) (or (car-safe initial-input) ""))
                     ((stringp default-val) default-val)
                     ((consp default-val) (or (car-safe default-val) ""))
                     (t "")))
         (clean-title (string-trim
                       (replace-regexp-in-string ":[ \t]*\\'" ""
                                                 (or prompt "请输入")))))
    (egaf-popup-read
     :name 'egaf-web-read-string
     :placement 'center
     :width 460
     :height 172
     :input-id 'egaf-web-prompt-input
     :state (list :val init)
     :keymap
     (lambda (papp popup)
       (let ((km (make-sparse-keymap)))
         (dolist (k '("RET" "<return>"))
           (define-key km (kbd k)
                       (lambda ()
                         (interactive)
                         (egaf-popup-finish
                          popup (or (egaf-untracked (egaf-get papp :val)) "")))))
         (dolist (k '("<escape>" "C-g"))
           (define-key km (kbd k)
                       (lambda () (interactive) (egaf-popup-abort popup))))
         km))
     :render
     (lambda (papp st _vw _vh)
       (egaf-vstack :width 'fill :height 'fill :padding '(16 18) :gap 12.0
                    :bg (plist-get st :surface-elevated)
                    :border (list 1.0 (plist-get st :border-strong))
                    :radius 8.0
         (egaf-text clean-title :size 13.5 :weight 'bold
                    :color (plist-get st :text) :ellipsis t)
         (egaf-ui-input :bind :val :id 'egaf-web-prompt-input
                        :width 'fill :height 32.0 :font-size 12.5 :style st
                        :on-submit
                        (lambda (txt)
                          (when-let* ((p (egaf-popup-active)))
                            (egaf-popup-finish p txt))))
         (egaf-hstack :width 'fill :justify 'end :gap 8.0
           (egaf-ui-button "取消" :id 'egaf-web-prm-cancel
                           :variant 'ghost :size 'sm :style st
                           :on-click (lambda (_e)
                                       (when-let* ((p (egaf-popup-active)))
                                         (egaf-popup-abort p))))
           (egaf-ui-button "确定" :id 'egaf-web-prm-ok
                           :variant 'primary :size 'sm :style st
                           :on-click (lambda (_e)
                                       (when-let* ((p (egaf-popup-active)))
                                         (egaf-popup-finish
                                          p (or (egaf-untracked
                                                  (egaf-get papp :val))
                                                "")))))))))))

(defun egaf-web--prompt-yes-no (prompt)
  "Read boolean confirmation inside active Web session via `egaf-popup-read'."
  (let ((clean (string-trim (or prompt "确认执行此操作？"))))
    (condition-case nil
        (egaf-popup-read
         :name 'egaf-web-confirm
         :placement 'center
         :width 432
         :height 158
         :keymap
         (lambda (_papp popup)
           (let ((km (make-sparse-keymap)))
             (dolist (k '("y" "Y" "RET" "<return>" "SPC"))
               (define-key km (kbd k)
                           (lambda () (interactive) (egaf-popup-finish popup t))))
             (dolist (k '("n" "N" "<escape>" "C-g" "q"))
               (define-key km (kbd k)
                           (lambda () (interactive) (egaf-popup-finish popup nil))))
             km))
         :render
         (lambda (_papp st _vw _vh)
           (egaf-vstack :width 'fill :height 'fill :padding '(16 18) :gap 14.0
                        :justify 'between
                        :bg (plist-get st :surface-elevated)
                        :border (list 1.0 (plist-get st :border-strong))
                        :radius 8.0
             (egaf-text clean :size 13.0 :weight 'medium
                        :color (plist-get st :text) :wrap t)
             (egaf-hstack :width 'fill :justify 'end :gap 8.0
               (egaf-ui-button "取消 (n)" :id 'egaf-web-yn-no
                               :variant 'ghost :size 'sm :style st
                               :on-click (lambda (_e)
                                           (when-let* ((p (egaf-popup-active)))
                                             (egaf-popup-finish p nil))))
               (egaf-ui-button "确定 (y)" :id 'egaf-web-yn-yes
                               :variant 'primary :size 'sm :style st
                               :on-click (lambda (_e)
                                           (when-let* ((p (egaf-popup-active)))
                                             (egaf-popup-finish p t))))))))
      (quit nil))))

(defun egaf-web--prompt-completing-read (prompt collection &optional predicate
                                                _require-match initial-input
                                                _hist def)
  "Read choice from COLLECTION inside active Web session via `egaf-popup-read'."
  (let* ((raw-cands (all-completions "" collection predicate))
         (cands (mapcar (lambda (c)
                          (if (symbolp c) (symbol-name c) (format "%s" c)))
                        raw-cands))
         (def-str (cond ((stringp def) def)
                        ((consp def) (car-safe def))
                        (t nil)))
         (init-q (cond ((stringp initial-input) initial-input)
                       ((consp initial-input) (or (car-safe initial-input) ""))
                       (t "")))
         (clean-title (string-trim
                       (replace-regexp-in-string ":[ \t]*\\'" ""
                                                 (or prompt "选择项目"))))
         (filter-fn
          (lambda (q)
            (let ((tr (downcase (string-trim (or q "")))))
              (if (string-empty-p tr)
                  cands
                (cl-remove-if-not
                 (lambda (s) (string-match-p (regexp-quote tr) (downcase s)))
                 cands))))))
    (egaf-popup-read
     :name 'egaf-web-completing-read
     :placement 'top-center
     :top-ratio 0.14
     :width 560
     :height 380
     :input-id 'egaf-web-cr-input
     :state (list :query init-q :idx 0)
     :keymap
     (lambda (papp popup)
       (let* ((km (make-sparse-keymap))
              (step (lambda (d)
                      (let* ((hits (funcall filter-fn
                                            (egaf-untracked (egaf-get papp :query ""))))
                             (n (length hits))
                             (cur (egaf-untracked (egaf-get papp :idx 0))))
                        (when (> n 0)
                          (egaf-set papp :idx (min (1- n) (max 0 (+ cur d)))))))))
         (dolist (k '("<down>" "C-n"))
           (define-key km (kbd k) (lambda () (interactive) (funcall step 1))))
         (dolist (k '("<up>" "C-p"))
           (define-key km (kbd k) (lambda () (interactive) (funcall step -1))))
         (dolist (k '("RET" "<return>"))
           (define-key km (kbd k)
                       (lambda ()
                         (interactive)
                         (let* ((q (string-trim
                                    (egaf-untracked (egaf-get papp :query ""))))
                                (hits (funcall filter-fn q))
                                (i (egaf-untracked (egaf-get papp :idx 0)))
                                (pick (or (and hits
                                               (nth (min (1- (length hits))
                                                         (max 0 i))
                                                    hits))
                                          (and (not (string-empty-p q)) q)
                                          def-str
                                          "")))
                           (egaf-popup-finish popup pick)))))
         (dolist (k '("<escape>" "C-g"))
           (define-key km (kbd k)
                       (lambda () (interactive) (egaf-popup-abort popup))))
         km))
     :render
     (lambda (papp st _vw _vh)
       (let* ((q (egaf-get papp :query ""))
              (hits (funcall filter-fn q))
              (nh (length hits))
              (idx (if (> nh 0) (min (1- nh) (max 0 (egaf-get papp :idx 0))) 0)))
         (egaf-vstack :width 'fill :height 'fill
                      :bg (plist-get st :surface-chrome)
                      :border (list 1.0 (plist-get st :border-strong))
                      :radius 8.0 :overflow 'hidden
           (egaf-hstack :width 'fill :height 44.0 :padding '(0 12) :gap 8.0
                        :align 'center :bg (plist-get st :surface)
                        :border-bottom (list 1.0 (plist-get st :border))
             (egaf-ui-input :bind :query :id 'egaf-web-cr-input
                            :flex 1.0 :height 30.0 :font-size 12.0 :style st
                            :placeholder clean-title
                            :on-change (lambda (_v) (egaf-set papp :idx 0))
                            :on-submit
                            (lambda (val)
                              (let* ((hs (funcall filter-fn val))
                                     (tr (string-trim val))
                                     (pick (or (and hs
                                                    (nth (min (1- (length hs))
                                                              (max 0 idx))
                                                         hs))
                                               (and (not (string-empty-p tr)) tr)
                                               def-str "")))
                                (egaf-popup-finish (egaf-popup-active) pick))))
             (egaf-ui-button "取消" :id 'egaf-web-cr-close
                             :variant 'ghost :size 'xs :style st
                             :on-click (lambda (_e)
                                         (when-let* ((p (egaf-popup-active)))
                                           (egaf-popup-abort p)))))
           (egaf-scroll :key 'egaf-web-cr-scroll :scroll-id 'egaf-web-cr-scroll
                        :width 'fill :flex 1.0 :padding '(6 8)
             (if (null hits)
                 (egaf-box :width 'fill :height 160.0 :align 'center :justify 'center
                   (egaf-text "无匹配选项，按回车提交当前输入" :size 12.0
                              :color (plist-get st :text-muted)))
               (cl-loop
                for item in hits for ri from 0
                for sel = (= ri idx)
                collect
                (let ((val item))
                  (egaf-hstack :key (format "wcr-%d" ri)
                               :id (intern (format "egaf-web-cr-row-%d" ri))
                               :width 'fill :height 30.0 :padding '(0 10)
                               :align 'center :radius 4.5 :cursor 'hand
                               :bg (when sel (plist-get st :surface-elevated))
                               :hover (unless sel
                                        (list :bg (plist-get st :surface-hover)))
                               :on-click (lambda (_e)
                                           (when-let* ((p (egaf-popup-active)))
                                             (egaf-popup-finish p val)))
                    (egaf-text val :size 12.2 :weight (if sel 'bold 'normal)
                               :color (plist-get st :text) :ellipsis t))))))))))))

(defun egaf-web--open-text-reader (sess buffer-name buf)
  "Display native Emacs text/Org BUFFER-NAME BUF inside Web session SESS."
  (when (and (consp sess) (eq (car sess) 'web) (buffer-live-p buf))
    (let* ((cid (cdr sess))
           (text (with-current-buffer buf
                   (buffer-substring-no-properties (point-min) (point-max))))
           (lines (split-string text "\n"))
           (ext (with-current-buffer buf
                  (cond ((derived-mode-p 'org-mode) ".org")
                        ((derived-mode-p 'markdown-mode) ".md")
                        (t ".txt"))))
           (base-title (string-trim
                        (replace-regexp-in-string "\\`\\*\\|\\*\\'" ""
                                                  (or buffer-name "Report"))))
           (dl-name (concat
                     (replace-regexp-in-string "[^[:alnum:]\u4e00-\u9fff._-]+" "-"
                                               base-title)
                     ext)))
      (egaf-remote-with-session
       sess
       (lambda ()
         (egaf-popup-open
          :name 'egaf-web-text-reader
          :placement 'center
          :width 780
          :height 540
          :keymap
          (lambda (_papp popup)
            (let ((km (make-sparse-keymap)))
              (dolist (k '("<escape>" "C-g" "q"))
                (define-key km (kbd k)
                            (lambda () (interactive) (egaf-popup-close popup))))
              km))
          :render
          (lambda (_papp st _vw _vh)
            (egaf-vstack :width 'fill :height 'fill
                         :bg (plist-get st :surface)
                         :border (list 1.0 (plist-get st :border-strong))
                         :radius 8.0 :overflow 'hidden
              (egaf-hstack :width 'fill :height 42.0 :padding '(0 14)
                           :justify 'between :align 'center
                           :bg (plist-get st :surface-chrome)
                           :border-bottom (list 1.0 (plist-get st :border))
                (egaf-text base-title :size 13.5 :weight 'bold
                           :color (plist-get st :text) :ellipsis t)
                (egaf-hstack :gap 8.0 :align 'center
                  (egaf-ui-button
                   "复制全文" :id 'egaf-web-rdr-copy :variant 'secondary :size 'xs
                   :style st :on-click (lambda (_e) (kill-new text)))
                  (egaf-ui-button
                   "下载文件" :id 'egaf-web-rdr-dl :variant 'secondary :size 'xs
                   :style st
                   :on-click
                   (lambda (_e)
                     (let ((tmp (expand-file-name dl-name
                                                  (egaf-web--ensure-export-dir))))
                       (with-temp-file tmp
                         (set-buffer-file-coding-system 'utf-8-unix)
                         (insert text))
                       (when (functionp egaf-web--download-client-fn)
                         (funcall egaf-web--download-client-fn cid tmp dl-name)))))
                  (egaf-ui-button
                   "关闭 ESC" :id 'egaf-web-rdr-close :variant 'ghost :size 'xs
                   :style st
                   :on-click (lambda (_e)
                               (when-let* ((p (egaf-popup-active)))
                                 (egaf-popup-close p))))))
              (egaf-scroll :key 'egaf-web-rdr-scroll :scroll-id 'egaf-web-rdr-scroll
                           :width 'fill :flex 1.0 :padding '(14 18)
                           :show-scrollbar t
                (egaf-vstack :width 'fill :gap 3.0
                  (cl-loop for ln in lines
                           for li from 0
                           collect
                           (if (string-empty-p ln)
                               (egaf-spacer :key (format "rln-%d" li) :height 8.0)
                             (egaf-text ln :key (format "rln-%d" li)
                                        :size 12.2 :font (plist-get st :font-mono)
                                        :color (plist-get st :text)
                                        :wrap t)))))))))))))

;;;; Session-Scoped Advices (Clipboard, URL, Files, Prompts, Audio & Alerts)

(defun egaf-web--advice-kill-new (string &rest _args)
  "Mirror copied STRING into active Web browser client clipboard."
  (when-let* ((client (egaf-web--active-client)))
    (when (and (stringp string) (not (string-empty-p string)))
      (plist-put client :clipboard string)
      (egaf-web--emit-host (plist-get client :cid)
                           `((op . "clipboard_write") (text . ,string))))))

(defun egaf-web--advice-current-kill (orig-fn n &optional do-not-move)
  "Read isolated browser session clipboard when inside an active Web session."
  (if-let* ((client (egaf-web--active-client)))
      (or (plist-get client :clipboard) "")
    (funcall orig-fn n do-not-move)))

(defun egaf-web--advice-browse-url (orig-fn url &rest args)
  "Open external URL in a new browser tab on the originating Web client."
  (if-let* ((client (egaf-web--active-client)))
      (progn
        (when (and (stringp url) (not (string-empty-p url)))
          (egaf-web--emit-host (plist-get client :cid)
                               `((op . "open_url") (url . ,url))))
        t)
    (apply orig-fn url args)))

(defun egaf-web--advice-read-file-name (orig-fn prompt &optional dir
                                                default-filename mustmatch
                                                initial predicate)
  "Bridge `read-file-name' to browser file picker upload or file download."
  (if-let* ((client (egaf-web--active-client)))
      (let ((cid (plist-get client :cid)))
        (if mustmatch
            (let* ((req-id (cl-incf egaf-web--file-req-seq))
                   (clean-prompt
                    (string-trim
                     (replace-regexp-in-string ":[ \t]*\\'" ""
                                               (or prompt "选择本地文件"))))
                   (rec (list :cid cid :status 'pending :path nil)))
              (puthash req-id rec egaf-web--file-waiters)
              (when (functionp egaf-web--flush-client-fn)
                (funcall egaf-web--flush-client-fn client))
              (egaf-web--emit-host
               cid `((op . "file_pick")
                     (reqId . ,req-id)
                     (prompt . ,clean-prompt)
                     (accept . "")))
              (unwind-protect
                  (progn
                    (while (and (eq (plist-get rec :status) 'pending)
                                (gethash cid egaf-web--clients))
                      (accept-process-output nil 0.03))
                    (if (and (eq (plist-get rec :status) 'ok)
                             (stringp (plist-get rec :path)))
                        (plist-get rec :path)
                      (signal 'quit nil)))
                (remhash req-id egaf-web--file-waiters)))
          (let* ((def-fn (if (consp default-filename)
                             (car-safe default-filename)
                           default-filename))
                 (fname (or (and (stringp initial)
                                 (not (string-empty-p (string-trim initial)))
                                 (file-name-nondirectory (string-trim initial)))
                            (and (stringp def-fn)
                                 (not (string-empty-p (string-trim def-fn)))
                                 (file-name-nondirectory (string-trim def-fn)))
                            "egaf-export.dat"))
                 (sub (make-temp-file "egaf-dl-" t))
                 (out-path (expand-file-name fname sub)))
            (ignore-errors (set-file-modes sub #o700))
            (egaf-web--watch-export-file cid out-path fname)
            out-path)))
    (funcall orig-fn prompt dir default-filename mustmatch initial predicate)))

(defun egaf-web--advice-read-directory-name (orig-fn prompt &optional dir
                                                     default-dirname mustmatch
                                                     initial)
  "Bridge `read-directory-name' to an in-canvas GPU prompt in Web sessions."
  (if (egaf-web--active-client)
      (egaf-web--prompt-string prompt (or initial dir) default-dirname)
    (funcall orig-fn prompt dir default-dirname mustmatch initial)))

(defun egaf-web--advice-read-string (orig-fn prompt &optional initial-input
                                             history default-value inherit-im)
  "Bridge `read-string' to an in-canvas GPU prompt inside Web sessions."
  (if (egaf-web--active-client)
      (egaf-web--prompt-string prompt initial-input default-value)
    (funcall orig-fn prompt initial-input history default-value inherit-im)))

(defun egaf-web--advice-completing-read (orig-fn prompt collection &optional
                                                 predicate require-match
                                                 initial-input hist def
                                                 inherit-im)
  "Bridge `completing-read' to an in-canvas GPU picker inside Web sessions."
  (if (egaf-web--active-client)
      (egaf-web--prompt-completing-read
       prompt collection predicate require-match initial-input hist def)
    (funcall orig-fn prompt collection predicate require-match
             initial-input hist def inherit-im)))

(defun egaf-web--advice-yes-no (orig-fn prompt)
  "Bridge `y-or-n-p' / `yes-or-no-p' to a GPU confirm modal in Web sessions."
  (if (egaf-web--active-client)
      (egaf-web--prompt-yes-no prompt)
    (funcall orig-fn prompt)))

;;;; Browser Notification & WebAudio Tone Bridges

(defun egaf-web--push-notification (title body &optional force-os app-slug)
  "Deliver notification TITLE and BODY to active Web client or broadcast."
  (let* ((now (float-time))
         (key (concat (or title "") "|" (or body ""))))
    (unless (and egaf-web--last-notify-dedup
                 (< (- now (car egaf-web--last-notify-dedup)) 0.35)
                 (equal key (cdr egaf-web--last-notify-dedup)))
      (setq egaf-web--last-notify-dedup (cons now key))
      (let* ((client (egaf-web--active-client))
             (cid (if client (plist-get client :cid) 0))
             (payload `((op . "notify")
                        (title . ,(or title "EGAF 提醒"))
                        (body . ,(or body ""))
                        (forceOs . ,(if force-os t :false)))))
        (when (or (> cid 0)
                  (and (not (display-graphic-p))
                       (hash-table-p egaf-web--clients)
                       (> (hash-table-count egaf-web--clients) 0)))
          (egaf-web--emit-host cid payload app-slug))))))

(defun egaf-web--parse-osascript-notify (args)
  "Extract `(TITLE . BODY)' when ARGS is an `osascript' notification call."
  (let ((script (cl-find-if
                 (lambda (a)
                   (and (stringp a) (string-match-p "display notification" a)))
                 args)))
    (when script
      (let ((body (and (string-match "display notification\\s-+\"\\([^\"]*\\)\""
                                     script)
                       (match-string 1 script)))
            (title (and (string-match "with title\\s-+\"\\([^\"]*\\)\"" script)
                        (match-string 1 script))))
        (cons (or title "EGAF 提醒") (or body ""))))))

(defun egaf-web--advice-start-process (orig-fn name buffer program &rest args)
  "Redirect `osascript' / `notify-send' alerts to Web browsers when remote."
  (let ((base (and (stringp program) (file-name-nondirectory program))))
    (cond
     ((and (or (egaf-web--active-client) (not (display-graphic-p)))
           (equal base "osascript")
           (egaf-web--parse-osascript-notify args))
      (let ((pair (egaf-web--parse-osascript-notify args)))
        (egaf-web--push-notification (car pair) (cdr pair) t)
        nil))
     ((and (or (egaf-web--active-client) (not (display-graphic-p)))
           (equal base "notify-send")
           args)
      (let ((title (or (car args) "EGAF 提醒"))
            (body (or (cadr args) "")))
        (egaf-web--push-notification title body t)
        nil))
     (t
      (apply orig-fn name buffer program args)))))

(defun egaf-web--advice-call-process (orig-fn program &optional infile
                                              destination display &rest args)
  "Redirect synchronous `osascript' / `notify-send' alerts in Web sessions."
  (let ((base (and (stringp program) (file-name-nondirectory program))))
    (cond
     ((and (or (egaf-web--active-client) (not (display-graphic-p)))
           (equal base "osascript")
           (egaf-web--parse-osascript-notify args))
      (let ((pair (egaf-web--parse-osascript-notify args)))
        (egaf-web--push-notification (car pair) (cdr pair) t)
        0))
     ((and (or (egaf-web--active-client) (not (display-graphic-p)))
           (equal base "notify-send")
           args)
      (egaf-web--push-notification (or (car args) "EGAF 提醒")
                                   (or (cadr args) "") t)
      0)
     (t
      (apply orig-fn program infile destination display args)))))

(defun egaf-web--advice-ui-notify (app message &rest kwargs)
  "Mirror warning/error `egaf-ui-notify' alerts to background browser tabs."
  (let ((variant (plist-get kwargs :variant)))
    (when (and (stringp message)
               (memq variant '(warning error))
               (hash-table-p egaf-web--clients)
               (> (hash-table-count egaf-web--clients) 0))
      (let* ((nm (and (egaf-app-p app) (egaf-app-name app)))
             (slug (and nm (symbol-name nm))))
        (egaf-web--push-notification
         (format "%s 提醒" (or slug "EGAF"))
         message
         nil
         slug)))))

(defun egaf-web--advice-ding (orig-fn &optional arg)
  "Play synthesized WebAudio chime on browser client instead of server bell."
  (if (and egaf-web-audio-bridge
           (or (egaf-web--active-client) (not (display-graphic-p))))
      (let* ((client (egaf-web--active-client))
             (cid (if client (plist-get client :cid) 0)))
        (when (or (> cid 0)
                  (and (hash-table-p egaf-web--clients)
                       (> (hash-table-count egaf-web--clients) 0)))
          (egaf-web--emit-host
           cid '((op . "audio_tone")
                 (freq . 880)
                 (duration . 0.16)
                 (wave . "sine")
                 (volume . 0.28)))))
    (funcall orig-fn arg)))

(defun egaf-web--advice-play-tone (orig-fn &rest kwargs)
  "Mirror `egfx-audio-play-tone' chimes to connected Web browser clients."
  (if (and egaf-web-audio-bridge
           (or (egaf-web--active-client) (not (display-graphic-p))))
      (let* ((client (egaf-web--active-client))
             (cid (if client (plist-get client :cid) 0))
             (freq (float (or (plist-get kwargs :freq) 440.0)))
             (dur (float (or (plist-get kwargs :duration) 0.15)))
             (vol (float (or (plist-get kwargs :volume) 0.35)))
             (wave (symbol-name (or (plist-get kwargs :wave) 'sine))))
        (egaf-web--emit-host
         cid `((op . "audio_tone")
               (freq . ,freq)
               (duration . ,dur)
               (wave . ,wave)
               (volume . ,vol)
               (chime . :false)))
        0)
    (apply orig-fn kwargs)))

;;;; Virtual MPV Audio Stream Activation & Clean Restoration

(defun egaf-web--activate-mpv-bridge (mpv-script ipc-port ipc-secret node-bin)
  "Point media apps at Virtual MPV script MPV-SCRIPT while `egaf-web' runs."
  (when (and egaf-web-audio-bridge
             (stringp mpv-script)
             (file-executable-p mpv-script))
    (unless egaf-web--saved-env
      (setq egaf-web--saved-env
            (list (getenv "EGAF_IPC_PORT")
                  (getenv "EGAF_IPC_SECRET")
                  (getenv "EGAF_NODE_BIN"))))
    (setenv "EGAF_IPC_PORT" (number-to-string (or ipc-port 0)))
    (setenv "EGAF_IPC_SECRET" (or ipc-secret ""))
    (when (stringp node-bin)
      (setenv "EGAF_NODE_BIN" node-bin))
    (when (or (not (display-graphic-p))
              (not (executable-find "mpv")))
      (dolist ( entry '((egaf-ncm-mpv-program . egaf-ncm-api--mpv-bin-cache)
                        (egaf-podcast-mpv-program . egaf-podcast-api--mpv-bin-cache)
                        (egaf-telegram-mpv-program . nil)))
        (let ((sym (car entry))
              (cache-sym (cdr entry)))
          (unless (assq sym egaf-web--saved-mpv-vars)
            (push (cons sym (cons (boundp sym)
                                  (and (boundp sym) (symbol-value sym))))
                  egaf-web--saved-mpv-vars))
          (let ((egaf-web--loading-config-p t))
            (set sym mpv-script))
          (when (and cache-sym (boundp cache-sym))
            (set cache-sym nil)))))))

(defun egaf-web--deactivate-mpv-bridge ()
  "Restore original `mpv' program variables and environment on `egaf-web-stop'."
  (when egaf-web--saved-env
    (setenv "EGAF_IPC_PORT" (nth 0 egaf-web--saved-env))
    (setenv "EGAF_IPC_SECRET" (nth 1 egaf-web--saved-env))
    (setenv "EGAF_NODE_BIN" (nth 2 egaf-web--saved-env))
    (setq egaf-web--saved-env nil))
  (dolist (saved egaf-web--saved-mpv-vars)
    (let ((sym (car saved))
          (was-bound (cadr saved))
          (orig (cddr saved)))
      (if was-bound
          (let ((egaf-web--loading-config-p t))
            (set sym orig))
        (makunbound sym))))
  (setq egaf-web--saved-mpv-vars nil)
  (dolist (csym '(egaf-ncm-api--mpv-bin-cache egaf-podcast-api--mpv-bin-cache))
    (when (boundp csym) (set csym nil))))

(defun egaf-web--install-runtime-bridges (popup-session-fn popup-lifecycle-fn
                                                           popup-live-fn)
  "Activate `egaf-remote' host `'web' and session-scoped capability advices."
  (egaf-remote-register-host
   'web
   :popup-session popup-session-fn
   :popup-lifecycle popup-lifecycle-fn
   :popup-live popup-live-fn
   :minibuffer-runner #'egaf-web--run-remote-minibuffer
   :text-view-runner #'egaf-web--open-text-reader)
  (unless egaf-web--bridges-installed-p
    (setq egaf-web--bridges-installed-p t)
    (advice-add 'kill-new :after #'egaf-web--advice-kill-new)
    (advice-add 'current-kill :around #'egaf-web--advice-current-kill)
    (advice-add 'browse-url :around #'egaf-web--advice-browse-url)
    (when (fboundp 'egfx-browser)
      (advice-add 'egfx-browser :around #'egaf-web--advice-browse-url))
    (when (fboundp 'egfx-browser-open)
      (advice-add 'egfx-browser-open :around #'egaf-web--advice-browse-url))
    (advice-add 'read-file-name :around #'egaf-web--advice-read-file-name)
    (advice-add 'read-directory-name :around #'egaf-web--advice-read-directory-name)
    (advice-add 'read-string :around #'egaf-web--advice-read-string)
    (advice-add 'completing-read :around #'egaf-web--advice-completing-read)
    (advice-add 'y-or-n-p :around #'egaf-web--advice-yes-no)
    (advice-add 'yes-or-no-p :around #'egaf-web--advice-yes-no)
    (advice-add 'start-process :around #'egaf-web--advice-start-process)
    (advice-add 'call-process :around #'egaf-web--advice-call-process)
    (advice-add 'egaf-ui-notify :after #'egaf-web--advice-ui-notify)
    (advice-add 'ding :around #'egaf-web--advice-ding)
    (when (fboundp 'egfx-audio-play-tone)
      (advice-add 'egfx-audio-play-tone :around #'egaf-web--advice-play-tone))))

(defun egaf-web--uninstall-runtime-bridges ()
  "Remove all `egaf-web' advices and unregister remote host `'web'."
  (egaf-remote-unregister-host 'web)
  (egaf-web--deactivate-mpv-bridge)
  (clrhash egaf-web--file-waiters)
  (when (and egaf-web--export-dir (file-directory-p egaf-web--export-dir))
    (ignore-errors (delete-directory egaf-web--export-dir t))
    (setq egaf-web--export-dir nil))
  (when egaf-web--bridges-installed-p
    (setq egaf-web--bridges-installed-p nil)
    (advice-remove 'kill-new #'egaf-web--advice-kill-new)
    (advice-remove 'current-kill #'egaf-web--advice-current-kill)
    (advice-remove 'browse-url #'egaf-web--advice-browse-url)
    (when (fboundp 'egfx-browser)
      (advice-remove 'egfx-browser #'egaf-web--advice-browse-url))
    (when (fboundp 'egfx-browser-open)
      (advice-remove 'egfx-browser-open #'egaf-web--advice-browse-url))
    (advice-remove 'read-file-name #'egaf-web--advice-read-file-name)
    (advice-remove 'read-directory-name #'egaf-web--advice-read-directory-name)
    (advice-remove 'read-string #'egaf-web--advice-read-string)
    (advice-remove 'completing-read #'egaf-web--advice-completing-read)
    (advice-remove 'y-or-n-p #'egaf-web--advice-yes-no)
    (advice-remove 'yes-or-no-p #'egaf-web--advice-yes-no)
    (advice-remove 'start-process #'egaf-web--advice-start-process)
    (advice-remove 'call-process #'egaf-web--advice-call-process)
    (advice-remove 'egaf-ui-notify #'egaf-web--advice-ui-notify)
    (advice-remove 'ding #'egaf-web--advice-ding)
    (when (fboundp 'egfx-audio-play-tone)
      (advice-remove 'egfx-audio-play-tone #'egaf-web--advice-play-tone))))

(provide 'egaf-web-bridge)
;;; egaf-web-bridge.el ends here
