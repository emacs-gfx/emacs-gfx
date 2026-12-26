;;; egfx-browser-library.el --- Bookmarks, history, and tab-history UIs -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Implements bookmark toggling/editing, Netscape HTML bookmark import/export,
;; the `*Browser Bookmarks*' and `*Browser History*' `tabulated-list-mode'
;; management buffers, and per-tab history jump selection for `egfx-browser'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'tabulated-list)
(require 'egfx-browser-store)
(require 'egfx-browser-privacy)
(require 'egfx-browser-popup)

(declare-function egfx-browser--hub-open "egfx-browser-hub" (section &optional interactive-p))
(declare-function egfx-browser--hub-notify-changed "egfx-browser-hub" (section))
(declare-function egfx-browser--ensure-buffer "egfx-browser-app" ())
(declare-function egfx-browser--refresh-chrome "egfx-browser-app" ())
(declare-function egfx-browser--refresh-all-chrome "egfx-browser-app" ())
(declare-function egfx-browser-open "egfx-browser-app" (&optional url-or-query other-window))
(declare-function egfx-browser-open-background "egfx-browser-app" (url-or-query))
(declare-function egfx-browser--open-folder-entries-as-group "egfx-browser-tabs"
                  (title bookmarks))
(declare-function egfx-browser-goto "egfx-browser-app" (url-or-query))
(declare-function egfx-browser-state "egfx-browser-app" (&optional buffer))
(declare-function egfx-browser--tab-history-entries "egfx-browser-app" ())
(declare-function egfx-browser--start-page-url-p "egfx-browser-start" (url))
(declare-function egfx-browser--start-page-refresh-all "egfx-browser-start" ())
(declare-function egfx-browser--client-memory-search-fast "egfx-browser-client"
                  (query &optional limit))

(defconst egfx-browser--bookmarks-buffer-name "*Browser Bookmarks*"
  "Buffer name for the interactive bookmarks manager.")

(defconst egfx-browser--history-buffer-name "*Browser History*"
  "Buffer name for the interactive browsing history manager.")

(defvar-local egfx-browser--bookmarks-filter nil
  "Active text filter inside `*Browser Bookmarks*'.")

(defvar-local egfx-browser--history-filter nil
  "Active text filter inside `*Browser History*'.")

;; ---------------------------------------------------------------------------
;; Bookmarks API & Manager Mode
;; ---------------------------------------------------------------------------

