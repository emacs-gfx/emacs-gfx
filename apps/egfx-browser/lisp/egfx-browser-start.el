;;; egfx-browser-start.el --- Built-in offline start page for egfx-browser -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Theme-adaptive offline start page (`about:start') for `egfx-browser'.
;; Renders a clean search/address bar with engine prefix chips, a one-click
;; previous-session restore banner when restorable tabs exist, bookmarked
;; shortcuts, frequently visited sites, and active-keymap shortcuts without
;; making external network requests.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'subr-x)
(require 'egfx)
(require 'egfx-browser-backend)
(require 'egfx-browser-store)
(require 'egfx-browser-favicon)
(require 'egfx-browser-omnibar)

(defvar egfx-browser--url)
(defvar egfx-browser--title)
(defvar egfx-browser--canvas)
(defvar egfx-browser--private)
(defvar egfx-browser--profile-name)
(defvar egfx-browser--profile-dir)
(defvar egfx-browser--loading)
(defvar egfx-browser--last-error)
(defvar egfx-browser--error-url)
(defvar egfx-browser--error-page-active)
(defvar egfx-browser--inline-html-active)
(defvar egfx-browser--startup-session-checked)
(defvar egfx-browser-keymap-style)
(defvar egfx-browser-search-engines)

(declare-function egfx-browser--all-buffers "egfx-browser-app" ())
(declare-function egfx-browser--safe-css-color "egfx-browser-app" (color fallback))
(declare-function egfx-browser--html-escape "egfx-browser-app" (str))
(declare-function egfx-browser--short-host "egfx-browser-app" (url))
(declare-function egfx-browser--normalize-target "egfx-browser-app" (input))
(declare-function egfx-browser--update-buffer-name "egfx-browser-app" ())
(declare-function egfx-browser--refresh-chrome "egfx-browser-app" ())
(declare-function egfx-browser--defer-interactive "egfx-browser-app" (buffer fn &optional on-abort))
(declare-function egfx-browser--open-with-options "egfx-browser-app"
                  (url-or-query &rest args))
(declare-function egfx-browser-goto "egfx-browser-app" (url-or-query))
(declare-function egfx-browser-bookmarks "egfx-browser-library" (&optional full-buffer))
(declare-function egfx-browser-history "egfx-browser-library" (&optional full-buffer))
(declare-function egfx-browser-import-browser-bookmarks "egfx-browser-import" (&optional browser profile))
(declare-function egfx-browser-menu "egfx-browser-menu" ())
(declare-function egfx-browser--active-session "egfx-browser-session" (&optional ensure))
(declare-function egfx-browser--session-mark-dirty "egfx-browser-session" (&optional immediate))
(declare-function egfx-browser--chrome-palette "egfx-browser-tabs" ())
(declare-function egfx-browser--color-luminance "egfx-browser-tabs" (color))
(declare-function egfx-browser--restore-session-entries "egfx-browser-tabs"
                  (entries &optional background-only skip-existing))
(declare-function egfx-browser--tabs-refresh-buffer "egfx-browser-tabs" ())
(declare-function egfx-browser--close-buffer "egfx-browser-tabs" (buf))
(declare-function egfx-browser--active-browser-buffer "egfx-browser-tabs" ())

;; ---------------------------------------------------------------------------
;; Single Source of Truth: Start Page URL & Session-Banner State
;; ---------------------------------------------------------------------------

(defconst egfx-browser--start-page-url "about:start"
  "Internal URL representing the built-in offline `egfx-browser' start page.")

(defconst egfx-browser--start-page-title "New Tab"
  "Default display title for the built-in offline `egfx-browser' start page.")

(defconst egfx-browser--start-max-bookmarks 8
  "Maximum number of bookmark tiles rendered on the built-in start page.")

(defconst egfx-browser--start-max-history 8
  "Maximum number of frequent/recent history items rendered on the start page.")

(defvar egfx-browser--start-session-dismissed nil
  "Non-nil after the user dismisses the start-page session-restore banner.")

(defun egfx-browser--start-page-url-p (url)
  "Return non-nil when URL targets the built-in offline start page."
  (and (stringp url)
       (string-equal-ignore-case (string-trim url) egfx-browser--start-page-url)))

;; ---------------------------------------------------------------------------
;; Data Collection (Offline, Zero Network Requests)
;; ---------------------------------------------------------------------------

(defun egfx-browser--start-restorable-session (&optional buffer)
  "Return restorable session plist for BUFFER, or nil if none applies.
Returns `(:name SID :entries ENTRIES :count N)' when saved tabs belonging to
the current active session are not yet open, or nil for private tabs, when
dismissed, or when all saved tabs are already open.  Never crosses workspace
or local/remote boundaries."
  (let* ((buf (or (and (buffer-live-p buffer) buffer) (current-buffer)))
         (priv (and (buffer-live-p buf)
                    (buffer-local-value 'egfx-browser--private buf))))
    (unless (or priv egfx-browser--start-session-dismissed)
      (let* ((sid (if (fboundp 'egfx-browser--active-session)
                      (egfx-browser--active-session)
                    "default"))
             (remote-p (egfx-browser--store-remote-session-p sid))
             (entries (ignore-errors (egfx-browser--store-session-load sid))))
        (when (consp entries)
          (let ((open-urls (make-hash-table :test #'equal)))
            (when (fboundp 'egfx-browser--all-buffers)
              (dolist (b (egfx-browser--all-buffers))
                (when (and (buffer-live-p b)
                           (not (buffer-local-value 'egfx-browser--private b)))
                  (let ((u (buffer-local-value 'egfx-browser--url b)))
                    (when (and (stringp u)
                               (not (string-empty-p u))
                               (not (egfx-browser--start-page-url-p u)))
                      (puthash u t open-urls))))))
            (let ((missing
                   (cl-remove-if
                    (lambda (e)
                      (let ((u (plist-get e :url))
                            (p (plist-get e :profile)))
                        (or (not (stringp u))
                            (string-empty-p u)
                            (string= u "about:blank")
                            (egfx-browser--start-page-url-p u)
                            (and (not remote-p)
                                 (egfx-browser--store-remote-profile-p p))
                            (gethash u open-urls))))
                    entries)))
              (when missing
                (list :name sid
                      :entries missing
                      :count (length missing))))))))))

(defun egfx-browser--start-cached-favicon-data-uri (host &optional dark-p)
  "Return cached theme-adapted local favicon `(DATA-URI . STYLE)' for HOST."
  (when (and (stringp host) (not (string-empty-p host))
             (fboundp 'egfx-browser--favicon-disk-path))
    (when-let* ((disk (ignore-errors (egfx-browser--favicon-disk-path host)))
                (raw-path (car disk))
                (raw-type (cdr disk))
                (adapted (if (and (eq raw-type 'png)
                                  (fboundp 'egfx-browser--favicon-adapt-png))
                             (ignore-errors (egfx-browser--favicon-adapt-png raw-path dark-p))
                           (list :path raw-path :style 'normal)))
                (path (or (plist-get adapted :path) raw-path))
                (style (or (plist-get adapted :style) 'normal))
                (type (if (string-suffix-p ".png" (downcase path)) 'png raw-type))
                (attrs (file-attributes path))
                (size (file-attribute-size attrs))
                ((and (numberp size) (> size 8) (<= size 65536)))
                (mime (pcase type
                        ('png "image/png")
                        ('svg "image/svg+xml")
                        ('jpeg "image/jpeg")
                        ('gif "image/gif")
                        ('webp "image/webp")
                        ('ico "image/x-icon")
                        (_ nil))))
      (ignore-errors
        (let ((raw (with-temp-buffer
                     (set-buffer-multibyte nil)
                     (insert-file-contents-literally path)
                     (buffer-string))))
          (cons (concat "data:" mime ";base64," (base64-encode-string raw t))
                style))))))

(defun egfx-browser--start-badge-html (host &optional private-p dark-p)
  "Return HTML snippet for HOST's theme-adapted favicon or letter badge."
  (let* ((clean (if (stringp host)
                    (replace-regexp-in-string "\\`www\\." "" (downcase (string-trim host)))
                  ""))
         (pair (unless private-p
                 (egfx-browser--start-cached-favicon-data-uri clean dark-p)))
         (uri (car pair))
         (style (cdr pair)))
    (if uri
        (format "<span class='tile-ico%s'><img src='%s' alt='' width='18' height='18'></span>"
                (pcase style
                  ('dark-opaque " tile-ico-rim-dark")
                  ('light-opaque " tile-ico-rim-light")
                  (_ ""))
                (egfx-browser--html-escape uri))
      (let* ((ch (if (string-match "[a-z0-9]" clean)
                     (upcase (match-string 0 clean))
                   "W"))
             (colors (if (boundp 'egfx-browser--favicon-badge-colors)
                         egfx-browser--favicon-badge-colors
                       '("#3b82f6" "#10b981" "#f59e0b" "#8b5cf6" "#ec4899")))
             (idx (mod (abs (sxhash-equal (if (string-empty-p clean) "web" clean)))
                       (length colors)))
             (col (nth idx colors)))
        (format "<span class='tile-ico tile-letter' style='background:%s'>%s</span>"
                col (egfx-browser--html-escape ch))))))

(defun egfx-browser--start-shortcuts ()
  "Return concise `(KEY . LABEL)' pairs for `egfx-browser-keymap-style'."
  (if (eq (bound-and-true-p egfx-browser-keymap-style) 'vimium)
      '(("o" . "Address bar")
        ("s-k" . "Switcher")
        ("i" . "Type in page")
        ("f" . "Link hints")
        ("b" . "Bookmarks")
        ("g h" . "History")
        ("?" . "Shortcuts"))
    '(("o" . "Address bar")
      ("s-k" . "Switcher")
      ("i" . "Search box")
      ("f" . "Link hints")
      ("B" . "Bookmarks")
      ("H" . "History")
      ("?" . "Shortcuts"))))

(defun egfx-browser--start-entry-title (title url)
  "Return a clean display title for an entry with TITLE and URL."
  (let ((ttl (string-trim (or title ""))))
    (if (not (string-empty-p ttl))
        ttl
      (egfx-browser--short-host url))))

;; ---------------------------------------------------------------------------
;; HTML Rendering (Theme-Adaptive, Responsive, Self-Contained)
;; ---------------------------------------------------------------------------

(defun egfx-browser--start-page-html (&optional buffer)
  "Build theme-adaptive offline HTML for the `egfx-browser' start page."
  (let* ((buf (or (and (buffer-live-p buffer) buffer) (current-buffer)))
         (priv (and (buffer-live-p buf)
                    (buffer-local-value 'egfx-browser--private buf)))
         (pname (or (and (buffer-live-p buf)
                         (buffer-local-value 'egfx-browser--profile-name buf))
                    "default"))
         (pdir (and (buffer-live-p buf)
                    (buffer-local-value 'egfx-browser--profile-dir buf)))
         (egfx-browser--store-dir-override pdir)
         (pal (if (fboundp 'egfx-browser--chrome-palette)
                  (egfx-browser--chrome-palette)
                nil))
         (dark (if pal
                   (and (plist-get pal :dark) t)
                 (eq (frame-parameter nil 'background-mode) 'dark)))
         (explicit-theme (and (boundp 'egfx-browser-chrome-theme)
                              (memq egfx-browser-chrome-theme '(dark light chrome))))
         (bg (if explicit-theme
                 (if dark "#1c2128" "#f6f8fa")
               (egfx-browser--safe-css-color
                (face-background 'default nil t)
                (if dark "#16181d" "#f6f8fa"))))
         (fg (if explicit-theme
                 (or (plist-get pal :fg) (if dark "#f1f3f4" "#1f2328"))
               (egfx-browser--safe-css-color
                (face-foreground 'default nil t)
                (if dark "#e5e7eb" "#1f2328"))))
         (pure-white-bg (and (not dark)
                             (>= (or (and (fboundp 'egfx-browser--color-luminance)
                                          (ignore-errors (egfx-browser--color-luminance bg)))
                                     0.0)
                                 0.96)))
         (muted (egfx-browser--safe-css-color
                 (plist-get pal :fg-muted)
                 (if dark "#9ca3af" "#57606a")))
         (dim (egfx-browser--safe-css-color
               (plist-get pal :fg-dim)
               (if dark "#6e7681" "#6e7781")))
         (accent (egfx-browser--safe-css-color
                  (plist-get pal :accent)
                  (if dark "#58a6ff" "#2563eb")))
         (priv-col (egfx-browser--safe-css-color
                    (plist-get pal :priv)
                    "#a855f7"))
         (accent-fg (if (and (fboundp 'egfx-browser--color-luminance)
                             (>= (or (ignore-errors (egfx-browser--color-luminance accent)) 0.0)
                                 0.56))
                        "#111827"
                      "#ffffff"))
         (restorable (egfx-browser--start-restorable-session buf))
         (raw-bm (unless priv
                   (ignore-errors (egfx-browser--store-bookmark-list))))
         (bookmarks (when (consp raw-bm)
                      (cl-subseq raw-bm 0 (min egfx-browser--start-max-bookmarks
                                               (length raw-bm)))))
         (bm-urls (let ((ht (make-hash-table :test #'equal)))
                    (dolist (bm bookmarks)
                      (when-let* ((u (plist-get bm :url)))
                        (puthash u t ht)))
                    ht))
         (raw-hist (unless priv
                     (ignore-errors (egfx-browser--store-history-frecency nil 24))))
         (history (let ((out nil))
                    (dolist (h raw-hist)
                      (let ((u (plist-get h :url)))
                        (when (and (< (length out) egfx-browser--start-max-history)
                                   (stringp u)
                                   (not (string-empty-p u))
                                   (not (gethash u bm-urls))
                                   (not (egfx-browser--start-page-url-p u)))
                          (push h out))))
                    (nreverse out)))
         (engines (cl-subseq egfx-browser-search-engines
                             0 (min 6 (length egfx-browser-search-engines))))
         (shortcuts (egfx-browser--start-shortcuts))
         (badge-pill
          (cond
           (priv
            (format "<span class='pill pill-priv'>Private</span>"))
           ((and (stringp pname) (not (string-empty-p pname)) (not (string= pname "default")))
            (format "<span class='pill pill-prof'>%s</span>"
                    (egfx-browser--html-escape pname)))
           (t "")))
         (restore-html
          (if (not restorable)
              ""
            (let* ((cnt (plist-get restorable :count))
                   (sname (plist-get restorable :name))
                   (entries (plist-get restorable :entries))
                   (previews
                    (mapconcat
                     (lambda (e)
                       (egfx-browser--html-escape
                        (egfx-browser--start-entry-title
                         (plist-get e :title) (plist-get e :url))))
                     (cl-subseq entries 0 (min 3 (length entries)))
                     " · "))
                   (more (if (> cnt 3) (format " +%d" (- cnt 3)) ""))
                   (sess-tag (if (and (stringp sname) (not (string= sname "default")))
                                 (format " (%s)" (egfx-browser--html-escape sname))
                               "")))
              (concat
               "<section class='restore-banner' aria-label='Restore previous session'>"
               "<div class='restore-copy'>"
               "<div class='restore-title'>Restore previous session" sess-tag
               " <span class='restore-count'>"
               (format "%d %s" cnt (if (= cnt 1) "tab" "tabs"))
               "</span></div>"
               "<div class='restore-preview'>" previews more "</div>"
               "</div>"
               "<div class='restore-actions'>"
               "<button type='button' class='btn-primary' id='restoreBtn'>"
               "Restore <kbd>M r</kbd></button>"
               "<button type='button' class='btn-ghost' id='dismissRestoreBtn' "
               "title='Dismiss for now (M r still restores anytime)'>&times;</button>"
               "</div>"
               "</section>"))))
         (engines-html
          (mapconcat
           (lambda (eng)
             (let ((pfx (egfx-browser--html-escape (or (nth 0 eng) "")))
                   (name (egfx-browser--html-escape (or (nth 1 eng) ""))))
               (format "<button type='button' class='chip' data-prefix='%s'><code>%s</code> %s</button>"
                       pfx pfx name)))
           engines
           ""))
         (bookmarks-html
          (if (null bookmarks)
              ""
            (concat
             "<section class='section'>"
             "<div class='section-head'>"
             "<h2>Bookmarks</h2>"
             "<button type='button' class='section-link' data-cmd='bookmarks'>Manage &rarr;</button>"
             "</div>"
             "<div class='tile-grid'>"
             (mapconcat
              (lambda (bm)
                (let* ((u (or (plist-get bm :url) ""))
                       (host (egfx-browser--short-host u))
                       (ttl (egfx-browser--start-entry-title (plist-get bm :title) u))
                       (fld (string-trim (or (plist-get bm :folder) "")))
                       (esc-u (egfx-browser--html-escape u))
                       (esc-t (egfx-browser--html-escape ttl))
                       (esc-h (egfx-browser--html-escape host))
                       (meta (if (string-empty-p fld)
                                 esc-h
                               (format "%s · %s" esc-h (egfx-browser--html-escape fld)))))
                  (concat
                   "<a class='tile' href='" esc-u "' data-start-url='" esc-u "' title='" esc-u "'>"
                   (egfx-browser--start-badge-html host priv dark)
                   "<div class='tile-body'>"
                   "<div class='tile-title'>" esc-t "</div>"
                   "<div class='tile-meta'>" meta "</div>"
                   "</div></a>")))
              bookmarks
              "")
             "</div></section>")))
         (history-html
          (if (null history)
              ""
            (concat
             "<section class='section'>"
             "<div class='section-head'>"
             "<h2>Frequently Visited</h2>"
             "<button type='button' class='section-link' data-cmd='history'>History &rarr;</button>"
             "</div>"
             "<div class='hist-grid'>"
             (mapconcat
              (lambda (h)
                (let* ((u (or (plist-get h :url) ""))
                       (host (egfx-browser--short-host u))
                       (ttl (egfx-browser--start-entry-title (plist-get h :title) u))
                       (age (if (fboundp 'egfx-browser--omnibar-relative-time)
                                (egfx-browser--omnibar-relative-time (plist-get h :last-visited))
                              ""))
                       (esc-u (egfx-browser--html-escape u))
                       (esc-t (egfx-browser--html-escape ttl))
                       (esc-h (egfx-browser--html-escape host))
                       (meta (if (string-empty-p age) esc-h (format "%s · %s" esc-h age))))
                  (concat
                   "<a class='hist-row' href='" esc-u "' data-start-url='" esc-u "' title='" esc-u "'>"
                   (egfx-browser--start-badge-html host priv dark)
                   "<div class='tile-body'>"
                   "<div class='tile-title'>" esc-t "</div>"
                   "<div class='tile-meta'>" meta "</div>"
                   "</div></a>")))
              history
              "")
             "</div></section>")))
         (empty-html
          (if (or bookmarks history)
              ""
            (concat
             "<section class='empty-card'>"
             (if priv
                 (concat
                  "<div class='empty-title'>Private browsing session</div>"
                  "<div class='empty-desc'>Pages visited here are not recorded in history, cookies, or saved sessions.</div>")
               (concat
                "<div class='empty-title'>Ready to browse inside Emacs</div>"
                "<div class='empty-desc'>Type any URL, local file path, or search query above, press <code>o</code> for the Emacs Omnibar, or import bookmarks from your desktop browser.</div>"
                "<div class='empty-actions'>"
                "<button type='button' class='btn-secondary' data-cmd='import-bookmarks'>Import Desktop Bookmarks</button>"
                "<button type='button' class='btn-secondary' data-cmd='menu'>View Command Menu (?)</button>"
                "</div>"))
             "</section>")))
         (shortcuts-html
          (mapconcat
           (lambda (pair)
             (format "<span class='sc-item'><kbd>%s</kbd><span>%s</span></span>"
                     (egfx-browser--html-escape (car pair))
                     (egfx-browser--html-escape (cdr pair))))
           shortcuts
           "")))
    (concat
     "<!doctype html><html lang='en' data-egfx-start='1'><head>"
     "<meta charset='utf-8'>"
     "<meta name='viewport' content='width=device-width,initial-scale=1'>"
     "<meta name='color-scheme' content='" (if dark "dark" "light") "'>"
     "<title>" egfx-browser--start-page-title "</title>"
     "<style class='darkreader'>"
     ":root{color-scheme:" (if dark "dark" "light") ";"
     "--bg:" bg ";--fg:" fg ";"
     "--card:" (cond (dark "color-mix(in srgb,var(--fg) 4.8%,var(--bg))")
                     (pure-white-bg "color-mix(in srgb,var(--fg) 3.2%,var(--bg))")
                     (t "#ffffff")) ";"
     "--card-hi:" (cond (dark "color-mix(in srgb,var(--fg) 8.5%,var(--bg))")
                        (pure-white-bg "color-mix(in srgb,var(--fg) 6.0%,var(--bg))")
                        (t "color-mix(in srgb,var(--fg) 3.5%,#ffffff)")) ";"
     "--search-bg:" (cond (dark "color-mix(in srgb,var(--fg) 6.5%,var(--bg))")
                          (pure-white-bg "color-mix(in srgb,var(--fg) 3.0%,var(--bg))")
                          (t "#ffffff")) ";"
     "--hairline:" (if dark "color-mix(in srgb,var(--fg) 8.5%,transparent)" "color-mix(in srgb,var(--fg) 9%,transparent)") ";"
     "--hairline-hi:" (if dark "color-mix(in srgb,var(--fg) 16%,transparent)" "color-mix(in srgb,var(--fg) 18%,transparent)") ";"
     "--soft:" (if dark "color-mix(in srgb,var(--fg) 7%,transparent)" "color-mix(in srgb,var(--fg) 6%,transparent)") ";"
     "--soft-hi:" (if dark "color-mix(in srgb,var(--fg) 12%,transparent)" "color-mix(in srgb,var(--fg) 10%,transparent)") ";"
     "--muted:" muted ";--dim:" dim ";"
     "--accent:" accent ";--accent-fg:" accent-fg ";--priv:" priv-col ";}"
     "*{box-sizing:border-box;}"
     "html,body{margin:0;padding:0;min-height:100vh;background:var(--bg);color:var(--fg);"
     "background-image:"
     (if dark
         "radial-gradient(ellipse 68% 42% at 50% -10%,color-mix(in srgb,var(--fg) 5.5%,transparent),transparent 72%);"
       "radial-gradient(ellipse 68% 42% at 50% -10%,color-mix(in srgb,var(--accent) 6%,transparent),transparent 72%);")
     "font:15.5px/1.55 'PragmataPro','LXGW WenKai','霞鹜文楷','PingFang SC',-apple-system,BlinkMacSystemFont,sans-serif;"
     "-webkit-font-smoothing:antialiased;}"
     "code,kbd{font-family:'PragmataPro','LXGW WenKai Mono','霞鹜文楷等宽',ui-monospace,SFMono-Regular,Menlo,monospace;}"
     ".page{max-width:760px;margin:0 auto;padding:clamp(36px,8.5vh,76px) 24px 44px;display:flex;flex-direction:column;gap:26px;}"
     ".hero{display:flex;flex-direction:column;align-items:center;gap:14px;}"
     ".brand{display:flex;align-items:center;gap:10px;user-select:none;margin-bottom:2px;}"
     ".brand-mark{width:28px;height:28px;border-radius:8px;background:var(--soft-hi);color:var(--fg);"
     "border:1px solid var(--hairline-hi);"
     "display:inline-flex;align-items:center;justify-content:center;font-weight:700;font-size:15px;letter-spacing:-0.02em;}"
     ".brand-name{font-size:20px;font-weight:600;letter-spacing:-0.025em;color:color-mix(in srgb,var(--fg) 92%,transparent);}"
     ".pill{font-size:11.5px;font-weight:600;padding:2px 9px;border-radius:999px;}"
     ".pill-priv{color:var(--priv);background:color-mix(in srgb,var(--priv) 14%,transparent);border:1px solid color-mix(in srgb,var(--priv) 32%,transparent);}"
     ".pill-prof{color:var(--fg);background:var(--soft);border:1px solid var(--hairline);}"
     ".search-form{width:100%;max-width:650px;display:flex;align-items:center;gap:10px;padding:6px 6px 6px 16px;"
     "background:var(--search-bg);border:1px solid var(--hairline-hi);border-radius:14px;"
     "box-shadow:" (if dark "0 10px 30px rgba(0,0,0,0.22);" "0 8px 24px rgba(15,23,42,0.06);")
     "transition:border-color .16s ease,box-shadow .16s ease,background .16s ease;}"
     ".search-form:hover{border-color:color-mix(in srgb,var(--fg) 24%,transparent);}"
     ".search-form:focus-within{border-color:color-mix(in srgb,var(--accent) 55%,var(--hairline-hi));"
     "box-shadow:" (if dark "0 12px 34px rgba(0,0,0,0.28),0 0 0 3px color-mix(in srgb,var(--accent) 14%,transparent);"
                     "0 8px 24px rgba(15,23,42,0.08),0 0 0 3px color-mix(in srgb,var(--accent) 14%,transparent);") "}"
     ".search-ico{width:16px;height:16px;flex:0 0 16px;color:var(--muted);opacity:0.75;}"
     ".search-input{flex:1;min-width:0;border:none;outline:none;background:transparent;color:var(--fg);font:inherit;font-size:15.5px;padding:8px 2px;}"
     ".search-input::placeholder{color:color-mix(in srgb,var(--muted) 78%,transparent);}"
     ".btn-primary{border:1px solid var(--hairline-hi);border-radius:9px;padding:7px 14px;"
     "background:var(--soft-hi);color:var(--fg);"
     "font:inherit;font-size:13.5px;font-weight:600;cursor:pointer;display:inline-flex;align-items:center;gap:7px;white-space:nowrap;"
     "transition:background .14s ease,border-color .14s ease;}"
     ".btn-primary:hover{background:color-mix(in srgb,var(--fg) 18%,transparent);border-color:color-mix(in srgb,var(--fg) 26%,transparent);}"
     ".search-form:focus-within .btn-primary{background:color-mix(in srgb,var(--accent) 22%,var(--soft-hi));border-color:color-mix(in srgb,var(--accent) 42%,transparent);}"
     ".btn-primary kbd{font-size:11.5px;padding:1px 5px;border-radius:4px;background:var(--soft);color:var(--muted);}"
     ".btn-secondary{border:1px solid var(--hairline);border-radius:9px;padding:7px 13px;background:var(--card);color:var(--fg);"
     "font:inherit;font-size:13.5px;cursor:pointer;transition:background .14s ease,border-color .14s ease;}"
     ".btn-secondary:hover{background:var(--card-hi);border-color:var(--hairline-hi);}"
     ".btn-ghost{border:none;border-radius:8px;padding:6px 10px;background:transparent;color:var(--muted);font-size:17px;line-height:1;cursor:pointer;}"
     ".btn-ghost:hover{background:var(--soft);color:var(--fg);}"
     ".chips{width:100%;max-width:650px;display:flex;flex-wrap:wrap;justify-content:center;gap:4px 6px;}"
     ".chip{border:1px solid transparent;border-radius:8px;padding:4px 9px;background:transparent;color:var(--muted);"
     "font:inherit;font-size:12.5px;cursor:pointer;display:inline-flex;align-items:center;gap:6px;"
     "transition:background .13s ease,color .13s ease,border-color .13s ease;}"
     ".chip code{font-size:11.5px;padding:1px 5px;border-radius:4px;background:var(--soft);color:color-mix(in srgb,var(--fg) 85%,transparent);font-weight:600;}"
     ".chip:hover{background:var(--card);color:var(--fg);border-color:var(--hairline);}"
     ".restore-banner{display:flex;align-items:center;justify-content:space-between;gap:14px;flex-wrap:wrap;"
     "padding:13px 16px;border-radius:12px;background:var(--card);border:1px solid var(--hairline);"
     "border-left:3px solid color-mix(in srgb,var(--accent) 65%,var(--fg));}"
     ".restore-copy{min-width:0;flex:1 1 240px;}"
     ".restore-title{font-size:14.5px;font-weight:600;display:flex;align-items:center;gap:8px;flex-wrap:wrap;}"
     ".restore-count{font-size:11.5px;font-weight:600;padding:1px 8px;border-radius:999px;"
     "background:var(--soft);color:var(--muted);}"
     ".restore-preview{font-size:12.5px;color:var(--muted);margin-top:3px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis;}"
     ".restore-actions{display:flex;align-items:center;gap:6px;}"
     ".section{display:flex;flex-direction:column;gap:10px;}"
     ".section-head{display:flex;align-items:center;justify-content:space-between;padding:0 2px;}"
     ".section-head h2{margin:0;font-size:12px;font-weight:600;letter-spacing:0.06em;text-transform:uppercase;color:color-mix(in srgb,var(--muted) 82%,transparent);}"
     ".section-link{border:none;background:transparent;color:var(--muted);font:inherit;font-size:12.5px;cursor:pointer;padding:2px 6px;border-radius:6px;}"
     ".section-link:hover{background:var(--soft);color:var(--fg);}"
     ".tile-grid{display:grid;grid-template-columns:repeat(auto-fill,minmax(160px,1fr));gap:10px;}"
     ".hist-grid{display:grid;grid-template-columns:repeat(auto-fill,minmax(290px,1fr));gap:4px 10px;}"
     ".tile{display:flex;align-items:center;gap:11px;min-width:0;text-decoration:none;color:var(--fg);"
     "padding:11px 13px;border-radius:12px;background:var(--card);border:1px solid var(--hairline);"
     "transition:background .14s ease,border-color .14s ease,transform .14s ease;}"
     ".tile:hover{background:var(--card-hi);border-color:var(--hairline-hi);transform:translateY(-1px);}"
     ".hist-row{display:flex;align-items:center;gap:11px;min-width:0;text-decoration:none;color:var(--fg);"
     "padding:9px 11px;border-radius:10px;background:transparent;border:1px solid transparent;"
     "transition:background .13s ease,border-color .13s ease;}"
     ".hist-row:hover{background:var(--card);border-color:var(--hairline);}"
     ".tile-ico{width:30px;height:30px;border-radius:8px;flex:0 0 30px;display:inline-flex;align-items:center;justify-content:center;"
     "background:var(--soft);overflow:hidden;}"
     ".tile-ico-rim-dark{box-shadow:inset 0 0 0 1px rgba(255,255,255,0.20);}"
     ".tile-ico-rim-light{box-shadow:inset 0 0 0 1px rgba(0,0,0,0.14);}"
     ".tile-ico img{width:18px;height:18px;object-fit:contain;display:block;}"
     ".tile-letter{color:#fff;font-size:13px;font-weight:700;}"
     ".tile-body{min-width:0;flex:1;}"
     ".tile-title{font-size:13.5px;font-weight:600;white-space:nowrap;overflow:hidden;text-overflow:ellipsis;}"
     ".tile-meta{font-size:12px;color:color-mix(in srgb,var(--muted) 80%,transparent);white-space:nowrap;overflow:hidden;text-overflow:ellipsis;margin-top:1px;}"
     ".empty-card{padding:20px 22px;border-radius:12px;background:var(--card);border:1px solid var(--hairline);display:flex;flex-direction:column;gap:10px;}"
     ".empty-title{font-size:15.5px;font-weight:600;}"
     ".empty-desc{font-size:13.5px;color:var(--muted);}"
     ".empty-actions{display:flex;gap:10px;flex-wrap:wrap;margin-top:4px;}"
     ".shortcuts{display:flex;flex-wrap:wrap;justify-content:center;gap:8px 18px;padding-top:6px;"
     "color:color-mix(in srgb,var(--muted) 78%,transparent);font-size:12.5px;}"
     ".sc-item{display:inline-flex;align-items:center;gap:6px;}"
     ".sc-item kbd{font-size:11.5px;padding:2px 6px;border-radius:5px;background:var(--soft);border:none;color:color-mix(in srgb,var(--fg) 84%,transparent);}"
     "@media (max-width:560px){.page{padding:24px 14px 32px;gap:20px;}.hist-grid{grid-template-columns:1fr;}}"
     "</style></head><body>"
     "<main class='page'>"
     "<header class='hero'>"
     "<div class='brand'><span class='brand-mark'>e</span><span class='brand-name'>egfx-browser</span>"
     badge-pill "</div>"
     "<form class='search-form' id='searchForm' autocomplete='off'>"
     "<svg class='search-ico' viewBox='0 0 16 16' fill='none' stroke='currentColor' stroke-width='1.65' aria-hidden='true'>"
     "<circle cx='7' cy='7' r='4.6'/><line x1='10.5' y1='10.5' x2='14' y2='14' stroke-linecap='round'/></svg>"
     "<input class='search-input' id='q' type='text' spellcheck='false' "
     "placeholder='Search or enter URL (g, gh, w, mdn, or ~/file)...' aria-label='Search or enter URL'>"
     "<button type='submit' class='btn-primary'>Go</button>"
     "</form>"
     (if (string-empty-p engines-html) "" (concat "<div class='chips'>" engines-html "</div>"))
     "</header>"
     restore-html
     bookmarks-html
     history-html
     empty-html
     "<footer class='shortcuts' aria-label='Keyboard shortcuts'>" shortcuts-html "</footer>"
     "</main>"
     "<script>"
     "(function(){"
     "function send(m){if(window.__egfxBridge&&window.__egfxBridge.send){window.__egfxBridge.send(m);return true;}return false;}"
     "var form=document.getElementById('searchForm'),inp=document.getElementById('q');"
     "if(form&&inp){form.addEventListener('submit',function(ev){ev.preventDefault();var v=(inp.value||'').trim();if(v)send('egfx:start:open:'+v);});}"
     "var chips=Array.from(document.querySelectorAll('.chip[data-prefix]'));"
     "var pfxs=chips.map(function(x){return x.getAttribute('data-prefix')+' ';});"
     "chips.forEach(function(b){"
     "b.addEventListener('click',function(){if(!inp)return;var p=b.getAttribute('data-prefix')+' ';var cur=inp.value;for(var i=0;i<pfxs.length;i++){if(cur.toLowerCase().indexOf(pfxs[i].toLowerCase())===0){cur=cur.slice(pfxs[i].length);break;}}inp.value=p+cur.replace(/^\\s+/,'');inp.focus();inp.setSelectionRange(inp.value.length,inp.value.length);});});"
     "document.querySelectorAll('a[data-start-url]').forEach(function(a){"
     "a.addEventListener('click',function(ev){var u=a.getAttribute('data-start-url');if(!u)return;ev.preventDefault();if(ev.metaKey||ev.ctrlKey||ev.button===1){send('egfx:start:open-bg:'+u);}else{send('egfx:start:open:'+u);}});"
     "a.addEventListener('auxclick',function(ev){if(ev.button!==1)return;var u=a.getAttribute('data-start-url');if(!u)return;ev.preventDefault();send('egfx:start:open-bg:'+u);});});"
     "var rb=document.getElementById('restoreBtn');if(rb){rb.addEventListener('click',function(){send('egfx:start:restore');});}"
     "var db=document.getElementById('dismissRestoreBtn');if(db){db.addEventListener('click',function(){send('egfx:start:dismiss-restore');});}"
     "document.querySelectorAll('[data-cmd]').forEach(function(b){"
     "b.addEventListener('click',function(){var c=b.getAttribute('data-cmd');if(c)send('egfx:start:cmd:'+c);});});"
     "})();"
     "</script></body></html>")))

;; ---------------------------------------------------------------------------
;; Mounting, Refreshing & Bridge Action Dispatch
;; ---------------------------------------------------------------------------

(defun egfx-browser--start-page-load-in-buffer (buf)
  "Render the built-in offline start page into live browser buffer BUF."
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (setq egfx-browser--url egfx-browser--start-page-url
            egfx-browser--title egfx-browser--start-page-title
            egfx-browser--loading nil
            egfx-browser--last-error nil
            egfx-browser--error-url nil
            egfx-browser--error-page-active nil
            egfx-browser--inline-html-active t)
      (egfx-browser--update-buffer-name)
      (when (and egfx-browser--canvas (egfx-live-p egfx-browser--canvas))
        (egfx-browser--call egfx-browser--canvas 'load-html
                            (egfx-browser--start-page-html buf)
                            nil))
      (egfx-browser--refresh-chrome)
      (egfx-browser--tabs-refresh-buffer)
      t)))

(defun egfx-browser--start-page-refresh-all ()
  "Re-render every live `egfx-browser' buffer currently showing the start page."
  (when (fboundp 'egfx-browser--all-buffers)
    (dolist (b (egfx-browser--all-buffers))
      (when (and (buffer-live-p b)
                 (egfx-browser--start-page-url-p
                  (buffer-local-value 'egfx-browser--url b)))
        (with-current-buffer b
          (when (and egfx-browser--canvas (egfx-live-p egfx-browser--canvas))
            (setq egfx-browser--inline-html-active t)
            (egfx-browser--call egfx-browser--canvas 'load-html
                                (egfx-browser--start-page-html b)
                                nil)))))))

(defun egfx-browser--start-restore-session (&optional start-buffer)
  "Restore the saved session from the start page and close empty START-BUFFER."
  (let* ((buf (or (and (buffer-live-p start-buffer) start-buffer) (current-buffer)))
         (info (egfx-browser--start-restorable-session buf))
         (entries (plist-get info :entries))
         (sname (or (plist-get info :name) "default"))
         (only-start-p
          (and (buffer-live-p buf)
               (egfx-browser--start-page-url-p (buffer-local-value 'egfx-browser--url buf))
               (fboundp 'egfx-browser--all-buffers)
               (= (length (egfx-browser--all-buffers)) 1))))
    (setq egfx-browser--startup-session-checked t)
    (if (not (consp entries))
        (progn
          (egfx-browser--start-page-refresh-all)
          (message "No saved browser tabs left to restore")
          nil)
      (let ((restored (egfx-browser--restore-session-entries
                       entries (not only-start-p) t)))
        (when (and restored only-start-p (buffer-live-p buf))
          (egfx-browser--close-buffer buf))
        (egfx-browser--session-mark-dirty t)
        (egfx-browser--start-page-refresh-all)
        (message "Restored %d tab(s) from session \"%s\" (lazy background)"
                 (length restored) sname)
        restored))))

(defun egfx-browser--start-handle-message (msg)
  "Handle `egfx:start:*' bridge MSG when current buffer shows the start page.
Returns non-nil if MSG was recognized (and consumed), nil otherwise."
  (when (and (stringp msg) (string-prefix-p "egfx:start:" msg))
    ;; Strictly ignore start-page bridge commands from any non-start document.
    (when (egfx-browser--start-page-url-p egfx-browser--url)
      (let ((buf (current-buffer)))
        (cond
         ((string-prefix-p "egfx:start:open:" msg)
          (let ((target (string-trim (substring msg 16))))
            (unless (string-empty-p target)
              (egfx-browser-goto target))))
         ((string-prefix-p "egfx:start:open-bg:" msg)
          (let ((target (string-trim (substring msg 19))))
            (unless (string-empty-p target)
              (egfx-browser--open-with-options
               target
               :background t
               :private egfx-browser--private
               :profile-name egfx-browser--profile-name))))
         ((string= msg "egfx:start:restore")
          (egfx-browser--start-restore-session buf))
         ((string= msg "egfx:start:dismiss-restore")
          (setq egfx-browser--start-session-dismissed t)
          (egfx-browser--start-page-refresh-all))
         ((string= msg "egfx:start:cmd:bookmarks")
          (egfx-browser--defer-interactive buf (lambda () (egfx-browser-bookmarks))))
         ((string= msg "egfx:start:cmd:history")
          (egfx-browser--defer-interactive buf (lambda () (egfx-browser-history))))
         ((string= msg "egfx:start:cmd:import-bookmarks")
          (egfx-browser--defer-interactive
           buf (lambda () (call-interactively #'egfx-browser-import-browser-bookmarks))))
         ((string= msg "egfx:start:cmd:menu")
          (egfx-browser--defer-interactive buf (lambda () (egfx-browser-menu)))))))
    t))

(provide 'egfx-browser-start)
;;; egfx-browser-start.el ends here
