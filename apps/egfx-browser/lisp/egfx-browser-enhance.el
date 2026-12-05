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

(defvar egfx-browser--canvas)
(defvar egfx-browser--url)
(defvar egfx-browser--title)
(defvar egfx-browser--private)
(defvar egfx-browser--profile-dir)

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

(defcustom egfx-browser-dark-mode 'auto
  "Dark mode policy for web pages rendered in `egfx-browser'.
`auto' follows the current Emacs frame theme polarity, `always' forces dark
mode, and `never' disables dark mode overrides."
  :type '(choice (const :tag "Follow Emacs theme" auto)
                 (const :tag "Always dark" always)
                 (const :tag "Never dark" never))
  :group 'egfx-browser)

(defcustom egfx-browser-dark-mode-stylesheet t
  "When non-nil, apply an adaptive dark stylesheet to light-only web pages.
Pages that already render dark backgrounds or native `prefers-color-scheme:
dark' themes are left untouched."
  :type 'boolean
  :group 'egfx-browser)

;; ---------------------------------------------------------------------------
;; Buffer-local Enhancement State
;; ---------------------------------------------------------------------------

(defvar-local egfx-browser--dark-mode-override nil
  "Buffer-local dark mode override (`dark', `light', or nil) for private tabs.")

(defvar-local egfx-browser--reader-active nil
  "Non-nil while the in-place Reader Mode overlay is active in this buffer.")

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

(defun egfx-browser--all-userscripts ()
  "Return combined list of configured and disk-discovered UserScripts."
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
    (let ((dir (and (stringp egfx-browser-userscripts-directory)
                    (expand-file-name egfx-browser-userscripts-directory))))
      (when (and dir (file-directory-p dir))
        (dolist (f (sort (directory-files dir t "\\.user\\.js\\'") #'string<))
          (when-let* ((parsed (egfx-browser--parse-user-file f 'script)))
            (push parsed out)))))
    (nreverse out)))

(defun egfx-browser--all-userstyles ()
  "Return combined list of configured and disk-discovered UserStyles."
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
    (let ((dir (and (stringp egfx-browser-userscripts-directory)
                    (expand-file-name egfx-browser-userscripts-directory))))
      (when (and dir (file-directory-p dir))
        (dolist (f (sort (directory-files dir t "\\.user\\.css\\'") #'string<))
          (when-let* ((parsed (egfx-browser--parse-user-file f 'style)))
            (push parsed out)))))
    (nreverse out)))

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

(defun egfx-browser--compile-user-bundles (&optional dark-mode use-dark-sheet)
  "Compile `(START-JS . END-JS)' native injection bundles.
Includes enabled UserStyles, UserScripts, and optional DARK-MODE (`dark',
`light', or `auto') initialization at `document-start'."
  (let ((start-parts nil)
        (end-parts nil)
        (idx 0))
    (when (memq dark-mode '(dark light))
      (push (format "try{if(window.__egfxBridge)window.__egfxBridge.applyDarkMode(%s,%s);}catch(e){}"
                    (json-encode (symbol-name dark-mode))
                    (if use-dark-sheet "true" "false"))
            start-parts))
    (dolist (st (egfx-browser--all-userstyles))
      (when (plist-get st :enabled)
        (cl-incf idx)
        (push (format "if(%s){try{if(window.__egfxBridge)window.__egfxBridge.setStyle(%s,%s);}catch(e){}}"
                      (egfx-browser--js-match-guard (plist-get st :match)
                                                    (plist-get st :exclude))
                      (json-encode (format "us_%d" idx))
                      (json-encode (plist-get st :css)))
              start-parts)))
    (dolist (sc (egfx-browser--all-userscripts))
      (when (plist-get sc :enabled)
        (let ((snippet (format "if(%s){try{(function(){\n%s\n})();}catch(e){console.error('UserScript %s:',e);}}"
                               (egfx-browser--js-match-guard (plist-get sc :match)
                                                             (plist-get sc :exclude))
                               (plist-get sc :code)
                               (replace-regexp-in-string "['\\\\]" "" (or (plist-get sc :name) "")))))
          (if (eq (plist-get sc :run-at) 'document-start)
              (push snippet start-parts)
            (push snippet end-parts)))))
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

;; ---------------------------------------------------------------------------
;; Adaptive Dark Mode State & Synchronization
;; ---------------------------------------------------------------------------

(defun egfx-browser--emacs-dark-p ()
  "Return non-nil when the current Emacs frame uses a dark background theme."
  (eq (frame-parameter nil 'background-mode) 'dark))

(defun egfx-browser--dark-mode-site-override (url &optional buffer)
  "Return per-origin dark mode override (`dark', `light', or nil) for URL."
  (let* ((buf (or buffer (and (derived-mode-p 'egfx-browser-mode) (current-buffer))))
         (priv (and buf (buffer-live-p buf)
                    (buffer-local-value 'egfx-browser--private buf))))
    (cond
     (priv
      (and buf (buffer-live-p buf)
           (buffer-local-value 'egfx-browser--dark-mode-override buf)))
     ((egfx-browser--store-trackable-url-p url)
      (let* ((egfx-browser--store-dir-override
              (and buf (buffer-live-p buf)
                   (buffer-local-value 'egfx-browser--profile-dir buf)))
             (orig (egfx-browser--origin-of url))
             (raw (ignore-errors (egfx-browser--store-site-pref-get orig 'dark-mode))))
        (cond
         ((or (eq raw 'dark) (equal raw "dark")) 'dark)
         ((or (eq raw 'light) (equal raw "light")) 'light)
         (t nil))))
     (t nil))))

(defun egfx-browser--dark-mode-effective (&optional buffer)
  "Return effective color scheme (`dark' or `light') for BUFFER."
  (let* ((buf (or buffer (and (derived-mode-p 'egfx-browser-mode) (current-buffer))))
         (url (and buf (buffer-live-p buf)
                   (buffer-local-value 'egfx-browser--url buf)))
         (override (egfx-browser--dark-mode-site-override url buf)))
    (cond
     (override override)
     ((eq egfx-browser-dark-mode 'always) 'dark)
     ((eq egfx-browser-dark-mode 'never) 'light)
     ((egfx-browser--emacs-dark-p) 'dark)
     (t 'light))))

(defun egfx-browser--enhance-sync-buffer (buffer &optional apply-live)
  "Push UserScripts, UserStyles, and dark mode configuration to BUFFER.
When APPLY-LIVE is non-nil, also updates the currently loaded page immediately."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (when (and (derived-mode-p 'egfx-browser-mode) egfx-browser--canvas)
        (let* ((scheme (egfx-browser--dark-mode-effective buffer))
               (use-sheet (and (eq scheme 'dark) egfx-browser-dark-mode-stylesheet))
               (bundles (egfx-browser--compile-user-bundles scheme use-sheet)))
          (egfx-browser--call egfx-browser--canvas 'set-color-scheme (symbol-name scheme))
          (egfx-browser--call egfx-browser--canvas 'set-user-scripts
                              (car bundles) (cdr bundles))
          (when apply-live
            (egfx-browser-eval-js
             (format "window.__egfxBridge&&window.__egfxBridge.applyDarkMode(%s,%s);"
                     (json-encode (symbol-name scheme))
                     (if use-sheet "true" "false")))
            ;; Re-apply matching UserStyles live without reload.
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
          (egfx-browser--refresh-chrome)
          scheme)))))

(defun egfx-browser--enhance-sync-all (&optional apply-live)
  "Synchronize UserScripts, UserStyles, and dark mode across all live tabs."
  (when (fboundp 'egfx-browser--all-buffers)
    (dolist (buf (egfx-browser--all-buffers))
      (egfx-browser--enhance-sync-buffer buf apply-live))))

(defun egfx-browser--on-theme-change (&rest _args)
  "Re-sync browser dark mode when Emacs theme polarity changes."
  (when (eq egfx-browser-dark-mode 'auto)
    (egfx-browser--enhance-sync-all t)))

(when (boundp 'enable-theme-functions)
  (add-hook 'enable-theme-functions #'egfx-browser--on-theme-change))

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
    (egfx-browser--enhance-sync-all t)
    (when (called-interactively-p 'any)
      (message "Added UserStyle \"%s\"" (plist-get entry :name)))
    entry))

(defun egfx-browser-userscripts-reload ()
  "Re-scan UserScripts/UserStyles and re-sync all open `egfx-browser' tabs."
  (interactive)
  (let ((scripts (egfx-browser--all-userscripts))
        (styles (egfx-browser--all-userstyles)))
    (egfx-browser--enhance-sync-all t)
    (when (called-interactively-p 'any)
      (message "Reloaded %d UserScript(s) and %d UserStyle(s)"
               (length scripts) (length styles)))
    (list :scripts (length scripts) :styles (length styles))))

(defun egfx-browser-userscripts ()
  "Display configured and disk-discovered UserScripts and UserStyles."
  (interactive)
  (let ((scripts (egfx-browser--all-userscripts))
        (styles (egfx-browser--all-userstyles)))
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
      (display-buffer (current-buffer)))
    (list :scripts scripts :styles styles)))

(defun egfx-browser-dark-mode-toggle (&optional global)
  "Toggle adaptive dark mode for the current site, or cycle globally if GLOBAL."
  (interactive "P")
  (if global
      (let ((next (pcase egfx-browser-dark-mode
                    ('auto 'always)
                    ('always 'never)
                    (_ 'auto))))
        (setq egfx-browser-dark-mode next)
        (egfx-browser--enhance-sync-all t)
        (when (called-interactively-p 'any)
          (message "Global browser dark mode: %s" next))
        next)
    (egfx-browser--ensure-buffer)
    (let* ((cur (egfx-browser--dark-mode-effective (current-buffer)))
           (next (if (eq cur 'dark) 'light 'dark)))
      (if (or egfx-browser--private
              (not (egfx-browser--store-trackable-url-p egfx-browser--url)))
          (setq egfx-browser--dark-mode-override next)
        (let ((egfx-browser--store-dir-override egfx-browser--profile-dir))
          (egfx-browser--store-site-pref-set
           (egfx-browser--origin-of egfx-browser--url)
           'dark-mode (symbol-name next))))
      (egfx-browser--enhance-sync-buffer (current-buffer) t)
      (when (called-interactively-p 'any)
        (message "Site dark mode (%s): %s"
                 (egfx-browser--origin-of egfx-browser--url) next))
      next)))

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
  if(c.id==='__egfx_reader_root'||c.id==='__egfx_hints_layer')continue;
  var tl=textLen(c);
  if(tl<80)continue;
  var s=scoreNode(c);
  if(s>bestScore){bestScore=s;best=c;}
}
if(!best)best=document.body||document.documentElement;
var clone=best.cloneNode(true);
var junk=clone.querySelectorAll('script,style,noscript,iframe,nav,footer,aside,form,button,input,select,.ad,.ads,[class*=\"sidebar\"],[class*=\"comment\"],[class*=\"share\"],[id*=\"__egfx_\"]');
for(var i=0;i<junk.length;i++){if(junk[i].parentNode)junk[i].parentNode.removeChild(junk[i]);}
var h1=document.querySelector('article h1,main h1,h1');
var title=(h1&&h1.innerText&&h1.innerText.trim())||document.title||location.hostname||'Article';
var cloneH1=clone.querySelector('h1');
if(cloneH1&&(cloneH1.innerText||'').trim()===title&&cloneH1.parentNode){
  cloneH1.parentNode.removeChild(cloneH1);
}
var byMeta=document.querySelector('meta[name=\"author\"],[rel=\"author\"],.byline,.author');
var byline=(byMeta&&(byMeta.content||byMeta.innerText)||'').trim().slice(0,120);
var blocks=[];
var walker=clone.querySelectorAll('h1,h2,h3,h4,p,li,blockquote,pre');
for(var i=0;i<walker.length;i++){
  var n=walker[i],t=(n.innerText||'').trim();
  if(!t)continue;
  var links=[];
  var la=n.querySelectorAll('a[href]');
  for(var j=0;j<la.length;j++){
    var lt=(la[j].innerText||'').trim();
    if(lt&&la[j].href)links.push({text:lt,href:la[j].href});
  }
  blocks.push({tag:n.tagName.toLowerCase(),text:t,links:links});
}
if(!blocks.length){
  var rawTxt=(clone.innerText||'').trim();
  if(rawTxt)blocks.push({tag:'p',text:rawTxt,links:[]});
}
if(renderOverlay){
  var ov=document.createElement('div');
  ov.id='__egfx_reader_root';
  ov.style.cssText='position:fixed;inset:0;z-index:2147483640;overflow:auto;'
    +'background:'+theme.bg+';color:'+theme.fg+';'
    +'font:18px/1.72 \"PragmataPro\",\"LXGW WenKai\",\"PingFang SC\",-apple-system,Georgia,serif;'
    +'padding:42px 24px 80px;box-sizing:border-box;';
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
  var imgs=body.querySelectorAll('img');
  for(var i=0;i<imgs.length;i++){imgs[i].style.maxWidth='100%%';imgs[i].style.height='auto';}
  var pres=body.querySelectorAll('pre,code');
  for(var i=0;i<pres.length;i++){pres[i].style.fontFamily='\"PragmataPro\",\"LXGW WenKai Mono\",ui-monospace,monospace';pres[i].style.overflowX='auto';}
  var as=body.querySelectorAll('a');
  for(var i=0;i<as.length;i++){as[i].style.color=theme.accent;}
  inner.appendChild(body);
  ov.appendChild(inner);
  document.documentElement.setAttribute('data-egfx-reader','1');
  document.documentElement.style.overflow='hidden';
  (document.body||document.documentElement).appendChild(ov);
  if(window.__egfxBridge)window.__egfxBridge.removeStyle('dark_mode');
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
         (bg (egfx-browser--safe-css-color
              (face-background 'default nil t)
              (if (egfx-browser--emacs-dark-p) "#16181d" "#fafaf9")))
         (dark (or (egfx-browser--emacs-dark-p)
                   (eq (egfx-browser--dark-mode-effective buf) 'dark)))
         (theme (list :bg bg
                      :fg (egfx-browser--safe-css-color
                           (face-foreground 'default nil t)
                           (if dark "#e5e7eb" "#1c1917"))
                      :muted (if dark "#9ca3af" "#57534e")
                      :accent (if dark "#60a5fa" "#2563eb")
                      :border (if dark "rgba(255,255,255,0.14)" "rgba(0,0,0,0.12)"))))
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
               (message "Reader Mode failed to extract page content"))
              (in-emacs
               (egfx-browser--render-reader-emacs-buffer res)
               (message "Opened article in Emacs Reader buffer"))
              (t
               (setq egfx-browser--reader-active (eq (plist-get res :active) t))
               (unless egfx-browser--reader-active
                 (egfx-browser--enhance-sync-buffer buf t))
               (egfx-browser--refresh-chrome)
               (message "Reader Mode %s"
                        (if egfx-browser--reader-active "enabled" "disabled")))))))))))

(provide 'egfx-browser-enhance)
;;; egfx-browser-enhance.el ends here