(defun egfx-browser--bookmarks-refresh-buffer ()
  "Refresh `*Browser Bookmarks*' if it is currently live."
  (when-let* ((buf (get-buffer egfx-browser--bookmarks-buffer-name)))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (when (derived-mode-p 'egfx-browser-bookmarks-mode)
          (let* ((saved-id (tabulated-list-get-id))
                 (items (egfx-browser--store-bookmark-list egfx-browser--bookmarks-filter)))
            (setq tabulated-list-entries
                  (mapcar
                   (lambda (b)
                     (let ((url (or (plist-get b :url) ""))
                           (ttl (or (plist-get b :title) ""))
                           (fld (or (plist-get b :folder) ""))
                           (tgs (or (plist-get b :tags) "")))
                       (list url (vector (if (string-empty-p ttl) url ttl)
                                         fld
                                         tgs
                                         url))))
                   items))
            (tabulated-list-print t)
            (when saved-id
              (goto-char (point-min))
              (while (and (not (eobp))
                          (not (equal (tabulated-list-get-id) saved-id)))
                (forward-line 1))))))))
  (when (fboundp 'egfx-browser--hub-notify-changed)
    (egfx-browser--hub-notify-changed 'bookmarks))
  (when (fboundp 'egfx-browser--start-page-refresh-all)
    (egfx-browser--start-page-refresh-all)))

(defvar egfx-browser-bookmarks-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "RET") #'egfx-browser-bookmark-open-at-point)
    (define-key map (kbd "o") #'egfx-browser-bookmark-open-at-point)
    (define-key map (kbd "T") #'egfx-browser-bookmark-open-background-at-point)
    (define-key map (kbd "j") #'next-line)
    (define-key map (kbd "k") #'previous-line)
    (define-key map (kbd "e") #'egfx-browser-bookmark-edit-at-point)
    (define-key map (kbd "d") #'egfx-browser-bookmark-delete-at-point)
    (define-key map (kbd "w") #'egfx-browser-bookmark-copy-url-at-point)
    (define-key map (kbd "s") #'egfx-browser-bookmarks-filter)
    (define-key map (kbd "/") #'egfx-browser-bookmarks-filter)
    (define-key map (kbd "I") #'egfx-browser-bookmarks-import-html)
    (define-key map (kbd "E") #'egfx-browser-bookmarks-export-html)
    (define-key map (kbd "M") #'egfx-browser-bookmark-move-folder)
    (define-key map (kbd "G") #'egfx-browser-bookmark-open-folder-as-group)
    map)
  "Keymap active in `egfx-browser-bookmarks-mode' buffers.")

(define-derived-mode egfx-browser-bookmarks-mode tabulated-list-mode "Browser-Bookmarks"
  "Major mode for browsing and managing `egfx-browser' bookmarks."
  (setq tabulated-list-format [("Title" 36 t)
                               ("Folder" 16 t)
                               ("Tags" 18 t)
                               ("URL" 0 t)])
  (setq tabulated-list-padding 2)
  (add-hook 'tabulated-list-revert-hook #'egfx-browser--bookmarks-refresh-buffer nil t)
  (tabulated-list-init-header))

(defun egfx-browser-bookmark-list (&optional query folder tag)
  "Return a list of bookmark plists matching optional QUERY, FOLDER, and TAG."
  (egfx-browser--store-bookmark-list query folder tag))

(defun egfx-browser-bookmark-folders ()
  "Return sorted list of hierarchical slash-delimited bookmark folder paths."
  (egfx-browser--store-bookmark-folders))

(defun egfx-browser-bookmark-tree (&optional query)
  "Return nested hierarchical bookmark folder tree matching optional QUERY."
  (egfx-browser--store-bookmark-tree query))

(defun egfx-browser-bookmark-move-folder (old-folder new-folder)
  "Move or rename bookmark folder OLD-FOLDER (and subfolders) to NEW-FOLDER.
Pass empty string for NEW-FOLDER to move bookmarks back to the root level."
  (interactive
   (let* ((folders (egfx-browser--store-bookmark-folders))
          (_ (unless folders
               (user-error "No bookmark folders exist yet")))
          (cur-bm (and (derived-mode-p 'egfx-browser-bookmarks-mode)
                       (tabulated-list-get-id)
                       (egfx-browser--store-bookmark-get (tabulated-list-get-id))))
          (def-old (or (and cur-bm
                            (not (string-empty-p (or (plist-get cur-bm :folder) "")))
                            (plist-get cur-bm :folder))
                       (car folders)))
          (old (completing-read "Move/rename bookmark folder: "
                                folders nil t nil nil def-old))
          (new (read-string (format "New folder path for \"%s\" (empty = root): " old)
                            old)))
     (list old new)))
  (let ((n (egfx-browser--store-bookmark-rename-folder old-folder new-folder)))
    (egfx-browser--bookmarks-refresh-buffer)
    (when (fboundp 'egfx-browser--refresh-all-chrome)
      (egfx-browser--refresh-all-chrome))
    (when (called-interactively-p 'any)
      (message "Moved %d bookmark(s) from \"%s\" -> \"%s\""
               n old-folder (egfx-browser--store-normalize-folder new-folder)))
    n))

(defun egfx-browser-bookmark-open-folder-as-group (folder)
  "Open all bookmarks inside hierarchical FOLDER as a live colored tab group."
  (interactive
   (let* ((folders (egfx-browser--store-bookmark-folders))
          (_ (unless folders
               (user-error "No bookmark folders exist yet")))
          (cur-bm (and (derived-mode-p 'egfx-browser-bookmarks-mode)
                       (tabulated-list-get-id)
                       (egfx-browser--store-bookmark-get (tabulated-list-get-id))))
          (def (or (and cur-bm
                        (not (string-empty-p (or (plist-get cur-bm :folder) "")))
                        (plist-get cur-bm :folder))
                   (car folders))))
     (list (completing-read "Open bookmark folder as tab group: "
                            folders nil t nil nil def))))
  (let* ((norm (egfx-browser--store-normalize-folder folder))
         (items (egfx-browser--store-bookmark-list-under-folder norm))
         (leaf (car (last (split-string norm "/" t)))))
    (unless items
      (user-error "No bookmarks found in folder \"%s\"" norm))
    (when (fboundp 'egfx-browser--open-folder-entries-as-group)
      (let ((opened (egfx-browser--open-folder-entries-as-group
                     (or leaf norm) (reverse items))))
        (when (called-interactively-p 'any)
          (message "Opened folder \"%s\" as tab group (%d tab%s)"
                   (or leaf norm) (length opened)
                   (if (= (length opened) 1) "" "s")))
        opened))))

(defun egfx-browser-bookmark-add (&optional url title folder tags notes)
  "Add or update a bookmark for URL with TITLE, FOLDER, TAGS, and NOTES.
When called interactively inside an `egfx-browser' buffer, defaults to the
current page and prompts to edit metadata."
  (interactive
   (let* ((in-browser (derived-mode-p 'egfx-browser-mode))
          (st (and in-browser (egfx-browser-state)))
          (cur-url (or (and st (or (plist-get st :canonical-url)
                                   (plist-get st :url)))
                       ""))
          (u (read-string "Bookmark URL: " cur-url))
          (existing (egfx-browser--store-bookmark-get u))
          (def-title (or (and existing (plist-get existing :title))
                         (and st (plist-get st :title))
                         u))
          (def-folder (or (and existing (plist-get existing :folder)) ""))
          (def-tags (or (and existing (plist-get existing :tags)) ""))
          (def-notes (or (and existing (plist-get existing :notes)) "")))
     (list u
           (read-string "Title: " def-title)
           (read-string "Folder: " def-folder)
           (read-string "Tags (comma-separated): " def-tags)
           (read-string "Notes: " def-notes))))
  (let* ((st (and (null url) (derived-mode-p 'egfx-browser-mode) (egfx-browser-state)))
         (u (string-trim (or url
                             (and st (or (plist-get st :canonical-url)
                                         (plist-get st :url)))
                             ""))))
    (when (string-empty-p u)
      (user-error "Cannot bookmark empty URL"))
    (let* ((ttl (or title (and st (plist-get st :title)) u))
           (bm (egfx-browser--store-bookmark-put u ttl folder tags notes)))
      (when (fboundp 'egfx-browser--refresh-all-chrome)
        (egfx-browser--refresh-all-chrome))
      (egfx-browser--bookmarks-refresh-buffer)
      (when (called-interactively-p 'any)
        (message "Bookmarked: %s" (or (plist-get bm :title) u)))
      bm)))

(defun egfx-browser-bookmark-toggle (&optional edit)
  "Toggle bookmark status for the current `egfx-browser' page.
With prefix argument EDIT, open the interactive metadata editor instead."
  (interactive "P")
  (egfx-browser--ensure-buffer)
  (when (and (boundp 'egfx-browser--private) egfx-browser--private)
    (user-error "Cannot save persistent bookmarks from an ephemeral private tab"))
  (if edit
      (call-interactively #'egfx-browser-bookmark-add)
    (let* ((st (egfx-browser-state))
           (url (or (plist-get st :canonical-url) (plist-get st :url) ""))
           (ttl (or (plist-get st :title) "")))
      (when (or (string-empty-p url)
                (and (fboundp 'egfx-browser--start-page-url-p)
                     (egfx-browser--start-page-url-p url)))
        (user-error "Cannot bookmark the built-in start page"))
      (if (egfx-browser--store-bookmark-p url)
          (progn
            (egfx-browser--store-bookmark-delete url)
            (when (fboundp 'egfx-browser--refresh-all-chrome)
              (egfx-browser--refresh-all-chrome))
            (egfx-browser--bookmarks-refresh-buffer)
            (when (called-interactively-p 'any)
              (message "Removed bookmark: %s" url))
            nil)
        (let ((bm (egfx-browser--store-bookmark-put url (if (string-empty-p ttl) url ttl))))
          (when (fboundp 'egfx-browser--refresh-all-chrome)
            (egfx-browser--refresh-all-chrome))
          (egfx-browser--bookmarks-refresh-buffer)
          (when (called-interactively-p 'any)
            (message "Bookmarked: %s" (or (plist-get bm :title) url)))
          bm)))))

(defun egfx-browser-bookmarks (&optional full-buffer)
  "Open bookmarks via the unified floating Browser Hub or full manager buffer.
When called interactively on a GUI frame with `egfx-browser-panel-style' set
to `popup' and without prefix argument FULL-BUFFER, toggles the centered
floating Hub on the Bookmarks view (press `E' inside the Hub or use `C-u B'
to expand to `*Browser Bookmarks*').  Otherwise displays `*Browser Bookmarks*'
and returns its buffer."
  (interactive "P")
  (if (and (not full-buffer)
           (called-interactively-p 'any)
           (display-graphic-p)
           (eq egfx-browser-panel-style 'popup)
           (fboundp 'egfx-browser--hub-open))
      (egfx-browser--hub-open 'bookmarks t)
    (let ((buf (get-buffer-create egfx-browser--bookmarks-buffer-name)))
      (with-current-buffer buf
        (unless (derived-mode-p 'egfx-browser-bookmarks-mode)
          (egfx-browser-bookmarks-mode))
        (egfx-browser--bookmarks-refresh-buffer))
      (egfx-browser--display-panel-buffer buf))))

(defun egfx-browser-bookmark-open-at-point (&optional other-window)
  "Open the bookmarked URL on the current line in `egfx-browser'."
  (interactive "P")
  (let ((url (tabulated-list-get-id)))
    (unless (and (stringp url) (not (string-empty-p url)))
      (user-error "No bookmark on this line"))
    (egfx-browser-open url other-window)))

(defun egfx-browser-bookmark-open-background-at-point ()
  "Open the bookmarked URL on the current line in a background buffer."
  (interactive)
  (let ((url (tabulated-list-get-id)))
    (unless (and (stringp url) (not (string-empty-p url)))
      (user-error "No bookmark on this line"))
    (egfx-browser-open-background url)))

(defun egfx-browser-bookmark-edit-at-point ()
  "Edit metadata for the bookmark on the current line."
  (interactive)
  (let* ((url (tabulated-list-get-id))
         (bm (and url (egfx-browser--store-bookmark-get url))))
    (unless bm
      (user-error "No bookmark on this line"))
    (egfx-browser-bookmark-add
     url
     (read-string "Title: " (or (plist-get bm :title) ""))
     (read-string "Folder: " (or (plist-get bm :folder) ""))
     (read-string "Tags (comma-separated): " (or (plist-get bm :tags) ""))
     (read-string "Notes: " (or (plist-get bm :notes) "")))))

(defun egfx-browser-bookmark-delete-at-point ()
  "Delete the bookmark on the current line."
  (interactive)
  (let ((url (tabulated-list-get-id)))
    (unless (and (stringp url) (not (string-empty-p url)))
      (user-error "No bookmark on this line"))
    (egfx-browser--store-bookmark-delete url)
    (when (fboundp 'egfx-browser--refresh-all-chrome)
      (egfx-browser--refresh-all-chrome))
    (egfx-browser--bookmarks-refresh-buffer)
    (message "Deleted bookmark: %s" url)))

(defun egfx-browser-bookmark-copy-url-at-point ()
  "Copy the bookmarked URL on the current line to the kill ring."
  (interactive)
  (let ((url (tabulated-list-get-id)))
    (unless (and (stringp url) (not (string-empty-p url)))
      (user-error "No bookmark on this line"))
    (kill-new url)
    (message "Copied URL: %s" url)
    url))

(defun egfx-browser-bookmarks-filter (query)
  "Filter `*Browser Bookmarks*' rows by QUERY (empty clears filter)."
  (interactive
   (list (read-string "Filter bookmarks (empty to clear): " egfx-browser--bookmarks-filter)))
  (setq egfx-browser--bookmarks-filter
        (unless (string-empty-p (string-trim (or query ""))) (string-trim query)))
  (egfx-browser--bookmarks-refresh-buffer))

(defun egfx-browser-bookmarks-export-html (file)
  "Export `egfx-browser' bookmarks to FILE in Netscape HTML format.
Return the count of exported bookmarks."
  (interactive (list (read-file-name "Export bookmarks HTML to: " nil nil nil "bookmarks.html")))
  (let ((n (egfx-browser--store-bookmarks-export-netscape file)))
    (when (called-interactively-p 'any)
      (message "Exported %d bookmark(s) to %s" n file))
    n))

(defun egfx-browser-bookmarks-import-html (file)
  "Import bookmarks from Netscape HTML FILE into `egfx-browser'.
Return the count of imported bookmarks."
  (interactive (list (read-file-name "Import bookmarks HTML file: " nil nil t)))
  (let ((n (egfx-browser--store-bookmarks-import-netscape file)))
    (when (fboundp 'egfx-browser--refresh-all-chrome)
      (egfx-browser--refresh-all-chrome))
    (egfx-browser--bookmarks-refresh-buffer)
    (when (called-interactively-p 'any)
      (message "Imported %d bookmark(s) from %s" n file))
    n))

;; ---------------------------------------------------------------------------
;; Browsing History API & Manager Mode
;; ---------------------------------------------------------------------------

(defun egfx-browser--history-refresh-buffer ()
  "Refresh `*Browser History*' if it is currently live."
  (when-let* ((buf (get-buffer egfx-browser--history-buffer-name)))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (when (derived-mode-p 'egfx-browser-history-mode)
          (let* ((saved-id (tabulated-list-get-id))
                 (base-items (egfx-browser--store-history-list egfx-browser--history-filter 500))
                 (items
                  (if (and (stringp egfx-browser--history-filter)
                           (>= (string-bytes egfx-browser--history-filter) 3)
                           (fboundp 'egfx-browser--client-memory-search-fast))
                      (let ((seen (make-hash-table :test #'equal))
                            (extra nil))
                        (dolist (it base-items)
                          (when-let* ((u (plist-get it :url)))
                            (puthash u t seen)))
                        (dolist (h (ignore-errors
                                     (egfx-browser--client-memory-search-fast
                                      egfx-browser--history-filter 30)))
                          (let ((u (or (alist-get 'url h) "")))
                            (when (and (not (string-empty-p u))
                                       (not (gethash u seen)))
                              (puthash u t seen)
                              (let* ((ttl (or (alist-get 'title h) u))
                                     (snip (truncate-string-to-width
                                            (replace-regexp-in-string
                                             "[ \t\r\n]+" " "
                                             (string-trim (or (alist-get 'snippet h) "")))
                                            52 nil nil "…")))
                                (push (list :url u
                                            :title (if (string-empty-p snip)
                                                       (format "[Memory] %s" ttl)
                                                     (format "[Memory] %s · %s" ttl snip))
                                            :visit-count 1
                                            :last-visited (or (alist-get 'captured_at h)
                                                              (float-time)))
                                      extra)))))
                        (append base-items (nreverse extra)))
                    base-items)))
            (setq tabulated-list-entries
                  (mapcar
                   (lambda (h)
                     (let ((url (or (plist-get h :url) ""))
                           (ttl (or (plist-get h :title) ""))
                           (vc (or (plist-get h :visit-count) 1))
                           (ts (or (plist-get h :last-visited) 0.0)))
                       (list url (vector (format-time-string "%Y-%m-%d %H:%M" (seconds-to-time ts))
                                         (number-to-string vc)
                                         (if (string-empty-p ttl) url ttl)
                                         url))))
                   items))
            (tabulated-list-print t)
            (when saved-id
              (goto-char (point-min))
              (while (and (not (eobp))
                          (not (equal (tabulated-list-get-id) saved-id)))
                (forward-line 1))))))))
  (when (fboundp 'egfx-browser--hub-notify-changed)
    (egfx-browser--hub-notify-changed 'history)))

(defvar egfx-browser-history-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "RET") #'egfx-browser-history-open-at-point)
    (define-key map (kbd "o") #'egfx-browser-history-open-at-point)
    (define-key map (kbd "T") #'egfx-browser-history-open-background-at-point)
    (define-key map (kbd "j") #'next-line)
    (define-key map (kbd "k") #'previous-line)
    (define-key map (kbd "d") #'egfx-browser-history-delete-at-point)
    (define-key map (kbd "F") #'egfx-browser-history-forget-site-at-point)
    (define-key map (kbd "w") #'egfx-browser-history-copy-url-at-point)
    (define-key map (kbd "s") #'egfx-browser-history-filter)
    (define-key map (kbd "/") #'egfx-browser-history-filter)
    (define-key map (kbd "C") #'egfx-browser-history-clear)
    map)
  "Keymap active in `egfx-browser-history-mode' buffers.")

(define-derived-mode egfx-browser-history-mode tabulated-list-mode "Browser-History"
  "Major mode for inspecting and searching `egfx-browser' browsing history."
  (setq tabulated-list-format [("Visited" 17 t)
                               ("Hits" 6 nil)
                               ("Title" 36 t)
                               ("URL" 0 t)])
  (setq tabulated-list-padding 2)
  (add-hook 'tabulated-list-revert-hook #'egfx-browser--history-refresh-buffer nil t)
  (tabulated-list-init-header))

(defun egfx-browser-history-list (&optional query limit)
  "Return browsing history plists matching optional QUERY, newest first."
  (egfx-browser--store-history-list query limit))

(defun egfx-browser-history (&optional full-buffer)
  "Open browsing history via the unified floating Browser Hub or full buffer.
When called interactively on a GUI frame with `egfx-browser-panel-style' set
to `popup' and without prefix argument FULL-BUFFER, toggles the centered
floating Hub on the History view (press `E' inside the Hub or use `C-u H' to
expand to `*Browser History*').  Otherwise displays `*Browser History*' and
returns its buffer."
  (interactive "P")
  (if (and (not full-buffer)
           (called-interactively-p 'any)
           (display-graphic-p)
           (eq egfx-browser-panel-style 'popup)
           (fboundp 'egfx-browser--hub-open))
      (egfx-browser--hub-open 'history t)
    (let ((buf (get-buffer-create egfx-browser--history-buffer-name)))
      (with-current-buffer buf
        (unless (derived-mode-p 'egfx-browser-history-mode)
          (egfx-browser-history-mode))
        (egfx-browser--history-refresh-buffer))
      (egfx-browser--display-panel-buffer buf))))

(defun egfx-browser-history-open-at-point (&optional other-window)
  "Open the history URL on the current line in `egfx-browser'."
  (interactive "P")
  (let ((url (tabulated-list-get-id)))
    (unless (and (stringp url) (not (string-empty-p url)))
      (user-error "No history entry on this line"))
    (egfx-browser-open url other-window)))

(defun egfx-browser-history-open-background-at-point ()
  "Open the history URL on the current line in a background buffer."
  (interactive)
  (let ((url (tabulated-list-get-id)))
    (unless (and (stringp url) (not (string-empty-p url)))
      (user-error "No history entry on this line"))
    (egfx-browser-open-background url)))

(defun egfx-browser-history-delete-at-point ()
  "Delete the browsing history entry on the current line."
  (interactive)
  (let ((url (tabulated-list-get-id)))
    (unless (and (stringp url) (not (string-empty-p url)))
      (user-error "No history entry on this line"))
    (egfx-browser--store-history-delete url)
    (egfx-browser--history-refresh-buffer)
    (message "Deleted history entry: %s" url)))

(defun egfx-browser-history-forget-site-at-point ()
  "Forget all data, history, and overrides for the site on the current line."
  (interactive)
  (let ((url (tabulated-list-get-id)))
    (unless (and (stringp url) (not (string-empty-p url)))
      (user-error "No history entry on this line"))
    (let ((dom (egfx-browser--privacy-root-domain url)))
      (unless dom
        (user-error "History entry has no HTTP(S) domain to forget: %s" url))
      (when (called-interactively-p 'any)
        (unless (y-or-n-p
                 (format "Forget \"%s\" (cookies, cache, storage, history, site overrides)? "
                         dom))
          (user-error "Forget site canceled")))
      (let ((res (egfx-browser-forget-site dom)))
        (egfx-browser--history-refresh-buffer)
        (when (called-interactively-p 'any)
          (message "Forgot %s (history=%d overrides=%d adblock=%d native=%s)"
                   dom
                   (plist-get res :history)
                   (plist-get res :site-overrides)
                   (plist-get res :adblock)
                   (plist-get res :native-status)))
        res))))

(defun egfx-browser-history-copy-url-at-point ()
  "Copy the history URL on the current line to the kill ring."
  (interactive)
  (let ((url (tabulated-list-get-id)))
    (unless (and (stringp url) (not (string-empty-p url)))
      (user-error "No history entry on this line"))
    (kill-new url)
    (message "Copied URL: %s" url)
    url))

(defun egfx-browser-history-filter (query)
  "Filter `*Browser History*' rows by QUERY (empty clears filter)."
  (interactive
   (list (read-string "Filter history (empty to clear): " egfx-browser--history-filter)))
  (setq egfx-browser--history-filter
        (unless (string-empty-p (string-trim (or query ""))) (string-trim query)))
  (egfx-browser--history-refresh-buffer))

(defun egfx-browser-history-clear (&optional spec)
  "Clear browsing history entries according to SPEC and return count deleted.
SPEC nil clears all history; positive number N clears the last N days;
string DOMAIN clears matching URLs."
  (interactive
   (let* ((scopes '("last 1 day" "last 7 days" "domain" "all"))
          (table (lambda (str pred action)
                   (if (eq action 'metadata)
                       '(metadata (display-sort-function . identity)
                                  (cycle-sort-function . identity))
                     (complete-with-action action scopes str pred))))
          (mode (completing-read "Clear history scope [last 1 day]: "
                                 table nil t nil nil "last 1 day")))
     (list (pcase mode
             ("all"
              (unless (y-or-n-p "Permanently clear ALL browsing history? ")
                (user-error "History clear canceled"))
              nil)
             ("last 1 day" 1)
             ("last 7 days" 7)
             ("domain"
              (let ((dom (string-trim (read-string "Domain substring to clear: "))))
                (when (string-empty-p dom)
                  (user-error "Domain substring cannot be empty"))
                dom))
             (_ (user-error "Unsupported history clear scope: %S" mode))))))
  (let ((n (egfx-browser--store-history-clear spec)))
    (egfx-browser--history-refresh-buffer)
    (when (called-interactively-p 'any)
      (message "Cleared %d history entry(s)" n))
    n))

;; ---------------------------------------------------------------------------
;; Per-Tab Navigation History Stack Jump
;; ---------------------------------------------------------------------------

(defun egfx-browser-tab-history ()
  "Jump directly to any visited page in the current browser tab's history."
  (interactive)
  (egfx-browser--ensure-buffer)
  (let ((entries (egfx-browser--tab-history-entries)))
    (unless entries
      (user-error "No navigation history in this browser buffer"))
    (let* ((table (make-hash-table :test #'equal))
           (cands nil)
           (idx 1))
      (dolist (e entries)
        (let* ((url (plist-get e :url))
               (ttl (or (plist-get e :title) ""))
               (cur (plist-get e :current))
               (label (format "%s%2d. %s  %s"
                              (if cur "* " "  ")
                              idx
                              (if (string-empty-p ttl) url ttl)
                              url)))
          (puthash label url table)
          (push label cands)
          (cl-incf idx)))
      (let* ((ordered (nreverse cands))
             (coll (lambda (str pred action)
                     (if (eq action 'metadata)
                         '(metadata (display-sort-function . identity)
                                    (cycle-sort-function . identity))
                       (complete-with-action action ordered str pred))))
             (pick (completing-read "Tab history: " coll nil t))
             (target (gethash pick table)))
        (when (and (stringp target) (not (string-empty-p target)))
          (egfx-browser-goto target))))))

(provide 'egfx-browser-library)
;;; egfx-browser-library.el ends here
