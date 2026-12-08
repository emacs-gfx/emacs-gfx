;;; egfx-browser-store.el --- SQLite persistence layer for egfx-browser -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Zero-external-dependency persistence layer for `egfx-browser' built on
;; Emacs 29.1+'s native SQLite (`sqlite-open'), with an automatic in-memory
;; fallback when Emacs was compiled without SQLite support.
;;
;; Stores browsing history (with frecency ranking), bookmarks (with Netscape
;; HTML import/export), per-origin site preferences (zoom & remembered
;; permissions), finished downloads, and named tab sessions inside
;; `<egfx-browser-profile-directory>/browser.sqlite'.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'subr-x)
(require 'url-parse)

(declare-function sqlite-available-p "sqlite.c" ())
(declare-function sqlite-open "sqlite.c" (&optional file))
(declare-function sqlite-close "sqlite.c" (db))
(declare-function sqlite-execute "sqlite.c" (db query &optional values))
(declare-function sqlite-select "sqlite.c" (db query &optional values return-type))
(declare-function sqlite-transaction "sqlite.c" (db))
(declare-function sqlite-commit "sqlite.c" (db))
(declare-function sqlite-rollback "sqlite.c" (db))

(defvar egfx-browser-profile-directory)
(defvar egfx-browser-profiles-root)
(defvar egfx-browser-active-profile)
(defvar egfx-browser--profile-dir)

(defvar egfx-browser--store-dir-override nil
  "When dynamically bound, forces `egfx-browser--store-path' to use this dir.")

(defconst egfx-browser--store-schema-version "1"
  "Current SQLite schema version for `egfx-browser'.")

