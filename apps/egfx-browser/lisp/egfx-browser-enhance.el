;;; egfx-browser-enhance.el --- UserScripts, UserStyles, adaptive dark mode & Reader Mode -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Page enhancement layer for `egfx-browser':
;;   - Native `document-start' / `document-end' UserScripts and UserStyles
;;     configured via Emacs customization or discovered from
;;     `egfx-browser-userscripts-directory' (`*.user.js', `*.user.css')
;;   - Adaptive dark mode synchronized with Emacs theme polarity (`auto',
;;     `always', `never') plus per-origin SQLite overrides and smart stylesheet
;;     fallback for light-only pages
;;   - One-key Reader Mode (`R') rendering a distraction-free, theme-matched
;;     in-page reader overlay or exporting directly into an Emacs buffer

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'subr-x)
(require 'egfx-browser-backend)
(require 'egfx-browser-store)
(require 'egfx-browser-popup)

(defvar egfx-browser--canvas)
(defvar egfx-browser--url)
(defvar egfx-browser--title)
(defvar egfx-browser--private)
(defvar egfx-browser--profile-dir)
(defvar egfx-browser--find-query)
(defvar egfx-browser--find-case-sensitive)

(declare-function egfx-browser--ensure-buffer "egfx-browser-app" ())
(declare-function egfx-browser--all-buffers "egfx-browser-app" ())
(declare-function egfx-browser--origin-of "egfx-browser-app" (url-or-origin))
(declare-function egfx-browser--refresh-chrome "egfx-browser-app" ())
(declare-function egfx-browser--refresh-all-chrome "egfx-browser-app" ())
(declare-function egfx-browser--safe-css-color "egfx-browser-app" (color fallback))
(declare-function egfx-browser-eval-js "egfx-browser-app" (script &optional callback))
(declare-function egfx-browser-open "egfx-browser-app" (&optional url-or-query other-window))

;; ---------------------------------------------------------------------------
;; Customization Variables
;; ---------------------------------------------------------------------------

(defcustom egfx-browser-userscripts nil
  "List of UserScript entries injected into matching web pages.
Each entry is a plist with keys:
  :name    Display identifier string
  :match   URL wildcard/regexp string or list of patterns (default \"*\")
  :exclude Optional URL pattern string or list of patterns to skip
  :run-at  `document-start' or `document-end' (default `document-end')
  :code    Inline JavaScript source string
  :file    Optional path to a `.js' file (used when :code is nil)
  :enabled Non-nil to activate (default t when omitted)"
  :type '(repeat plist)
  :group 'egfx-browser)

(defcustom egfx-browser-userstyles nil
  "List of UserStyle entries injected at `document-start' into matching pages.
Each entry is a plist with keys:
  :name    Display identifier string
  :match   URL wildcard/regexp string or list of patterns (default \"*\")
  :exclude Optional URL pattern string or list of patterns to skip
  :css     Inline CSS string
  :file    Optional path to a `.css' file (used when :css is nil)
  :enabled Non-nil to activate (default t when omitted)"
  :type '(repeat plist)
  :group 'egfx-browser)

(defcustom egfx-browser-userscripts-directory
  (expand-file-name "egfx-browser/userscripts" user-emacs-directory)
  "Directory scanned automatically for `*.user.js' and `*.user.css' files."
  :type 'directory
  :group 'egfx-browser)

(defcustom egfx-browser-color-scheme 'auto
  "Color scheme policy for web pages rendered in `egfx-browser'.
`auto' follows the current Emacs frame theme polarity, `dark' prefers dark
pages, and `light' prefers light pages.  Per-site overrides set via
`egfx-browser-color-scheme-toggle' take precedence over this setting."
  :type '(choice (const :tag "Follow Emacs theme" auto)
                 (const :tag "Always dark" dark)
                 (const :tag "Always light" light))
  :group 'egfx-browser)

(defcustom egfx-browser-dark-reader 'auto
  "Dark Reader behavior when a page's effective color scheme is `dark'.
- `auto': Native-first strategy.  Sites with native `prefers-color-scheme:
  dark' themes render untouched; light-only sites automatically use the bundled
  MIT Dark Reader dynamic CSS engine.
- `force': Always apply Dark Reader even on native dark pages.
- nil: Off.  Send `prefers-color-scheme: dark' only and never alter page CSS."
  :type '(choice (const :tag "Native dark first + Dark Reader (recommended)" auto)
                 (const :tag "Force Dark Reader on all dark pages" force)
                 (const :tag "Off (native prefers-color-scheme only)" nil))
  :group 'egfx-browser)

(defcustom egfx-browser-dark-reader-options '(:brightness 100 :contrast 100 :sepia 0)
  "Theme tuning plist for the bundled Dark Reader engine.
Supported keys: `:brightness' (50–150), `:contrast' (50–150), and
`:sepia' (0–100)."
  :type '(plist :key-type symbol :value-type integer)
  :group 'egfx-browser)

;; ---------------------------------------------------------------------------
;; Built-in Custom Web Typography / Font Plugin
;; ---------------------------------------------------------------------------

(defcustom egfx-browser-font-override 'manual
  "Custom CJK/Latin web font override policy for `egfx-browser'.
- `manual': Toggle on per site with `egfx-browser-font-toggle' (`a'); choice is
  persisted per origin in `browser.sqlite'.
- `always': Apply custom fonts on all websites by default (sites can still opt
  out individually via `a').
- `never': Disable custom font overrides globally."
  :type '(choice (const :tag "Per-site toggle (manual)" manual)
                 (const :tag "All websites by default (always)" always)
                 (const :tag "Disabled (never)" never))
  :group 'egfx-browser)

(defcustom egfx-browser-font-latin nil
  "Primary Latin font family for custom web body typography.
When nil, falls back to neutral system fonts."
  :type '(choice (const :tag "System default" nil)
                 (string :tag "Font family"))
  :group 'egfx-browser)

(defcustom egfx-browser-font-cjk nil
  "Primary CJK font family for custom web body typography.
When nil, falls back to neutral system fonts."
  :type '(choice (const :tag "System default" nil)
                 (string :tag "Font family"))
  :group 'egfx-browser)

(defcustom egfx-browser-font-mono-latin nil
  "Primary Latin monospace font family for web `<pre>' and `<code>' blocks.
When nil, falls back to neutral system monospace fonts."
  :type '(choice (const :tag "System default" nil)
                 (string :tag "Font family"))
  :group 'egfx-browser)

(defcustom egfx-browser-font-mono-cjk nil
  "Primary CJK monospace font family for web `<pre>' and `<code>' blocks.
When nil, falls back to neutral system monospace fonts."
  :type '(choice (const :tag "System default" nil)
                 (string :tag "Font family"))
  :group 'egfx-browser)

(defcustom egfx-browser-font-scale nil
  "Optional root font-size scale multiplier (e.g. 1.05), or nil for unchanged."
  :type '(choice (const :tag "Site default" nil)
                 (number :tag "Scale multiplier"))
  :group 'egfx-browser)

(defcustom egfx-browser-font-line-height nil
  "Optional body paragraph line-height (e.g. 1.65), or nil for site default."
  :type '(choice (const :tag "Site default" nil)
                 (number :tag "Line height"))
  :group 'egfx-browser)

(defcustom egfx-browser-font-presets
  '(("pragmata-wenkai"
     :desc "PragmataPro + 霞鹜文楷 (LXGW WenKai)"
     :latin "PragmataPro" :cjk "LXGW WenKai"
     :mono-latin "PragmataPro" :mono-cjk "LXGW WenKai Mono")
    ("emacs-frame"
     :desc "Follow current Emacs frame Latin + CJK fonts"
     :dynamic emacs-frame)
    ("inter-pingfang"
     :desc "Inter + PingFang SC / JetBrains Mono"
     :latin "Inter, -apple-system" :cjk "PingFang SC, Noto Sans CJK SC"
     :mono-latin "JetBrains Mono" :mono-cjk "LXGW WenKai Mono")
    ("georgia-songti"
     :desc "Editorial Serif: Georgia + Songti SC"
     :latin "Georgia, Charter" :cjk "Songti SC, Noto Serif CJK SC"
     :mono-latin "PragmataPro" :mono-cjk "LXGW WenKai Mono")
    ("jetbrains-wenkai"
     :desc "JetBrains Mono + 霞鹜文楷 (LXGW WenKai)"
     :latin "JetBrains Mono" :cjk "LXGW WenKai"
     :mono-latin "JetBrains Mono" :mono-cjk "LXGW WenKai Mono"))
  "Alist of named typography presets for `egfx-browser-font-set'."
  :type '(alist :key-type string :value-type plist)
  :group 'egfx-browser)

;; ---------------------------------------------------------------------------
;; Buffer-local Enhancement State
;; ---------------------------------------------------------------------------

(defvar-local egfx-browser--dark-mode-override nil
  "Buffer-local dark mode override (`dark', `light', or nil) for private tabs.")

(defvar-local egfx-browser--font-override-local nil
  "Buffer-local font override (`on', `off', or nil) for private tabs.")

(defvar-local egfx-browser--reader-active nil
  "Non-nil while the in-place Reader Mode overlay is active in this buffer.")

(defvar-local egfx-browser--last-enhance-sig nil
  "Last enhancement bundle signature pushed to this WebView.")

(defvar egfx-browser--user-assets-cache nil
  "Cached plist of discovered UserScripts, UserStyles, and compiled JS bundles.")

(defvar egfx-browser--darkreader-source-cache nil
  "Lazily loaded cached source of bundled MIT `assets/darkreader.js'.")

;; ---------------------------------------------------------------------------
;; URL Pattern Matching (Elisp + Compiled JS)
;; ---------------------------------------------------------------------------

(defun egfx-browser--pattern-list (pat)
  "Normalize PAT (string, list of strings, or nil) into a list of strings."
  (cond
   ((null pat) nil)
   ((stringp pat) (list pat))
   ((listp pat) (cl-remove-if-not #'stringp pat))
   (t nil)))

(defun egfx-browser--glob-to-js-regex (pattern)
  "Convert URL wildcard or `re:' PATTERN into a JS RegExp pattern string."
  (let ((s (string-trim (or pattern "*"))))
    (cond
     ((or (string-empty-p s) (string= s "*") (string= s "<all_urls>"))
      ".*")
     ((string-prefix-p "re:" s)
      (substring s 3))
     (t
      (let ((out "^"))
        (dotimes (i (length s))
          (let ((ch (aref s i)))
            (cond
             ((= ch ?*) (setq out (concat out ".*")))
             ((memq ch '(?. ?+ ?? ?^ ?$ ?\( ?\) ?\[ ?\] ?\{ ?\} ?| ?\\ ?/))
              (setq out (concat out "\\" (char-to-string ch))))
             (t (setq out (concat out (char-to-string ch)))))))
        (concat out "$"))))))

(defun egfx-browser--url-pattern-match-p (url pattern)
  "Return non-nil when URL matches wildcard or `re:' PATTERN."
  (let ((u (or url ""))
        (s (string-trim (or pattern "*"))))
    (cond
     ((or (string-empty-p s) (string= s "*") (string= s "<all_urls>")) t)
     ((string-prefix-p "re:" s)
      (and (string-match-p (substring s 3) u) t))
     (t
      (let ((re (concat "\\`"
                        (mapconcat #'regexp-quote (split-string s "\\*") ".*")
                        "\\'")))
        (and (string-match-p re u) t))))))

(defun egfx-browser--entry-matches-url-p (entry url)
  "Return non-nil when UserScript/UserStyle ENTRY matches URL."
  (let ((matches (or (egfx-browser--pattern-list (plist-get entry :match)) '("*")))
        (excludes (egfx-browser--pattern-list (plist-get entry :exclude))))
    (and (cl-some (lambda (p) (egfx-browser--url-pattern-match-p url p)) matches)
         (not (cl-some (lambda (p) (egfx-browser--url-pattern-match-p url p)) excludes)))))

(defun egfx-browser--entry-enabled-p (entry)
  "Return non-nil when UserScript/UserStyle ENTRY is enabled."
  (if (plist-member entry :enabled)
      (and (plist-get entry :enabled) t)
    t))

;; ---------------------------------------------------------------------------
;; Disk Discovery (`*.user.js' & `*.user.css') + Bundle Compilation
;; ---------------------------------------------------------------------------

(defun egfx-browser--parse-user-file (file kind)
  "Parse metadata headers and body of user FILE (KIND is `script' or `style')."
  (when (file-readable-p file)
    (with-temp-buffer
      (insert-file-contents file)
      (let* ((content (buffer-string))
             (name (file-name-base file))
             (matches nil)
             (excludes nil)
             (run-at (if (eq kind 'style) 'document-start 'document-end)))
        (goto-char (point-min))
        (let ((limit (min (point-max) 4096)))
          (while (re-search-forward
                  "@\\(name\\|match\\|include\\|exclude\\|run-at\\)[ \t]+\\([^\r\n*]+\\)"
                  limit t)
            (let ((k (downcase (match-string 1)))
                  (v (string-trim (match-string 2))))
              (pcase k
                ("name" (unless (string-empty-p v) (setq name v)))
                ((or "match" "include") (push v matches))
                ("exclude" (push v excludes))
                ("run-at"
                 (when (string= (downcase v) "document-start")
                   (setq run-at 'document-start)))))))
        (if (eq kind 'style)
            (list :name name
                  :match (or (nreverse matches) '("*"))
                  :exclude (nreverse excludes)
                  :css content
                  :file file
                  :source 'disk
                  :enabled t)
          (list :name name
                :match (or (nreverse matches) '("*"))
                :exclude (nreverse excludes)
                :run-at run-at
                :code content
                :file file
                :source 'disk
                :enabled t))))))

(defun egfx-browser--user-assets-invalidate ()
  "Invalidate cached disk-scanned UserScripts, UserStyles, and JS bundles."
  (setq egfx-browser--user-assets-cache nil))

(defun egfx-browser--scan-userscripts (dir dir-exists-p)
  "Read configured and disk-discovered UserScripts from DIR when DIR-EXISTS-P."
  (let ((out nil))
    (dolist (e egfx-browser-userscripts)
      (when (listp e)
        (let* ((code (or (plist-get e :code)
                         (let ((f (plist-get e :file)))
                           (when (and (stringp f) (file-readable-p f))
                             (with-temp-buffer
                               (insert-file-contents f)
                               (buffer-string)))))))
          (when (and (stringp code) (not (string-empty-p code)))
            (push (list :name (or (plist-get e :name) "unnamed")
                        :match (or (egfx-browser--pattern-list (plist-get e :match)) '("*"))
                        :exclude (egfx-browser--pattern-list (plist-get e :exclude))
                        :run-at (if (eq (plist-get e :run-at) 'document-start)
                                    'document-start
                                  'document-end)
                        :code code
                        :file (plist-get e :file)
                        :source 'config
                        :enabled (egfx-browser--entry-enabled-p e))
                  out)))))
    (when dir-exists-p
      (dolist (f (sort (directory-files dir t "\\.user\\.js\\'") #'string<))
        (when-let* ((parsed (egfx-browser--parse-user-file f 'script)))
          (push parsed out))))
    (nreverse out)))

(defun egfx-browser--scan-userstyles (dir dir-exists-p)
  "Read configured and disk-discovered UserStyles from DIR when DIR-EXISTS-P."
  (let ((out nil))
    (dolist (e egfx-browser-userstyles)
      (when (listp e)
        (let* ((css (or (plist-get e :css)
                        (let ((f (plist-get e :file)))
                          (when (and (stringp f) (file-readable-p f))
                            (with-temp-buffer
                              (insert-file-contents f)
                              (buffer-string)))))))
          (when (and (stringp css) (not (string-empty-p css)))
            (push (list :name (or (plist-get e :name) "unnamed")
                        :match (or (egfx-browser--pattern-list (plist-get e :match)) '("*"))
                        :exclude (egfx-browser--pattern-list (plist-get e :exclude))
                        :css css
                        :file (plist-get e :file)
                        :source 'config
                        :enabled (egfx-browser--entry-enabled-p e))
                  out)))))
    (when dir-exists-p
      (dolist (f (sort (directory-files dir t "\\.user\\.css\\'") #'string<))
        (when-let* ((parsed (egfx-browser--parse-user-file f 'style)))
          (push parsed out))))
    (nreverse out)))

(defun egfx-browser--user-assets-ensure ()
  "Return the up-to-date cached UserScripts/UserStyles asset plist."
  (let* ((dir (and (stringp egfx-browser-userscripts-directory)
                   (expand-file-name egfx-browser-userscripts-directory)))
         (attrs (and dir (file-attributes dir)))
         (is-dir (and attrs (eq (file-attribute-type attrs) t)))
         (mtime (and is-dir (file-attribute-modification-time attrs))))
    (unless (and egfx-browser--user-assets-cache
                 (equal (plist-get egfx-browser--user-assets-cache :dir) dir)
                 (equal (plist-get egfx-browser--user-assets-cache :mtime) mtime)
                 (equal (plist-get egfx-browser--user-assets-cache :scripts-cfg)
                        egfx-browser-userscripts)
                 (equal (plist-get egfx-browser--user-assets-cache :styles-cfg)
                        egfx-browser-userstyles))
      (setq egfx-browser--user-assets-cache
            (list :dir dir
                  :mtime mtime
                  :scripts-cfg (copy-tree egfx-browser-userscripts)
                  :styles-cfg (copy-tree egfx-browser-userstyles)
                  :scripts (egfx-browser--scan-userscripts dir is-dir)
                  :styles (egfx-browser--scan-userstyles dir is-dir)
                  :bundles nil)))
    egfx-browser--user-assets-cache))

(defun egfx-browser--all-userscripts ()
  "Return combined list of configured and disk-discovered UserScripts."
  (plist-get (egfx-browser--user-assets-ensure) :scripts))

(defun egfx-browser--all-userstyles ()
  "Return combined list of configured and disk-discovered UserStyles."
  (plist-get (egfx-browser--user-assets-ensure) :styles))

(defun egfx-browser--js-match-guard (matches excludes)
  "Return a JS expression testing `location.href' against MATCHES and EXCLUDES."
  (let ((m-arr (vconcat (mapcar #'egfx-browser--glob-to-js-regex (or matches '("*")))))
        (e-arr (vconcat (mapcar #'egfx-browser--glob-to-js-regex excludes))))
    (format "__egfxMatch(%s,%s)"
            (json-encode m-arr)
            (json-encode e-arr))))

(defconst egfx-browser--js-match-helper
  "function __egfxMatch(ms,ex){var u=String(location.href||'');var ok=false;
for(var i=0;i<ms.length;i++){try{if(new RegExp(ms[i]).test(u)){ok=true;break;}}catch(e){}}
if(!ok)return false;
for(var j=0;j<ex.length;j++){try{if(new RegExp(ex[j]).test(u))return false;}catch(e){}}
return true;}\n"
  "Shared JS URL-matching helper prepended to compiled UserScript bundles.")

(defun egfx-browser--darkreader-asset-path ()
  "Return absolute path to bundled `assets/darkreader.js', or nil."
  (when-let* ((root (egfx-browser--package-root))
              (f (expand-file-name "assets/darkreader.js" root)))
    (and (file-readable-p f) f)))

(defun egfx-browser--darkreader-source ()
  "Return lazily cached Dark Reader JS bundle guarded against double load."
  (or egfx-browser--darkreader-source-cache
      (when-let* ((path (egfx-browser--darkreader-asset-path)))
        (let ((raw (with-temp-buffer
                     (insert-file-contents path)
                     (buffer-string))))
          ;; Shadow AMD/CommonJS globals (`define', `module', `exports') so UMD
          ;; always attaches `window.DarkReader' even when injected live after
          ;; page load on RequireJS/AMD sites (e.g. Baidu).
          (setq egfx-browser--darkreader-source-cache
                (concat "if(!window.DarkReader){(function(define,module,exports){\n"
                        raw
                        "\n}).call(window,void 0,void 0,void 0);}\n"))))))

(defun egfx-browser--font-quote-family (family)
  "Quote and sanitize CSS font FAMILY names unless generic."
  (let ((generics '("sans-serif" "serif" "monospace" "ui-monospace"
                    "ui-sans-serif" "ui-serif" "system-ui" "-apple-system"
                    "blinkmacsystemfont" "cursive" "fantasy")))
    (mapconcat
     (lambda (part)
       (let* ((raw (string-trim (replace-regexp-in-string "[;{}\\\\]" "" part)))
              (unq (replace-regexp-in-string "\\`[\"']\\|[\"']\\'" "" raw))
              (low (downcase unq)))
         (cond
          ((string-empty-p unq) "")
          ((member low generics)
           (if (string= low "blinkmacsystemfont") "BlinkMacSystemFont" low))
          (t (format "\"%s\"" (replace-regexp-in-string "\"" "" unq))))))
     (split-string (or family "") "," t)
     ", ")))

(defun egfx-browser--font-expand-aliases (family)
  "Return FAMILY plus common localized aliases (e.g., LXGW WenKai -> 霞鹜文楷)."
  (let ((s (string-trim (or family ""))))
    (cond
     ((string-match-p "\\`LXGW WenKai Mono\\'" s)
      (list s "霞鹜文楷等宽"))
     ((string-match-p "\\`LXGW WenKai\\'" s)
      (list s "霞鹜文楷"))
     ((string-empty-p s) nil)
     (t (list s)))))

(defun egfx-browser--font-join-stack (parts)
  "Build deduplicated CSS font-family stack from PARTS."
  (let ((seen nil)
        (out nil))
    (dolist (raw parts)
      (dolist (tok (split-string (or raw "") "," t))
        (let* ((q (egfx-browser--font-quote-family tok))
               (k (downcase q)))
          (when (and (not (string-empty-p q))
                     (not (member k seen)))
            (push k seen)
            (push q out)))))
    (mapconcat #'identity (nreverse out) ", ")))

(defun egfx-browser--font-body-stack ()
  "Return the active CSS `font-family' stack for custom body text."
  (egfx-browser--font-join-stack
   (append (egfx-browser--font-expand-aliases egfx-browser-font-latin)
           (egfx-browser--font-expand-aliases egfx-browser-font-cjk)
           '("PingFang SC" "Noto Sans CJK SC" "-apple-system" "sans-serif"
             "Apple Color Emoji" "Segoe UI Emoji" "Noto Color Emoji"))))

(defun egfx-browser--font-mono-stack ()
  "Return the active CSS `font-family' stack for custom code/monospace blocks."
  (egfx-browser--font-join-stack
   (append (egfx-browser--font-expand-aliases egfx-browser-font-mono-latin)
           (egfx-browser--font-expand-aliases egfx-browser-font-mono-cjk)
           '("ui-monospace" "monospace"))))

(defun egfx-browser--font-family-name (obj)
  "Extract clean string family name from font-object/spec/symbol/string OBJ."
  (let ((raw (cond
              ((null obj) nil)
              ((eq obj 'unspecified) nil)
              ((stringp obj) obj)
              ((symbolp obj) (symbol-name obj))
              ((and (fboundp 'fontp) (fontp obj))
               (let ((f (and (fboundp 'font-get) (font-get obj :family))))
                 (if (symbolp f) (symbol-name f) (and (stringp f) f))))
              (t nil))))
    (when (and (stringp raw)
               (not (string-empty-p (string-trim raw)))
               (not (string= (downcase (string-trim raw)) "unspecified")))
      (string-trim raw))))

(defun egfx-browser--font-resolve-emacs-frame ()
  "Resolve Latin, CJK (`han'), and fixed-pitch families from the live frame."
  (let* ((f (or (frame-parent (selected-frame)) (selected-frame)))
         (win (frame-selected-window f))
         (lat (or (ignore-errors
                    (egfx-browser--font-family-name (face-attribute 'default :font f)))
                  (ignore-errors
                    (let ((fam (face-attribute 'default :family f t)))
                      (and (stringp fam) (not (string= fam "unspecified")) fam)))))
         (cjk (or (ignore-errors
                    (and (window-live-p win)
                         (fboundp 'font-at)
                         (egfx-browser--font-family-name (font-at 0 win "中"))))
                  (ignore-errors
                    (let* ((fs (frame-parameter f 'font))
                           (spec (and fs (fboundp 'fontset-font)
                                      (fontset-font fs ?中))))
                      (cond
                       ((vectorp spec) (egfx-browser--font-family-name (aref spec 0)))
                       ((consp spec) (egfx-browser--font-family-name (car spec)))
                       (t (egfx-browser--font-family-name spec)))))))
         (fp-raw (or (ignore-errors
                       (egfx-browser--font-family-name (face-attribute 'fixed-pitch :font f)))
                     (ignore-errors
                       (let ((fp (face-attribute 'fixed-pitch :family f t)))
                         (and (stringp fp) (not (string= fp "unspecified")) fp)))))
         (mono (if (and fp-raw
                        (not (member (downcase fp-raw)
                                     '("monospace" "sans serif" "serif" "default"))))
                   fp-raw
                 lat)))
    (list :latin lat
          :cjk cjk
          :mono-latin mono
          :mono-cjk (if (and (stringp cjk) (string-match-p "LXGW WenKai" cjk))
                        "LXGW WenKai Mono"
                      cjk))))

(defun egfx-browser--font-site-override (url &optional buffer)
  "Return per-origin custom font override (`on', `off', or nil) for URL."
  (let* ((buf (or buffer (and (derived-mode-p 'egfx-browser-mode) (current-buffer))))
         (priv (and buf (buffer-live-p buf)
                    (buffer-local-value 'egfx-browser--private buf))))
    (cond
     (priv
      (and buf (buffer-live-p buf)
           (buffer-local-value 'egfx-browser--font-override-local buf)))
     ((egfx-browser--store-trackable-url-p url)
      (let* ((egfx-browser--store-dir-override
              (and buf (buffer-live-p buf)
                   (buffer-local-value 'egfx-browser--profile-dir buf)))
             (orig (egfx-browser--origin-of url))
             (raw (ignore-errors (egfx-browser--store-site-pref-get orig 'font-override))))
        (cond
         ((or (eq raw 'on) (equal raw "on") (eq raw t)) 'on)
         ((or (eq raw 'off) (equal raw "off")) 'off)
         (t nil))))
     (t nil))))

(defun egfx-browser--font-override-effective (&optional buffer)
  "Return non-nil when custom CJK/Latin web fonts are active in BUFFER."
  (let* ((buf (or buffer (and (derived-mode-p 'egfx-browser-mode) (current-buffer))))
         (url (and buf (buffer-live-p buf)
                   (buffer-local-value 'egfx-browser--url buf)))
         (override (egfx-browser--font-site-override url buf)))
    (cond
     ((eq egfx-browser-font-override 'never) nil)
     ((eq override 'on) t)
     ((eq override 'off) nil)
     ((eq egfx-browser-font-override 'always) t)
     (t nil))))

(defun egfx-browser--font-override-source (&optional buffer)
  "Return source of effective custom font state for BUFFER.
Returns `site', `tab', or `global'."
  (let* ((buf (or buffer (and (derived-mode-p 'egfx-browser-mode) (current-buffer))))
         (priv (and buf (buffer-live-p buf)
                    (buffer-local-value 'egfx-browser--private buf)))
         (url (and buf (buffer-live-p buf)
                   (buffer-local-value 'egfx-browser--url buf)))
         (override (and (not (eq egfx-browser-font-override 'never))
                        (egfx-browser--font-site-override url buf))))
    (cond
     ((and override priv) 'tab)
     (override 'site)
     (t 'global))))

(defun egfx-browser--font-config-alist (enabled)
  "Build JSON-encodable font configuration alist for JS `applyFont'."
  (if (not enabled)
      '((enabled . :json-false))
    (append `((enabled . t)
              (body . ,(egfx-browser--font-body-stack))
              (mono . ,(egfx-browser--font-mono-stack)))
            (when (and (numberp egfx-browser-font-scale) (> egfx-browser-font-scale 0))
              `((scale . ,(float egfx-browser-font-scale))))
            (when (and (numberp egfx-browser-font-line-height) (> egfx-browser-font-line-height 0))
              `((lineHeight . ,(float egfx-browser-font-line-height)))))))

(defun egfx-browser--dark-mode-effective-engine ()
  "Return active JS dark engine (`darkreader', `force-darkreader', or `native')."
  (pcase egfx-browser-dark-reader
    ('force 'force-darkreader)
    ('nil 'native)
    (_ 'darkreader)))

(defun egfx-browser--dark-mode-opts-alist ()
  "Build Dark Reader theme options alist from `egfx-browser-dark-reader-options'."
  (let ((opts (and (listp egfx-browser-dark-reader-options)
                   egfx-browser-dark-reader-options)))
    `((brightness . ,(max 50 (min 150 (or (plist-get opts :brightness) 100))))
      (contrast . ,(max 50 (min 150 (or (plist-get opts :contrast) 100))))
      (sepia . ,(max 0 (min 100 (or (plist-get opts :sepia) 0)))))))

(defun egfx-browser--compile-user-bundles (&optional dark-mode dark-engine dark-opts font-cfg site-overrides)
  "Compile `(START-JS . END-JS)' native injection bundles.
Includes host-aware color-scheme initialization matching C
`egfx_wv_scheme_policy_resolve' 1-to-1, Dark Reader guarded to run only when
the target host resolves to dark, UserStyles, UserScripts, and optional custom
font override at `document-start'."
  (let* ((eng (cond
               ((eq dark-engine t) 'darkreader)
               ((or (null dark-engine) (eq dark-engine 'native)) 'native)
               (t dark-engine)))
         (any-dark (or (eq dark-mode 'dark)
                       (cl-some (lambda (kv) (equal (cdr kv) "dark")) site-overrides)))
         (need-dr (and any-dark
                       (memq eng '(darkreader force-darkreader))))
         (cache (egfx-browser--user-assets-ensure))
         (bkey (list dark-mode eng dark-opts font-cfg site-overrides))
         (hit (assoc bkey (plist-get cache :bundles))))
    (if hit
        (cdr hit)
      (let ((start-parts nil)
            (end-parts nil)
            (idx 0))
        (when (or (memq dark-mode '(dark light)) site-overrides)
          (let* ((def-str (if (eq dark-mode 'dark) "dark" "light"))
                 (map-json (if site-overrides (json-encode site-overrides) "{}"))
                 (resolver
                  (format
                   "var __egfxDmDef=%s,__egfxDmEng=%s,__egfxDmMap=%s;
var __egfxDmMode=(function(){try{var l=location;if(l&&/^https?:$/i.test(l.protocol)){var h=(l.hostname||'').toLowerCase(),p=l.port||'';var k=(p&&!((l.protocol==='http:'&&p==='80')||(l.protocol==='https:'&&p==='443')))?(h+':'+p):h;if(k&&Object.prototype.hasOwnProperty.call(__egfxDmMap,k))return __egfxDmMap[k];}}catch(e){}return __egfxDmDef;})();"
                   (json-encode def-str)
                   (json-encode (symbol-name eng))
                   map-json)))
            (push resolver start-parts)
            (when need-dr
              (when-let* ((dr-src (egfx-browser--darkreader-source)))
                (push (concat "if(__egfxDmMode===\"dark\"){\n" dr-src "\n}")
                      start-parts)))
            (push (format "try{if(window.__egfxBridge)window.__egfxBridge.applyDarkMode(__egfxDmMode,__egfxDmMode===\"dark\"?__egfxDmEng:\"native\",%s);}catch(e){}"
                          (json-encode (or dark-opts (egfx-browser--dark-mode-opts-alist))))
                  start-parts)))
        (when (and font-cfg (eq (alist-get 'enabled font-cfg) t))
          (push (format "try{if(window.__egfxBridge)window.__egfxBridge.applyFont(%s);}catch(e){}"
                        (json-encode font-cfg))
                start-parts))
        (dolist (st (plist-get cache :styles))
          (when (plist-get st :enabled)
            (cl-incf idx)
            (push (format "if(%s){try{if(window.__egfxBridge)window.__egfxBridge.setStyle(%s,%s);}catch(e){}}"
                          (egfx-browser--js-match-guard (plist-get st :match)
                                                        (plist-get st :exclude))
                          (json-encode (format "us_%d" idx))
                          (json-encode (plist-get st :css)))
                  start-parts)))
        (dolist (sc (plist-get cache :scripts))
          (when (plist-get sc :enabled)
            (let ((snippet (format "if(%s){try{(function(){\n%s\n})();}catch(e){console.error('UserScript %s:',e);}}"
                                   (egfx-browser--js-match-guard (plist-get sc :match)
                                                                 (plist-get sc :exclude))
                                   (plist-get sc :code)
                                   (replace-regexp-in-string "['\\\\]" "" (or (plist-get sc :name) "")))))
              (if (eq (plist-get sc :run-at) 'document-start)
                  (push snippet start-parts)
                (push snippet end-parts)))))
        (let ((compiled
               (cons (if start-parts
                         (concat "(function(){\n" egfx-browser--js-match-helper
                                 (mapconcat #'identity (nreverse start-parts) "\n")
                                 "\n})();")
                       "")
                     (if end-parts
                         (concat "(function(){\n" egfx-browser--js-match-helper
                                 (mapconcat #'identity (nreverse end-parts) "\n")
                                 "\n})();")
                       ""))))
          (plist-put cache :bundles (cons (cons bkey compiled) (plist-get cache :bundles)))
          compiled)))))

;; ---------------------------------------------------------------------------
;; Adaptive Dark Mode State & Synchronization
;; ---------------------------------------------------------------------------

(defun egfx-browser--emacs-dark-p (&optional buffer)
  "Return non-nil when the top-level frame for BUFFER uses a dark theme."
  (let* ((win (and (bufferp buffer) (buffer-live-p buffer)
                   (get-buffer-window buffer t)))
         (fr (or (and (window-live-p win) (window-frame win))
                 (selected-frame)))
         (top (or (and (frame-live-p fr) (frame-parent fr)) fr))
         (mode (and (frame-live-p top) (frame-parameter top 'background-mode))))
    (cond
     ((eq mode 'dark) t)
     ((eq mode 'light) nil)
     (t
      (when-let* ((bg (and (frame-live-p top) (face-background 'default top t)))
                  (rgb (color-name-to-rgb bg)))
        (< (+ (* 0.299 (nth 0 rgb)) (* 0.587 (nth 1 rgb)) (* 0.114 (nth 2 rgb)))
           0.5))))))

(defun egfx-browser--dark-mode-site-override (url &optional buffer)
  "Return per-host color-scheme override (`dark', `light', or nil) for URL."
  (let* ((buf (or buffer (and (derived-mode-p 'egfx-browser-mode) (current-buffer))))
         (priv (and buf (buffer-live-p buf)
                    (buffer-local-value 'egfx-browser--private buf))))
    (cond
     (priv
      (and buf (buffer-live-p buf)
           (buffer-local-value 'egfx-browser--dark-mode-override buf)))
     ((egfx-browser--store-trackable-url-p url)
      (let ((egfx-browser--store-dir-override
             (and buf (buffer-live-p buf)
                  (buffer-local-value 'egfx-browser--profile-dir buf))))
        (ignore-errors (egfx-browser--store-dark-mode-override-for url))))
     (t nil))))

(defun egfx-browser--dark-mode-base (&optional buffer)
  "Return default color scheme (`dark' or `light') for BUFFER without site prefs.
Private buffers respect their buffer-local override when set."
  (let* ((buf (or buffer (and (derived-mode-p 'egfx-browser-mode) (current-buffer))))
         (priv (and buf (buffer-live-p buf)
                    (buffer-local-value 'egfx-browser--private buf)))
         (priv-ov (and priv (buffer-local-value 'egfx-browser--dark-mode-override buf))))
    (cond
     (priv-ov priv-ov)
     ((eq egfx-browser-color-scheme 'dark) 'dark)
     ((eq egfx-browser-color-scheme 'light) 'light)
     ((egfx-browser--emacs-dark-p buf) 'dark)
     (t 'light))))

(defun egfx-browser--dark-mode-effective (&optional buffer)
  "Return effective color scheme (`dark' or `light') for BUFFER."
  (let* ((buf (or buffer (and (derived-mode-p 'egfx-browser-mode) (current-buffer))))
         (url (and buf (buffer-live-p buf)
                   (buffer-local-value 'egfx-browser--url buf)))
         (override (egfx-browser--dark-mode-site-override url buf)))
    (or override (egfx-browser--dark-mode-base buf))))

(defun egfx-browser--dark-mode-source (&optional buffer)
  "Return source of effective dark mode state for BUFFER.
Returns `site', `tab', or `global'."
  (let* ((buf (or buffer (and (derived-mode-p 'egfx-browser-mode) (current-buffer))))
         (priv (and buf (buffer-live-p buf)
                    (buffer-local-value 'egfx-browser--private buf)))
         (url (and buf (buffer-live-p buf)
                   (buffer-local-value 'egfx-browser--url buf)))
         (override (egfx-browser--dark-mode-site-override url buf)))
    (cond
     ((and override priv) 'tab)
     (override 'site)
     (t 'global))))

(defun egfx-browser--inject-darkreader-live (buffer)
  "Inject the bundled Dark Reader library on demand into BUFFER.
Triggered asynchronously via `egfx:need-darkreader' only when a page that
originally opened in light mode actually needs Dark Reader (native-dark sites
like GitHub never pay the 352 KB transfer/parse cost)."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (when (and (derived-mode-p 'egfx-browser-mode) egfx-browser--canvas)
        (let ((scheme (egfx-browser--dark-mode-effective buffer))
              (engine (egfx-browser--dark-mode-effective-engine)))
          (when (and (eq scheme 'dark)
                     (memq engine '(darkreader force-darkreader)))
            (let ((dr-src (egfx-browser--darkreader-source))
                  (opts (egfx-browser--dark-mode-opts-alist)))
              (if (and (stringp dr-src) (not (string-empty-p dr-src)))
                  (egfx-browser-eval-js
                   (concat dr-src "\n"
                           (format "window.__egfxBridge&&window.__egfxBridge.applyDarkMode(%s,%s,%s);"
                                   (json-encode (symbol-name scheme))
                                   (json-encode (symbol-name engine))
                                   (json-encode opts))))
                (egfx-browser-eval-js
                 (format "window.__egfxBridge&&window.__egfxBridge.applyDarkMode(%s,\"native\",%s);"
                         (json-encode (symbol-name scheme))
                         (json-encode opts)))))))))))

(defun egfx-browser--enhance-sync-buffer (buffer &optional apply-live force)
  "Push color-scheme policy, UserScripts, UserStyles, and fonts to BUFFER.
When APPLY-LIVE is non-nil, updates the currently loaded page immediately for
any setting whose signature changed (or all settings when FORCE is non-nil)."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (when (and (derived-mode-p 'egfx-browser-mode) egfx-browser--canvas)
        (let* ((scheme (egfx-browser--dark-mode-effective buffer))
               (base-scheme (egfx-browser--dark-mode-base buffer))
               (active-eng (egfx-browser--dark-mode-effective-engine))
               (engine (if (eq scheme 'dark) active-eng 'native))
               (dk-opts (egfx-browser--dark-mode-opts-alist))
               (font-on (egfx-browser--font-override-effective buffer))
               (font-cfg (egfx-browser--font-config-alist font-on))
               (site-overrides
                (unless egfx-browser--private
                  (let ((egfx-browser--store-dir-override egfx-browser--profile-dir))
                    (ignore-errors (egfx-browser--store-dark-mode-overrides)))))
               (overrides-csv
                (if site-overrides
                    (mapconcat (lambda (kv) (format "%s=%s" (car kv) (cdr kv)))
                               site-overrides ",")
                  ""))
               (policy-sig (cons base-scheme overrides-csv))
               (bundles (egfx-browser--compile-user-bundles
                         base-scheme active-eng dk-opts font-cfg site-overrides))
               (sig (list egfx-browser--canvas scheme engine dk-opts font-cfg
                          (car bundles) (cdr bundles) policy-sig))
               (prev egfx-browser--last-enhance-sig)
               (same-canvas (and prev (eq (nth 0 prev) egfx-browser--canvas)))
               (scheme-changed (or force (not same-canvas) (not (eq (nth 1 prev) scheme))))
               (dark-changed (or force scheme-changed
                                 (not (eq (nth 2 prev) engine))
                                 (not (equal (nth 3 prev) dk-opts))))
               (font-changed (or force (not same-canvas)
                                 (not (equal (nth 4 prev) font-cfg))))
               (scripts-changed (or force (not same-canvas)
                                    (not (eq (nth 5 prev) (car bundles)))
                                    (not (eq (nth 6 prev) (cdr bundles)))))
               (policy-changed (or force (not same-canvas)
                                   (not (equal (nth 7 prev) policy-sig)))))
          (when policy-changed
            (egfx-browser--call egfx-browser--canvas 'set-color-scheme-policy
                                (symbol-name base-scheme) overrides-csv))
          (when scheme-changed
            (egfx-browser--call egfx-browser--canvas 'set-color-scheme (symbol-name scheme)))
          (when (and scripts-changed (not apply-live))
            (egfx-browser--call egfx-browser--canvas 'set-user-scripts
                                (car bundles) (cdr bundles)))
          (when (or scheme-changed dark-changed font-changed scripts-changed policy-changed)
            (setq egfx-browser--last-enhance-sig sig))
          (when apply-live
            (when dark-changed
              (egfx-browser-eval-js
               (format "window.__egfxBridge&&window.__egfxBridge.applyDarkMode(%s,%s,%s);"
                       (json-encode (symbol-name scheme))
                       (json-encode (symbol-name engine))
                       (json-encode dk-opts))))
            (when font-changed
              (egfx-browser-eval-js
               (format "window.__egfxBridge&&window.__egfxBridge.applyFont(%s);"
                       (json-encode font-cfg))))
            (when (or scripts-changed force)
              (let ((idx 0))
                (dolist (st (egfx-browser--all-userstyles))
                  (when (plist-get st :enabled)
                    (cl-incf idx)
                    (if (egfx-browser--entry-matches-url-p st egfx-browser--url)
                        (egfx-browser-eval-js
                         (format "window.__egfxBridge&&window.__egfxBridge.setStyle(%s,%s);"
                                 (json-encode (format "us_%d" idx))
                                 (json-encode (plist-get st :css))))
                      (egfx-browser-eval-js
                       (format "window.__egfxBridge&&window.__egfxBridge.removeStyle(%s);"
                               (json-encode (format "us_%d" idx)))))))))
            (when scripts-changed
              (egfx-browser--call egfx-browser--canvas 'set-user-scripts
                                  (car bundles) (cdr bundles))))
          (when (or scheme-changed dark-changed font-changed scripts-changed policy-changed)
            (egfx-browser--refresh-chrome))
          scheme)))))

(defun egfx-browser--enhance-sync-all (&optional apply-live force)
  "Synchronize UserScripts, UserStyles, and color scheme across all live tabs.
Visible tabs are synced before hidden background tabs so the active viewport
responds first."
  (when (fboundp 'egfx-browser--all-buffers)
    (let ((visible nil)
          (hidden nil))
      (dolist (buf (egfx-browser--all-buffers))
        (if (get-buffer-window buf t)
            (push buf visible)
          (push buf hidden)))
      (dolist (buf (nconc (nreverse visible) (nreverse hidden)))
        (egfx-browser--enhance-sync-buffer buf apply-live force)))))

(defun egfx-browser--enhance-sync-origin (origin profile-dir &optional skip-buffer force)
  "Sync color scheme and fonts across tabs in PROFILE-DIR after ORIGIN changes.
Tabs currently showing ORIGIN's host update live; other tabs silently refresh
their native policy and `document-start' map.  Skips SKIP-BUFFER."
  (when (and (stringp origin) (not (string-empty-p origin))
             (fboundp 'egfx-browser--all-buffers))
    (let ((pdir (and (stringp profile-dir) (expand-file-name profile-dir)))
          (target-hkey (egfx-browser--store-host-key origin)))
      (dolist (b (egfx-browser--all-buffers))
        (when (and (buffer-live-p b)
                   (not (eq b skip-buffer))
                   (not (buffer-local-value 'egfx-browser--private b)))
          (let ((b-url (buffer-local-value 'egfx-browser--url b))
                (b-pdir (buffer-local-value 'egfx-browser--profile-dir b)))
            (when (equal (and (stringp b-pdir) (expand-file-name b-pdir)) pdir)
              (if (and target-hkey
                       (equal (egfx-browser--store-host-key b-url) target-hkey))
                  (egfx-browser--enhance-sync-buffer b t force)
                (egfx-browser--enhance-sync-buffer b nil nil)))))))))

(defvar egfx-browser--theme-refresh-timer nil
  "Coalesced deferred timer refreshing chrome after Emacs theme switches.")

(defun egfx-browser--apply-theme-change ()
  "Invalidate chrome palette cache and repaint toolbar, sidebar, and pages."
  (setq egfx-browser--theme-refresh-timer nil)
  (when (boundp 'egfx-browser--chrome-palette-cache)
    (setq egfx-browser--chrome-palette-cache nil))
  (when (fboundp 'egfx-browser--refresh-all-chrome)
    (egfx-browser--refresh-all-chrome))
  (when (eq egfx-browser-color-scheme 'auto)
    (egfx-browser--enhance-sync-all t)))

(defun egfx-browser--on-theme-change (&rest _args)
  "Coalesce browser chrome and dark-mode re-sync until theme switch finishes.
Defers work to the next event turn so `disable-theme-functions' followed by
`enable-theme-functions' never flashes dark tabs white in between."
  (unless (timerp egfx-browser--theme-refresh-timer)
    (setq egfx-browser--theme-refresh-timer
          (run-at-time 0 nil #'egfx-browser--apply-theme-change))))

(when (boundp 'enable-theme-functions)
  (add-hook 'enable-theme-functions #'egfx-browser--on-theme-change))
(when (boundp 'disable-theme-functions)
  (add-hook 'disable-theme-functions #'egfx-browser--on-theme-change))

;; ---------------------------------------------------------------------------
;; Public UserScripts, UserStyles & Dark Mode Commands
;; ---------------------------------------------------------------------------

(defun egfx-browser-userscript-add (name match code &optional run-at)
  "Register or replace UserScript NAME for MATCH patterns with JavaScript CODE.
RUN-AT may be `document-start' or `document-end' (default `document-end')."
  (interactive
   (list (read-string "UserScript name: ")
         (read-string "URL match pattern (e.g. *://*.example.com/*): " "*")
         (read-string "JavaScript code: ")
         (intern (completing-read "Run at: " '("document-end" "document-start") nil t))))
  (let* ((nm (string-trim (or name "")))
         (timing (if (eq run-at 'document-start) 'document-start 'document-end))
         (entry (list :name (if (string-empty-p nm) "unnamed" nm)
                      :match (or (egfx-browser--pattern-list match) '("*"))
                      :run-at timing
                      :code code
                      :enabled t)))
    (setq egfx-browser-userscripts
          (append (cl-remove-if (lambda (e) (equal (plist-get e :name) (plist-get entry :name)))
                                egfx-browser-userscripts)
                  (list entry)))
    (egfx-browser--user-assets-invalidate)
    (egfx-browser--enhance-sync-all nil)
    (when (called-interactively-p 'any)
      (message "Added UserScript \"%s\" (%s)" (plist-get entry :name) timing))
    entry))

(defun egfx-browser-userstyle-add (name match css)
  "Register or replace UserStyle NAME for MATCH patterns with CSS rules."
  (interactive
   (list (read-string "UserStyle name: ")
         (read-string "URL match pattern (e.g. *://*.example.com/*): " "*")
         (read-string "CSS rules: ")))
  (let* ((nm (string-trim (or name "")))
         (entry (list :name (if (string-empty-p nm) "unnamed" nm)
                      :match (or (egfx-browser--pattern-list match) '("*"))
                      :css css
                      :enabled t)))
    (setq egfx-browser-userstyles
          (append (cl-remove-if (lambda (e) (equal (plist-get e :name) (plist-get entry :name)))
                                egfx-browser-userstyles)
                  (list entry)))
    (egfx-browser--user-assets-invalidate)
    (egfx-browser--enhance-sync-all t)
    (when (called-interactively-p 'any)
      (message "Added UserStyle \"%s\"" (plist-get entry :name)))
    entry))

(defun egfx-browser-userscripts-reload ()
  "Re-scan UserScripts/UserStyles and re-sync all open `egfx-browser' tabs."
  (interactive)
  (egfx-browser--user-assets-invalidate)
  (let ((scripts (egfx-browser--all-userscripts))
        (styles (egfx-browser--all-userstyles)))
    (egfx-browser--enhance-sync-all t t)
    (when (called-interactively-p 'any)
      (message "Reloaded %d UserScript(s) and %d UserStyle(s)"
               (length scripts) (length styles)))
    (list :scripts (length scripts) :styles (length styles))))

(defun egfx-browser--userscripts-open-buffer (scripts styles)
  "Populate and display `*Browser UserScripts*' for SCRIPTS and STYLES."
  (with-current-buffer (get-buffer-create "*Browser UserScripts*")
    (let ((inhibit-read-only t))
      (erase-buffer)
      (insert "egfx-browser UserScripts & UserStyles\n")
      (insert "=====================================\n")
      (insert (format "Directory: %s\n\n" egfx-browser-userscripts-directory))
      (insert (format "UserScripts (%d):\n" (length scripts)))
      (if (null scripts)
          (insert "  (none)\n")
        (dolist (s scripts)
          (insert (format "  [%s] %-22s %-14s %-7s match=%s\n"
                          (if (plist-get s :enabled) "ON " "OFF")
                          (plist-get s :name)
                          (plist-get s :run-at)
                          (plist-get s :source)
                          (mapconcat #'identity (plist-get s :match) ", ")))))
      (insert (format "\nUserStyles (%d):\n" (length styles)))
      (if (null styles)
          (insert "  (none)\n")
        (dolist (s styles)
          (insert (format "  [%s] %-22s %-14s %-7s match=%s\n"
                          (if (plist-get s :enabled) "ON " "OFF")
                          (plist-get s :name)
                          "document-start"
                          (plist-get s :source)
                          (mapconcat #'identity (plist-get s :match) ", ")))))
      (insert "\nRun `M-x egfx-browser-userscripts-reload' after editing files.\n"))
    (special-mode)
    (goto-char (point-min))
    (egfx-browser--display-panel-buffer (current-buffer))))

(defun egfx-browser-userscripts (&optional full-buffer)
  "Display configured and disk-discovered UserScripts and UserStyles.
When called interactively on a GUI frame with `egfx-browser-panel-style' set
to `popup' and without prefix argument FULL-BUFFER, opens a centered floating
inspector card (press `g' to reload or `E' for `*Browser UserScripts*')."
  (interactive "P")
  (let ((scripts (egfx-browser--all-userscripts))
        (styles (egfx-browser--all-userstyles)))
    (if (and (not full-buffer)
             (called-interactively-p 'any)
             (display-graphic-p)
             (eq egfx-browser-panel-style 'popup))
        (egfx-browser--popup-show-info-card
         :title "UserScripts & UserStyles"
         :subtitle (format "%d script%s · %d style%s"
                           (length scripts) (if (= (length scripts) 1) "" "s")
                           (length styles) (if (= (length styles) 1) "" "s"))
         :sections
         (list (cons "Directory" (list (abbreviate-file-name egfx-browser-userscripts-directory)))
               (cons (format "UserScripts (%d)" (length scripts))
                     (if (null scripts)
                         (list "(none)")
                       (mapcar (lambda (s)
                                 (let ((on (plist-get s :enabled)))
                                   (list (format "[%s] %s" (if on "ON" "OFF")
                                                 (or (plist-get s :name) "unnamed"))
                                         (format "%s · %s" (plist-get s :run-at)
                                                 (mapconcat #'identity (plist-get s :match) ", "))
                                         (if on :ok :dim))))
                               scripts)))
               (cons (format "UserStyles (%d)" (length styles))
                     (if (null styles)
                         (list "(none)")
                       (mapcar (lambda (s)
                                 (let ((on (plist-get s :enabled)))
                                   (list (format "[%s] %s" (if on "ON" "OFF")
                                                 (or (plist-get s :name) "unnamed"))
                                         (mapconcat #'identity (plist-get s :match) ", ")
                                         (if on :ok :dim))))
                               styles))))
         :actions
         (list (list "g" "Reload"
                     (lambda ()
                       (egfx-browser-userscripts-reload)
                       (call-interactively #'egfx-browser-userscripts))))
         :buffer-fn (lambda () (egfx-browser--userscripts-open-buffer scripts styles)))
      (egfx-browser--userscripts-open-buffer scripts styles))
    (list :scripts scripts :styles styles)))

(defun egfx-browser-color-scheme-toggle (&optional global)
  "Toggle color scheme for the current site, or cycle globally if GLOBAL.
With prefix argument GLOBAL (`C-u d'), cycles `egfx-browser-color-scheme'
between `auto', `dark', and `light'."
  (interactive "P")
  (if global
      (progn
        (egfx-browser--prefs-ensure-hydrated)
        (let* ((next (pcase egfx-browser-color-scheme
                       ('auto 'dark)
                       ('dark 'light)
                       (_ 'auto)))
               (saved (egfx-browser--pref-set 'egfx-browser-color-scheme next)))
          (egfx-browser--enhance-sync-all t)
          (when (called-interactively-p 'any)
            (message "Global browser color scheme: %s [%s]"
                     next (if saved "saved" "session only")))
          next))
    (egfx-browser--ensure-buffer)
    (let* ((cur (egfx-browser--dark-mode-effective (current-buffer)))
           (global-base (cond
                         ((eq egfx-browser-color-scheme 'dark) 'dark)
                         ((eq egfx-browser-color-scheme 'light) 'light)
                         ((egfx-browser--emacs-dark-p (current-buffer)) 'dark)
                         (t 'light)))
           (next (if (eq cur 'dark) 'light 'dark))
           ;; Toggling back to match the global/Emacs polarity clears the
           ;; per-site override so the site returns to automatic tracking.
           (stored (unless (eq next global-base) next))
           (stored-str (and stored (symbol-name stored)))
           (orig (and (not egfx-browser--private)
                      (egfx-browser--store-trackable-url-p egfx-browser--url)
                      (egfx-browser--origin-of egfx-browser--url))))
      (if (not orig)
          (setq egfx-browser--dark-mode-override stored)
        (let ((egfx-browser--store-dir-override egfx-browser--profile-dir))
          (egfx-browser--store-site-pref-stage orig 'dark-mode stored-str)))
      (egfx-browser--enhance-sync-buffer (current-buffer) t)
      (when orig
        (let ((egfx-browser--store-dir-override egfx-browser--profile-dir))
          (egfx-browser--store-site-pref-set orig 'dark-mode stored-str)
          (when (null stored-str)
            (let ((alt (cond
                        ((string-prefix-p "http://" orig) (concat "https://" (substring orig 7)))
                        ((string-prefix-p "https://" orig) (concat "http://" (substring orig 8)))
                        (t nil))))
              (when (and alt (egfx-browser--store-site-pref-get alt 'dark-mode))
                (egfx-browser--store-site-pref-set alt 'dark-mode nil)))))
        (egfx-browser--enhance-sync-origin orig egfx-browser--profile-dir (current-buffer)))
      (when (called-interactively-p 'any)
        (message "Site color scheme (%s): %s [Dark Reader: %s; %s]"
                 (egfx-browser--origin-of egfx-browser--url) next
                 (or egfx-browser-dark-reader 'off)
                 (cond
                  ((null stored) (format "auto / global %s" egfx-browser-color-scheme))
                  (orig "saved for site, d again to follow global")
                  (t "tab only"))))
      next)))

(defun egfx-browser-dark-reader-set (setting)
  "Set `egfx-browser-dark-reader' interactively and apply live.
SETTING is `auto' (native dark first + Dark Reader on light sites), `force'
\(always apply Dark Reader on dark pages), or nil / `off' (native
`prefers-color-scheme' only)."
  (interactive
   (progn
     (egfx-browser--prefs-ensure-hydrated)
     (let* ((descs '(("auto"  . "Native dark first + Dark Reader on light sites (recommended)")
                     ("force" . "Force Dark Reader on every dark page")
                     ("off"   . "Off (native prefers-color-scheme only, never alter CSS)")))
            (cur (if egfx-browser-dark-reader (symbol-name egfx-browser-dark-reader) "off"))
            (table (lambda (str pred action)
                     (if (eq action 'metadata)
                         `(metadata
                           (display-sort-function . identity)
                           (cycle-sort-function . identity)
                           (annotation-function
                            . ,(lambda (cand)
                                 (format "  - %s%s"
                                         (or (cdr (assoc cand descs)) "")
                                         (if (string= cand cur) " [current]" "")))))
                       (complete-with-action action (mapcar #'car descs) str pred))))
            (choice (completing-read
                     (format "Dark Reader (current: %s): " cur)
                     table nil t nil nil cur)))
       (list (if (string= choice "off") nil (intern choice))))))
  (let ((val (if (eq setting 'off) nil setting)))
    (unless (memq val '(auto force nil))
      (user-error "Unsupported Dark Reader setting: %S" setting))
    (let ((saved (egfx-browser--pref-set 'egfx-browser-dark-reader val)))
      (egfx-browser--enhance-sync-all t t)
      (when (called-interactively-p 'any)
        (message "Browser Dark Reader set to %s [%s]"
                 (or val 'off) (if saved "saved" "session only")))
      val)))

(defun egfx-browser-color-scheme-reset-site ()
  "Clear the persisted per-site color-scheme override for the current site."
  (interactive)
  (egfx-browser--ensure-buffer)
  (let ((orig (and (not egfx-browser--private)
                   (egfx-browser--store-trackable-url-p egfx-browser--url)
                   (egfx-browser--origin-of egfx-browser--url))))
    (if (not orig)
        (setq egfx-browser--dark-mode-override nil)
      (let ((egfx-browser--store-dir-override egfx-browser--profile-dir))
        (egfx-browser--store-site-pref-stage orig 'dark-mode nil)))
    (egfx-browser--enhance-sync-buffer (current-buffer) t t)
    (when orig
      (let ((egfx-browser--store-dir-override egfx-browser--profile-dir)
            (alt (cond
                  ((string-prefix-p "http://" orig) (concat "https://" (substring orig 7)))
                  ((string-prefix-p "https://" orig) (concat "http://" (substring orig 8)))
                  (t nil))))
        (egfx-browser--store-site-pref-set orig 'dark-mode nil)
        (when (and alt (egfx-browser--store-site-pref-get alt 'dark-mode))
          (egfx-browser--store-site-pref-set alt 'dark-mode nil)))
      (egfx-browser--enhance-sync-origin orig egfx-browser--profile-dir (current-buffer) t)))
  (when (called-interactively-p 'any)
    (message "Reset site color scheme (%s -> global %s)"
             (egfx-browser--origin-of egfx-browser--url)
             egfx-browser-color-scheme))
  t)

(defun egfx-browser-font-toggle (&optional global)
  "Toggle custom CJK/Latin web fonts for the current site.
With prefix arg GLOBAL (`C-u a'), toggles `egfx-browser-font-override' globally
between `always' (on for all sites by default) and `manual' (per-site opt-in)."
  (interactive "P")
  (if global
      (progn
        (egfx-browser--prefs-ensure-hydrated)
        (let* ((next (if (eq egfx-browser-font-override 'always) 'manual 'always))
               (saved (egfx-browser--pref-set 'egfx-browser-font-override next)))
          (egfx-browser--enhance-sync-all t nil)
          (when (called-interactively-p 'any)
            (message "Global browser custom fonts: %s [%s + %s; %s]"
                     next
                     (or egfx-browser-font-latin "default")
                     (or egfx-browser-font-cjk "default")
                     (if saved "saved" "session only")))
          next))
    (egfx-browser--ensure-buffer)
    (when (eq egfx-browser-font-override 'never)
      (user-error "Custom web fonts are disabled globally (`egfx-browser-font-override' is never; use C-u a to enable)"))
    (let* ((cur (egfx-browser--font-override-effective (current-buffer)))
           (global-on (eq egfx-browser-font-override 'always))
           (next (if cur 'off 'on))
           (next-on (eq next 'on))
           ;; Toggling back to match global policy clears the per-site override
           ;; so stale `font=off' rows never linger under `manual'.
           (stored (unless (eq next-on global-on) next))
           (stored-str (and stored (symbol-name stored)))
           (orig (and (not egfx-browser--private)
                      (egfx-browser--store-trackable-url-p egfx-browser--url)
                      (egfx-browser--origin-of egfx-browser--url))))
      (if (not orig)
          (setq egfx-browser--font-override-local stored)
        (let ((egfx-browser--store-dir-override egfx-browser--profile-dir))
          (egfx-browser--store-site-pref-set orig 'font-override stored-str)))
      (egfx-browser--enhance-sync-buffer (current-buffer) t nil)
      (when orig
        (egfx-browser--enhance-sync-origin orig egfx-browser--profile-dir (current-buffer)))
      (when (called-interactively-p 'any)
        (message "Site custom font (%s): %s [%s + %s; %s]"
                 (egfx-browser--origin-of egfx-browser--url)
                 (if next-on "ON" "OFF")
                 (or egfx-browser-font-latin "default")
                 (or egfx-browser-font-cjk "default")
                 (cond
                  ((null stored) (format "global %s" egfx-browser-font-override))
                  (orig "saved for site, a again to follow global")
                  (t "tab only"))))
      next-on)))

(defun egfx-browser--font-read-family (prompt families current)
  "Read a font family name with PROMPT from FAMILIES, marking CURRENT."
  (let* ((ordered (if (and (stringp current) (not (string-empty-p current)))
                      (cons current (cl-remove current families :test #'equal))
                    families))
         (table (lambda (str pred action)
                  (if (eq action 'metadata)
                      `(metadata
                        (category . font-family)
                        (display-sort-function . identity)
                        (cycle-sort-function . identity)
                        (annotation-function
                         . ,(lambda (cand)
                              (if (and (stringp current) (string= cand current))
                                  "  [current]"
                                ""))))
                    (complete-with-action action ordered str pred)))))
    (completing-read prompt table nil nil nil nil current)))

(defun egfx-browser-font-set (&optional preset latin cjk mono-latin mono-cjk)
  "Select a font PRESET or configure custom Latin/CJK web fonts live.
When called interactively, presents presets from `egfx-browser-font-presets'
plus \"custom\" (with system font completion).  If invoked inside a browser
buffer where custom fonts are off, activates them on the current site."
  (interactive
   (progn
     (egfx-browser--prefs-ensure-hydrated)
     (let* ((choices (append (mapcar #'car egfx-browser-font-presets) '("custom")))
            (table (lambda (str pred action)
                     (if (eq action 'metadata)
                         `(metadata
                           (display-sort-function . identity)
                           (cycle-sort-function . identity)
                           (annotation-function
                            . ,(lambda (cand)
                                 (if (string= cand "custom")
                                     "  - Pick custom Latin / CJK / Mono font families"
                                   (format "  - %s"
                                           (or (plist-get (cdr (assoc cand egfx-browser-font-presets)) :desc)
                                               ""))))))
                       (complete-with-action action choices str pred))))
            (pick (completing-read
                   (format "Web font preset [%s + %s]: "
                           (or egfx-browser-font-latin "default")
                           (or egfx-browser-font-cjk "default"))
                   table nil t nil nil (car choices))))
       (when (string-empty-p (string-trim (or pick "")))
         (user-error "Font selection canceled"))
       (if (string= pick "custom")
           (let* ((fams (ignore-errors (sort (cl-remove-duplicates (font-family-list) :test #'equal) #'string<)))
                  (l (egfx-browser--font-read-family
                      (format "Latin body font [%s]: " (or egfx-browser-font-latin "default"))
                      fams egfx-browser-font-latin))
                  (c (egfx-browser--font-read-family
                      (format "CJK body font [%s]: " (or egfx-browser-font-cjk "default"))
                      fams egfx-browser-font-cjk))
                  (ml (egfx-browser--font-read-family
                       (format "Latin mono font [%s]: " (or egfx-browser-font-mono-latin "default"))
                       fams egfx-browser-font-mono-latin))
                  (mc (egfx-browser--font-read-family
                       (format "CJK mono font [%s]: " (or egfx-browser-font-mono-cjk "default"))
                       fams egfx-browser-font-mono-cjk)))
             (list "custom" l c ml mc))
         (list pick)))))
  (egfx-browser--prefs-ensure-hydrated)
  (let* ((entry (and (stringp preset) (cdr (assoc preset egfx-browser-font-presets))))
         (vals (cond
                ((eq (plist-get entry :dynamic) 'emacs-frame)
                 (egfx-browser--font-resolve-emacs-frame))
                (entry entry)
                (t (list :latin (or latin egfx-browser-font-latin)
                         :cjk (or cjk egfx-browser-font-cjk)
                         :mono-latin (or mono-latin egfx-browser-font-mono-latin)
                         :mono-cjk (or mono-cjk egfx-browser-font-mono-cjk)))))
         (saved nil))
    (when (and (stringp (plist-get vals :latin))
               (not (string-empty-p (string-trim (plist-get vals :latin)))))
      (setq saved (or (egfx-browser--pref-set 'egfx-browser-font-latin
                                              (string-trim (plist-get vals :latin)))
                      saved)))
    (when (and (stringp (plist-get vals :cjk))
               (not (string-empty-p (string-trim (plist-get vals :cjk)))))
      (setq saved (or (egfx-browser--pref-set 'egfx-browser-font-cjk
                                              (string-trim (plist-get vals :cjk)))
                      saved)))
    (when (and (stringp (plist-get vals :mono-latin))
               (not (string-empty-p (string-trim (plist-get vals :mono-latin)))))
      (setq saved (or (egfx-browser--pref-set 'egfx-browser-font-mono-latin
                                              (string-trim (plist-get vals :mono-latin)))
                      saved)))
    (when (and (stringp (plist-get vals :mono-cjk))
               (not (string-empty-p (string-trim (plist-get vals :mono-cjk)))))
      (setq saved (or (egfx-browser--pref-set 'egfx-browser-font-mono-cjk
                                              (string-trim (plist-get vals :mono-cjk)))
                      saved)))
    ;; Auto-enable on current browser page when interactively selecting a font
    (when (and (called-interactively-p 'any)
               (derived-mode-p 'egfx-browser-mode))
      (when (eq egfx-browser-font-override 'never)
        (egfx-browser--pref-set 'egfx-browser-font-override 'manual))
      (unless (egfx-browser--font-override-effective (current-buffer))
        (egfx-browser-font-toggle nil)))
    (egfx-browser--enhance-sync-all t nil)
    (when (called-interactively-p 'any)
      (message "Web fonts updated: %s + %s (mono: %s + %s) [%s]"
               (or egfx-browser-font-latin "default")
               (or egfx-browser-font-cjk "default")
               (or egfx-browser-font-mono-latin "default")
               (or egfx-browser-font-mono-cjk "default")
               (if saved "saved" "session only")))
    (list :latin egfx-browser-font-latin
          :cjk egfx-browser-font-cjk
          :mono-latin egfx-browser-font-mono-latin
          :mono-cjk egfx-browser-font-mono-cjk)))

(defun egfx-browser-font-reset-site ()
  "Clear the persisted custom font preference for the current site."
  (interactive)
  (egfx-browser--ensure-buffer)
  (let ((orig (and (not egfx-browser--private)
                   (egfx-browser--store-trackable-url-p egfx-browser--url)
                   (egfx-browser--origin-of egfx-browser--url))))
    (if (not orig)
        (setq egfx-browser--font-override-local nil)
      (let ((egfx-browser--store-dir-override egfx-browser--profile-dir))
        (egfx-browser--store-site-pref-set orig 'font-override nil)))
    (egfx-browser--enhance-sync-buffer (current-buffer) t nil)
    (when orig
      (egfx-browser--enhance-sync-origin orig egfx-browser--profile-dir (current-buffer))))
  (when (called-interactively-p 'any)
    (message "Reset site custom font override (%s -> global %s)"
             (egfx-browser--origin-of egfx-browser--url)
             egfx-browser-font-override))
  t)

;; ---------------------------------------------------------------------------
;; Reader Mode (In-Place Theme-Matched Overlay & Emacs Reader Buffer)
;; ---------------------------------------------------------------------------

(defun egfx-browser--reader-extract-script (render-overlay theme-plist)
  "Build JS snippet extracting the main readable article from the current DOM.
When RENDER-OVERLAY is non-nil, renders an in-place theme-matched reader view
using THEME-PLIST (`:bg', `:fg', `:muted', `:accent', `:border')."
  (format
   "(function(renderOverlay,theme){
var existing=document.getElementById('__egfx_reader_root');
if(renderOverlay&&existing){
  existing.parentNode.removeChild(existing);
  document.documentElement.removeAttribute('data-egfx-reader');
  document.documentElement.style.overflow='';
  return JSON.stringify({active:false});
}
function textLen(el){return ((el&&el.innerText)||'').replace(/\\s+/g,' ').trim().length;}
function linkRatio(el){
  var tl=textLen(el);if(tl<20)return 1;
  var ll=0,as=el.querySelectorAll('a');
  for(var i=0;i<as.length;i++)ll+=textLen(as[i]);
  return ll/tl;
}
function scoreNode(el){
  if(!el||!el.tagName)return -999;
  var tag=el.tagName.toLowerCase();
  if(tag==='script'||tag==='style'||tag==='nav'||tag==='footer'||tag==='header'||tag==='aside')return -999;
  var cls=((el.className||'')+' '+(el.id||'')).toLowerCase();
  var sc=0;
  if(tag==='article'||tag==='main'||el.getAttribute('role')==='main')sc+=80;
  if(/(article|content|entry|post|story|body|prose|markdown)/.test(cls))sc+=35;
  if(/(nav|footer|sidebar|comment|menu|popup|modal|banner|advert|cookie|promo|related|share)/.test(cls))sc-=70;
  var ps=el.querySelectorAll('p');
  var pLen=0;
  for(var i=0;i<ps.length;i++){var l=textLen(ps[i]);if(l>=25)pLen+=l;}
  var total=textLen(el);
  var lr=linkRatio(el);
  sc+=Math.min(400,pLen*0.35)+Math.min(160,total*0.12)-(lr*220);
  return sc;
}
var cands=document.querySelectorAll('article,main,[role=\"main\"],section,div');
var best=null,bestScore=-999;
for(var i=0;i<cands.length;i++){
  var c=cands[i];
  if(c.id==='__egfx_reader_root'||c.id==='__egfx_hints_layer'||(c.closest&&c.closest('#__egfx_reader_root')))continue;
  var tl=textLen(c);
  if(tl<80)continue;
  var s=scoreNode(c);
  if(s>bestScore){bestScore=s;best=c;}
}
if(!best)best=document.body||document.documentElement;
var clone=best.cloneNode(true);
var oAll=best.querySelectorAll('*'),cAll=clone.querySelectorAll('*');
var origMap=new WeakMap();
origMap.set(clone,best);
var dirtySet=new WeakSet();
var excludedSet=new WeakSet();
function markDirty(el){
  var p=el;
  while(p&&!dirtySet.has(p)){dirtySet.add(p);p=p.parentNode;}
}
function removeNode(el){
  if(el&&el.parentNode){markDirty(el.parentNode);el.parentNode.removeChild(el);}
}
if(oAll.length===cAll.length){
  var hiddenNodes=[];
  for(var hi=0;hi<oAll.length;hi++){
    var oe=oAll[hi],ce=cAll[hi];
    origMap.set(ce,oe);
    var cs=getComputedStyle(oe);
    if(oe.hasAttribute('hidden')||oe.getAttribute('aria-hidden')==='true'||
       cs.display==='none'||cs.visibility==='hidden'||cs.visibility==='collapse'||
       parseFloat(cs.opacity)===0||
       (cs.overflow==='hidden'&&(oe.offsetWidth<=2||oe.offsetHeight<=2)&&
        (cs.position==='absolute'||cs.position==='fixed'))){
      hiddenNodes.push(ce);
    }
  }
  for(var hi=0;hi<hiddenNodes.length;hi++){removeNode(hiddenNodes[hi]);}
}
var junk=clone.querySelectorAll('script,style,noscript,iframe,nav,footer,aside,form,button,input,select,.ad,.ads,[class*=\"sidebar\"],[class*=\"comment\"],[class*=\"share\"],[id*=\"__egfx_\"],.infobox,.navbox,.vertical-navbox,.ambox,.tmbox,.ombox,.sistersitebox,.mw-editsection,.shortdescription,.mw-jump-link,.mw-empty-elt,.noprint,.vector-dropdown,.vector-page-titlebar,.vector-body-before-content,.mw-indicators,[role=\"navigation\"]');
for(var i=0;i<junk.length;i++){
  var jn=junk[i];
  if(jn.closest&&jn.closest('pre,code,.CodeMirror-code,.cm-content')){
    if(!jn.matches||!jn.matches('script,style,noscript,iframe,form,button,input,select,[id*=\"__egfx_\"]'))continue;
  }
  removeNode(jn);
}
var BLOCK_TAGS={DIV:1,P:1,PRE:1,BLOCKQUOTE:1,LI:1,TR:1,H1:1,H2:1,H3:1,H4:1,H5:1,H6:1,SECTION:1,ARTICLE:1,HEADER:1,FOOTER:1,FIGURE:1,FIGCAPTION:1,DT:1,DD:1,HR:1,TABLE:1,UL:1,OL:1,DL:1};
function getCS(el){
  var oe=origMap.get(el);
  if(!oe||oe.nodeType!==1)return null;
  try{return getComputedStyle(oe);}catch(e){return null;}
}
function isRendered(oe){
  return !!(oe&&oe.isConnected&&oe.getClientRects&&oe.getClientRects().length>0);
}
function isUnselectable(el){
  var cs=getCS(el);
  if(!cs)return false;
  var us=cs.userSelect||cs.webkitUserSelect||'';
  return us==='none';
}
function hasSelectableText(root){
  var w=document.createTreeWalker(root,4);
  var tn;
  while((tn=w.nextNode())){
    if(!tn.nodeValue||!/\\S/.test(tn.nodeValue))continue;
    if(!isUnselectable(tn.parentElement))return true;
  }
  return false;
}
function markUnselectableInCode(codeRoot){
  var sel=hasSelectableText(codeRoot);
  var els=codeRoot.querySelectorAll('*');
  for(var k=0;k<els.length;k++){
    var el=els[k];
    if(excludedSet.has(el))continue;
    if(sel&&isUnselectable(el)&&!hasSelectableText(el)){
      excludedSet.add(el);
      markDirty(el.parentNode);
      continue;
    }
    var ecs=getCS(el);
    if(ecs&&(ecs.display==='flex'||ecs.display==='inline-flex')&&
       ecs.flexDirection!=='column'&&ecs.flexDirection!=='column-reverse'&&
       el.children&&el.children.length>1){
      markDirty(el);
    }
  }
}
function isGutterCodeNode(n){
  var selfCls=typeof n.className==='string'?n.className:'';
  if(/(?:^|[\\s_-])(gutter|linenos?|line-numbers-rows|hljs-ln-numbers)(?:$|[\\s_-])/i.test(selfCls))return true;
  var cell=n.closest&&n.closest('td,th');
  if(cell){
    var cellCls=typeof cell.className==='string'?cell.className:'';
    if(/(?:^|[\\s_-])(gutter|linenos?|line-numbers?|hljs-ln-numbers)(?:$|[\\s_-])/i.test(cellCls))return true;
  }
  if(!hasSelectableText(n)){
    var tbl=n.closest&&n.closest('table');
    if(tbl){
      var sibs=tbl.querySelectorAll('pre');
      for(var si=0;si<sibs.length;si++){
        if(sibs[si]!==n&&hasSelectableText(sibs[si]))return true;
      }
    }
  }
  return false;
}
function isBlockDisplay(el,pcs){
  var cs=getCS(el);
  if(cs){
    var d=cs.display||'';
    if(d==='none')return false;
    if(d==='contents'||d==='table-cell'||d==='table-column'||d==='table-column-group'||d.indexOf('inline')===0||d.indexOf('ruby')===0)return false;
    if(pcs){
      var pd=pcs.display||'';
      if((pd==='flex'||pd==='inline-flex')&&pcs.flexDirection!=='column'&&pcs.flexDirection!=='column-reverse')return false;
    }
    return true;
  }
  return !!BLOCK_TAGS[el.tagName];
}
function sameVisualRow(prevEl,curEl){
  var po=origMap.get(prevEl),co=origMap.get(curEl);
  if(!isRendered(po)||!isRendered(co))return false;
  var pr=po.getBoundingClientRect(),cr=co.getBoundingClientRect();
  if(pr.height<=0||cr.height<=0)return false;
  return cr.top<pr.bottom-1&&pr.top<cr.bottom-1;
}
function visibleText(node,isPre){
  if(!node||excludedSet.has(node))return '';
  if(node.nodeType===3){
    var val=node.nodeValue||'';
    var pcs=getCS(node.parentNode);
    var ws=pcs?pcs.whiteSpace:(isPre?'pre':'normal');
    if(ws==='pre'||ws==='pre-wrap'||ws==='break-spaces')return val;
    if(ws==='pre-line')return val.replace(/[ \\t\\f\\v]+/g,' ');
    return val.replace(/\\s+/g,' ');
  }
  if(node.nodeType!==1)return '';
  if(node.tagName==='BR')return '\\n';
  var orig=origMap.get(node);
  if(!dirtySet.has(node)&&isRendered(orig)){
    return (orig.innerText||'').replace(/\\r\\n?/g,'\\n');
  }
  var pcs=getCS(node);
  var pws=pcs?pcs.whiteSpace:(isPre?'pre':'normal');
  var preWS=(pws==='pre'||pws==='pre-wrap'||pws==='break-spaces');
  var out='';
  var needNL=false;
  var prevEl=null;
  var prevCell=false;
  for(var ci=0;ci<node.childNodes.length;ci++){
    var ch=node.childNodes[ci];
    if(excludedSet.has(ch))continue;
    if(ch.nodeType===3){
      var sv=visibleText(ch,isPre);
      if(!sv)continue;
      if(!preWS&&!/\\S/.test(sv)){
        if(out&&!out.endsWith('\\n')&&!out.endsWith(' ')&&!needNL){
          var nxt=ch.nextSibling;
          while(nxt&&(excludedSet.has(nxt)||(nxt.nodeType===3&&!/\\S/.test(nxt.nodeValue||''))))nxt=nxt.nextSibling;
          if(nxt&&(nxt.nodeType!==1||!isBlockDisplay(nxt,pcs)))out+=' ';
        }
        continue;
      }
      if(isPre&&needNL&&sv.charAt(0)==='\\n'){
        out+=sv;
        needNL=false;
        continue;
      }
      if(needNL){
        if(!out.endsWith('\\n'))out+='\\n';
        needNL=false;
      }
      out+=sv;
      prevEl=null;
      prevCell=false;
      continue;
    }
    if(ch.nodeType!==1)continue;
    if(ch.tagName==='BR'){
      if(needNL){
        if(!out.endsWith('\\n'))out+='\\n';
        needNL=false;
      }
      out+='\\n';
      prevEl=ch;
      prevCell=false;
      continue;
    }
    var ccs=getCS(ch);
    var cdisp=ccs?ccs.display:'';
    var isCell=(cdisp==='table-cell'||ch.tagName==='TD'||ch.tagName==='TH');
    var isBlk=!isCell&&isBlockDisplay(ch,pcs);
    if(prevEl&&isBlk&&sameVisualRow(prevEl,ch)){
      isBlk=false;
    }
    var ct=visibleText(ch,isPre);
    var chOrig=origMap.get(ch);
    var emptyLine=false;
    if(!ct&&isPre&&isBlk&&isRendered(chOrig)&&chOrig.getBoundingClientRect().height>0){
      ct='\\n';
      emptyLine=true;
    }
    if(!ct&&!emptyLine)continue;
    if(isCell&&prevCell&&out&&!out.endsWith('\\n')&&!out.endsWith('\\t')){
      out+='\\t';
    }else if((isBlk||needNL)&&out){
      if(!out.endsWith('\\n'))out+='\\n';
    }
    needNL=false;
    out+=ct;
    if(isBlk&&!ct.endsWith('\\n'))needNL=true;
    prevEl=ch;
    prevCell=isCell;
  }
  return out;
}
function trimCode(s){
  return String(s||'').replace(/\\r\\n?/g,'\\n').replace(/\\u00a0/g,' ').replace(/[\\u200b\\ufeff]/g,'').replace(/^(?:[ \\t]*\\n)+/,'').replace(/[ \\t\\n]+$/,'');
}
var LANG_SKIP={none:1,nohighlight:1,'no-highlight':1,'default':1,undefined:1,'null':1,notranslate:1,code:1,pre:1,wrap:1,block:1,line:1,lines:1,source:1,highlight:1,frame:1,terminal:1};
function cleanLang(raw){
  var s=String(raw||'').trim().toLowerCase();
  if(!s||LANG_SKIP[s]||!/^[a-z0-9_+.#-]+$/.test(s))return '';
  return s;
}
function langFromEl(el){
  if(!el||el.nodeType!==1)return '';
  var a=el.getAttribute('data-language')||el.getAttribute('data-lang')||el.getAttribute('data-code-language');
  if(a){var ca=cleanLang(a);if(ca)return ca;}
  var cls=typeof el.className==='string'?el.className:'';
  if(!cls)return '';
  var m=cls.match(/(?:^|\\s)(?:language|lang)-([A-Za-z0-9_+.#-]+)/i)
     ||cls.match(/(?:^|\\s)highlight-source-([A-Za-z0-9_+.#-]+)/i)
     ||cls.match(/(?:^|\\s)sourceCode\\s+([A-Za-z0-9_+.#-]+)/i)
     ||cls.match(/brush:\\s*([A-Za-z0-9_+.#-]+)/i);
  if(m){var cm=cleanLang(m[1]);if(cm)return cm;}
  var hm=cls.match(/(?:^|\\s)highlight-([A-Za-z0-9_+.#-]+)/i);
  if(hm){var ch=cleanLang(hm[1]);if(ch)return ch;}
  return '';
}
function detectCodeLang(el){
  var cand=langFromEl(el);
  if(cand)return cand;
  var cd=el.querySelector&&el.querySelector('code');
  if(cd){cand=langFromEl(cd);if(cand)return cand;}
  var p=el.parentElement;
  for(var d=0;d<5&&p;d++,p=p.parentElement){
    if(p.tagName==='ARTICLE'||p.tagName==='MAIN'||p.tagName==='BODY'||p.tagName==='SECTION')break;
    cand=langFromEl(p);
    if(cand)return cand;
  }
  return '';
}
var h1=document.querySelector('article h1,main h1,h1');
var title=(h1&&h1.innerText&&h1.innerText.trim())||document.title||location.hostname||'Article';
var cloneH1=clone.querySelector('h1');
if(cloneH1&&visibleText(cloneH1,false).trim()===title&&cloneH1.parentNode){
  removeNode(cloneH1);
}
var byMeta=document.querySelector('meta[name=\"author\"],[rel=\"author\"],.byline,.author');
var byline=(byMeta&&(byMeta.content||byMeta.innerText)||'').trim().slice(0,120);
var blocks=[];
var walker=clone.querySelectorAll('h1,h2,h3,h4,p,li,blockquote,pre,.CodeMirror-code,.cm-content');
for(var i=0;i<walker.length;i++){
  var n=walker[i];
  if(n.parentElement&&n.parentElement.closest&&n.parentElement.closest('blockquote,li,pre,.CodeMirror-code,.cm-content'))continue;
  var rawTag=n.tagName.toLowerCase();
  var isPre=(rawTag==='pre'||(n.matches&&n.matches('.CodeMirror-code,.cm-content')));
  if(isPre&&isGutterCodeNode(n))continue;
  if(isPre)markUnselectableInCode(n);
  var t=isPre?trimCode(visibleText(n,true)):visibleText(n,false).trim();
  if(!t)continue;
  var links=[];
  if(!isPre){
    var la=n.querySelectorAll('a[href]');
    for(var j=0;j<la.length;j++){
      var lt=visibleText(la[j],false).trim();
      if(lt&&la[j].href)links.push({text:lt,href:la[j].href});
    }
  }
  var blk={tag:isPre?'pre':rawTag,text:t,links:links};
  if(isPre){
    var lang=detectCodeLang(origMap.get(n)||n);
    if(lang)blk.lang=lang;
  }
  blocks.push(blk);
}
if(!blocks.length){
  var rawTxt=visibleText(clone,false).trim();
  if(rawTxt)blocks.push({tag:'p',text:rawTxt,links:[]});
}
if(renderOverlay){
  var ov=document.createElement('div');
  ov.id='__egfx_reader_root';
  ov.style.cssText='position:fixed;inset:0;z-index:2147483640;overflow:auto;'
    +'background:'+theme.bg+';color:'+theme.fg+';'
    +'color-scheme:'+(theme.dark?'dark':'light')+';'
    +'font:18px/1.72 '+theme.fontBody+';'
    +'padding:42px 24px 80px;box-sizing:border-box;';
  var rcss=document.createElement('style');
  rcss.id='__egfx_reader_css';
  rcss.textContent=''
    +'#__egfx_reader_root{color-scheme:'+(theme.dark?'dark':'light')+'!important;'
    +(theme.dark?'scrollbar-color:#546e7a '+theme.bg+'!important;':'')+'}'
    +'#__egfx_reader_root header,#__egfx_reader_root header *{'
    +'background:transparent!important;background-image:none!important;border-color:'+theme.border+'!important;box-shadow:none!important;}'
    +'#__egfx_reader_root header h1{color:'+theme.fg+'!important;}'
    +'#__egfx_reader_root .__egfx_reader_body,#__egfx_reader_root .__egfx_reader_body *{'
    +'background:transparent!important;background-color:transparent!important;background-image:none!important;'
    +'color:inherit!important;border-color:'+theme.border+'!important;'
    +'box-shadow:none!important;float:none!important;position:static!important;'
    +'max-width:100%%!important;box-sizing:border-box!important;}'
    +'#__egfx_reader_root .__egfx_reader_body *::before,#__egfx_reader_root .__egfx_reader_body *::after{'
    +'background:transparent!important;background-image:none!important;}'
    +'#__egfx_reader_root .__egfx_reader_body a,#__egfx_reader_root .__egfx_reader_body a *{color:'+theme.accent+'!important;}'
    +'#__egfx_reader_root .__egfx_reader_body p{margin:0 0 1.05em!important;}'
    +'#__egfx_reader_root .__egfx_reader_body h2,#__egfx_reader_root .__egfx_reader_body h3{margin:1.5em 0 0.6em!important;line-height:1.3!important;}'
    +'#__egfx_reader_root .__egfx_reader_body table{width:100%%!important;border-collapse:collapse!important;margin:1.2em 0!important;display:table!important;}'
    +'#__egfx_reader_root .__egfx_reader_body th,#__egfx_reader_root .__egfx_reader_body td{border:1px solid '+theme.border+'!important;padding:8px 10px!important;text-align:left!important;}'
    +'#__egfx_reader_root .__egfx_reader_body th{background:'+theme.surface+'!important;}'
    +'#__egfx_reader_root .__egfx_reader_body pre,#__egfx_reader_root .__egfx_reader_body code{font-family:'+theme.fontMono+'!important;background:'+theme.surface+'!important;border-radius:4px!important;}'
    +'#__egfx_reader_root .__egfx_reader_body pre{padding:12px 14px!important;overflow-x:auto!important;}'
    +'#__egfx_reader_root .__egfx_reader_body code{padding:1px 5px!important;}'
    +'#__egfx_reader_root .__egfx_reader_body pre code{padding:0!important;background:transparent!important;}'
    +'#__egfx_reader_root .__egfx_reader_body blockquote{margin:1em 0!important;padding:4px 0 4px 16px!important;border-left:3px solid '+theme.accent+'!important;color:'+theme.muted+'!important;}'
    +'#__egfx_reader_root .__egfx_reader_body img{height:auto!important;border-radius:6px!important;margin:0.8em 0!important;}';
  ov.appendChild(rcss);
  var inner=document.createElement('article');
  inner.style.cssText='max-width:68ch;margin:0 auto;';
  var hdr=document.createElement('header');
  hdr.style.cssText='border-bottom:1px solid '+theme.border+';padding-bottom:16px;margin-bottom:24px;';
  var hEl=document.createElement('h1');
  hEl.style.cssText='margin:0 0 8px;font-size:1.7em;line-height:1.25;';
  hEl.textContent=title;
  hdr.appendChild(hEl);
  var meta=document.createElement('div');
  meta.style.cssText='font-size:0.8em;color:'+theme.muted+';';
  meta.textContent=(byline?(byline+' · '):'')+(location.hostname||location.href)+' · Press R to exit Reader Mode';
  hdr.appendChild(meta);
  inner.appendChild(hdr);
  var body=document.createElement('div');
  body.className='__egfx_reader_body';
  body.innerHTML=clone.innerHTML;
  var styled=body.querySelectorAll('[style],[bgcolor],[width]');
  for(var i=0;i<styled.length;i++){
    styled[i].removeAttribute('bgcolor');
    if(styled[i].tagName!=='IMG')styled[i].removeAttribute('width');
    styled[i].style.color='';styled[i].style.background='';styled[i].style.backgroundColor='';styled[i].style.float='';styled[i].style.width='';
  }
  var imgs=body.querySelectorAll('img');
  for(var i=0;i<imgs.length;i++){imgs[i].style.maxWidth='100%%';imgs[i].style.height='auto';}
  var pres=body.querySelectorAll('pre,code');
  for(var i=0;i<pres.length;i++){pres[i].style.fontFamily=theme.fontMono;pres[i].style.overflowX='auto';}
  var as=body.querySelectorAll('a');
  for(var i=0;i<as.length;i++){as[i].style.color=theme.accent;}
  inner.appendChild(body);
  ov.appendChild(inner);
  document.documentElement.setAttribute('data-egfx-reader','1');
  document.documentElement.style.overflow='hidden';
  (document.body||document.documentElement).appendChild(ov);
  if(window.__egfxBridge){window.__egfxBridge.applyDarkMode('light','native');}
  return JSON.stringify({active:true,title:title,byline:byline,blocks:blocks.length});
}
return JSON.stringify({active:false,title:title,byline:byline,url:location.href,blocks:blocks});
})(%s,%s);"
   (if render-overlay "true" "false")
   (json-encode theme-plist)))

(defun egfx-browser--render-reader-emacs-buffer (data)
  "Render extracted reader DATA plist inside a native Emacs buffer."
  (let* ((title (or (plist-get data :title) "Article"))
         (byline (or (plist-get data :byline) ""))
         (url (or (plist-get data :url) ""))
         (blocks (plist-get data :blocks))
         (buf (get-buffer-create (format "*Browser Reader: %s*" title))))
    (with-current-buffer buf
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert (propertize title 'face '(:height 1.35 :weight bold)) "\n")
        (when (not (string-empty-p byline))
          (insert (propertize byline 'face 'shadow) "\n"))
        (when (not (string-empty-p url))
          (insert (propertize url 'face 'link) "\n"))
        (insert (propertize (make-string 68 ?─) 'face 'shadow) "\n\n")
        (dolist (blk blocks)
          (let ((tag (or (plist-get blk :tag) "p"))
                (txt (or (plist-get blk :text) ""))
                (links (plist-get blk :links)))
            (pcase tag
              ((or "h1" "h2" "h3" "h4")
               (insert (propertize txt 'face '(:weight bold :height 1.12)) "\n\n"))
              ("li"
               (insert "  • " txt "\n"))
              ("blockquote"
               (insert (propertize (concat "  │ " txt) 'face 'font-lock-doc-face) "\n\n"))
              ("pre"
               (insert (propertize txt 'face 'fixed-pitch) "\n\n"))
              (_
               (let ((start (point)))
                 (insert txt "\n\n")
                 (save-excursion
                   (fill-region start (point))))))
            (dolist (lk links)
              (let ((href (plist-get lk :href))
                    (ltxt (plist-get lk :text)))
                (when (and (stringp href) (not (string-empty-p href))
                           (string-prefix-p "http" href))
                  (insert "    ")
                  (insert-text-button
                   (format "[%s]" (if (and (stringp ltxt) (not (string-empty-p ltxt)))
                                      ltxt href))
                   'action (lambda (_btn) (egfx-browser-open href))
                   'help-echo href
                   'follow-link t)
                  (insert "\n")))))))
      (special-mode)
      (visual-line-mode 1)
      (goto-char (point-min))
      (display-buffer buf))
    buf))

(defun egfx-browser-reader-mode (&optional in-emacs)
  "Toggle distraction-free Reader Mode on the current web page.
Without prefix arg, renders a theme-matched in-place Reader overlay inside the
WebView (call again to restore the original page cleanly).  With prefix arg
IN-EMACS (`C-u R'), extracts the article into a native Emacs buffer."
  (interactive "P")
  (egfx-browser--ensure-buffer)
  (let* ((buf (current-buffer))
         (emacs-dark (egfx-browser--emacs-dark-p buf))
         (dark (or emacs-dark
                   (eq (egfx-browser--dark-mode-effective buf) 'dark)))
         (bg (if (eq (and emacs-dark t) (and dark t))
                 (egfx-browser--safe-css-color
                  (face-background 'default nil t)
                  (if dark "#16181d" "#fafaf9"))
               (if dark "#16181d" "#fafaf9")))
         (fg (if (eq (and emacs-dark t) (and dark t))
                 (egfx-browser--safe-css-color
                  (face-foreground 'default nil t)
                  (if dark "#e5e7eb" "#1c1917"))
               (if dark "#e5e7eb" "#1c1917")))
         (theme (list :bg bg
                      :fg fg
                      :dark (if dark t :json-false)
                      :surface (if dark "rgba(255,255,255,0.06)" "rgba(0,0,0,0.04)")
                      :muted (if dark "#9ca3af" "#57534e")
                      :accent (if dark "#60a5fa" "#2563eb")
                      :border (if dark "rgba(255,255,255,0.14)" "rgba(0,0,0,0.12)")
                      :fontBody (egfx-browser--font-body-stack)
                      :fontMono (egfx-browser--font-mono-stack))))
    (egfx-browser-eval-js
     (egfx-browser--reader-extract-script (not in-emacs) theme)
     (lambda (ok val)
       (when (buffer-live-p buf)
         (with-current-buffer buf
           (let ((res (and ok (stringp val) (not (string-empty-p val))
                           (ignore-errors
                             (json-parse-string val
                                                :object-type 'plist
                                                :array-type 'list)))))
             (cond
              ((not (listp res))
               (egfx-browser--notify "Reader Mode failed to extract page content"))
              (in-emacs
               (egfx-browser--render-reader-emacs-buffer res)
               (egfx-browser--notify "Opened article in Emacs Reader buffer"))
              (t
               (setq egfx-browser--reader-active (eq (plist-get res :active) t))
               (unless egfx-browser--reader-active
                 (egfx-browser--enhance-sync-buffer buf t t))
               (when (and egfx-browser--canvas
                          (stringp egfx-browser--find-query)
                          (not (string-empty-p egfx-browser--find-query)))
                 (egfx-browser--call egfx-browser--canvas 'find
                                     egfx-browser--find-query nil
                                     (and egfx-browser--find-case-sensitive t)))
               (egfx-browser--refresh-chrome)
               (egfx-browser--notify "Reader Mode %s"
                                     (if egfx-browser--reader-active "enabled" "disabled")))))))))))

(provide 'egfx-browser-enhance)
;;; egfx-browser-enhance.el ends here
