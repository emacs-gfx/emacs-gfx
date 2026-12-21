;;; evoke-sources.el --- 11 built-in Emacs ecosystem sources & workspace profiles -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Built-in Evoke sources wrapping live Emacs ecosystem primitives:
;;  1. `buffers'       (`b ') — live Emacs buffers
;;  2. `project-files' (`f ') — `project.el' files
;;  3. `recentf'       (`r ') — `recentf-list'
;;  4. `bookmarks'     (`m ') — `bookmark-alist'
;;  5. `org'           (`o ') — Org headings across current/open/agenda Org files
;;  6. `kill-ring'     (`y ') — `kill-ring' entries + macOS clipboard image detection
;;  7. `ripgrep'       (`/ ') — non-blocking async `rg --vimgrep' project search
;;  8. `lines'         (`l ') — current buffer live Swiper-style line search
;;  9. `git'           (`g ') — Git working-tree changes & local branches
;; 10. `symbols'       (`s ') — Emacs functions, variables & faces (30 s cached)
;; 11. `commands'      (`> ') — interactive `M-x' commands (30 s cached)
;; Plus declarative built-in profiles (`default', `ripgrep', `lines',
;; `kill-ring', `org', `git').

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'bookmark)
(require 'project)
(require 'recentf)
(require 'egaf)
(require 'evoke-core)

;;;; Shared Project / Git Root Helpers

(defun evoke--project-root ()
  "Return active project root directory, or nil when outside a project."
  (when-let* ((pr (ignore-errors (project-current nil))))
    (expand-file-name (project-root pr))))

(defun evoke--git-root ()
  "Return enclosing Git repository root directory, or nil."
  (when-let* ((root (locate-dominating-file default-directory ".git")))
    (expand-file-name root)))

;;;; 1. Buffers Source (`b ')

(defun evoke--collect-buffers ()
  "Collect user-visible live Emacs buffers as `evoke-item' structs."
  (let (out)
    (dolist (buf (buffer-list))
      (let ((name (buffer-name buf)))
        (unless (or (null name) (string-prefix-p " " name))
          (with-current-buffer buf
            (let* ((file (buffer-file-name buf))
                   (mod (and file (buffer-modified-p buf)))
                   (mode-str (string-remove-suffix "-mode" (symbol-name major-mode)))
                   (sub (if file
                            (abbreviate-file-name file)
                          (abbreviate-file-name (or default-directory "")))))
              (push (evoke-item-create
                     :id (format "buf:%s" name)
                     :title name
                     :subtitle sub
                     :category 'buffer
                     :source 'buffers
                     :value buf
                     :icon 'layers
                     :badge mode-str
                     :badge-color (when mod :warning))
                    out))))))
    (nreverse out)))

(evoke-define-source buffers
  :title "Buffers"
  :category 'buffer
  :narrow-key ?b
  :icon 'layers
  :priority 10
  :default-limit 8
  :items #'evoke--collect-buffers)

;;;; 2. Project Files Source (`f ')

(defun evoke--collect-project-files ()
  "Collect files inside the current `project.el' project."
  (when-let* ((pr (ignore-errors (project-current nil)))
              (root (expand-file-name (project-root pr))))
    (let ((files (ignore-errors (project-files pr)))
          (out nil))
      (dolist (f files)
        (let* ((rel (file-relative-name f root))
               (base (file-name-nondirectory f))
               (dir (file-name-directory rel))
               (ext (file-name-extension base)))
          (push (evoke-item-create
                 :id (format "pfile:%s" f)
                 :title rel
                 :subtitle (or dir (abbreviate-file-name root))
                 :category 'project-file
                 :source 'project-files
                 :value f
                 :match-text (concat base " " rel)
                 :icon 'code
                 :badge (if (and ext (not (string-empty-p ext)))
                            (upcase ext)
                          "File"))
                out)))
      (nreverse out))))

(evoke-define-source project-files
  :title "Files"
  :category 'project-file
  :narrow-key ?f
  :icon 'code
  :priority 15
  :default-limit 8
  :enabled-p #'evoke--project-root
  :items #'evoke--collect-project-files)

;;;; 3. Recent Files Source (`r ')

(defun evoke--collect-recentf ()
  "Collect `recentf-list' entries as `evoke-item' structs."
  (let (out)
    (dolist (path (bound-and-true-p recentf-list))
      (when (stringp path)
        (let* ((abbr (abbreviate-file-name path))
               (base (file-name-nondirectory (directory-file-name path)))
               (dir (file-name-directory abbr))
               (ext (file-name-extension base)))
          (push (evoke-item-create
                 :id (format "file:%s" path)
                 :title (if (string-empty-p base) abbr base)
                 :subtitle (or dir abbr)
                 :category 'file
                 :source 'recentf
                 :value path
                 :match-text (concat base " " abbr)
                 :icon (if (string-suffix-p "/" path) 'folder 'code)
                 :badge (if (and ext (not (string-empty-p ext)))
                            (upcase ext)
                          "File"))
                out))))
    (nreverse out)))

(evoke-define-source recentf
  :title "Recent"
  :category 'file
  :narrow-key ?r
  :icon 'clock
  :priority 20
  :default-limit 6
  :items #'evoke--collect-recentf)

;;;; 4. Bookmarks Source (`m ')

(defun evoke--collect-bookmarks ()
  "Collect Emacs `bookmark-alist' entries as `evoke-item' structs."
  (ignore-errors (bookmark-maybe-load-default-file))
  (let (out)
    (dolist (rec (bound-and-true-p bookmark-alist))
      (when (and (consp rec) (stringp (car rec)))
        (let* ((name (car rec))
               (file (cdr (assq 'filename (cdr rec))))
               (loc (or (and (stringp file) (abbreviate-file-name file))
                        (cdr (assq 'location (cdr rec)))
                        "")))
          (push (evoke-item-create
                 :id (format "bmk:%s" name)
                 :title name
                 :subtitle loc
                 :category 'bookmark
                 :source 'bookmarks
                 :value rec
                 :icon 'star
                 :badge "Bookmark")
                out))))
    (nreverse out)))

(evoke-define-source bookmarks
  :title "Bookmarks"
  :category 'bookmark
  :narrow-key ?m
  :icon 'star
  :priority 30
  :default-limit 6
  :items #'evoke--collect-bookmarks)

;;;; 5. Org Headings Source (`o ')

(defconst evoke--org-heading-re
  "^\\(\\*+\\)[ \t]+\\(?:\\(TODO\\|NEXT\\|WAIT\\|HOLD\\|DONE\\|CANCELLED\\)[ \t]+\\)?\\(.*?\\)\\(?:[ \t]+:\\([[:alnum:]_@#%:]+\\):\\)?[ \t]*$"
  "Fast regexp matching Org heading lines with optional TODO and tags.")

(defun evoke--scan-org-text (text file buf out-acc limit)
  "Scan Org TEXT from FILE/BUF and prepend heading items to OUT-ACC up to LIMIT."
  (let ((ln 0)
        (stack nil)
        (count (length out-acc))
        (label (cond (buf (buffer-name buf))
                     (file (file-name-nondirectory file))
                     (t "Org"))))
    (dolist (line (split-string text "\n"))
      (setq ln (1+ ln))
      (when (and (< count limit) (string-match evoke--org-heading-re line))
        (let* ((lvl (length (match-string 1 line)))
               (todo (match-string 2 line))
               (raw-ttl (string-trim (or (match-string 3 line) "")))
               (tag-str (match-string 4 line))
               (tags (and tag-str (split-string tag-str ":" t))))
          (while (and stack (>= (caar stack) lvl))
            (pop stack))
          (let* ((parents (mapcar #'cdr (reverse stack)))
                 (crumb (if parents
                            (format "%s › %s" label (string-join parents " › "))
                          label)))
            (push (cons lvl raw-ttl) stack)
            (push (evoke-item-create
                   :id (format "org:%s:%d" (or file label) ln)
                   :title raw-ttl
                   :subtitle crumb
                   :category 'org-heading
                   :source 'org
                   :value raw-ttl
                   :match-text (concat raw-ttl " " crumb " " (or tag-str ""))
                   :icon 'list
                   :badge (or todo (format "H%d" lvl))
                   :badge-color (when todo :warning)
                   :meta (list :buffer buf :file file :line ln
                               :level lvl :todo todo :tags tags))
                  out-acc)
            (setq count (1+ count))))))
    out-acc))

(defun evoke--collect-org ()
  "Collect Org headings from live Org buffers and readable `org-agenda-files'."
  (let ((acc nil)
        (seen-files (make-hash-table :test #'equal))
        (limit 800))
    (dolist (buf (buffer-list))
      (when (< (length acc) limit)
        (with-current-buffer buf
          (when (derived-mode-p 'org-mode)
            (let ((f (buffer-file-name buf)))
              (when f (puthash (expand-file-name f) t seen-files))
              (setq acc (evoke--scan-org-text
                         (buffer-substring-no-properties (point-min) (point-max))
                         f buf acc limit)))))))
    (when (and (boundp 'org-agenda-files) (listp (symbol-value 'org-agenda-files)))
      (dolist (af (symbol-value 'org-agenda-files))
        (when (and (< (length acc) limit)
                   (stringp af) (file-regular-p af) (file-readable-p af))
          (let ((ef (expand-file-name af)))
            (unless (gethash ef seen-files)
              (puthash ef t seen-files)
              (let ((txt (with-temp-buffer
                           (ignore-errors (insert-file-contents ef nil 0 262144))
                           (buffer-string))))
                (setq acc (evoke--scan-org-text txt ef nil acc limit))))))))
    (nreverse acc)))

(evoke-define-source org
  :title "Org"
  :category 'org-heading
  :narrow-key ?o
  :icon 'list
  :priority 35
  :default-limit 6
  :items #'evoke--collect-org)

;;;; 6. Kill-Ring & Clipboard Image Source (`y ')

(defun evoke--clipboard-image-item ()
  "Return an `evoke-item' for a macOS clipboard PNG image when present."
  (when (and (not noninteractive)
             (eq system-type 'darwin)
             (executable-find "pngpaste"))
    (let ((tmp (expand-file-name "evoke-clipboard-preview.png" temporary-file-directory)))
      (when (eql 0 (ignore-errors (call-process "pngpaste" nil nil nil tmp)))
        (when (and (file-exists-p tmp) (> (file-attribute-size (file-attributes tmp)) 0))
          (evoke-item-create
           :id "kill:clipboard-image"
           :title "Clipboard Image (PNG)"
           :subtitle (abbreviate-file-name tmp)
           :category 'kill-ring
           :source 'kill-ring
           :value tmp
           :icon 'sparkles
           :badge "Image"
           :badge-color :accent
           :meta (list :image tmp)))))))

(defun evoke--collect-kill-ring ()
  "Collect deduplicated `kill-ring' text entries and clipboard images."
  (let ((seen (make-hash-table :test #'equal))
        (out nil)
        (idx 0))
    (when-let* ((img-it (evoke--clipboard-image-item)))
      (push img-it out))
    (dolist (entry kill-ring)
      (when (and (< idx 80) (stringp entry))
        (let* ((plain (substring-no-properties entry))
               (trimmed (string-trim plain)))
          (unless (or (string-empty-p trimmed) (gethash plain seen))
            (puthash plain t seen)
            (setq idx (1+ idx))
            (let* ((lines (split-string trimmed "\n"))
                   (first-ln (string-trim (car lines)))
                   (nlines (length lines)))
              (push (evoke-item-create
                     :id (format "kill:%d:%d" idx (sxhash-equal plain))
                     :title (if (> (length first-ln) 72)
                                (concat (substring first-ln 0 71) "…")
                              first-ln)
                     :subtitle (if (> nlines 1)
                                   (format "%d lines · %d chars" nlines (length plain))
                                 (format "%d chars" (length plain)))
                     :category 'kill-ring
                     :source 'kill-ring
                     :value plain
                     :match-text (if (> (length plain) 240)
                                     (substring plain 0 240)
                                   plain)
                     :icon 'sparkles
                     :badge (if (> nlines 1) (format "%dL" nlines) "Clip"))
                    out))))))
    (nreverse out)))

(evoke-define-source kill-ring
  :title "Kill-Ring"
  :category 'kill-ring
  :narrow-key ?y
  :icon 'sparkles
  :priority 40
  :default-limit 5
  :items #'evoke--collect-kill-ring)

;;;; 7. Async Ripgrep Full-Text Search Source (`/ ')

(defun evoke--parse-rg-output (output root)
  "Parse `rg --vimgrep' OUTPUT relative to ROOT into `evoke-item' structs."
  (let ((out nil)
        (count 0))
    (dolist (line (split-string (or output "") "\n" t))
      (when (and (< count 250)
                 (string-match "\\`\\([^:]+\\):\\([0-9]+\\):\\([0-9]+\\):\\(.*\\)\\'" line))
        (let* ((rel (match-string 1 line))
               (ln (string-to-number (match-string 2 line)))
               (col (string-to-number (match-string 3 line)))
               (txt (string-trim (match-string 4 line)))
               (abs (expand-file-name rel root)))
          (setq count (1+ count))
          (push (evoke-item-create
                 :id (format "rg:%s:%d:%d" rel ln col)
                 :title (if (string-empty-p txt) rel txt)
                 :subtitle (format "%s:%d" rel ln)
                 :category 'grep-line
                 :source 'ripgrep
                 :value abs
                 :match-text (concat txt " " rel)
                 :icon 'search
                 :badge (format "L%d" ln)
                 :meta (list :file abs :rel rel :root root
                             :line ln :col col :text txt))
                out))))
    (nreverse out)))

(defun evoke--async-ripgrep (query emit done)
  "Run non-blocking `rg --vimgrep' for QUERY and stream hits to EMIT/DONE."
  (let* ((rg (executable-find "rg"))
         (root (or (evoke--project-root) default-directory)))
    (if (or (null rg) (string-empty-p query))
        (progn (funcall done) nil)
      (egaf-process-run
       (list rg "--no-config" "--vimgrep" "--smart-case" "--no-heading"
             "--color=never" "--max-count=40" "--" query ".")
       :directory root
       :name "evoke-rg"
       :timeout 8.0
       :callback (lambda (res)
                   (let* ((out (and (listp res) (plist-get res :output)))
                          (items (evoke--parse-rg-output out root)))
                     (when items (funcall emit items)))
                   (funcall done))))))

(evoke-define-source ripgrep
  :title "Search"
  :category 'grep-line
  :narrow-key ?/
  :icon 'search
  :priority 45
  :default-limit 8
  :min-query 2
  :debounce 0.10
  :match-mode 'passthrough
  :enabled-p (lambda () (not (null (executable-find "rg"))))
  :async #'evoke--async-ripgrep)

;;;; 8. Current Buffer Lines Source (`l ' — GPU Swiper)

(defun evoke--collect-lines ()
  "Collect non-empty lines of the caller buffer as `grep-line' items."
  (let* ((buf (current-buffer))
         (file (buffer-file-name buf))
         (bname (buffer-name buf))
         (txt (buffer-substring-no-properties (point-min) (point-max)))
         (ln 0)
         (out nil))
    (dolist (raw (split-string txt "\n"))
      (setq ln (1+ ln))
      (let ((trimmed (string-trim raw)))
        (unless (string-empty-p trimmed)
          (push (evoke-item-create
                 :id (format "line:%s:%d" bname ln)
                 :title (if (> (length trimmed) 84)
                            (concat (substring trimmed 0 83) "…")
                          trimmed)
                 :subtitle (format "%s:%d" bname ln)
                 :category 'grep-line
                 :source 'lines
                 :value ln
                 :match-text trimmed
                 :icon 'search
                 :badge (format "L%d" ln)
                 :meta (list :buffer buf :file file :line ln :col 1 :text raw))
                out))))
    (nreverse out)))

(evoke-define-source lines
  :title "Lines"
  :category 'grep-line
  :narrow-key ?l
  :icon 'search
  :priority 12
  :default-limit 8
  :items #'evoke--collect-lines)

;;;; 9. Git Changes & Branches Source (`g ')

(defun evoke--collect-git ()
  "Collect Git working-tree changes and local branches for the current repo."
  (when-let* ((root (evoke--git-root)))
    (let ((default-directory root)
          (process-environment (cons "GIT_OPTIONAL_LOCKS=0" process-environment))
          (out nil))
      ;; Uncommitted changes
      (let ((st-out (with-temp-buffer
                      (ignore-errors
                        (call-process "git" nil t nil
                                      "--no-pager" "-c" "color.ui=false"
                                      "status" "--porcelain"))
                      (buffer-string))))
        (dolist (line (split-string st-out "\n" t))
          (when (>= (length line) 4)
            (let* ((code (string-trim (substring line 0 2)))
                   (rel (string-trim (substring line 3)))
                   (staged-p (not (eq (aref line 0) ?\s))))
              (push (evoke-item-create
                     :id (format "git-file:%s" rel)
                     :title rel
                     :subtitle (abbreviate-file-name root)
                     :category 'git-change
                     :source 'git
                     :value (expand-file-name rel root)
                     :icon 'sliders
                     :badge (if (string-empty-p code) "MOD" code)
                     :badge-color (if staged-p :success :warning)
                     :meta (list :kind 'file :root root :rel rel :status code))
                    out)))))
      ;; Local branches
      (let ((br-out (with-temp-buffer
                      (ignore-errors
                        (call-process "git" nil t nil
                                      "--no-pager" "-c" "color.ui=false"
                                      "branch"
                                      "--format=%(HEAD)|%(refname:short)|%(subject)"))
                      (buffer-string))))
        (dolist (line (split-string br-out "\n" t))
          (let* ((parts (split-string line "|"))
                 (head (nth 0 parts))
                 (br (nth 1 parts))
                 (subj (or (nth 2 parts) ""))
                 (cur-p (equal head "*")))
            (when (and br (not (string-empty-p br)))
              (push (evoke-item-create
                     :id (format "git-br:%s" br)
                     :title br
                     :subtitle subj
                     :category 'git-change
                     :source 'git
                     :value br
                     :icon 'sliders
                     :badge (if cur-p "HEAD" "Branch")
                     :badge-color (when cur-p :accent)
                     :meta (list :kind 'branch :root root :branch br
                                 :status (if cur-p "Current" "Branch")))
                    out)))))
      (nreverse out))))

(evoke-define-source git
  :title "Git"
  :category 'git-change
  :narrow-key ?g
  :icon 'sliders
  :priority 50
  :default-limit 8
  :enabled-p #'evoke--git-root
  :items #'evoke--collect-git)

;;;; 10. Emacs Symbols Source (`s ')

(defvar evoke--symbols-cache nil
  "Cached `(TIMESTAMP . ITEMS)' list for `evoke--collect-symbols'.")

(defconst evoke--cache-ttl 30.0
  "Seconds to reuse cached `obarray' symbol/command inventories.")

(defun evoke--collect-symbols ()
  "Collect Emacs functions, variables, and faces as `evoke-item' structs."
  (let ((now (float-time)))
    (if (and evoke--symbols-cache
             (< (- now (car evoke--symbols-cache)) evoke--cache-ttl))
        (cdr evoke--symbols-cache)
      (let (out)
        (mapatoms
         (lambda (sym)
           (let ((is-f (fboundp sym))
                 (is-v (boundp sym))
                 (is-c (facep sym)))
             (when (and (or is-f is-v is-c)
                        (not (get sym 'byte-obsolete-info))
                        (not (get sym 'byte-obsolete-variable)))
               (let ((name (symbol-name sym)))
                 (unless (string-match-p "--" name)
                   (push (evoke-item-create
                          :id (format "sym:%s" name)
                          :title name
                          :subtitle ""
                          :category 'symbol
                          :source 'symbols
                          :value sym
                          :match-text name
                          :icon 'info
                          :badge (cond ((commandp sym) "Cmd")
                                       (is-f "Fn")
                                       (is-v "Var")
                                       (t "Face")))
                         out)))))))
        (let ((sorted (sort out (lambda (a b)
                                  (string< (evoke-item-title a)
                                           (evoke-item-title b))))))
          (setq evoke--symbols-cache (cons now sorted))
          sorted)))))

(evoke-define-source symbols
  :title "Symbols"
  :category 'symbol
  :narrow-key ?s
  :icon 'info
  :priority 60
  :default-limit 6
  :items #'evoke--collect-symbols)

;;;; 11. Interactive Commands Source (`> ')

(defconst evoke--ignored-key-events
  '(menu-bar tool-bar tab-bar remap open help-echo
             mouse-1 mouse-2 mouse-3 down-mouse-1 down-mouse-2 down-mouse-3
             drag-mouse-1 double-mouse-1 triple-mouse-1
             wheel-up wheel-down mouse-movement)
  "Non-keyboard event symbols skipped when building compact keybinding badges.")

(defun evoke--build-command-key-table ()
  "Build O(bindings) hash table mapping command symbols to primary key strings."
  (let ((tbl (make-hash-table :test #'eq)))
    (cl-labels
        ((walk (km prefix depth)
           (when (and (keymapp km) (<= depth 2))
             (map-keymap
              (lambda (ev def)
                (when (and (or (integerp ev) (symbolp ev))
                           (not (memq ev evoke--ignored-key-events))
                           (not (and (symbolp ev)
                                     (string-match-p
                                      "\\`\\(?:C-\\|M-\\|S-\\)?\\(?:mouse\\|wheel\\|drag\\|double\\|triple\\|ns-\\)"
                                      (symbol-name ev)))))
                  (let ((seq (vconcat prefix (vector ev))))
                    (cond
                     ((and (symbolp def) (commandp def))
                      (unless (gethash def tbl)
                        (puthash def (key-description seq) tbl)))
                     ((keymapp def)
                      (walk def seq (1+ depth)))))))
              km))))
      (dolist (km (current-active-maps))
        (walk km [] 0)))
    tbl))

(defvar evoke--commands-cache nil
  "Cached `(TIMESTAMP . ITEMS)' list for `evoke--collect-commands'.")

(defun evoke--collect-commands ()
  "Collect interactive Emacs commands (`M-x') as `evoke-item' structs."
  (let ((now (float-time)))
    (if (and evoke--commands-cache
             (< (- now (car evoke--commands-cache)) evoke--cache-ttl))
        (cdr evoke--commands-cache)
      (let ((key-tbl (evoke--build-command-key-table))
            (out nil))
        (mapatoms
         (lambda (sym)
           (when (and (commandp sym) (not (get sym 'byte-obsolete-info)))
             (let* ((name (symbol-name sym))
                    (kstr (gethash sym key-tbl)))
               (push (evoke-item-create
                      :id (format "cmd:%s" name)
                      :title name
                      :subtitle ""
                      :category 'command
                      :source 'commands
                      :value sym
                      :match-text name
                      :icon 'terminal
                      :badge (or kstr "Cmd")
                      :badge-color (when kstr :accent))
                     out)))))
        (let ((sorted (sort out (lambda (a b)
                                  (string< (evoke-item-title a)
                                           (evoke-item-title b))))))
          (setq evoke--commands-cache (cons now sorted))
          sorted)))))

(evoke-define-source commands
  :title "Commands"
  :category 'command
  :narrow-key ?>
  :icon 'terminal
  :priority 48
  :default-limit 6
  :items #'evoke--collect-commands)

;;;; Built-in Declarative Workspace Profiles

(evoke-define-profile default
  :title "Evoke"
  :sources nil ; falls back to `evoke-default-sources'
  :initial-scope 'all
  :layout 'rich)

(evoke-define-profile ripgrep
  :title "Search Project"
  :sources '(ripgrep)
  :initial-scope 'ripgrep
  :layout 'rich
  :placeholder "Ripgrep project (type # to refine in Emacs)…")

(evoke-define-profile lines
  :title "Buffer Lines"
  :sources '(lines)
  :initial-scope 'lines
  :layout 'rich
  :placeholder "Search lines in current buffer…")

(evoke-define-profile kill-ring
  :title "Kill-Ring & Clipboard"
  :sources '(kill-ring)
  :initial-scope 'kill-ring
  :layout 'rich
  :placeholder "Filter kill-ring & clipboard history…")

(evoke-define-profile org
  :title "Org Outline"
  :sources '(org)
  :initial-scope 'org
  :layout 'rich
  :placeholder "Search Org headings, TODOs & tags…")

(evoke-define-profile git
  :title "Git Changes & Branches"
  :sources '(git)
  :initial-scope 'git
  :layout 'rich
  :placeholder "Filter modified files or branches…")

(evoke-define-profile symbols
  :title "Emacs Symbols"
  :sources '(symbols)
  :initial-scope 'symbols
  :layout 'rich
  :placeholder "Search Emacs functions, variables & faces…")

(provide 'evoke-sources)
;;; evoke-sources.el ends here