(defvar egfx-browser--store-dbs (make-hash-table :test #'equal)
  "Map expanded SQLite file paths to open database handles.")

(defvar egfx-browser--store-bm-cache (make-hash-table :test #'equal)
  "Map DB path to hash table of bookmarked URLs for O(1) header-line lookups.")

(defvar egfx-browser--store-meta-cache (make-hash-table :test #'equal)
  "Map DB path to hash table of `meta' key values for O(1) lookups.")

(defvar egfx-browser--store-site-cache (make-hash-table :test #'equal)
  "Map DB path to hash table of origin -> `(ZOOM . PREFS-ALIST)' for O(1) lookups.")

(defvar egfx-browser--store-mem (make-hash-table :test #'equal)
  "In-memory fallback store keyed by DB path when SQLite is unavailable.")

;; ---------------------------------------------------------------------------
;; Backend Selection, Initialization & Lifecycle
;; ---------------------------------------------------------------------------

(defun egfx-browser--store-sqlite-p ()
  "Return non-nil when native Emacs SQLite support is available."
  (and (fboundp 'sqlite-available-p)
       (sqlite-available-p)
       t))

(defun egfx-browser--store-path ()
  "Return the expanded path of the active `browser.sqlite' database."
  (let* ((buf-dir (and (boundp 'egfx-browser--profile-dir)
                       (stringp egfx-browser--profile-dir)
                       (not (string-empty-p egfx-browser--profile-dir))
                       egfx-browser--profile-dir))
         (active (and (boundp 'egfx-browser-active-profile)
                      (stringp egfx-browser-active-profile)
                      (string-trim egfx-browser-active-profile)))
         (dir (cond
               ((and (stringp egfx-browser--store-dir-override)
                     (not (string-empty-p egfx-browser--store-dir-override)))
                egfx-browser--store-dir-override)
               (buf-dir buf-dir)
               ((and active (not (string-empty-p active))
                     (not (string= active "default"))
                     (boundp 'egfx-browser-profiles-root)
                     (stringp egfx-browser-profiles-root))
                (expand-file-name active (expand-file-name egfx-browser-profiles-root)))
               ((and (boundp 'egfx-browser-profile-directory)
                     (stringp egfx-browser-profile-directory)
                     (not (string-empty-p egfx-browser-profile-directory)))
                egfx-browser-profile-directory)
               (t (expand-file-name "egfx-browser/profile" user-emacs-directory)))))
    (expand-file-name "browser.sqlite" (expand-file-name dir))))

(defun egfx-browser--store-mem-state (path)
  "Return the in-memory fallback table bundle for PATH."
  (or (gethash path egfx-browser--store-mem)
      (let ((st (list :history (make-hash-table :test #'equal)
                      :bookmarks (make-hash-table :test #'equal)
                      :site-prefs (make-hash-table :test #'equal)
                      :downloads nil
                      :sessions (make-hash-table :test #'equal))))
        (puthash path st egfx-browser--store-mem)
        st)))

(defun egfx-browser--store-init-schema (db)
  "Create tables and indexes in SQLite handle DB if not yet present."
  (ignore-errors (sqlite-execute db "PRAGMA journal_mode=WAL"))
  (ignore-errors (sqlite-execute db "PRAGMA synchronous=NORMAL"))
  (ignore-errors (sqlite-execute db "PRAGMA busy_timeout=3000"))
  (sqlite-execute
   db "CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT)")
  (sqlite-execute
   db
   "CREATE TABLE IF NOT EXISTS history (
      url TEXT PRIMARY KEY,
      title TEXT NOT NULL DEFAULT '',
      visit_count INTEGER NOT NULL DEFAULT 1,
      typed_count INTEGER NOT NULL DEFAULT 0,
      last_visited REAL NOT NULL
    )")
  (sqlite-execute
   db "CREATE INDEX IF NOT EXISTS idx_history_last ON history(last_visited DESC)")
  (sqlite-execute
   db
   "CREATE TABLE IF NOT EXISTS bookmarks (
      url TEXT PRIMARY KEY,
      title TEXT NOT NULL DEFAULT '',
      folder TEXT NOT NULL DEFAULT '',
      tags TEXT NOT NULL DEFAULT '',
      notes TEXT NOT NULL DEFAULT '',
      created_at REAL NOT NULL,
      updated_at REAL NOT NULL
    )")
  (sqlite-execute
   db "CREATE INDEX IF NOT EXISTS idx_bookmarks_updated ON bookmarks(updated_at DESC)")
  (sqlite-execute
   db
   "CREATE TABLE IF NOT EXISTS site_prefs (
      origin TEXT PRIMARY KEY,
      zoom REAL,
      prefs_json TEXT NOT NULL DEFAULT '{}',
      updated_at REAL NOT NULL
    )")
  (sqlite-execute
   db
   "CREATE TABLE IF NOT EXISTS downloads (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      url TEXT NOT NULL DEFAULT '',
      filename TEXT NOT NULL DEFAULT '',
      path TEXT NOT NULL DEFAULT '',
      received INTEGER NOT NULL DEFAULT 0,
      total INTEGER NOT NULL DEFAULT -1,
      state TEXT NOT NULL DEFAULT 'completed',
      error TEXT NOT NULL DEFAULT '',
      started_at REAL NOT NULL DEFAULT 0,
      updated_at REAL NOT NULL DEFAULT 0
    )")
  (sqlite-execute
   db
   "CREATE TABLE IF NOT EXISTS sessions (
      name TEXT NOT NULL,
      position INTEGER NOT NULL,
      url TEXT NOT NULL,
      title TEXT NOT NULL DEFAULT '',
      zoom REAL NOT NULL DEFAULT 1.0,
      pinned INTEGER NOT NULL DEFAULT 0,
      scroll_x INTEGER NOT NULL DEFAULT 0,
      scroll_y INTEGER NOT NULL DEFAULT 0,
      active INTEGER NOT NULL DEFAULT 0,
      profile TEXT NOT NULL DEFAULT 'default',
      saved_at REAL NOT NULL,
      PRIMARY KEY (name, position)
    )")
  (ignore-errors
    (sqlite-execute db "ALTER TABLE sessions ADD COLUMN profile TEXT NOT NULL DEFAULT 'default'"))
  (sqlite-execute
   db "INSERT OR REPLACE INTO meta (key, value) VALUES ('schema_version', ?)"
   (list egfx-browser--store-schema-version)))

(defun egfx-browser--store-db ()
  "Return the open SQLite handle for the active profile, or nil if fallback."
  (when (egfx-browser--store-sqlite-p)
    (let* ((path (egfx-browser--store-path))
           (existing (gethash path egfx-browser--store-dbs)))
      (or existing
          (condition-case nil
              (progn
                (make-directory (file-name-directory path) t)
                (let ((db (sqlite-open path)))
                  (egfx-browser--store-init-schema db)
                  (puthash path db egfx-browser--store-dbs)
                  db))
            (error nil))))))

(defun egfx-browser--store-close-dir (profile-dir)
  "Close any cached SQLite handle and caches for PROFILE-DIR."
  (when (and (stringp profile-dir) (not (string-empty-p profile-dir)))
    (let ((path (expand-file-name "browser.sqlite" (expand-file-name profile-dir))))
      (when-let* ((db (gethash path egfx-browser--store-dbs)))
        (ignore-errors (sqlite-close db))
        (remhash path egfx-browser--store-dbs))
      (remhash path egfx-browser--store-bm-cache)
      (remhash path egfx-browser--store-meta-cache)
      (remhash path egfx-browser--store-site-cache)
      (remhash path egfx-browser--store-mem))))

(defun egfx-browser--store-close-all ()
  "Close all open SQLite handles managed by `egfx-browser'."
  (maphash (lambda (_path db)
             (ignore-errors (sqlite-close db)))
           egfx-browser--store-dbs)
  (clrhash egfx-browser--store-dbs)
  (clrhash egfx-browser--store-bm-cache)
  (clrhash egfx-browser--store-meta-cache)
  (clrhash egfx-browser--store-site-cache))

(add-hook 'kill-emacs-hook #'egfx-browser--store-close-all)

(defun egfx-browser--store-trackable-url-p (url)
  "Return non-nil when URL should be recorded in browsing history."
  (and (stringp url)
       (not (string-empty-p url))
       (not (string-prefix-p "about:" url))
       (not (string-prefix-p "data:" url))
       (not (string-prefix-p "blob:" url))))

;; ---------------------------------------------------------------------------
;; Browsing History & Frecency
;; ---------------------------------------------------------------------------

(defun egfx-browser--store-frecency-score (visit-count typed-count last-visited now)
  "Compute browser frecency score from VISIT-COUNT, TYPED-COUNT, LAST-VISITED."
  (let* ((age-hours (max 0.0 (/ (- now (or last-visited 0.0)) 3600.0)))
         (weight (cond
                  ((<= age-hours 4.0) 4.0)
                  ((<= age-hours 24.0) 2.5)
                  ((<= age-hours 168.0) 1.5)
                  ((<= age-hours 720.0) 0.8)
                  (t 0.3)))
         (base (+ (max 1 (or visit-count 1))
                  (* 2 (max 0 (or typed-count 0))))))
    (* (float base) weight)))

(defun egfx-browser--store-record-visit (url title &optional typed)
  "Record a visit to URL with optional TITLE and TYPED flag."
  (when (egfx-browser--store-trackable-url-p url)
    (let ((ttl (string-trim (or title "")))
          (now (float-time))
          (typed-inc (if typed 1 0))
          (db (egfx-browser--store-db)))
      (if db
          (sqlite-execute
           db
           "INSERT INTO history (url, title, visit_count, typed_count, last_visited)
            VALUES (?, ?, 1, ?, ?)
            ON CONFLICT(url) DO UPDATE SET
              title = CASE WHEN excluded.title <> '' THEN excluded.title ELSE history.title END,
              visit_count = history.visit_count + 1,
              typed_count = history.typed_count + excluded.typed_count,
              last_visited = excluded.last_visited"
           (list url ttl typed-inc now))
        (let* ((ht (plist-get (egfx-browser--store-mem-state (egfx-browser--store-path)) :history))
               (cur (gethash url ht)))
          (if cur
              (progn
                (when (not (string-empty-p ttl)) (plist-put cur :title ttl))
                (plist-put cur :visit-count (1+ (or (plist-get cur :visit-count) 0)))
                (plist-put cur :typed-count (+ (or (plist-get cur :typed-count) 0) typed-inc))
                (plist-put cur :last-visited now))
            (puthash url (list :url url :title ttl :visit-count 1
                               :typed-count typed-inc :last-visited now)
                     ht)))))))

(defun egfx-browser--store-history-update-title (url title)
  "Update stored TITLE for existing history entry URL without bumping visits."
  (when (and (egfx-browser--store-trackable-url-p url)
             (stringp title)
             (not (string-empty-p (string-trim title))))
    (let ((ttl (string-trim title))
          (db (egfx-browser--store-db)))
      (if db
          (sqlite-execute db "UPDATE history SET title = ? WHERE url = ?" (list ttl url))
        (let* ((ht (plist-get (egfx-browser--store-mem-state (egfx-browser--store-path)) :history))
               (cur (gethash url ht)))
          (when cur (plist-put cur :title ttl)))))))

(defun egfx-browser--store-history-list (&optional query limit)
  "Return history entry plists matching optional QUERY, newest first."
  (let* ((lim (or limit 300))
         (q (and (stringp query) (not (string-empty-p (string-trim query)))
                 (downcase (string-trim query))))
         (db (egfx-browser--store-db)))
    (if db
        (let* ((rows (if q
                         (let ((pat (concat "%" q "%")))
                           (sqlite-select
                            db
                            "SELECT url, title, visit_count, typed_count, last_visited
                             FROM history
                             WHERE lower(url) LIKE ? OR lower(title) LIKE ?
                             ORDER BY last_visited DESC LIMIT ?"
                            (list pat pat lim)))
                       (sqlite-select
                        db
                        "SELECT url, title, visit_count, typed_count, last_visited
                         FROM history ORDER BY last_visited DESC LIMIT ?"
                        (list lim)))))
          (mapcar (lambda (r)
                    (list :url (nth 0 r)
                          :title (nth 1 r)
                          :visit-count (nth 2 r)
                          :typed-count (nth 3 r)
                          :last-visited (nth 4 r)))
                  rows))
      (let ((ht (plist-get (egfx-browser--store-mem-state (egfx-browser--store-path)) :history))
            (out nil))
        (maphash (lambda (_k v)
                   (when (or (null q)
                             (string-match-p (regexp-quote q) (downcase (or (plist-get v :url) "")))
                             (string-match-p (regexp-quote q) (downcase (or (plist-get v :title) ""))))
                     (push (copy-sequence v) out)))
                 ht)
        (setq out (sort out (lambda (a b)
                              (> (or (plist-get a :last-visited) 0.0)
                                 (or (plist-get b :last-visited) 0.0)))))
        (if (> (length out) lim) (cl-subseq out 0 lim) out)))))

(defun egfx-browser--store-history-frecency (&optional query limit)
  "Return history entry plists matching QUERY sorted by frecency score."
  (let* ((lim (or limit 100))
         (items (egfx-browser--store-history-list query (* lim 3)))
         (now (float-time))
         (scored (mapcar (lambda (it)
                           (cons (egfx-browser--store-frecency-score
                                  (plist-get it :visit-count)
                                  (plist-get it :typed-count)
                                  (plist-get it :last-visited)
                                  now)
                                 it))
                         items)))
    (setq scored (sort scored (lambda (a b) (> (car a) (car b)))))
    (let ((res (mapcar #'cdr scored)))
      (if (> (length res) lim) (cl-subseq res 0 lim) res))))

(defun egfx-browser--store-history-delete (url)
  "Remove a single history entry matching URL."
  (let ((db (egfx-browser--store-db)))
    (if db
        (sqlite-execute db "DELETE FROM history WHERE url = ?" (list url))
      (remhash url (plist-get (egfx-browser--store-mem-state (egfx-browser--store-path)) :history)))))

(defun egfx-browser--store-history-clear (&optional spec)
  "Clear history entries according to SPEC and return count deleted.
SPEC nil clears all history; positive number N clears entries from the
last N days; string DOMAIN clears entries whose URL contains DOMAIN."
  (let ((db (egfx-browser--store-db)))
    (if db
        (cond
         ((null spec)
          (let ((cnt (or (caar (sqlite-select db "SELECT COUNT(*) FROM history")) 0)))
            (sqlite-execute db "DELETE FROM history")
            cnt))
         ((numberp spec)
          (let* ((cutoff (- (float-time) (* (float spec) 86400.0)))
                 (cnt (or (caar (sqlite-select db "SELECT COUNT(*) FROM history WHERE last_visited >= ?"
                                               (list cutoff)))
                          0)))
            (sqlite-execute db "DELETE FROM history WHERE last_visited >= ?" (list cutoff))
            cnt))
         ((stringp spec)
          (let ((needle (downcase (string-trim spec))))
            (if (string-empty-p needle)
                0
              (let* ((pat (concat "%" needle "%"))
                     (cnt (or (caar (sqlite-select db "SELECT COUNT(*) FROM history WHERE lower(url) LIKE ?"
                                                   (list pat)))
                              0)))
                (sqlite-execute db "DELETE FROM history WHERE lower(url) LIKE ?" (list pat))
                cnt))))
         (t 0))
      (let* ((ht (plist-get (egfx-browser--store-mem-state (egfx-browser--store-path)) :history))
             (removed 0)
             (keys nil))
        (cond
         ((null spec)
          (setq removed (hash-table-count ht))
          (clrhash ht))
         ((numberp spec)
          (let ((cutoff (- (float-time) (* (float spec) 86400.0))))
            (maphash (lambda (k v)
                       (when (>= (or (plist-get v :last-visited) 0.0) cutoff)
                         (push k keys)))
                     ht)))
         ((stringp spec)
          (let ((needle (downcase (string-trim spec))))
            (unless (string-empty-p needle)
              (maphash (lambda (k _v)
                         (when (string-match-p (regexp-quote needle) (downcase k))
                           (push k keys)))
                       ht)))))
        (dolist (k keys)
          (remhash k ht)
          (cl-incf removed))
        removed))))

;; ---------------------------------------------------------------------------
;; Bookmarks + Netscape HTML Import / Export
;; ---------------------------------------------------------------------------

(defun egfx-browser--store-bm-url-set ()
  "Return the cached O(1) URL lookup hash-table for active profile bookmarks."
  (let* ((path (egfx-browser--store-path))
         (cached (gethash path egfx-browser--store-bm-cache)))
    (or cached
        (let ((set (make-hash-table :test #'equal))
              (db (egfx-browser--store-db)))
          (if db
              (dolist (r (sqlite-select db "SELECT url FROM bookmarks"))
                (puthash (car r) t set))
            (maphash (lambda (k _v) (puthash k t set))
                     (plist-get (egfx-browser--store-mem-state path) :bookmarks)))
          (puthash path set egfx-browser--store-bm-cache)
          set))))

(defun egfx-browser--store-bookmark-p (url)
  "Return non-nil when URL is currently bookmarked (O(1) cached)."
  (and (stringp url)
       (not (string-empty-p url))
       (gethash url (egfx-browser--store-bm-url-set))
       t))

(defun egfx-browser--store-bookmark-get (url)
  "Return bookmark plist for URL, or nil if not bookmarked."
  (when (and (stringp url) (not (string-empty-p url)))
    (let ((db (egfx-browser--store-db)))
      (if db
          (when-let* ((r (car (sqlite-select
                               db
                               "SELECT url, title, folder, tags, notes, created_at, updated_at
                                FROM bookmarks WHERE url = ?"
                               (list url)))))
            (list :url (nth 0 r) :title (nth 1 r) :folder (nth 2 r)
                  :tags (nth 3 r) :notes (nth 4 r)
                  :created-at (nth 5 r) :updated-at (nth 6 r)))
        (when-let* ((v (gethash url (plist-get (egfx-browser--store-mem-state (egfx-browser--store-path))
                                               :bookmarks))))
          (copy-sequence v))))))

(defun egfx-browser--store-bookmark-put (url title &optional folder tags notes)
  "Insert or update bookmark for URL with TITLE, FOLDER, TAGS, and NOTES."
  (let* ((ttl (string-trim (or title "")))
         (fld (string-trim (or folder "")))
         (tgs (string-trim (or tags "")))
         (nts (string-trim (or notes "")))
         (now (float-time))
         (db (egfx-browser--store-db)))
    (if db
        (sqlite-execute
         db
         "INSERT INTO bookmarks (url, title, folder, tags, notes, created_at, updated_at)
          VALUES (?, ?, ?, ?, ?, ?, ?)
          ON CONFLICT(url) DO UPDATE SET
            title = excluded.title,
            folder = excluded.folder,
            tags = excluded.tags,
            notes = excluded.notes,
            updated_at = excluded.updated_at"
         (list url ttl fld tgs nts now now))
      (let* ((ht (plist-get (egfx-browser--store-mem-state (egfx-browser--store-path)) :bookmarks))
             (old (gethash url ht))
             (created (or (and old (plist-get old :created-at)) now)))
        (puthash url (list :url url :title ttl :folder fld :tags tgs
                           :notes nts :created-at created :updated-at now)
                 ht)))
    (puthash url t (egfx-browser--store-bm-url-set))
    (egfx-browser--store-bookmark-get url)))

(defun egfx-browser--store-bookmark-delete (url)
  "Delete bookmark for URL if present."
  (let ((db (egfx-browser--store-db)))
    (if db
        (sqlite-execute db "DELETE FROM bookmarks WHERE url = ?" (list url))
      (remhash url (plist-get (egfx-browser--store-mem-state (egfx-browser--store-path)) :bookmarks))))
  (remhash url (egfx-browser--store-bm-url-set))
  t)

(defun egfx-browser--store-bookmark-list (&optional query folder tag)
  "Return bookmark plists matching optional QUERY, FOLDER, and TAG."
  (let* ((q (and (stringp query) (not (string-empty-p (string-trim query)))
                 (downcase (string-trim query))))
         (f (and (stringp folder) (not (string-empty-p (string-trim folder)))
                 (string-trim folder)))
         (tg (and (stringp tag) (not (string-empty-p (string-trim tag)))
                  (downcase (string-trim tag))))
         (db (egfx-browser--store-db))
         (all
          (if db
              (mapcar (lambda (r)
                        (list :url (nth 0 r) :title (nth 1 r) :folder (nth 2 r)
                              :tags (nth 3 r) :notes (nth 4 r)
                              :created-at (nth 5 r) :updated-at (nth 6 r)))
                      (sqlite-select
                       db
                       "SELECT url, title, folder, tags, notes, created_at, updated_at
                        FROM bookmarks ORDER BY updated_at DESC"))
            (let ((out nil))
              (maphash (lambda (_k v) (push (copy-sequence v) out))
                       (plist-get (egfx-browser--store-mem-state (egfx-browser--store-path))
                                  :bookmarks))
              (sort out (lambda (a b)
                          (> (or (plist-get a :updated-at) 0.0)
                             (or (plist-get b :updated-at) 0.0))))))))
    (cl-remove-if-not
     (lambda (b)
       (and (or (null f) (string= (or (plist-get b :folder) "") f))
            (or (null tg)
                (member tg (mapcar (lambda (s) (downcase (string-trim s)))
                                   (split-string (or (plist-get b :tags) "") "," t))))
            (or (null q)
                (string-match-p (regexp-quote q) (downcase (or (plist-get b :title) "")))
                (string-match-p (regexp-quote q) (downcase (or (plist-get b :url) "")))
                (string-match-p (regexp-quote q) (downcase (or (plist-get b :folder) "")))
                (string-match-p (regexp-quote q) (downcase (or (plist-get b :tags) "")))
                (string-match-p (regexp-quote q) (downcase (or (plist-get b :notes) ""))))))
     all)))

(defun egfx-browser--store-xml-escape (s)
  "Escape HTML entities in string S for Netscape bookmark export."
  (let ((out (or s "")))
    (setq out (replace-regexp-in-string "&" "&amp;" out t t))
    (setq out (replace-regexp-in-string "<" "&lt;" out t t))
    (setq out (replace-regexp-in-string ">" "&gt;" out t t))
    (setq out (replace-regexp-in-string "\"" "&quot;" out t t))
    out))

(defun egfx-browser--store-xml-unescape (s)
  "Decode basic HTML entities in string S during Netscape bookmark import."
  (let ((out (or s "")))
    (setq out (replace-regexp-in-string "&quot;" "\"" out t t))
    (setq out (replace-regexp-in-string "&#39;" "'" out t t))
    (setq out (replace-regexp-in-string "&lt;" "<" out t t))
    (setq out (replace-regexp-in-string "&gt;" ">" out t t))
    (setq out (replace-regexp-in-string "&amp;" "&" out t t))
    out))

(defun egfx-browser--store-bookmarks-export-netscape (file)
  "Export all bookmarks to FILE in standard Netscape HTML bookmark format.
Return the number of exported bookmarks."
  (let* ((items (egfx-browser--store-bookmark-list))
         (groups (make-hash-table :test #'equal))
         (folders nil)
         (count (length items)))
    (dolist (b items)
      (let ((f (or (plist-get b :folder) "")))
        (unless (gethash f groups)
          (push f folders))
        (push b (gethash f groups))))
    (setq folders (sort folders #'string<))
    (make-directory (file-name-directory (expand-file-name file)) t)
    (with-temp-file file
      (insert "<!DOCTYPE NETSCAPE-Bookmark-file-1>\n")
      (insert "<!-- Generated by egfx-browser -->\n")
      (insert "<META HTTP-EQUIV=\"Content-Type\" CONTENT=\"text/html; charset=UTF-8\">\n")
      (insert "<TITLE>Bookmarks</TITLE>\n")
      (insert "<H1>Bookmarks</H1>\n")
      (insert "<DL><p>\n")
      (dolist (f folders)
        (let ((entries (nreverse (gethash f groups))))
          (when (not (string-empty-p f))
            (insert (format "    <DT><H3>%s</H3>\n    <DL><p>\n"
                            (egfx-browser--store-xml-escape f))))
          (dolist (b entries)
            (let ((indent (if (string-empty-p f) "    " "        "))
                  (url (egfx-browser--store-xml-escape (plist-get b :url)))
                  (ttl (egfx-browser--store-xml-escape
                        (if (string-empty-p (or (plist-get b :title) ""))
                            (plist-get b :url)
                          (plist-get b :title))))
                  (ts (round (or (plist-get b :created-at) (float-time))))
                  (tgs (or (plist-get b :tags) "")))
              (insert (format "%s<DT><A HREF=\"%s\" ADD_DATE=\"%d\"%s>%s</A>\n"
                              indent url ts
                              (if (string-empty-p tgs)
                                  ""
                                (format " TAGS=\"%s\"" (egfx-browser--store-xml-escape tgs)))
                              ttl))))
          (when (not (string-empty-p f))
            (insert "    </DL><p>\n"))))
      (insert "</DL><p>\n"))
    count))

(defun egfx-browser--store-bookmarks-import-netscape (file)
  "Import bookmarks from Netscape HTML bookmark FILE.
Return the number of imported bookmarks."
  (let ((count 0)
        (folder-stack nil)
        (pending-folder nil))
    (with-temp-buffer
      (insert-file-contents file)
      (goto-char (point-min))
      (let ((case-fold-search t))
        (while (re-search-forward
                "<H3[^>]*>\\([^<]*\\)</H3>\\|<DL\\b\\|</DL>\\|<A\\s-+\\([^>]+\\)>\\([^<]*\\)</A>"
                nil t)
          (cond
           ((match-string 1)
            (setq pending-folder
                  (string-trim (egfx-browser--store-xml-unescape (match-string 1)))))
           ((string-prefix-p "<dl" (downcase (match-string 0)))
            (when pending-folder
              (push pending-folder folder-stack)
              (setq pending-folder nil)))
           ((string-prefix-p "</dl" (downcase (match-string 0)))
            (when folder-stack (pop folder-stack)))
           ((match-string 2)
            (let* ((attrs (match-string 2))
                   (title (string-trim (egfx-browser--store-xml-unescape (match-string 3))))
                   (href (when (string-match "HREF=\"\\([^\"]+\\)\"" attrs)
                           (egfx-browser--store-xml-unescape (match-string 1 attrs))))
                   (tags (when (string-match "TAGS=\"\\([^\"]*\\)\"" attrs)
                           (egfx-browser--store-xml-unescape (match-string 1 attrs))))
                   (folder (mapconcat #'identity (reverse folder-stack) "/")))
              (when (and href (not (string-empty-p href))
                         (string-match-p "\\`\\(?:https?\\|file\\):" href))
                (egfx-browser--store-bookmark-put href title folder tags "")
                (cl-incf count))))))))
    count))

;; ---------------------------------------------------------------------------
;; Per-Origin Site Preferences (Zoom & Remembered Permissions)
;; ---------------------------------------------------------------------------

(defun egfx-browser--store-meta-table (path)
  "Return the per-DB `meta' cache hash table for PATH."
  (or (gethash path egfx-browser--store-meta-cache)
      (let ((ht (make-hash-table :test #'equal)))
        (puthash path ht egfx-browser--store-meta-cache)
        ht)))

(defun egfx-browser--store-site-table (path)
  "Return the per-DB `site_prefs' cache hash table for PATH."
  (or (gethash path egfx-browser--store-site-cache)
      (let ((ht (make-hash-table :test #'equal)))
        (puthash path ht egfx-browser--store-site-cache)
        ht)))

(defun egfx-browser--store-site-row (origin)
  "Return `(ZOOM . PREFS-ALIST)' for ORIGIN."
  (let* ((path (egfx-browser--store-path))
         (db (egfx-browser--store-db)))
    (if db
        (let* ((ht (egfx-browser--store-site-table path))
               (cached (gethash origin ht 'egfx-browser--store-miss)))
          (if (not (eq cached 'egfx-browser--store-miss))
              (cons (car cached) (copy-alist (cdr cached)))
            (let ((row (if-let* ((r (car (sqlite-select
                                          db "SELECT zoom, prefs_json FROM site_prefs WHERE origin = ?"
                                          (list origin)))))
                           (let ((z (nth 0 r))
                                 (prefs (ignore-errors
                                          (json-parse-string (or (nth 1 r) "{}")
                                                             :object-type 'alist))))
                             (cons z (and (listp prefs) prefs)))
                         (cons nil nil))))
              (puthash origin (cons (car row) (copy-alist (cdr row))) ht)
              (cons (car row) (copy-alist (cdr row))))))
      (let* ((ht (plist-get (egfx-browser--store-mem-state path)
                            :site-prefs))
             (row (gethash origin ht)))
        (if row (cons (car row) (copy-alist (cdr row))) (cons nil nil))))))

(defun egfx-browser--store-site-row-put (origin zoom prefs-alist)
  "Persist ZOOM and PREFS-ALIST for ORIGIN."
  (let* ((path (egfx-browser--store-path))
         (db (egfx-browser--store-db))
         (now (float-time)))
    (if db
        (let ((json-str (if prefs-alist (json-encode prefs-alist) "{}")))
          (if (and (null zoom) (null prefs-alist))
              (sqlite-execute db "DELETE FROM site_prefs WHERE origin = ?" (list origin))
            (sqlite-execute
             db
             "INSERT INTO site_prefs (origin, zoom, prefs_json, updated_at)
              VALUES (?, ?, ?, ?)
              ON CONFLICT(origin) DO UPDATE SET
                zoom = excluded.zoom,
                prefs_json = excluded.prefs_json,
                updated_at = excluded.updated_at"
             (list origin zoom json-str now)))
          (puthash origin (cons zoom (copy-alist prefs-alist))
                   (egfx-browser--store-site-table path)))
      (let ((ht (plist-get (egfx-browser--store-mem-state path)
                           :site-prefs)))
        (if (and (null zoom) (null prefs-alist))
            (remhash origin ht)
          (puthash origin (cons zoom (copy-alist prefs-alist)) ht))))))

(defun egfx-browser--store-meta-get (key)
  "Return string value for KEY in `meta' table, or nil."
  (let* ((path (egfx-browser--store-path))
         (db (egfx-browser--store-db)))
    (if db
        (let* ((ht (egfx-browser--store-meta-table path))
               (cached (gethash key ht 'egfx-browser--store-miss)))
          (if (not (eq cached 'egfx-browser--store-miss))
              (unless (eq cached 'egfx-browser--store-nil) cached)
            (let ((val (caar (sqlite-select db "SELECT value FROM meta WHERE key = ?" (list key)))))
              (puthash key (if (null val) 'egfx-browser--store-nil val) ht)
              val)))
      (let* ((st (egfx-browser--store-mem-state path))
             (meta (plist-get st :meta)))
        (and (hash-table-p meta) (gethash key meta))))))

(defun egfx-browser--store-meta-set (key value)
  "Persist string VALUE under KEY in `meta' table (nil removes KEY)."
  (let* ((path (egfx-browser--store-path))
         (db (egfx-browser--store-db)))
    (if db
        (let ((ht (egfx-browser--store-meta-table path)))
          (if (null value)
              (progn
                (sqlite-execute db "DELETE FROM meta WHERE key = ?" (list key))
                (puthash key 'egfx-browser--store-nil ht))
            (let ((str (format "%s" value)))
              (sqlite-execute db "INSERT OR REPLACE INTO meta (key, value) VALUES (?, ?)"
                              (list key str))
              (puthash key str ht))))
      (let* ((st (egfx-browser--store-mem-state path))
             (meta (or (plist-get st :meta)
                       (let ((ht (make-hash-table :test #'equal)))
                         (plist-put st :meta ht)
                         ht))))
        (if (null value)
            (remhash key meta)
          (puthash key (format "%s" value) meta))))))

(defun egfx-browser--store-zoom-clear-all ()
  "Clear all persisted per-origin zoom settings and return count cleared."
  (let* ((path (egfx-browser--store-path))
         (db (egfx-browser--store-db))
         (removed 0))
    (if db
        (progn
          (setq removed (or (caar (sqlite-select
                                   db "SELECT COUNT(*) FROM site_prefs WHERE zoom IS NOT NULL"))
                            0))
          (sqlite-execute db "UPDATE site_prefs SET zoom = NULL WHERE zoom IS NOT NULL")
          (sqlite-execute db "DELETE FROM site_prefs WHERE zoom IS NULL AND (prefs_json = '{}' OR prefs_json = '')")
          (remhash path egfx-browser--store-site-cache)
          removed)
      (let ((ht (plist-get (egfx-browser--store-mem-state path)
                           :site-prefs))
            (drop nil))
        (maphash (lambda (orig row)
                   (when (car row)
                     (cl-incf removed)
                     (setcar row nil)
                     (when (null (cdr row))
                       (push orig drop))))
                 ht)
        (dolist (o drop) (remhash o ht))
        removed))))

(defun egfx-browser--store-site-zoom-get (origin)
  "Return remembered zoom factor for ORIGIN, or nil if default."
  (let ((z (car (egfx-browser--store-site-row origin))))
    (and (numberp z) (> z 0.0) (float z))))

(defun egfx-browser--store-site-zoom-set (origin zoom)
  "Persist ZOOM for ORIGIN, or clear custom zoom when ZOOM is nil or ~1.0."
  (let* ((row (egfx-browser--store-site-row origin))
         (norm-z (and (numberp zoom) (> (abs (- (float zoom) 1.0)) 0.01) (float zoom))))
    (egfx-browser--store-site-row-put origin norm-z (cdr row))))

(defun egfx-browser--store-site-pref-get (origin key)
  "Return persisted per-origin preference KEY for ORIGIN, or nil."
  (let ((prefs (cdr (egfx-browser--store-site-row origin))))
    (alist-get key prefs)))

(defun egfx-browser--store-site-pref-stage (origin key value)
  "Update the in-memory site-pref cache for ORIGIN's KEY without disk I/O.
Call `egfx-browser--store-site-pref-set' afterwards to flush to SQLite."
  (let* ((row (egfx-browser--store-site-row origin))
         (zoom (car row))
         (prefs (assq-delete-all key (copy-alist (cdr row)))))
    (when (not (null value))
      (push (cons key value) prefs))
    (if (egfx-browser--store-db)
        (puthash origin (cons zoom (copy-alist prefs))
                 (egfx-browser--store-site-table (egfx-browser--store-path)))
      (egfx-browser--store-site-row-put origin zoom prefs))
    value))

(defun egfx-browser--store-site-pref-set (origin key value)
  "Persist per-origin preference KEY to VALUE for ORIGIN (nil removes KEY)."
  (let* ((row (egfx-browser--store-site-row origin))
         (zoom (car row))
         (prefs (assq-delete-all key (copy-alist (cdr row)))))
    (when (not (null value))
      (push (cons key value) prefs))
    (egfx-browser--store-site-row-put origin zoom prefs)
    value))

(defun egfx-browser--store-permission-get (origin kind)
  "Return remembered permission (`allow' or `deny') for ORIGIN and KIND, or nil."
  (let* ((prefs (cdr (egfx-browser--store-site-row origin)))
         (perms (alist-get 'permissions prefs))
         (val (alist-get kind perms)))
    (cond
     ((equal val "allow") 'allow)
     ((equal val "deny") 'deny)
     ((memq val '(allow deny)) val)
     (t nil))))

(defun egfx-browser--store-permission-set (origin kind decision)
  "Persist site permission DECISION (`allow' or `deny') for ORIGIN and KIND."
  (let* ((row (egfx-browser--store-site-row origin))
         (zoom (car row))
         (prefs (copy-alist (cdr row)))
         (perms (copy-alist (alist-get 'permissions prefs))))
    (setf (alist-get kind perms) (symbol-name decision))
    (setf (alist-get 'permissions prefs) perms)
    (egfx-browser--store-site-row-put origin zoom prefs)))

(defun egfx-browser--store-permissions-all ()
  "Return sorted alist of `((ORIGIN . KIND) . DECISION)' across all origins."
  (let ((entries nil)
        (db (egfx-browser--store-db)))
    (if db
        (dolist (r (sqlite-select db "SELECT origin, prefs_json FROM site_prefs"))
          (let* ((origin (nth 0 r))
                 (prefs (ignore-errors
                          (json-parse-string (or (nth 1 r) "{}") :object-type 'alist)))
                 (perms (and (listp prefs) (alist-get 'permissions prefs))))
            (dolist (pair perms)
              (let ((dec (cond ((equal (cdr pair) "allow") 'allow)
                               ((equal (cdr pair) "deny") 'deny)
                               (t nil))))
                (when dec
                  (push (cons (cons origin (car pair)) dec) entries))))))
      (maphash (lambda (origin row)
                 (dolist (pair (alist-get 'permissions (cdr row)))
                   (let ((dec (cond ((equal (cdr pair) "allow") 'allow)
                                    ((equal (cdr pair) "deny") 'deny)
                                    ((memq (cdr pair) '(allow deny)) (cdr pair))
                                    (t nil))))
                     (when dec
                       (push (cons (cons origin (car pair)) dec) entries)))))
               (plist-get (egfx-browser--store-mem-state (egfx-browser--store-path))
                          :site-prefs)))
    (sort entries (lambda (a b)
                    (or (string< (caar a) (caar b))
                        (and (string= (caar a) (caar b))
                             (string< (symbol-name (cdar a)) (symbol-name (cdar b)))))))))

(defun egfx-browser--store-permissions-clear (&optional origin)
  "Clear persisted permissions for ORIGIN (or all origins when nil).
Return count of cleared permission entries."
  (let ((all (egfx-browser--store-permissions-all))
        (removed 0)
        (touched nil))
    (dolist (e all)
      (let ((orig (caar e)))
        (when (or (null origin) (string= orig origin))
          (cl-incf removed)
          (cl-pushnew orig touched :test #'equal))))
    (dolist (orig touched)
      (let* ((row (egfx-browser--store-site-row orig))
             (prefs (assq-delete-all 'permissions (copy-alist (cdr row)))))
        (egfx-browser--store-site-row-put orig (car row) prefs)))
    removed))

;; ---------------------------------------------------------------------------
;; Download History Persistence
;; ---------------------------------------------------------------------------

(defun egfx-browser--store-download-save (rec)
  "Persist a finished download record REC."
  (let ((db (egfx-browser--store-db)))
    (if db
        (sqlite-execute
         db
         "INSERT INTO downloads (url, filename, path, received, total, state, error, started_at, updated_at)
          VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)"
         (list (or (plist-get rec :url) "")
               (or (plist-get rec :filename) "")
               (or (plist-get rec :path) "")
               (or (plist-get rec :received) 0)
               (or (plist-get rec :total) -1)
               (symbol-name (or (plist-get rec :state) 'completed))
               (or (plist-get rec :error) "")
               (or (plist-get rec :started-at) (float-time))
               (or (plist-get rec :updated-at) (float-time))))
      (let ((st (egfx-browser--store-mem-state (egfx-browser--store-path))))
        (plist-put st :downloads (cons (copy-sequence rec) (plist-get st :downloads)))))))

(defun egfx-browser--store-downloads-list (&optional limit)
  "Return persisted finished downloads, newest first."
  (let ((lim (or limit 100))
        (db (egfx-browser--store-db)))
    (if db
        (mapcar (lambda (r)
                  (list :persisted-id (nth 0 r)
                        :url (nth 1 r)
                        :filename (nth 2 r)
                        :path (nth 3 r)
                        :received (nth 4 r)
                        :total (nth 5 r)
                        :state (intern (or (nth 6 r) "completed"))
                        :error (nth 7 r)
                        :started-at (nth 8 r)
                        :updated-at (nth 9 r)))
                (sqlite-select
                 db
                 "SELECT id, url, filename, path, received, total, state, error, started_at, updated_at
                  FROM downloads ORDER BY id DESC LIMIT ?"
                 (list lim)))
      (let ((dls (plist-get (egfx-browser--store-mem-state (egfx-browser--store-path)) :downloads)))
        (mapcar #'copy-sequence (if (> (length dls) lim) (cl-subseq dls 0 lim) dls))))))

(defun egfx-browser--store-downloads-clear ()
  "Delete all persisted download history records."
  (let ((db (egfx-browser--store-db)))
    (if db
        (sqlite-execute db "DELETE FROM downloads")
      (plist-put (egfx-browser--store-mem-state (egfx-browser--store-path)) :downloads nil))))

;; ---------------------------------------------------------------------------
;; Named Tab Sessions
;; ---------------------------------------------------------------------------

(defun egfx-browser--store-session-save (name entries)
  "Persist ordered list of tab ENTRIES under session NAME."
  (let ((sname (if (and (stringp name) (not (string-empty-p (string-trim name))))
                   (string-trim name)
                 "default"))
        (now (float-time))
        (db (egfx-browser--store-db)))
    (if db
        (progn
          (sqlite-transaction db)
          (condition-case err
              (progn
                (sqlite-execute db "DELETE FROM sessions WHERE name = ?" (list sname))
                (let ((pos 0))
                  (dolist (e entries)
                    (sqlite-execute
                     db
                     "INSERT INTO sessions
                        (name, position, url, title, zoom, pinned, scroll_x, scroll_y, active, profile, saved_at)
                      VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)"
                     (list sname pos
                           (or (plist-get e :url) "")
                           (or (plist-get e :title) "")
                           (float (or (plist-get e :zoom) 1.0))
                           (if (plist-get e :pinned) 1 0)
                           (or (plist-get e :scroll-x) 0)
                           (or (plist-get e :scroll-y) 0)
                           (if (plist-get e :active) 1 0)
                           (or (plist-get e :profile) "default")
                           now))
                    (cl-incf pos)))
                (sqlite-commit db))
            (error
             (ignore-errors (sqlite-rollback db))
             (signal (car err) (cdr err)))))
      (puthash sname (mapcar #'copy-sequence entries)
               (plist-get (egfx-browser--store-mem-state (egfx-browser--store-path))
                          :sessions)))
    (length entries)))

(defun egfx-browser--store-session-load (name)
  "Return ordered list of saved tab plists for session NAME."
  (let ((sname (if (and (stringp name) (not (string-empty-p (string-trim name))))
                   (string-trim name)
                 "default"))
        (db (egfx-browser--store-db)))
    (if db
        (mapcar (lambda (r)
                  (list :url (nth 0 r)
                        :title (nth 1 r)
                        :zoom (float (or (nth 2 r) 1.0))
                        :pinned (= (or (nth 3 r) 0) 1)
                        :scroll-x (or (nth 4 r) 0)
                        :scroll-y (or (nth 5 r) 0)
                        :active (= (or (nth 6 r) 0) 1)
                        :profile (or (nth 7 r) "default")
                        :saved-at (nth 8 r)))
                (sqlite-select
                 db
                 "SELECT url, title, zoom, pinned, scroll_x, scroll_y, active, profile, saved_at
                  FROM sessions WHERE name = ? ORDER BY position ASC"
                 (list sname)))
      (mapcar #'copy-sequence
              (gethash sname
                       (plist-get (egfx-browser--store-mem-state (egfx-browser--store-path))
                                  :sessions))))))

(defun egfx-browser--store-session-names ()
  "Return list of saved session names."
  (let ((db (egfx-browser--store-db)))
    (if db
        (mapcar #'car
                (sqlite-select db "SELECT DISTINCT name FROM sessions ORDER BY name ASC"))
      (let ((names nil))
        (maphash (lambda (k _v) (push k names))
                 (plist-get (egfx-browser--store-mem-state (egfx-browser--store-path))
                            :sessions))
        (sort names #'string<)))))

(defun egfx-browser--store-session-delete (name)
  "Delete saved session NAME."
  (let ((sname (or name "default"))
        (db (egfx-browser--store-db)))
    (if db
        (sqlite-execute db "DELETE FROM sessions WHERE name = ?" (list sname))
      (remhash sname
               (plist-get (egfx-browser--store-mem-state (egfx-browser--store-path))
                          :sessions)))))

(provide 'egfx-browser-store)
;;; egfx-browser-store.el ends here
