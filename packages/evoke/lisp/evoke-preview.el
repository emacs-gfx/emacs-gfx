;;; evoke-preview.el --- Shared syntax highlighter & 10 GPU rich previewers -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Category-dispatched zero-side-effect GPU previewers for Evoke:
;; - Shared `evoke--preview-rich-code-box': projects live Emacs buffer faces
;;   (or hook-free delayed-mode font-lock slices from disk) into `egaf-rich-text'
;;   spans so every code, grep, Org, and diff preview inherits the user's real
;;   Emacs syntax theme cleanly.
;; - Built-in previewers: `default', `buffer', `file', `project-file',
;;   `command', `symbol', `bookmark', `grep-line', `kill-ring', `org-heading',
;;   `git-change', and `url'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'color)
(require 'egaf)
(require 'evoke-core)

(defconst evoke--preview-max-bytes 24576
  "Maximum bytes read from disk when previewing a text/code file.")

(defconst evoke--preview-max-lines 24
  "Maximum code/text lines rendered in a preview card.")

(defconst evoke--preview-image-extensions
  '("png" "jpg" "jpeg" "webp" "gif" "bmp" "ico" "svg")
  "File extensions rendered directly via `egaf-image'.")

(defconst evoke--preview-skip-modes
  '(image-mode doc-view-mode pdf-view-mode archive-mode tar-mode hexl-mode
               fundamental-mode)
  "Major modes never invoked inside the lightweight fontification scratch buffer.")

;;;; Shared Face -> Hex Color & Syntax-to-EGAF Rich-Text Projector

(defvar evoke--preview-face-cache (make-hash-table :test #'equal)
  "Short-lived cache mapping face spec -> hex foreground color.")

(defun evoke--preview-color-to-hex (col)
  "Convert Emacs color name or hex COL to `#rrggbb', or nil."
  (cond
   ((not (stringp col)) nil)
   ((string-match-p "\\`#[0-9a-fA-F]\\{6\\}\\'" col) col)
   ((string-equal col "unspecified") nil)
   ((string-equal col "unspecified-fg") nil)
   (t
    (when-let* ((rgb (ignore-errors (color-name-to-rgb col))))
      (apply #'color-rgb-to-hex (append rgb '(2)))))))

(defun evoke--preview-face-fg (face default-fg)
  "Resolve foreground hex color for Emacs FACE spec, falling back to DEFAULT-FG."
  (cond
   ((null face) default-fg)
   ((and (consp face) (keywordp (car face)))
    (or (evoke--preview-color-to-hex (plist-get face :foreground)) default-fg))
   (t
    (let* ((sym (if (consp face) (car face) face))
           (cached (and (symbolp sym) (gethash sym evoke--preview-face-cache 'miss))))
      (if (not (eq cached 'miss))
          (or cached default-fg)
        (let ((hex (when (and (symbolp sym) (facep sym))
                     (evoke--preview-color-to-hex
                      (face-foreground sym nil t)))))
          (when (symbolp sym)
            (puthash sym hex evoke--preview-face-cache))
          (or hex default-fg)))))))

(defun evoke--preview-line-spans (line default-fg)
  "Project propertized string LINE into single-line `egaf-rich-text' spans."
  (let* ((raw (if (> (length line) 36)
                  (concat (substring line 0 35) "…")
                line))
         (len (length raw))
         (pos 0)
         (spans nil))
    (if (= len 0)
        (list (list :text " " :color default-fg))
      (while (< pos len)
        (let* ((next (or (next-single-property-change pos 'face raw) len))
               (seg (substring-no-properties raw pos next))
               (face (get-text-property pos 'face raw))
               (col (evoke--preview-face-fg face default-fg)))
          (when (> (length seg) 0)
            (push (list :text seg :color col) spans))
          (setq pos next)))
      (nreverse spans))))

(defun evoke--preview-fontify-string (text filename)
  "Return propertized copy of TEXT fontified for FILENAME with zero hooks/LSP."
  (if (or noninteractive (null filename) (not (stringp text)) (string-empty-p text))
      text
    (let ((mode (let ((case-fold-search nil))
                  (assoc-default filename auto-mode-alist #'string-match))))
      (while (and (consp mode) (symbolp (car mode)))
        (setq mode (car mode)))
      (if (or (not (symbolp mode))
              (not (fboundp mode))
              (memq mode evoke--preview-skip-modes))
          text
        (condition-case nil
            (with-current-buffer (get-buffer-create " *evoke-fontify*")
              (let ((inhibit-read-only t)
                    (inhibit-message t)
                    (enable-local-variables nil)
                    (vc-handled-backends nil))
                (erase-buffer)
                (insert text)
                (unless (eq major-mode mode)
                  (delay-mode-hooks (funcall mode)))
                (font-lock-ensure (point-min) (point-max))
                (buffer-string)))
          (error text))))))

(defun evoke--preview-rich-code-box (lines start-line st &optional highlight-line)
  "Render propertized LINES from START-LINE as a syntax-highlighted code box."
  (clrhash evoke--preview-face-cache)
  (let* ((surf2 (egaf-style-get st :surface-2))
         (bdr-sub (egaf-style-get st :border-subtle))
         (fg (egaf-style-get st :text))
         (fg-mut (egaf-style-get st :text-subtle))
         (accent (egaf-style-get st :accent))
         (mono (or (egaf-style-get st :font-mono) "monospace"))
         (ln (1- (max 1 start-line))))
    (egaf-vstack
     :width 'fill :padding '(8 8) :gap 1.5 :radius 6.0
     :bg surf2 :border (list 1.0 bdr-sub) :overflow 'hidden
     (mapcar
      (lambda (line)
        (setq ln (1+ ln))
        (let* ((is-hl (and highlight-line (= ln highlight-line)))
               (spans (evoke--preview-line-spans line fg)))
          (egaf-hstack
           :width 'fill :gap 8.0 :padding '(1 4) :radius 3.0 :align 'center
           :bg (when is-hl (egaf-color-alpha accent 0.16))
           (egaf-text (format "%4d" ln)
                      :size 10.5 :font mono :color (if is-hl accent fg-mut)
                      :flex-shrink 0.0)
           (apply #'egaf-rich-text
                  :size 11.0 :font mono :color fg :line-height 1.2 :flex 1.0
                  spans))))
      lines))))

(defun evoke--preview-diff-box (diff-text st)
  "Render unified git DIFF-TEXT with semantic green/red/accent coloring."
  (let* ((surf2 (egaf-style-get st :surface-2))
         (bdr-sub (egaf-style-get st :border-subtle))
         (fg (egaf-style-get st :text))
         (fg-mut (egaf-style-get st :text-muted))
         (accent (egaf-style-get st :accent))
         (ok (or (egaf-style-get st :success) accent))
         (err (or (egaf-style-get st :danger) accent))
         (mono (or (egaf-style-get st :font-mono) "monospace"))
         (raw-lines (split-string (or diff-text "") "\n"))
         (lines (if (> (length raw-lines) evoke--preview-max-lines)
                    (cl-subseq raw-lines 0 evoke--preview-max-lines)
                  raw-lines)))
    (egaf-vstack
     :width 'fill :padding '(8 8) :gap 1.5 :radius 6.0
     :bg surf2 :border (list 1.0 bdr-sub) :overflow 'hidden
     (mapcar
      (lambda (line)
        (let* ((safe (if (> (length line) 80) (concat (substring line 0 79) "…") line))
               (bg (cond ((and (string-prefix-p "+" safe) (not (string-prefix-p "+++" safe)))
                          (egaf-color-alpha ok 0.14))
                         ((and (string-prefix-p "-" safe) (not (string-prefix-p "---" safe)))
                          (egaf-color-alpha err 0.14))
                         ((string-prefix-p "@@" safe)
                          (egaf-color-alpha accent 0.14))
                         (t nil)))
               (col (cond ((and (string-prefix-p "+" safe) (not (string-prefix-p "+++" safe))) ok)
                          ((and (string-prefix-p "-" safe) (not (string-prefix-p "---" safe))) err)
                          ((string-prefix-p "@@" safe) accent)
                          ((or (string-prefix-p "diff " safe)
                               (string-prefix-p "index " safe)
                               (string-prefix-p "--- " safe)
                               (string-prefix-p "+++ " safe))
                           fg-mut)
                          (t fg))))
          (egaf-box :width 'fill :padding '(1 4) :radius 3.0 :bg bg
            (egaf-text (if (string-empty-p safe) " " safe)
                       :size 10.8 :font mono :color col :ellipsis t))))
      lines))))

;;;; Common Preview Utilities

(defun evoke--preview-human-bytes (bytes)
  "Format integer BYTES into a compact human-readable string."
  (cond
   ((null bytes) "")
   ((< bytes 1024) (format "%d B" bytes))
   ((< bytes (* 1024 1024)) (format "%.1f KB" (/ (float bytes) 1024.0)))
   (t (format "%.1f MB" (/ (float bytes) (* 1024.0 1024.0))))))

(defun evoke--preview-header-card (item st &optional chips)
  "Render standard fast header block for ITEM with optional metadata CHIPS."
  (let* ((fg (egaf-style-get st :text))
         (fg-sec (egaf-style-get st :text-secondary))
         (fg-mut (egaf-style-get st :text-muted))
         (surf2 (egaf-style-get st :surface-2))
         (ttl (or (evoke-item-title item) ""))
         (sub-str (or (evoke-item-subtitle item) "")))
    (egaf-vstack
     :width 'fill :gap 5.0 :flex-shrink 0.0
     (egaf-text ttl :size 13.5 :weight 'bold :color fg :max-lines 2 :ellipsis t)
     (unless (string-empty-p sub-str)
       (egaf-text sub-str :size 11.0 :color fg-mut :max-lines 2 :ellipsis t))
     (when chips
       (egaf-hstack
        :width 'fill :gap 5.0 :wrap t
        (mapcar
         (lambda (chip)
           (let ((lbl (if (consp chip) (car chip) chip))
                 (col (if (consp chip) (cdr chip) nil)))
             (egaf-box
              :height 19.0 :padding '(0 6) :radius 4.0
              :align 'center :justify 'center
              :bg (if col (egaf-color-alpha col 0.16) surf2)
              (egaf-text lbl :size 10.5 :weight 'semibold
                         :color (or col fg-sec) :ellipsis nil))))
         chips))))))

(defun evoke--preview-binary-p (str)
  "Return non-nil when STR contains a NUL byte."
  (and (stringp str) (string-match-p "\0" str)))

(defun evoke--preview-read-file-slice (path target-line)
  "Read syntax-highlighted `(START-LINE . LINES)' around TARGET-LINE from PATH."
  (when (and (stringp path) (file-readable-p path) (not (file-directory-p path)))
    (let* ((buf-open (find-buffer-visiting path)))
      (if (and buf-open (buffer-live-p buf-open))
          (with-current-buffer buf-open
            (save-excursion
              (let* ((tl (max 1 (or target-line 1)))
                     (sl (max 1 (- tl 7)))
                     (_ (progn (goto-char (point-min)) (forward-line (1- sl))))
                     (beg (point))
                     (_ (forward-line evoke--preview-max-lines))
                     (txt (buffer-substring beg (point))))
                (cons sl (split-string txt "\n")))))
        (let ((raw (with-temp-buffer
                     (ignore-errors
                       (insert-file-contents path nil 0
                                             (if (and target-line (> target-line 60))
                                                 (* evoke--preview-max-bytes 4)
                                               evoke--preview-max-bytes)))
                     (buffer-string))))
          (unless (evoke--preview-binary-p raw)
            (let* ((all-lines (split-string raw "\n"))
                   (tl (max 1 (or target-line 1)))
                   (sl (max 1 (- tl 7)))
                   (drop (min (length all-lines) (1- sl)))
                   (rest (nthcdr drop all-lines))
                   (head (if (> (length rest) evoke--preview-max-lines)
                             (cl-subseq rest 0 evoke--preview-max-lines)
                           rest))
                   (joined (string-join head "\n"))
                   (colored (evoke--preview-fontify-string joined path)))
              (cons sl (split-string colored "\n")))))))))

(defun evoke--preview-file-rich (path st &optional target-line)
  "Build zero-side-effect rich preview node for disk PATH."
  (let* ((surf2 (egaf-style-get st :surface-2))
         (bdr-sub (egaf-style-get st :border-subtle))
         (fg-sec (egaf-style-get st :text-secondary))
         (fg-mut (egaf-style-get st :text-muted))
         (ext (downcase (or (and (stringp path) (file-name-extension path)) ""))))
    (cond
     ((not (and (stringp path) (file-exists-p path)))
      (egaf-box :width 'fill :padding 10.0 :radius 6.0 :bg surf2
        (egaf-text "File does not exist on disk" :size 11.5 :color fg-mut)))
     ((file-directory-p path)
      (let* ((entries (ignore-errors
                        (cl-remove-if (lambda (e) (member e '("." "..")))
                                      (directory-files path))))
             (shown (if (> (length entries) 14) (cl-subseq entries 0 14) entries)))
        (egaf-vstack
         :width 'fill :padding 8.0 :gap 4.0 :radius 6.0
         :bg surf2 :border (list 1.0 bdr-sub)
         (egaf-text (format "Directory · %d entries" (length entries))
                    :size 11.0 :weight 'semibold :color fg-sec)
         (mapcar (lambda (e)
                   (egaf-text e :size 11.0 :color fg-mut :ellipsis t))
                 shown))))
     ((and (member ext evoke--preview-image-extensions) (file-readable-p path))
      (egaf-box :width 'fill :height 176.0 :radius 6.0 :overflow 'hidden
                :bg surf2 :border (list 1.0 bdr-sub)
                :align 'center :justify 'center
        (egaf-image path :width 276.0 :height 172.0 :fit 'contain :radius 5.0)))
     ((not (file-readable-p path))
      (egaf-box :width 'fill :padding 10.0 :radius 6.0 :bg surf2
        (egaf-text "Permission denied" :size 11.5 :color fg-mut)))
     (t
      (let ((slice (evoke--preview-read-file-slice path target-line)))
        (if (null slice)
            (let ((attrs (file-attributes path)))
              (egaf-vstack
               :width 'fill :padding 10.0 :gap 4.0 :radius 6.0
               :bg surf2 :border (list 1.0 bdr-sub)
               (egaf-text "Binary file" :size 11.5 :weight 'semibold :color fg-sec)
               (egaf-text (format "Size: %s"
                                  (evoke--preview-human-bytes
                                   (and attrs (file-attribute-size attrs))))
                          :size 11.0 :color fg-mut)))
          (evoke--preview-rich-code-box (cdr slice) (car slice) st target-line)))))))

(defun evoke--preview-human-keys (sym)
  "Return up to 3 clean keyboard bindings for command SYM."
  (when (symbolp sym)
    (let ((out nil))
      (dolist (seq (where-is-internal sym))
        (when (and (< (length out) 3)
                   (vectorp seq) (> (length seq) 0)
                   (not (memq (aref seq 0)
                              '(menu-bar tool-bar tab-bar remap mouse-1 mouse-2
                                         mouse-3 down-mouse-1 open))))
          (let ((desc (key-description seq)))
            (unless (or (string-match-p "<menu-bar>\\|<tool-bar>\\|<mouse\\|<open>" desc)
                        (member desc out))
              (push desc out)))))
      (nreverse out))))

;;;; Built-in 10+ Category Previewer Registrations

(evoke-define-previewer default
  :fast (lambda (item st)
          (evoke--preview-header-card
           item st
           (when-let* ((b (evoke-item-badge item)))
             (unless (string-empty-p b) (list b))))))

(evoke-define-previewer buffer
  :debounce 0.04
  :fast (lambda (item st)
          (let* ((val (evoke-item-value item))
                 (buf (if (bufferp val) val (and (stringp val) (get-buffer val))))
                 (live (and (bufferp buf) (buffer-live-p buf)))
                 (chips nil))
            (when live
              (with-current-buffer buf
                (push (symbol-name major-mode) chips)
                (when (buffer-modified-p)
                  (push (cons "Modified" (egaf-style-get st :warning)) chips))
                (when buffer-read-only
                  (push "Read-Only" chips))))
            (evoke--preview-header-card item st (nreverse chips))))
  :rich (lambda (item st)
          (let* ((val (evoke-item-value item))
                 (buf (if (bufferp val) val (and (stringp val) (get-buffer val)))))
            (when (and (bufferp buf) (buffer-live-p buf))
              (with-current-buffer buf
                (save-excursion
                  (let* ((cur-line (line-number-at-pos (point)))
                         (start-line (max 1 (- cur-line 6)))
                         (_ (progn (goto-char (point-min))
                                   (forward-line (1- start-line))))
                         (beg (point))
                         (_ (forward-line evoke--preview-max-lines))
                         (txt (buffer-substring beg (point)))
                         (lines (split-string txt "\n")))
                    (evoke--preview-rich-code-box lines start-line st cur-line))))))))

(defun evoke--preview-file-fast (item st)
  "Fast header builder for `file' and `project-file' categories."
  (let* ((path (evoke-item-value item))
         (attrs (and (stringp path) (file-attributes path)))
         (chips nil))
    (when attrs
      (push (if (file-attribute-type attrs)
                "Directory"
              (evoke--preview-human-bytes (file-attribute-size attrs)))
            chips))
    (when-let* ((ext (and (stringp path) (file-name-extension path))))
      (unless (string-empty-p ext)
        (push (upcase ext) chips)))
    (evoke--preview-header-card item st (nreverse chips))))

(evoke-define-previewer file
  :debounce 0.06
  :fast #'evoke--preview-file-fast
  :rich (lambda (item st)
          (evoke--preview-file-rich (evoke-item-value item) st)))

(evoke-define-previewer project-file
  :debounce 0.06
  :fast #'evoke--preview-file-fast
  :rich (lambda (item st)
          (evoke--preview-file-rich (evoke-item-value item) st)))

(evoke-define-previewer command
  :debounce 0.03
  :fast (lambda (item st)
          (let* ((val (evoke-item-value item))
                 (sym (if (symbolp val) val (and (stringp val) (intern-soft val))))
                 (keys (evoke--preview-human-keys sym))
                 (accent (egaf-style-get st :accent))
                 (chips (mapcar (lambda (k) (cons k accent)) keys)))
            (evoke--preview-header-card item st chips)))
  :rich (lambda (item st)
          (let* ((val (evoke-item-value item))
                 (sym (if (symbolp val) val (and (stringp val) (intern-soft val))))
                 (raw-doc (and (symbolp sym) (documentation sym t)))
                 (doc (if (and (stringp raw-doc) (not (string-empty-p raw-doc)))
                          (or (ignore-errors (substitute-command-keys raw-doc)) raw-doc)
                        "No documentation available."))
                 (lib (and (symbolp sym) (ignore-errors (symbol-file sym 'defun))))
                 (surf2 (egaf-style-get st :surface-2))
                 (bdr-sub (egaf-style-get st :border-subtle))
                 (fg (egaf-style-get st :text))
                 (fg-mut (egaf-style-get st :text-muted)))
            (egaf-vstack
             :width 'fill :padding 10.0 :gap 8.0 :radius 6.0
             :bg surf2 :border (list 1.0 bdr-sub)
             (egaf-text doc :size 11.5 :color fg :max-lines 14 :ellipsis t)
             (when lib
               (egaf-text (format "Defined in %s" (abbreviate-file-name lib))
                          :size 10.5 :color fg-mut :ellipsis t))))))

(evoke-define-previewer symbol
  :debounce 0.03
  :fast (lambda (item st)
          (let* ((val (evoke-item-value item))
                 (sym (if (symbolp val) val (and (stringp val) (intern-soft val))))
                 (accent (egaf-style-get st :accent))
                 (chips nil))
            (when (symbolp sym)
              (when (commandp sym) (push (cons "Command" accent) chips))
              (when (and (fboundp sym) (not (commandp sym))) (push "Function" chips))
              (when (boundp sym) (push "Variable" chips))
              (when (facep sym) (push "Face" chips)))
            (evoke--preview-header-card item st (nreverse chips))))
  :rich (lambda (item st)
          (let* ((val (evoke-item-value item))
                 (sym (if (symbolp val) val (and (stringp val) (intern-soft val))))
                 (surf2 (egaf-style-get st :surface-2))
                 (bdr-sub (egaf-style-get st :border-subtle))
                 (fg (egaf-style-get st :text))
                 (fg-sec (egaf-style-get st :text-secondary))
                 (fg-mut (egaf-style-get st :text-muted))
                 (mono (or (egaf-style-get st :font-mono) "monospace"))
                 (val-str (when (and (symbolp sym) (boundp sym))
                            (let ((print-level 3) (print-length 12))
                              (let ((s (ignore-errors (prin1-to-string (symbol-value sym)))))
                                (if (and s (> (length s) 220))
                                    (concat (substring s 0 219) "…")
                                  s)))))
                 (raw-doc (or (and (symbolp sym) (fboundp sym) (documentation sym t))
                              (and (symbolp sym) (boundp sym)
                                   (documentation-property sym 'variable-documentation t))
                              "No documentation available."))
                 (doc (or (ignore-errors (substitute-command-keys raw-doc)) raw-doc))
                 (lib (and (symbolp sym) (ignore-errors (symbol-file sym)))))
            (egaf-vstack
             :width 'fill :gap 8.0
             (when val-str
               (egaf-vstack
                :width 'fill :padding 8.0 :gap 3.0 :radius 6.0
                :bg surf2 :border (list 1.0 bdr-sub)
                (egaf-text "Value" :size 10.0 :weight 'bold :color fg-mut)
                (egaf-text val-str :size 11.0 :font mono :color fg-sec
                           :max-lines 4 :ellipsis t)))
             (egaf-vstack
              :width 'fill :padding 10.0 :gap 6.0 :radius 6.0
              :bg surf2 :border (list 1.0 bdr-sub)
              (egaf-text doc :size 11.5 :color fg :max-lines 10 :ellipsis t)
              (when lib
                (egaf-text (format "Defined in %s" (abbreviate-file-name lib))
                           :size 10.5 :color fg-mut :ellipsis t)))))))

(evoke-define-previewer bookmark
  :debounce 0.05
  :fast (lambda (item st)
          (evoke--preview-header-card item st '("Bookmark")))
  :rich (lambda (item st)
          (let* ((rec (evoke-item-value item))
                 (file (and (consp rec) (cdr (assq 'filename (cdr rec)))))
                 (annot (and (consp rec) (cdr (assq 'annotation (cdr rec)))))
                 (surf2 (egaf-style-get st :surface-2))
                 (fg-sec (egaf-style-get st :text-secondary)))
            (egaf-vstack
             :width 'fill :gap 8.0
             (when (and (stringp annot) (not (string-empty-p annot)))
               (egaf-box :width 'fill :padding 8.0 :radius 6.0 :bg surf2
                 (egaf-text annot :size 11.5 :color fg-sec :max-lines 5 :ellipsis t)))
             (when (and (stringp file) (file-exists-p (expand-file-name file)))
               (evoke--preview-file-rich (expand-file-name file) st))))))

(evoke-define-previewer grep-line
  :debounce 0.04
  :fast (lambda (item st)
          (let* ((meta (evoke-item-meta item))
                 (ln (plist-get meta :line))
                 (col (plist-get meta :col))
                 (accent (egaf-style-get st :accent))
                 (chips (delq nil
                              (list (when ln (cons (format "Line %d" ln) accent))
                                    (when col (format "Col %d" col))))))
            (evoke--preview-header-card item st chips)))
  :rich (lambda (item st)
          (let* ((meta (evoke-item-meta item))
                 (buf (plist-get meta :buffer))
                 (path (plist-get meta :file))
                 (ln (or (plist-get meta :line) 1)))
            (cond
             ((and (bufferp buf) (buffer-live-p buf))
              (with-current-buffer buf
                (save-excursion
                  (let* ((sl (max 1 (- ln 7)))
                         (_ (progn (goto-char (point-min)) (forward-line (1- sl))))
                         (beg (point))
                         (_ (forward-line evoke--preview-max-lines))
                         (txt (buffer-substring beg (point))))
                    (evoke--preview-rich-code-box (split-string txt "\n") sl st ln)))))
             ((stringp path)
              (evoke--preview-file-rich path st ln))))))

(evoke-define-previewer kill-ring
  :debounce 0.02
  :fast (lambda (item st)
          (let* ((meta (evoke-item-meta item))
                 (img (plist-get meta :image))
                 (txt (and (stringp (evoke-item-value item)) (evoke-item-value item)))
                 (chips (if img
                            (list (cons "Clipboard Image" (egaf-style-get st :accent)))
                          (list (format "%d chars" (length (or txt "")))
                                (format "%d lines"
                                        (1+ (cl-count ?\n (or txt ""))))))))
            (evoke--preview-header-card item st chips)))
  :rich (lambda (item st)
          (let* ((meta (evoke-item-meta item))
                 (img (plist-get meta :image))
                 (surf2 (egaf-style-get st :surface-2))
                 (bdr-sub (egaf-style-get st :border-subtle))
                 (fg (egaf-style-get st :text))
                 (mono (or (egaf-style-get st :font-mono) "monospace")))
            (if (and (stringp img) (file-readable-p img))
                (egaf-box :width 'fill :height 180.0 :radius 6.0 :overflow 'hidden
                          :bg surf2 :border (list 1.0 bdr-sub)
                          :align 'center :justify 'center
                  (egaf-image img :width 276.0 :height 176.0 :fit 'contain :radius 5.0))
              (let* ((txt (or (evoke-item-value item) ""))
                     (clip (if (> (length txt) 2400) (concat (substring txt 0 2399) "…") txt)))
                (egaf-box :width 'fill :padding 10.0 :radius 6.0
                          :bg surf2 :border (list 1.0 bdr-sub)
                  (egaf-text clip :size 11.2 :font mono :color fg :max-lines 18 :ellipsis t)))))))

(evoke-define-previewer org-heading
  :debounce 0.04
  :fast (lambda (item st)
          (let* ((meta (evoke-item-meta item))
                 (todo (plist-get meta :todo))
                 (tags (plist-get meta :tags))
                 (lvl (plist-get meta :level))
                 (accent (egaf-style-get st :accent))
                 (warn (egaf-style-get st :warning))
                 (chips (delq nil
                              (append
                               (when todo (list (cons todo warn)))
                               (when lvl (list (format "H%d" lvl)))
                               (mapcar (lambda (tg) (cons (concat ":" tg ":") accent))
                                       (cl-subseq tags 0 (min 3 (length tags))))))))
            (evoke--preview-header-card item st chips)))
  :rich (lambda (item st)
          (let* ((meta (evoke-item-meta item))
                 (buf (plist-get meta :buffer))
                 (path (plist-get meta :file))
                 (ln (or (plist-get meta :line) 1)))
            (cond
             ((and (bufferp buf) (buffer-live-p buf))
              (with-current-buffer buf
                (save-excursion
                  (goto-char (point-min))
                  (forward-line (1- ln))
                  (let* ((beg (point))
                         (_ (forward-line evoke--preview-max-lines))
                         (txt (buffer-substring beg (point))))
                    (evoke--preview-rich-code-box (split-string txt "\n") ln st ln)))))
             ((stringp path)
              (evoke--preview-file-rich path st ln))))))

(evoke-define-previewer git-change
  :debounce 0.05
  :fast (lambda (item st)
          (let* ((meta (evoke-item-meta item))
                 (status (plist-get meta :status))
                 (kind (plist-get meta :kind))
                 (accent (egaf-style-get st :accent))
                 (warn (egaf-style-get st :warning))
                 (ok (egaf-style-get st :success))
                 (chips (delq nil
                              (list (when kind (cons (capitalize (symbol-name kind)) accent))
                                    (when status
                                      (cons status (if (string-prefix-p "M" status) ok warn)))))))
            (evoke--preview-header-card item st chips)))
  :rich (lambda (item st)
          (let* ((meta (evoke-item-meta item))
                 (kind (plist-get meta :kind))
                 (root (plist-get meta :root))
                 (rel (plist-get meta :rel))
                 (branch (plist-get meta :branch))
                 (surf2 (egaf-style-get st :surface-2))
                 (fg-mut (egaf-style-get st :text-muted)))
            (cond
             ((and (eq kind 'file) root rel)
              (let* ((default-directory root)
                     (process-environment (cons "GIT_OPTIONAL_LOCKS=0" process-environment))
                     (diff (with-temp-buffer
                             (ignore-errors
                               (call-process "git" nil t nil
                                             "--no-pager" "-c" "color.ui=false"
                                             "diff" "--no-ext-diff" "--no-color" "--" rel))
                             (when (= (buffer-size) 0)
                               (ignore-errors
                                 (call-process "git" nil t nil
                                               "--no-pager" "-c" "color.ui=false"
                                               "diff" "--no-ext-diff" "--no-color"
                                               "--cached" "--" rel)))
                             (buffer-string))))
                (if (string-empty-p (string-trim diff))
                    (evoke--preview-file-rich (expand-file-name rel root) st)
                  (evoke--preview-diff-box diff st))))
             ((and (eq kind 'branch) root branch)
              (let* ((default-directory root)
                     (process-environment (cons "GIT_OPTIONAL_LOCKS=0" process-environment))
                     (log (with-temp-buffer
                            (ignore-errors
                              (call-process "git" nil t nil
                                            "--no-pager" "-c" "color.ui=false"
                                            "log" "--no-color" "-n" "10"
                                            "--oneline" branch))
                            (buffer-string))))
                (egaf-box :width 'fill :padding 10.0 :radius 6.0 :bg surf2
                  (egaf-text (if (string-empty-p (string-trim log))
                                 "No commits"
                               log)
                             :size 11.0 :font (or (egaf-style-get st :font-mono) "monospace")
                             :color fg-mut :max-lines 14 :ellipsis t))))
             (t nil)))))

(evoke-define-previewer url
  :debounce 0.02
  :fast (lambda (item st)
          (let* ((url (or (and (stringp (evoke-item-value item)) (evoke-item-value item))
                          (evoke-item-title item)))
                 (host (when (and (stringp url)
                                  (string-match "\\`https?://\\([^/:]+\\)" url))
                         (match-string 1 url))))
            (evoke--preview-header-card item st (delq nil (list "URL" host)))))
  :rich (lambda (item st)
          (let* ((meta (evoke-item-meta item))
                 (thumb (plist-get meta :thumb))
                 (snip (plist-get meta :snippet))
                 (surf2 (egaf-style-get st :surface-2))
                 (bdr-sub (egaf-style-get st :border-subtle))
                 (fg-sec (egaf-style-get st :text-secondary)))
            (egaf-vstack
             :width 'fill :gap 8.0
             (when (and (stringp thumb) (file-readable-p thumb))
               (egaf-box :width 'fill :height 148.0 :radius 6.0 :overflow 'hidden
                         :bg surf2 :border (list 1.0 bdr-sub)
                 (egaf-image thumb :width 276.0 :height 148.0 :radius 5.0)))
             (when (and (stringp snip) (not (string-empty-p snip)))
               (egaf-box :width 'fill :padding 8.0 :radius 6.0 :bg surf2
                 (egaf-text snip :size 11.5 :color fg-sec :max-lines 8 :ellipsis t)))))))

(provide 'evoke-preview)
;;; evoke-preview.el ends here
