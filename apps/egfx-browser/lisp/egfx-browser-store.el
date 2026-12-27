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

(defcustom egfx-browser-persist-settings t
  "When non-nil, persist interactive global settings across Emacs sessions.
Interactive global changes (dark mode policy/engine, custom web fonts and
policy, tab UI style, global adblock, active profile, global User-Agent, and
proxy) are saved in the default profile store and restored on startup unless
the user subsequently changed the corresponding variable in their init file.
When nil, interactive global changes apply to the current Emacs session only."
  :type 'boolean
  :group 'egfx-browser)

(defvar egfx-browser--store-dir-override nil
  "When dynamically bound, forces `egfx-browser--store-path' to use this dir.")

(defconst egfx-browser--store-schema-version "4"
  "Current SQLite schema version for `egfx-browser'.")

(defvar egfx-browser--store-dbs (make-hash-table :test #'equal)
  "Map expanded SQLite file paths to open database handles.")

(defvar egfx-browser--store-bm-cache (make-hash-table :test #'equal)
  "Map DB path to hash table of bookmarked URLs for O(1) header-line lookups.")

(defvar egfx-browser--store-meta-cache (make-hash-table :test #'equal)
  "Map DB path to hash table of `meta' key values for O(1) lookups.")

(defvar egfx-browser--store-site-cache (make-hash-table :test #'equal)
  "Map DB path to hash table of origin -> `(ZOOM . PREFS-ALIST)' for O(1) lookups.")

(defvar egfx-browser--store-dark-overrides-cache (make-hash-table :test #'equal)
  "Map DB path to hash table of origin -> `\"dark\"'|`\"light\"' overrides.")

(defvar egfx-browser--store-mem (make-hash-table :test #'equal)
  "In-memory fallback store keyed by DB path when SQLite is unavailable.")

(defvar egfx-browser--prefs-hydrated (make-hash-table :test #'equal)
  "Map default DB path to t once Tier-1 global preferences have been hydrated.")

(defvar egfx-browser--prefs-baselines (make-hash-table :test #'equal)
  "Map default DB path to startup `(SYM . VALUE)' baselines for 3-way merge.")

(defconst egfx-browser--global-pref-specs
  '(("color-scheme"     egfx-browser-color-scheme     symbol  (auto dark light) "Color scheme")
    ("dark-reader"      egfx-browser-dark-reader      symbol  (auto force nil)  "Dark Reader")
    ("font-override"    egfx-browser-font-override    symbol  (manual always never) "Custom font policy")
    ("font-latin"       egfx-browser-font-latin       string  nil "Latin body font")
    ("font-cjk"         egfx-browser-font-cjk         string  nil "CJK body font")
    ("font-mono-latin"  egfx-browser-font-mono-latin  string  nil "Latin mono font")
    ("font-mono-cjk"    egfx-browser-font-mono-cjk    string  nil "CJK mono font")
    ("chrome-layout"    egfx-browser-chrome-layout    symbol  (topbar classic sidebar minimal) "Chrome layout")
    ("tab-style"        egfx-browser-tab-style        symbol  (compact fixed sidebar popover none) "Legacy tab UI style")
    ("adblock-enabled"  egfx-browser-adblock-enabled  boolean nil "Global adblock")
    ("active-profile"   egfx-browser-active-profile   profile nil "Active profile")
    ("user-agent"       egfx-browser-user-agent       string  nil "Global User-Agent")
    ("proxy"            egfx-browser-proxy            string  nil "Global proxy"))
  "Declarative registry of interactively persisted global preferences (Tier 1).
Each entry is `(KEY SYM TYPE CHOICES LABEL)'.")

(defconst egfx-browser--site-pref-specs
  '((dark-mode     :plist-key :color-scheme  :label "scheme")
    (font-override :plist-key :font-override :label "font")
    (user-agent    :plist-key :user-agent    :label "ua")
    (passthrough   :plist-key :passthrough   :label "pass"))
  "Declarative registry of persisted Tier-2 per-origin site preferences.")

;; ---------------------------------------------------------------------------
;; Backend Selection, Initialization & Lifecycle
;; ---------------------------------------------------------------------------

(defun egfx-browser--store-sqlite-p ()
  "Return non-nil when native Emacs SQLite support is available."
  (and (fboundp 'sqlite-available-p)
       (sqlite-available-p)
       t))

(defun egfx-browser--store-default-dir ()
  "Return the expanded storage directory of the default profile."
  (expand-file-name
   (if (and (boundp 'egfx-browser-profile-directory)
            (stringp egfx-browser-profile-directory)
            (not (string-empty-p egfx-browser-profile-directory)))
       egfx-browser-profile-directory
     (expand-file-name "egfx-browser/profile" user-emacs-directory))))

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
                      :sessions (make-hash-table :test #'equal)
                      :v4-sessions (make-hash-table :test #'equal)
                      :v4-tabs (make-hash-table :test #'equal)
                      :v4-groups (make-hash-table :test #'equal)
                      :v4-checkpoints (make-hash-table :test #'equal)
                      :v4-leases (make-hash-table :test #'equal)
                      :v4-pending nil)))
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
   db
   "CREATE TABLE IF NOT EXISTS workspace_sessions (
      session_id TEXT PRIMARY KEY,
      label TEXT NOT NULL,
      scope TEXT NOT NULL DEFAULT 'global',
      project_root TEXT NOT NULL DEFAULT '',
      active_tab_id TEXT NOT NULL DEFAULT '',
      parent_id TEXT NOT NULL DEFAULT '',
      profile TEXT NOT NULL DEFAULT '',
      proxy TEXT NOT NULL DEFAULT '',
      color TEXT NOT NULL DEFAULT '',
      icon TEXT NOT NULL DEFAULT '',
      created_at REAL NOT NULL,
      updated_at REAL NOT NULL
    )")
  (dolist (col '("profile TEXT NOT NULL DEFAULT ''"
                 "proxy TEXT NOT NULL DEFAULT ''"
                 "color TEXT NOT NULL DEFAULT ''"
                 "icon TEXT NOT NULL DEFAULT ''"))
    (ignore-errors
      (sqlite-execute db (concat "ALTER TABLE workspace_sessions ADD COLUMN " col))))
  (sqlite-execute
   db
   "CREATE TABLE IF NOT EXISTS tab_groups (
      group_id TEXT PRIMARY KEY,
      session_id TEXT NOT NULL,
      title TEXT NOT NULL DEFAULT '',
      color TEXT NOT NULL DEFAULT '#38bdf8',
      collapsed INTEGER NOT NULL DEFAULT 0,
      auto_created INTEGER NOT NULL DEFAULT 1,
      position INTEGER NOT NULL DEFAULT 0,
      updated_at REAL NOT NULL
    )")
  (sqlite-execute
   db "CREATE INDEX IF NOT EXISTS idx_tab_groups_sid_pos ON tab_groups(session_id, position)")
  (sqlite-execute
   db
   "CREATE TABLE IF NOT EXISTS session_tabs (
      tab_id TEXT PRIMARY KEY,
      session_id TEXT NOT NULL,
      position INTEGER NOT NULL,
      url TEXT NOT NULL,
      title TEXT NOT NULL DEFAULT '',
      profile TEXT NOT NULL DEFAULT 'default',
      pinned INTEGER NOT NULL DEFAULT 0,
      zoom REAL NOT NULL DEFAULT 1.0,
      scroll_x INTEGER NOT NULL DEFAULT 0,
      scroll_y INTEGER NOT NULL DEFAULT 0,
      scroll_ratio REAL NOT NULL DEFAULT 0.0,
      muted INTEGER NOT NULL DEFAULT 0,
      host_mode TEXT NOT NULL DEFAULT 'embedded',
      owner_client TEXT NOT NULL DEFAULT '',
      act_state TEXT NOT NULL DEFAULT 'idle',
      act_kind TEXT NOT NULL DEFAULT '',
      act_msg TEXT NOT NULL DEFAULT '',
      need_human INTEGER NOT NULL DEFAULT 0,
      parent_tab_id TEXT NOT NULL DEFAULT '',
      group_id TEXT NOT NULL DEFAULT '',
      pinned_home_url TEXT NOT NULL DEFAULT '',
      archived_earlier INTEGER NOT NULL DEFAULT 0,
      last_active REAL NOT NULL DEFAULT 0.0,
      updated_at REAL NOT NULL
    )")
  (dolist (col '("parent_tab_id TEXT NOT NULL DEFAULT ''"
                 "group_id TEXT NOT NULL DEFAULT ''"
                 "pinned_home_url TEXT NOT NULL DEFAULT ''"
                 "archived_earlier INTEGER NOT NULL DEFAULT 0"
                 "last_active REAL NOT NULL DEFAULT 0.0"))
    (ignore-errors
      (sqlite-execute db (concat "ALTER TABLE session_tabs ADD COLUMN " col))))
  (sqlite-execute
   db "CREATE INDEX IF NOT EXISTS idx_session_tabs_sid_pos ON session_tabs(session_id, position)")
  (sqlite-execute
   db
   "CREATE TABLE IF NOT EXISTS tab_checkpoints (
      tab_id TEXT PRIMARY KEY,
      history_json TEXT NOT NULL DEFAULT '[]',
      drafts_json TEXT NOT NULL DEFAULT '{}',
      media_time REAL NOT NULL DEFAULT 0.0,
      anchor_json TEXT NOT NULL DEFAULT '{}',
      updated_at REAL NOT NULL
    )")
  (sqlite-execute
   db
   "CREATE TABLE IF NOT EXISTS client_leases (
      client_id TEXT PRIMARY KEY,
      label TEXT NOT NULL,
      kind TEXT NOT NULL DEFAULT 'emacs-gui',
      host TEXT NOT NULL,
      pid INTEGER NOT NULL,
      session_id TEXT NOT NULL,
      remote_control INTEGER NOT NULL DEFAULT 0,
      heartbeat_at REAL NOT NULL
    )")
  (sqlite-execute
   db
   "CREATE TABLE IF NOT EXISTS pending_queue (
      seq INTEGER PRIMARY KEY AUTOINCREMENT,
      session_id TEXT NOT NULL,
      action TEXT NOT NULL,
      payload_json TEXT NOT NULL,
      created_at REAL NOT NULL
    )")
  ;; Cross-device E2EE sync tombstones & peer device tables
  (sqlite-execute
   db
   "CREATE TABLE IF NOT EXISTS sync_bookmark_tombstones (
      url TEXT PRIMARY KEY,
      deleted_at REAL NOT NULL
    )")
  (sqlite-execute
   db
   "CREATE TRIGGER IF NOT EXISTS trg_bookmarks_after_delete
    AFTER DELETE ON bookmarks
    BEGIN
      INSERT OR REPLACE INTO sync_bookmark_tombstones (url, deleted_at)
      VALUES (OLD.url, CAST((julianday('now') - 2440587.5) * 86400.0 AS REAL));
    END")
  (sqlite-execute
   db
   "CREATE TRIGGER IF NOT EXISTS trg_bookmarks_after_insert
    AFTER INSERT ON bookmarks
    BEGIN
      DELETE FROM sync_bookmark_tombstones WHERE url = NEW.url;
    END")
  (sqlite-execute
   db
   "CREATE TABLE IF NOT EXISTS sync_site_pref_tombstones (
      origin TEXT PRIMARY KEY,
      deleted_at REAL NOT NULL
    )")
  (sqlite-execute
   db
   "CREATE TRIGGER IF NOT EXISTS trg_site_prefs_after_delete
    AFTER DELETE ON site_prefs
    BEGIN
      INSERT OR REPLACE INTO sync_site_pref_tombstones (origin, deleted_at)
      VALUES (OLD.origin, CAST((julianday('now') - 2440587.5) * 86400.0 AS REAL));
    END")
  (sqlite-execute
   db
   "CREATE TRIGGER IF NOT EXISTS trg_site_prefs_after_insert
    AFTER INSERT ON site_prefs
    BEGIN
      DELETE FROM sync_site_pref_tombstones WHERE origin = NEW.origin;
    END")
  (sqlite-execute
   db
   "CREATE TABLE IF NOT EXISTS sync_forget_tombstones (
      domain TEXT PRIMARY KEY,
      deleted_at REAL NOT NULL,
      device_id TEXT NOT NULL DEFAULT ''
    )")
  (sqlite-execute
   db
   "CREATE TABLE IF NOT EXISTS sync_peer_devices (
      device_id TEXT PRIMARY KEY,
      device_name TEXT NOT NULL DEFAULT '',
      platform TEXT NOT NULL DEFAULT '',
      last_seq INTEGER NOT NULL DEFAULT 0,
      last_seen_at REAL NOT NULL DEFAULT 0.0,
      open_tabs_json TEXT NOT NULL DEFAULT '[]'
    )")
  (egfx-browser--store-migrate-v3-sessions db)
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
      (remhash path egfx-browser--store-dark-overrides-cache)
      (remhash path egfx-browser--store-mem)
      (remhash path egfx-browser--prefs-hydrated)
      (remhash path egfx-browser--prefs-baselines))))

(defun egfx-browser--store-close-all ()
  "Close all open SQLite handles managed by `egfx-browser'."
  (maphash (lambda (_path db)
             (ignore-errors (sqlite-close db)))
           egfx-browser--store-dbs)
  (clrhash egfx-browser--store-dbs)
  (clrhash egfx-browser--store-bm-cache)
  (clrhash egfx-browser--store-meta-cache)
  (clrhash egfx-browser--store-site-cache)
  (clrhash egfx-browser--store-dark-overrides-cache)
  (clrhash egfx-browser--prefs-hydrated)
  (clrhash egfx-browser--prefs-baselines))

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

(defun egfx-browser--store-host-of-url (url)
  "Extract normalized lowercase hostname from URL or bare host, or nil."
  (let ((s (string-trim (or url ""))))
    (cond
     ((string-empty-p s) nil)
     ((string-match-p "\\`https?://" s)
      (let ((h (url-host (url-generic-parse-url s))))
        (and (stringp h) (not (string-empty-p h))
             (string-trim (downcase h) "\\.+" "\\.+"))))
     ((string-match-p "\\`\\.?[[:alnum:]_.:-]+\\'" s)
      (let ((h (string-trim (downcase s) "\\.+" "\\.+")))
        (when (string-match "\\`\\([^:]+\\):[0-9]+\\'" h)
          (setq h (match-string 1 h)))
        (unless (string-empty-p h) h)))
     (t nil))))

(defun egfx-browser--store-domain-matches-p (host domain)
  "Return non-nil when HOST equals DOMAIN or is a subdomain of DOMAIN."
  (let ((h (egfx-browser--store-host-of-url host))
        (d (egfx-browser--store-host-of-url domain)))
    (and h d
         (or (string= h d)
             (string-suffix-p (concat "." d) h)))))

(defun egfx-browser--store-history-delete (url)
  "Remove a single history entry matching URL."
  (let ((db (egfx-browser--store-db)))
    (if db
        (sqlite-execute db "DELETE FROM history WHERE url = ?" (list url))
      (remhash url (plist-get (egfx-browser--store-mem-state (egfx-browser--store-path)) :history)))))

(defun egfx-browser--store-history-delete-domain (domain)
  "Delete all history entries whose URL host matches DOMAIN or a subdomain.
Return the number of deleted entries."
  (let ((d (egfx-browser--store-host-of-url domain)))
    (if (not d)
        0
      (let ((db (egfx-browser--store-db)))
        (if db
            (let* ((rows (sqlite-select db "SELECT url FROM history"))
                   (matched nil))
              (dolist (r rows)
                (let ((u (car r)))
                  (when (and (stringp u)
                             (egfx-browser--store-domain-matches-p u d))
                    (push u matched))))
              (when matched
                (sqlite-transaction db)
                (condition-case err
                    (progn
                      (dolist (u matched)
                        (sqlite-execute db "DELETE FROM history WHERE url = ?" (list u)))
                      (sqlite-commit db))
                  (error
                   (ignore-errors (sqlite-rollback db))
                   (signal (car err) (cdr err)))))
              (length matched))
          (let* ((ht (plist-get (egfx-browser--store-mem-state (egfx-browser--store-path)) :history))
                 (matched nil))
            (maphash (lambda (u _v)
                       (when (and (stringp u)
                                  (egfx-browser--store-domain-matches-p u d))
                         (push u matched)))
                     ht)
            (dolist (u matched) (remhash u ht))
            (length matched)))))))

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

(defun egfx-browser--store-normalize-folder (folder)
  "Normalize hierarchical slash-delimited bookmark FOLDER path."
  (let* ((raw (string-trim (or folder "")))
         (parts (cl-remove-if #'string-empty-p
                              (mapcar #'string-trim (split-string raw "/" t)))))
    (string-join parts "/")))

(defun egfx-browser--store-bookmark-put (url title &optional folder tags notes)
  "Insert or update bookmark for URL with TITLE, FOLDER, TAGS, and NOTES."
  (let* ((ttl (string-trim (or title "")))
         (fld (egfx-browser--store-normalize-folder folder))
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
    (when (fboundp 'egfx-browser--sync-schedule-debounced)
      (egfx-browser--sync-schedule-debounced))
    (egfx-browser--store-bookmark-get url)))

(defun egfx-browser--store-bookmark-delete (url)
  "Delete bookmark for URL if present."
  (let ((db (egfx-browser--store-db)))
    (if db
        (sqlite-execute db "DELETE FROM bookmarks WHERE url = ?" (list url))
      (remhash url (plist-get (egfx-browser--store-mem-state (egfx-browser--store-path)) :bookmarks))))
  (remhash url (egfx-browser--store-bm-url-set))
  (when (fboundp 'egfx-browser--sync-schedule-debounced)
    (egfx-browser--sync-schedule-debounced))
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

(defun egfx-browser--store-bookmark-folders ()
  "Return sorted distinct hierarchical bookmark folder paths (including parents)."
  (let ((seen (make-hash-table :test #'equal))
        (out nil))
    (dolist (b (egfx-browser--store-bookmark-list))
      (let* ((fld (egfx-browser--store-normalize-folder (plist-get b :folder)))
             (segs (and (not (string-empty-p fld)) (split-string fld "/" t)))
             (acc nil))
        (dolist (seg segs)
          (setq acc (if acc (concat acc "/" seg) seg))
          (unless (gethash acc seen)
            (puthash acc t seen)
            (push acc out)))))
    (sort out #'string<)))

(defun egfx-browser--store-bookmark-list-under-folder (folder &optional direct-only)
  "Return bookmarks inside hierarchical FOLDER.
Includes nested subfolders unless DIRECT-ONLY is non-nil."
  (let* ((norm (egfx-browser--store-normalize-folder folder))
         (prefix (concat norm "/")))
    (cl-remove-if-not
     (lambda (b)
       (let ((bf (egfx-browser--store-normalize-folder (plist-get b :folder))))
         (if (string-empty-p norm)
             (if direct-only (string-empty-p bf) t)
           (or (string= bf norm)
               (and (not direct-only) (string-prefix-p prefix bf))))))
     (egfx-browser--store-bookmark-list))))

(defun egfx-browser--store-bookmark-rename-folder (old-folder new-folder)
  "Move or rename bookmark OLD-FOLDER (and descendants) to NEW-FOLDER.
Returns the number of updated bookmarks."
  (let* ((src (egfx-browser--store-normalize-folder old-folder))
         (dst (egfx-browser--store-normalize-folder new-folder)))
    (if (or (string-empty-p src) (string= src dst))
        0
      (let ((prefix (concat src "/"))
            (count 0))
        (dolist (b (egfx-browser--store-bookmark-list))
          (let ((bf (egfx-browser--store-normalize-folder (plist-get b :folder))))
            (when (or (string= bf src) (string-prefix-p prefix bf))
              (let* ((tail (if (string= bf src) "" (substring bf (length src))))
                     (next (egfx-browser--store-normalize-folder
                            (if (string-empty-p dst)
                                (string-remove-prefix "/" tail)
                              (concat dst tail)))))
                (egfx-browser--store-bookmark-put
                 (plist-get b :url)
                 (plist-get b :title)
                 next
                 (plist-get b :tags)
                 (plist-get b :notes))
                (cl-incf count)))))
        count))))

(defun egfx-browser--store-bookmark-tree (&optional query)
  "Build a nested hierarchical bookmark folder tree matching optional QUERY.
Returns root plist `(:name \"\" :path \"\" :bookmarks LIST :children LIST)'."
  (let* ((items (egfx-browser--store-bookmark-list query))
         (nodes (make-hash-table :test #'equal))
         (root (list :name "" :path "" :bookmarks nil :children nil)))
    (puthash "" root nodes)
    (cl-labels ((ensure-node (path)
                  (or (gethash path nodes)
                      (let* ((slash (cl-position ?/ path :from-end t))
                             (parent-path (if slash (substring path 0 slash) ""))
                             (leaf (if slash (substring path (1+ slash)) path))
                             (parent (ensure-node parent-path))
                             (node (list :name leaf :path path :bookmarks nil :children nil)))
                        (puthash path node nodes)
                        (plist-put parent :children
                                   (append (plist-get parent :children) (list node)))
                        node)))
                (sort-node (node)
                  (let ((kids (sort (copy-sequence (plist-get node :children))
                                    (lambda (a b)
                                      (string< (plist-get a :name) (plist-get b :name))))))
                    (plist-put node :children (mapcar #'sort-node kids))
                    (plist-put node :bookmarks (nreverse (plist-get node :bookmarks)))
                    node)))
      (dolist (b items)
        (let* ((fld (egfx-browser--store-normalize-folder (plist-get b :folder)))
               (node (ensure-node fld)))
          (plist-put node :bookmarks (cons b (plist-get node :bookmarks)))))
      (sort-node root))))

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
          (puthash origin (cons zoom (copy-alist prefs-alist)) ht))))
    (when-let* ((dk-ht (gethash path egfx-browser--store-dark-overrides-cache))
                (hkey (egfx-browser--store-host-key origin)))
      (let ((norm (egfx-browser--store-dark-overrides-norm
                   (alist-get 'dark-mode prefs-alist))))
        (if norm
            (puthash hkey norm dk-ht)
          (remhash hkey dk-ht))))))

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
              (puthash key str ht)
              (when (equal key "global_prefs")
                (let ((ts (format "%.3f" (float-time))))
                  (sqlite-execute db "INSERT OR REPLACE INTO meta (key, value) VALUES ('global_prefs_updated_at', ?)"
                                  (list ts))
                  (puthash "global_prefs_updated_at" ts ht))))))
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

(defun egfx-browser--store-host-key (url-or-origin)
  "Normalize HTTP(S) or `file://' URL-OR-ORIGIN to a color-scheme policy key.
Matches C `egfx_wv_url_scheme_key' and JS `__egfxDmMode' 1-to-1:
  - HTTP(S): lowercase `HOST' or `HOST:PORT' (stripping default :80 / :443).
  - `file://': strips `?query' / `#fragment', normalizes `file://localhost/'
    to `file:///' and Windows drive letters to uppercase (`file:///C:/...'),
    and percent-encodes control/whitespace and `,', `;', `=' delimiters."
  (when (stringp url-or-origin)
    (cond
     ((let ((case-fold-search t))
        (string-prefix-p "file://" url-or-origin))
      (let* ((rest (substring url-or-origin 7))
             (rest (if (let ((case-fold-search t))
                         (string-prefix-p "localhost/" rest))
                       (substring rest 9)
                     rest))
             (base (car (split-string rest "[?#]"))))
        (when (and (stringp base) (> (length base) 0))
          (let* ((norm (if (let ((case-fold-search nil))
                             (string-match "\\`/[a-z]:" base))
                           (concat "/" (upcase (substring base 1 2)) (substring base 2))
                         base))
                 (escaped
                  (replace-regexp-in-string
                   "[\x00-\x20,;=]"
                   (lambda (m) (format "%%%02X" (aref m 0)))
                   norm t t)))
            (concat "file://" escaped)))))
     ((let ((case-fold-search t))
        (string-match
         "\\`\\(https?\\)://\\(?:[^/@]*@\\)?\\(\\[[^]]+\\]\\|[^/:?#]+\\)\\(?::\\([0-9]+\\)\\)?"
         url-or-origin))
      (let* ((sch (downcase (match-string 1 url-or-origin)))
             (host (downcase (match-string 2 url-or-origin)))
             (port (match-string 3 url-or-origin)))
        (if (and port (not (string-empty-p port))
                 (not (or (and (string= sch "http") (string= port "80"))
                          (and (string= sch "https") (string= port "443")))))
            (concat host ":" port)
          host))))))

(defun egfx-browser--store-dark-overrides-norm (val)
  "Normalize color-scheme override VAL to `\"dark\"', `\"light\"', or nil."
  (cond
   ((or (eq val 'dark) (equal val "dark")) "dark")
   ((or (eq val 'light) (equal val "light")) "light")
   (t nil)))

(defun egfx-browser--store-dark-overrides-table (path)
  "Return the per-DB host-key -> `\"dark\"'|`\"light\"' hash table for PATH."
  (or (gethash path egfx-browser--store-dark-overrides-cache)
      (let ((ht (make-hash-table :test #'equal))
            (db (egfx-browser--store-db)))
        (if db
            (dolist (row (ignore-errors
                           (sqlite-select
                            db "SELECT origin, prefs_json FROM site_prefs WHERE prefs_json LIKE '%dark-mode%' ORDER BY updated_at ASC")))
              (let* ((hkey (egfx-browser--store-host-key (nth 0 row)))
                     (prefs (ignore-errors
                              (json-parse-string (or (nth 1 row) "{}")
                                                 :object-type 'alist)))
                     (norm (and (listp prefs)
                                (egfx-browser--store-dark-overrides-norm
                                 (alist-get 'dark-mode prefs)))))
                (when (and hkey norm)
                  (puthash hkey norm ht))))
          (let ((site-ht (plist-get (egfx-browser--store-mem-state path) :site-prefs)))
            (when (hash-table-p site-ht)
              (maphash (lambda (orig row)
                         (when-let* ((hkey (egfx-browser--store-host-key orig))
                                     (norm (egfx-browser--store-dark-overrides-norm
                                            (alist-get 'dark-mode (cdr row)))))
                           (puthash hkey norm ht)))
                       site-ht))))
        (puthash path ht egfx-browser--store-dark-overrides-cache)
        ht)))

(defun egfx-browser--store-dark-mode-override-for (url-or-origin)
  "Return cached per-host color-scheme override (`dark', `light', or nil)."
  (when-let* ((hkey (egfx-browser--store-host-key url-or-origin))
              (raw (gethash hkey (egfx-browser--store-dark-overrides-table
                                  (egfx-browser--store-path)))))
    (cond
     ((equal raw "dark") 'dark)
     ((equal raw "light") 'light)
     (t nil))))

(defun egfx-browser--store-dark-mode-overrides ()
  "Return sorted alist of persisted `(HOST-KEY . \"dark\"|\"light\")' overrides."
  (let* ((ht (egfx-browser--store-dark-overrides-table (egfx-browser--store-path)))
         (out nil))
    (maphash (lambda (hkey val)
               (push (cons hkey val) out))
             ht)
    (sort out (lambda (a b) (string< (car a) (car b))))))

(defun egfx-browser--store-dark-mode-overrides-csv ()
  "Return comma-separated `HOST=SCHEME' policy string for native WebViews."
  (mapconcat (lambda (kv) (format "%s=%s" (car kv) (cdr kv)))
             (egfx-browser--store-dark-mode-overrides)
             ","))

(defun egfx-browser--store-dark-overrides-update (origin value)
  "Keep cached per-host color-scheme override map synchronized for ORIGIN."
  (when-let* ((hkey (egfx-browser--store-host-key origin)))
    (let* ((ht (egfx-browser--store-dark-overrides-table (egfx-browser--store-path)))
           (norm (egfx-browser--store-dark-overrides-norm value)))
      (if norm
          (puthash hkey norm ht)
        (remhash hkey ht)))))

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
    (when (eq key 'dark-mode)
      (egfx-browser--store-dark-overrides-update origin value))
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

(defun egfx-browser--store-site-prefs-all ()
  "Return sorted list of per-origin site-preference plists for active profile.
Each plist has keys `:origin', `:zoom', `:color-scheme', `:font-override',
`:user-agent', `:passthrough', and `:permissions'."
  (let ((rows nil)
        (db (egfx-browser--store-db)))
    (cl-flet ((to-plist (origin zoom prefs)
                (let* ((z (and (numberp zoom) (> (abs (- (float zoom) 1.0)) 0.01) (float zoom)))
                       (dm-raw (alist-get 'dark-mode prefs))
                       (dm (cond ((or (eq dm-raw 'dark) (equal dm-raw "dark")) 'dark)
                                 ((or (eq dm-raw 'light) (equal dm-raw "light")) 'light)
                                 (t nil)))
                       (fo-raw (alist-get 'font-override prefs))
                       (fo (cond ((or (eq fo-raw 'on) (equal fo-raw "on") (eq fo-raw t)) 'on)
                                 ((or (eq fo-raw 'off) (equal fo-raw "off")) 'off)
                                 (t nil)))
                       (ua-raw (alist-get 'user-agent prefs))
                       (ua (and (stringp ua-raw)
                                (not (string-empty-p (string-trim ua-raw)))
                                (string-trim ua-raw)))
                       (ps-raw (alist-get 'passthrough prefs))
                       (ps (cond ((or (eq ps-raw 'on) (equal ps-raw "on") (eq ps-raw t)) 'on)
                                 ((or (eq ps-raw 'off) (equal ps-raw "off")) 'off)
                                 (t nil)))
                       (perms (let ((out nil))
                                (dolist (pair (alist-get 'permissions prefs))
                                  (let ((dec (cond ((or (eq (cdr pair) 'allow) (equal (cdr pair) "allow")) 'allow)
                                                   ((or (eq (cdr pair) 'deny) (equal (cdr pair) "deny")) 'deny)
                                                   (t nil))))
                                    (when dec (push (cons (car pair) dec) out))))
                                (nreverse out))))
                  (when (or z dm fo ua ps perms)
                    (list :origin origin
                          :zoom z
                          :color-scheme dm
                          :font-override fo
                          :user-agent ua
                          :passthrough ps
                          :permissions perms)))))
      (if db
          (dolist (r (sqlite-select db "SELECT origin, zoom, prefs_json FROM site_prefs ORDER BY origin ASC"))
            (let* ((origin (nth 0 r))
                   (zoom (nth 1 r))
                   (prefs (ignore-errors
                            (json-parse-string (or (nth 2 r) "{}") :object-type 'alist)))
                   (pl (to-plist origin zoom (and (listp prefs) prefs))))
              (when pl (push pl rows))))
        (maphash (lambda (origin row)
                   (when-let* ((pl (to-plist origin (car row) (cdr row))))
                     (push pl rows)))
                 (plist-get (egfx-browser--store-mem-state (egfx-browser--store-path))
                            :site-prefs))))
    (sort rows (lambda (a b)
                 (string< (or (plist-get a :origin) "")
                          (or (plist-get b :origin) ""))))))

(defun egfx-browser--store-site-pref-clear-keys (keys &optional origin)
  "Clear preference KEYS (symbols) for ORIGIN (or all origins when nil).
Return the number of cleared key entries."
  (let* ((klist (if (listp keys) keys (list keys)))
         (origins (if (and (stringp origin) (not (string-empty-p origin)))
                      (list origin)
                    (mapcar (lambda (p) (plist-get p :origin))
                            (egfx-browser--store-site-prefs-all))))
         (removed 0))
    (dolist (orig origins)
      (let* ((row (egfx-browser--store-site-row orig))
             (zoom (car row))
             (prefs (copy-alist (cdr row)))
             (hit nil))
        (dolist (k klist)
          (when (assq k prefs)
            (setq prefs (assq-delete-all k prefs)
                  hit t)
            (cl-incf removed)))
        (when hit
          (egfx-browser--store-site-row-put orig zoom prefs))))
    removed))

(defun egfx-browser--store-site-reset (origin)
  "Remove all persisted `site_prefs' for ORIGIN.
Clears zoom, dark mode, custom font, and permissions.  Returns non-nil when
ORIGIN had any persisted site preferences."
  (when (and (stringp origin) (not (string-empty-p origin)))
    (let* ((row (egfx-browser--store-site-row origin))
           (had (or (car row) (cdr row))))
      (when had
        (egfx-browser--store-site-row-put origin nil nil))
      (and had t))))

(defun egfx-browser--store-site-reset-domain (domain)
  "Remove all persisted `site_prefs' rows whose host matches DOMAIN or subdomain.
Return the list of cleared origin strings."
  (let ((d (egfx-browser--store-host-of-url domain))
        (cleared nil))
    (when d
      (dolist (pl (egfx-browser--store-site-prefs-all))
        (let ((orig (plist-get pl :origin)))
          (when (and (stringp orig)
                     (egfx-browser--store-domain-matches-p orig d))
            (when (egfx-browser--store-site-reset orig)
              (push orig cleared))))))
    (nreverse cleared)))

;; ---------------------------------------------------------------------------
;; Tier-1 Global Preferences Persistence (3-Way Baseline Merge)
;; ---------------------------------------------------------------------------

(defun egfx-browser--pref-spec-by-sym (sym)
  "Return the `egfx-browser--global-pref-specs' entry for variable SYM."
  (cl-find sym egfx-browser--global-pref-specs :key #'cadr))

(defun egfx-browser--pref-standard-value (sym)
  "Return the `defcustom' standard default value of SYM."
  (let ((sv (get sym 'standard-value)))
    (if (consp sv)
        (ignore-errors (eval (car sv) t))
      nil)))

(defun egfx-browser--pref-encode (val type)
  "Encode Lisp preference value VAL of TYPE for JSON storage."
  (pcase type
    ('symbol (if (symbolp val) (symbol-name val) :null))
    ('boolean (if val t :false))
    ('profile (if (and (stringp val) (not (string-empty-p val))) val "default"))
    (_ (if (and (stringp val) (not (string-empty-p val))) val :null))))

(defun egfx-browser--pref-decode (raw type choices)
  "Decode JSON value RAW of TYPE (validated against CHOICES).
Returns `(t . VALUE)' when valid, or nil if invalid/corrupt."
  (pcase type
    ('symbol
     (when (stringp raw)
       (let ((sym (intern raw)))
         (when (or (null choices) (memq sym choices))
           (cons t sym)))))
    ('boolean
     (cond
      ((eq raw t) (cons t t))
      ((or (eq raw :false) (eq raw :json-false)) (cons t nil))
      (t nil)))
    ('profile
     (when (and (stringp raw)
                (string-match-p "\\`[[:alnum:]][[:alnum:]_-]*\\'" raw))
       (cons t raw)))
    (_
     (cond
      ((or (eq raw :null) (null raw)) (cons t nil))
      ((stringp raw) (cons t (if (string-empty-p raw) nil raw)))
      (t nil)))))

(defun egfx-browser--prefs-read-map ()
  "Read persisted Tier-1 global preference alist from default profile `meta'."
  (let* ((egfx-browser--store-dir-override (egfx-browser--store-default-dir))
         (raw (ignore-errors (egfx-browser--store-meta-get "global_prefs"))))
    (when (and (stringp raw) (not (string-empty-p raw)))
      (let ((parsed (ignore-errors
                      (json-parse-string raw
                                         :object-type 'alist
                                         :null-object :null
                                         :false-object :false))))
        (and (listp parsed) parsed)))))

(defun egfx-browser--prefs-write-map (alist)
  "Persist Tier-1 global preference ALIST to default profile `meta'."
  (let ((egfx-browser--store-dir-override (egfx-browser--store-default-dir)))
    (ignore-errors
      (egfx-browser--store-meta-set
       "global_prefs"
       (if alist
           (decode-coding-string
            (json-serialize alist :null-object :null :false-object :false)
            'utf-8)
         nil)))))

(defun egfx-browser--prefs-ensure-hydrated (&optional force)
  "Hydrate persisted global preferences once for the default profile store.
Uses 3-way baseline comparison so user edits to `init.el' win over stale
persisted values while unchanged init defaults restore interactive choices.
When FORCE is non-nil, re-runs hydration against current startup baselines."
  (let* ((def-dir (egfx-browser--store-default-dir))
         (db-path (expand-file-name "browser.sqlite" def-dir)))
    (when (or force (not (gethash db-path egfx-browser--prefs-hydrated)))
      (let ((baselines
             (or (and (not force) (gethash db-path egfx-browser--prefs-baselines))
                 (let ((al nil))
                   (dolist (spec egfx-browser--global-pref-specs)
                     (let ((sym (nth 1 spec)))
                       (when (boundp sym)
                         (push (cons sym (symbol-value sym)) al))))
                   (puthash db-path al egfx-browser--prefs-baselines)
                   al))))
        (puthash db-path t egfx-browser--prefs-hydrated)
        (when egfx-browser-persist-settings
          (let* ((saved (egfx-browser--prefs-read-map))
                 (kept nil)
                 (changed nil))
            (dolist (pair saved)
              (let* ((key-sym (car pair))
                     (key-str (symbol-name key-sym))
                     (entry (cdr pair))
                     (spec (assoc key-str egfx-browser--global-pref-specs)))
                (if (not (and spec (listp entry)))
                    (setq changed t)
                  (let* ((sym (nth 1 spec))
                         (type (nth 2 spec))
                         (choices (nth 3 spec))
                         (v-pair (assq 'v entry))
                         (b-pair (assq 'b entry))
                         (dec-v (and v-pair (egfx-browser--pref-decode (cdr v-pair) type choices)))
                         (dec-b (and b-pair (egfx-browser--pref-decode (cdr b-pair) type choices))))
                    (if (not (and dec-v dec-b (boundp sym)))
                        (setq changed t)
                      (let* ((val (cdr dec-v))
                             (base (cdr dec-b))
                             (cur (cdr (assq sym baselines)))
                             (profile-ok
                              (or (not (eq type 'profile))
                                  (string= val "default")
                                  (and (boundp 'egfx-browser-profiles-root)
                                       (stringp egfx-browser-profiles-root)
                                       (file-directory-p
                                        (expand-file-name
                                         val (expand-file-name egfx-browser-profiles-root)))))))
                        (if (and profile-ok (equal cur base))
                            (progn
                              (set sym val)
                              (push pair kept))
                          (setq changed t))))))))
            (when changed
              (egfx-browser--prefs-write-map (nreverse kept)))))))
    t))

(defun egfx-browser--pref-persist (sym)
  "Persist the current value of global preference SYM when enabled.
Returns non-nil when persisted to storage, nil when session-only."
  (when egfx-browser-persist-settings
    (when-let* ((spec (egfx-browser--pref-spec-by-sym sym)))
      (egfx-browser--prefs-ensure-hydrated)
      (let* ((def-dir (egfx-browser--store-default-dir))
             (db-path (expand-file-name "browser.sqlite" def-dir))
             (key-sym (intern (nth 0 spec)))
             (type (nth 2 spec))
             (val (and (boundp sym) (symbol-value sym)))
             (baselines (gethash db-path egfx-browser--prefs-baselines))
             (base-pair (assq sym baselines))
             (base (if base-pair (cdr base-pair)
                     (egfx-browser--pref-standard-value sym)))
             (saved (assq-delete-all key-sym (copy-alist (egfx-browser--prefs-read-map)))))
        (unless (equal val base)
          (push (cons key-sym
                      `((v . ,(egfx-browser--pref-encode val type))
                        (b . ,(egfx-browser--pref-encode base type))))
                saved))
        (egfx-browser--prefs-write-map saved)
        t))))

(defun egfx-browser--pref-set (sym value)
  "Ensure Tier-1 preferences hydrated, set SYM to VALUE, and persist if enabled.
Returns non-nil when persisted to storage, nil when session-only."
  (egfx-browser--prefs-ensure-hydrated)
  (set sym value)
  (egfx-browser--pref-persist sym))

(defun egfx-browser--pref-source (sym)
  "Return the source tag of global preference SYM.
Returns `saved', `session', `init', or `default'."
  (egfx-browser--prefs-ensure-hydrated)
  (let* ((def-dir (egfx-browser--store-default-dir))
         (db-path (expand-file-name "browser.sqlite" def-dir))
         (spec (egfx-browser--pref-spec-by-sym sym))
         (key-sym (and spec (intern (nth 0 spec))))
         (saved (and key-sym (egfx-browser--prefs-read-map)))
         (cur (and (boundp sym) (symbol-value sym)))
         (base-pair (assq sym (gethash db-path egfx-browser--prefs-baselines)))
         (base (if base-pair (cdr base-pair) (egfx-browser--pref-standard-value sym)))
         (std (egfx-browser--pref-standard-value sym)))
    (cond
     ((and key-sym (assq key-sym saved)) 'saved)
     ((not (equal cur base)) 'session)
     ((not (equal cur std)) 'init)
     (t 'default))))

(defun egfx-browser--prefs-reset-all ()
  "Clear all persisted Tier-1 global preferences and restore startup baselines.
Returns the number of cleared persisted entries."
  (egfx-browser--prefs-ensure-hydrated)
  (let* ((def-dir (egfx-browser--store-default-dir))
         (db-path (expand-file-name "browser.sqlite" def-dir))
         (saved (egfx-browser--prefs-read-map))
         (count (length saved))
         (baselines (gethash db-path egfx-browser--prefs-baselines)))
    (egfx-browser--prefs-write-map nil)
    (dolist (spec egfx-browser--global-pref-specs)
      (let* ((sym (nth 1 spec))
             (base-pair (assq sym baselines))
             (target (if base-pair (cdr base-pair)
                       (egfx-browser--pref-standard-value sym))))
        (when (boundp sym)
          (set sym target))))
    count))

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
;; Named Tab Sessions (Global across Profiles — stored in default DB)
;; ---------------------------------------------------------------------------

(defun egfx-browser--store-session-dir ()
  "Return the storage directory for cross-profile named tab sessions.
Sessions carry an explicit `:profile' column per tab and live in the default
profile store so switching `egfx-browser-active-profile' never hides saved
sessions (explicit `egfx-browser--store-dir-override' is still honored)."
  (if (and (stringp egfx-browser--store-dir-override)
           (not (string-empty-p egfx-browser--store-dir-override)))
      egfx-browser--store-dir-override
    (egfx-browser--store-default-dir)))

(defun egfx-browser--store-gen-id (prefix)
  "Generate a collision-resistant random identifier starting with PREFIX."
  (format "%s_%04x%04x%04x%04x"
          prefix
          (random 65536) (random 65536) (random 65536) (random 65536)))

(defun egfx-browser--store-migrate-v3-sessions (db)
  "Migrate legacy `sessions' rows into Schema v4 `workspace_sessions' once."
  (ignore-errors
    (let ((v4-count (caar (sqlite-select db "SELECT COUNT(*) FROM workspace_sessions")))
          (v3-names (mapcar #'car (sqlite-select db "SELECT DISTINCT name FROM sessions"))))
      (when (and (= (or v4-count 0) 0) v3-names)
        (sqlite-transaction db)
        (condition-case nil
            (progn
              (dolist (sname v3-names)
                (let* ((rows (sqlite-select
                              db
                              "SELECT position, url, title, zoom, pinned, scroll_x, scroll_y, active, profile, saved_at
                               FROM sessions WHERE name = ? ORDER BY position ASC"
                              (list sname)))
                       (now (float-time))
                       (active-tid "")
                       (saved-ts now))
                  (dolist (r rows)
                    (let* ((tid (egfx-browser--store-gen-id "tab"))
                           (is-act (= (or (nth 7 r) 0) 1))
                           (ts (float (or (nth 9 r) now))))
                      (setq saved-ts ts)
                      (when (or is-act (string-empty-p active-tid))
                        (setq active-tid tid))
                      (sqlite-execute
                       db
                       "INSERT OR REPLACE INTO session_tabs
                          (tab_id, session_id, position, url, title, profile, pinned, zoom,
                           scroll_x, scroll_y, scroll_ratio, muted, host_mode, owner_client,
                           act_state, act_kind, act_msg, need_human, updated_at)
                        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0.0, 0, 'embedded', '', 'idle', '', '', 0, ?)"
                       (list tid sname (or (nth 0 r) 0) (or (nth 1 r) "")
                             (or (nth 2 r) "") (or (nth 8 r) "default")
                             (if (= (or (nth 4 r) 0) 1) 1 0)
                             (float (or (nth 3 r) 1.0))
                             (or (nth 5 r) 0) (or (nth 6 r) 0) ts))))
                  (sqlite-execute
                   db
                   "INSERT OR REPLACE INTO workspace_sessions
                      (session_id, label, scope, project_root, active_tab_id, parent_id, created_at, updated_at)
                    VALUES (?, ?, ?, '', ?, '', ?, ?)"
                   (list sname sname (if (string= sname "default") "global" "named")
                         active-tid saved-ts saved-ts))))
              (sqlite-commit db))
          (error (ignore-errors (sqlite-rollback db))))))))

(defun egfx-browser--store-remote-session-p (session-id)
  "Return non-nil when SESSION-ID denotes a federated remote host workspace."
  (and (stringp session-id)
       (string-prefix-p "remote:" session-id)))

(defun egfx-browser--store-remote-profile-p (profile-name)
  "Return non-nil when PROFILE-NAME belongs to an isolated remote host."
  (and (stringp profile-name)
       (string-prefix-p "remote-" profile-name)))

(defun egfx-browser--store-session-scope (session-id)
  "Return canonical `workspace_sessions.scope' for SESSION-ID."
  (cond
   ((egfx-browser--store-remote-session-p session-id) "remote")
   ((and (stringp session-id) (string-prefix-p "proj:" session-id)) "project")
   ((and (stringp session-id)
         (or (string-prefix-p "inst:" session-id)
             (string-prefix-p "scratch-" session-id)))
    "instance")
   ((equal session-id "default") "global")
   (t "named")))

(defun egfx-browser--store-filter-entries-for-session (session-id entries)
  "Filter ENTRIES to enforce strict local vs remote workspace isolation.
Local sessions never persist tabs carrying an isolated `remote-*' profile."
  (if (egfx-browser--store-remote-session-p session-id)
      entries
    (cl-remove-if
     (lambda (e)
       (egfx-browser--store-remote-profile-p (plist-get e :profile)))
     entries)))

(defun egfx-browser--store-session-save (name entries)
  "Persist ordered list of tab ENTRIES under session NAME (v4 + v3 compat)."
  (let* ((egfx-browser--store-dir-override (egfx-browser--store-session-dir))
         (sname (if (and (stringp name) (not (string-empty-p (string-trim name))))
                    (string-trim name)
                  "default"))
         (clean-entries (egfx-browser--store-filter-entries-for-session sname entries))
         (now (float-time))
         (db (egfx-browser--store-db)))
    (if db
        (progn
          (sqlite-transaction db)
          (condition-case err
              (let ((pos 0)
                    (active-tid "")
                    (old-ids (mapcar #'car
                                     (sqlite-select db "SELECT tab_id FROM session_tabs WHERE session_id = ?"
                                                    (list sname))))
                    (kept-ids nil))
                (sqlite-execute db "DELETE FROM sessions WHERE name = ?" (list sname))
                (sqlite-execute db "DELETE FROM session_tabs WHERE session_id = ?" (list sname))
                (dolist (e clean-entries)
                  (let* ((raw-tid (and (stringp (plist-get e :tab-id))
                                       (not (string-empty-p (plist-get e :tab-id)))
                                       (plist-get e :tab-id)))
                         (owner-sid (and raw-tid
                                         (caar (sqlite-select
                                                db
                                                "SELECT session_id FROM session_tabs WHERE tab_id = ?"
                                                (list raw-tid)))))
                         ;; Never steal a `tab_id' already owned by another session when saving a snapshot.
                         (tid (if (and raw-tid (or (null owner-sid) (equal owner-sid sname)))
                                  raw-tid
                                (egfx-browser--store-gen-id "tab")))
                         (is-act (and (plist-get e :active) t)))
                    (push tid kept-ids)
                    (when (or is-act (string-empty-p active-tid))
                      (setq active-tid tid))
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
                           (if is-act 1 0)
                           (or (plist-get e :profile) "default")
                           now))
                    (sqlite-execute
                     db
                     "INSERT OR REPLACE INTO session_tabs
                        (tab_id, session_id, position, url, title, profile, pinned, zoom,
                         scroll_x, scroll_y, scroll_ratio, muted, host_mode, owner_client,
                         act_state, act_kind, act_msg, need_human,
                         parent_tab_id, group_id, pinned_home_url, archived_earlier, last_active,
                         updated_at)
                      VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)"
                     (list tid sname pos
                           (or (plist-get e :url) "")
                           (or (plist-get e :title) "")
                           (or (plist-get e :profile) "default")
                           (if (plist-get e :pinned) 1 0)
                           (float (or (plist-get e :zoom) 1.0))
                           (or (plist-get e :scroll-x) 0)
                           (or (plist-get e :scroll-y) 0)
                           (float (or (plist-get e :scroll-ratio) 0.0))
                           (if (plist-get e :muted) 1 0)
                           (or (plist-get e :host-mode) "embedded")
                           (or (plist-get e :owner-client) "")
                           (or (plist-get e :act-state) "idle")
                           (or (plist-get e :act-kind) "")
                           (or (plist-get e :act-msg) "")
                           (if (plist-get e :need-human) 1 0)
                           (or (plist-get e :parent-tab-id) "")
                           (or (plist-get e :group-id) "")
                           (or (plist-get e :pinned-home-url) "")
                           (if (plist-get e :archived-earlier) 1 0)
                           (float (or (plist-get e :last-active) now))
                           now))
                    (cl-incf pos)))
                (dolist (oid old-ids)
                  (unless (member oid kept-ids)
                    (sqlite-execute db "DELETE FROM tab_checkpoints WHERE tab_id = ?" (list oid))))
                (let ((existing (car (sqlite-select
                                      db
                                      "SELECT label, scope, project_root, parent_id, profile, proxy, color, icon, created_at
                                       FROM workspace_sessions WHERE session_id = ?"
                                      (list sname)))))
                  (sqlite-execute
                   db
                   "INSERT OR REPLACE INTO workspace_sessions
                      (session_id, label, scope, project_root, active_tab_id, parent_id,
                       profile, proxy, color, icon, created_at, updated_at)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)"
                   (list sname
                         (or (nth 0 existing) sname)
                         (or (nth 1 existing) (egfx-browser--store-session-scope sname))
                         (or (nth 2 existing) "")
                         active-tid
                         (or (nth 3 existing) "")
                         (or (nth 4 existing) "")
                         (or (nth 5 existing) "")
                         (or (nth 6 existing) "")
                         (or (nth 7 existing) "")
                         (or (nth 8 existing) now)
                         now)))
                (sqlite-commit db))
            (error
             (ignore-errors (sqlite-rollback db))
             (signal (car err) (cdr err)))))
      (let* ((mem (egfx-browser--store-mem-state (egfx-browser--store-path)))
             (copied (mapcar (lambda (e)
                               (let ((c (copy-sequence e)))
                                 (unless (plist-get c :tab-id)
                                   (setq c (plist-put c :tab-id (egfx-browser--store-gen-id "tab"))))
                                 c))
                             clean-entries)))
        (puthash sname copied (plist-get mem :sessions))
        (puthash sname (list :session-id sname :label sname :updated-at now)
                 (plist-get mem :v4-sessions))
        (puthash sname copied (plist-get mem :v4-tabs))))
    (length clean-entries)))

(defun egfx-browser--store-session-load-current-db (sname)
  "Load session SNAME from the currently selected store DB (preferring v4).
Enforces strict local vs remote isolation on read as well as write so legacy
`remote-*' rows never resurrect inside local sessions."
  (let* ((db (egfx-browser--store-db))
         (raw
          (if db
              (let* ((meta-row (car (sqlite-select
                                     db
                                     "SELECT active_tab_id FROM workspace_sessions WHERE session_id = ?"
                                     (list sname))))
                     (active-tid (or (car meta-row) ""))
                     (v4-rows (sqlite-select
                               db
                               "SELECT tab_id, url, title, zoom, pinned, scroll_x, scroll_y,
                                       scroll_ratio, muted, profile, host_mode, owner_client,
                                       act_state, act_kind, act_msg, need_human, updated_at,
                                       parent_tab_id, group_id, pinned_home_url,
                                       archived_earlier, last_active
                                FROM session_tabs WHERE session_id = ? ORDER BY position ASC"
                               (list sname))))
                (cond
                 (v4-rows
                  (mapcar (lambda (r)
                            (let* ((tid (nth 0 r))
                                   (ckpt (car (sqlite-select
                                               db
                                               "SELECT history_json, drafts_json, media_time, anchor_json
                                                FROM tab_checkpoints WHERE tab_id = ?"
                                               (list tid)))))
                              (list :tab-id tid
                                    :url (nth 1 r)
                                    :title (nth 2 r)
                                    :zoom (float (or (nth 3 r) 1.0))
                                    :pinned (= (or (nth 4 r) 0) 1)
                                    :scroll-x (or (nth 5 r) 0)
                                    :scroll-y (or (nth 6 r) 0)
                                    :scroll-ratio (float (or (nth 7 r) 0.0))
                                    :muted (= (or (nth 8 r) 0) 1)
                                    :active (and (not (string-empty-p active-tid))
                                                 (string= tid active-tid))
                                    :profile (or (nth 9 r) "default")
                                    :host-mode (or (nth 10 r) "embedded")
                                    :owner-client (or (nth 11 r) "")
                                    :act-state (or (nth 12 r) "idle")
                                    :act-kind (or (nth 13 r) "")
                                    :act-msg (or (nth 14 r) "")
                                    :need-human (= (or (nth 15 r) 0) 1)
                                    :saved-at (nth 16 r)
                                    :parent-tab-id (or (nth 17 r) "")
                                    :group-id (or (nth 18 r) "")
                                    :pinned-home-url (or (nth 19 r) "")
                                    :archived-earlier (= (or (nth 20 r) 0) 1)
                                    :last-active (float (or (nth 21 r) (nth 16 r) 0.0))
                                    :history-json (or (nth 0 ckpt) "[]")
                                    :drafts-json (or (nth 1 ckpt) "{}")
                                    :media-time (float (or (nth 2 ckpt) 0.0))
                                    :anchor-json (or (nth 3 ckpt) "{}"))))
                          v4-rows))
                 (meta-row
                  ;; Managed by Schema v4 with zero tabs: never resurrect stale v3 rows.
                  nil)
                 (t
                  (mapcar (lambda (r)
                            (list :tab-id (egfx-browser--store-gen-id "tab")
                                  :url (nth 0 r)
                                  :title (nth 1 r)
                                  :zoom (float (or (nth 2 r) 1.0))
                                  :pinned (= (or (nth 3 r) 0) 1)
                                  :scroll-x (or (nth 4 r) 0)
                                  :scroll-y (or (nth 5 r) 0)
                                  :scroll-ratio 0.0
                                  :muted nil
                                  :active (= (or (nth 6 r) 0) 1)
                                  :profile (or (nth 7 r) "default")
                                  :host-mode "embedded"
                                  :saved-at (nth 8 r)))
                          (sqlite-select
                           db
                           "SELECT url, title, zoom, pinned, scroll_x, scroll_y, active, profile, saved_at
                            FROM sessions WHERE name = ? ORDER BY position ASC"
                           (list sname))))))
            (let ((mem (egfx-browser--store-mem-state (egfx-browser--store-path))))
              (mapcar #'copy-sequence
                      (or (gethash sname (plist-get mem :v4-tabs))
                          (gethash sname (plist-get mem :sessions))))))))
    (egfx-browser--store-filter-entries-for-session sname raw)))

(defun egfx-browser--store-session-load (name)
  "Return ordered list of saved tab plists for session NAME.
Reads from the global default session store first, falling back to a legacy
non-default profile DB if present."
  (let* ((sname (if (and (stringp name) (not (string-empty-p (string-trim name))))
                    (string-trim name)
                  "default"))
         (primary (let ((egfx-browser--store-dir-override (egfx-browser--store-session-dir)))
                    (egfx-browser--store-session-load-current-db sname))))
    (or primary
        (unless (and (stringp egfx-browser--store-dir-override)
                     (not (string-empty-p egfx-browser--store-dir-override)))
          (let ((cur-path (egfx-browser--store-path))
                (def-path (expand-file-name "browser.sqlite" (egfx-browser--store-default-dir))))
            (unless (equal cur-path def-path)
              (egfx-browser--store-session-load-current-db sname)))))))

(defun egfx-browser--store-scratch-session-pid (session-id)
  "Return integer PID encoded in ephemeral `scratch-<pid>' SESSION-ID, or nil."
  (when (and (stringp session-id)
             (string-match "\\`scratch-\\([0-9]+\\)\\'" session-id))
    (string-to-number (match-string 1 session-id))))

(defun egfx-browser--store-scratch-session-p (session-id)
  "Return non-nil when SESSION-ID is an ephemeral `scratch-<pid>' session."
  (and (egfx-browser--store-scratch-session-pid session-id) t))

(defun egfx-browser--store-prune-dead-scratch-sessions (&optional db)
  "Delete ephemeral `scratch-<pid>' sessions whose owning Emacs PID is dead.
Operates on DB (or the currently selected store DB / in-memory fallback)
and returns the number of pruned scratch sessions."
  (let ((handle (or db (egfx-browser--store-db)))
        (me (emacs-pid))
        (host (system-name))
        (pruned 0))
    (if handle
        (let ((rows (ignore-errors
                      (sqlite-select
                       handle
                       "SELECT DISTINCT session_id FROM workspace_sessions WHERE session_id LIKE 'scratch-%'
                        UNION
                        SELECT DISTINCT name FROM sessions WHERE name LIKE 'scratch-%'"))))
          (dolist (r rows)
            (let* ((sid (car r))
                   (pid (egfx-browser--store-scratch-session-pid sid)))
              (when (and pid (/= pid me)
                         (not (egfx-browser--store-pid-alive-p host pid)))
                (ignore-errors
                  (egfx-browser--store-session-delete-db handle sid)
                  (cl-incf pruned))))))
      (let* ((mem (egfx-browser--store-mem-state (egfx-browser--store-path)))
             (s-tbl (plist-get mem :sessions))
             (v4-s (plist-get mem :v4-sessions))
             (v4-t (plist-get mem :v4-tabs))
             (dead nil))
        (dolist (tbl (list s-tbl v4-s v4-t))
          (maphash (lambda (sid _v)
                     (let ((pid (egfx-browser--store-scratch-session-pid sid)))
                       (when (and pid (/= pid me)
                                  (not (egfx-browser--store-pid-alive-p host pid)))
                         (cl-pushnew sid dead :test #'equal))))
                   tbl))
        (dolist (sid dead)
          (remhash sid s-tbl)
          (remhash sid v4-s)
          (remhash sid v4-t)
          (cl-incf pruned))))
    pruned))

(defun egfx-browser--store-session-names-current-db (&optional include-scratch include-remote)
  "Return saved session names from the currently selected store DB.
Automatically prunes dead `scratch-<pid>' sessions, hides ephemeral scratch
sessions unless INCLUDE-SCRATCH is non-nil, and excludes isolated federated
`remote:*' workspaces unless INCLUDE-REMOTE is non-nil."
  (let ((db (egfx-browser--store-db)))
    (egfx-browser--store-prune-dead-scratch-sessions db)
    (let ((names nil))
      (if db
          (progn
            (dolist (r (sqlite-select
                        db
                        "SELECT DISTINCT session_id FROM workspace_sessions
                         WHERE EXISTS (SELECT 1 FROM session_tabs t WHERE t.session_id = workspace_sessions.session_id)"))
              (cl-pushnew (car r) names :test #'equal))
            (dolist (r (sqlite-select
                        db
                        "SELECT DISTINCT name FROM sessions
                         WHERE name NOT IN (SELECT session_id FROM workspace_sessions)"))
              (cl-pushnew (car r) names :test #'equal)))
        (let ((mem (egfx-browser--store-mem-state (egfx-browser--store-path))))
          (maphash (lambda (k v) (when v (cl-pushnew k names :test #'equal)))
                   (plist-get mem :v4-tabs))
          (maphash (lambda (k v)
                     (when (and v (not (gethash k (plist-get mem :v4-sessions))))
                       (cl-pushnew k names :test #'equal)))
                   (plist-get mem :sessions))))
      (unless include-scratch
        (setq names (cl-remove-if #'egfx-browser--store-scratch-session-p names)))
      (unless include-remote
        (setq names (cl-remove-if #'egfx-browser--store-remote-session-p names)))
      (sort names #'string<))))

(defun egfx-browser--store-session-names (&optional include-scratch include-remote)
  "Return sorted list of saved session names (global store + legacy fallback).
Prunes dead `scratch-<pid>' sessions, excludes ephemeral scratch sessions
unless INCLUDE-SCRATCH is non-nil, and excludes isolated `remote:*' host
workspaces unless INCLUDE-REMOTE is non-nil."
  (let ((names (let ((egfx-browser--store-dir-override (egfx-browser--store-session-dir)))
                 (egfx-browser--store-session-names-current-db include-scratch include-remote))))
    (unless (and (stringp egfx-browser--store-dir-override)
                 (not (string-empty-p egfx-browser--store-dir-override)))
      (let ((cur-path (egfx-browser--store-path))
            (def-path (expand-file-name "browser.sqlite" (egfx-browser--store-default-dir))))
        (unless (equal cur-path def-path)
          (dolist (n (egfx-browser--store-session-names-current-db include-scratch include-remote))
            (cl-pushnew n names :test #'equal)))))
    (sort (copy-sequence names) #'string<)))

(defun egfx-browser--store-session-delete-db (db sname)
  "Delete session SNAME from v4 and v3 tables in SQLite handle DB."
  (sqlite-transaction db)
  (condition-case err
      (progn
        (sqlite-execute
         db
         "DELETE FROM tab_checkpoints WHERE tab_id IN (SELECT tab_id FROM session_tabs WHERE session_id = ?)"
         (list sname))
        (sqlite-execute db "DELETE FROM session_tabs WHERE session_id = ?" (list sname))
        (sqlite-execute db "DELETE FROM tab_groups WHERE session_id = ?" (list sname))
        (sqlite-execute db "DELETE FROM workspace_sessions WHERE session_id = ?" (list sname))
        (sqlite-execute db "DELETE FROM pending_queue WHERE session_id = ?" (list sname))
        (sqlite-execute db "DELETE FROM sessions WHERE name = ?" (list sname))
        (sqlite-commit db))
    (error
     (ignore-errors (sqlite-rollback db))
     (signal (car err) (cdr err)))))

(defun egfx-browser--store-session-delete (name)
  "Delete saved session NAME from the global store (and legacy profile DB if any)."
  (let ((sname (or name "default")))
    (let ((egfx-browser--store-dir-override (egfx-browser--store-session-dir)))
      (let ((db (egfx-browser--store-db)))
        (if db
            (egfx-browser--store-session-delete-db db sname)
          (let ((mem (egfx-browser--store-mem-state (egfx-browser--store-path))))
            (remhash sname (plist-get mem :sessions))
            (remhash sname (plist-get mem :v4-sessions))
            (remhash sname (plist-get mem :v4-groups))
            (remhash sname (plist-get mem :v4-tabs))))))
    (unless (and (stringp egfx-browser--store-dir-override)
                 (not (string-empty-p egfx-browser--store-dir-override)))
      (let ((cur-path (egfx-browser--store-path))
            (def-path (expand-file-name "browser.sqlite" (egfx-browser--store-default-dir))))
        (unless (equal cur-path def-path)
          (let ((db (egfx-browser--store-db)))
            (if db
                (egfx-browser--store-session-delete-db db sname)
              (let ((mem (egfx-browser--store-mem-state (egfx-browser--store-path))))
                (remhash sname (plist-get mem :sessions))
                (remhash sname (plist-get mem :v4-sessions))
                (remhash sname (plist-get mem :v4-tabs))))))))))

;; ---------------------------------------------------------------------------
;; Schema v4 Incremental Session, Checkpoint, Lease & Offline Queue Operations
;; ---------------------------------------------------------------------------

(defun egfx-browser--store-v4-ensure-session (session-id &optional label scope project-root parent-id)
  "Ensure SESSION-ID exists in `workspace_sessions' and return its plist."
  (let* ((egfx-browser--store-dir-override (egfx-browser--store-session-dir))
         (sid (if (and (stringp session-id) (not (string-empty-p (string-trim session-id))))
                  (string-trim session-id)
                "default"))
         (lbl (or (and (stringp label) (not (string-empty-p label)) label) sid))
         (sc (or (and (stringp scope) (not (string-empty-p scope)) scope)
                 (egfx-browser--store-session-scope sid)))
         (proj (or project-root ""))
         (par (or parent-id ""))
         (now (float-time))
         (db (egfx-browser--store-db)))
    (if db
        (let ((row (car (sqlite-select
                         db
                         "SELECT label, scope, project_root, active_tab_id, parent_id,
                                 profile, proxy, color, icon, created_at, updated_at
                          FROM workspace_sessions WHERE session_id = ?"
                         (list sid)))))
          (if row
              (list :session-id sid
                    :label (nth 0 row)
                    :scope (nth 1 row)
                    :project-root (nth 2 row)
                    :active-tab-id (nth 3 row)
                    :parent-id (nth 4 row)
                    :profile (or (nth 5 row) "")
                    :proxy (or (nth 6 row) "")
                    :color (or (nth 7 row) "")
                    :icon (or (nth 8 row) "")
                    :created-at (nth 9 row)
                    :updated-at (nth 10 row))
            (sqlite-execute
             db
             "INSERT OR REPLACE INTO workspace_sessions
                (session_id, label, scope, project_root, active_tab_id, parent_id,
                 profile, proxy, color, icon, created_at, updated_at)
              VALUES (?, ?, ?, ?, '', ?, '', '', '', '', ?, ?)"
             (list sid lbl sc proj par now now))
            (list :session-id sid :label lbl :scope sc :project-root proj
                  :active-tab-id "" :parent-id par
                  :profile "" :proxy "" :color "" :icon ""
                  :created-at now :updated-at now)))
      (let* ((mem (egfx-browser--store-mem-state (egfx-browser--store-path)))
             (tbl (plist-get mem :v4-sessions))
             (cur (gethash sid tbl)))
        (or cur
            (let ((rec (list :session-id sid :label lbl :scope sc :project-root proj
                             :active-tab-id "" :parent-id par
                             :profile "" :proxy "" :color "" :icon ""
                             :created-at now :updated-at now)))
              (puthash sid rec tbl)
              rec))))))

(cl-defun egfx-browser--store-space-configure (session-id &key label profile proxy color icon)
  "Update Space 3-in-1 bindings on SESSION-ID.
Optional keys: LABEL, PROFILE, PROXY, COLOR, and ICON."
  (let* ((egfx-browser--store-dir-override (egfx-browser--store-session-dir))
         (sid (if (and (stringp session-id) (not (string-empty-p (string-trim session-id))))
                  (string-trim session-id)
                "default"))
         (cur (egfx-browser--store-v4-ensure-session sid label))
         (next-lbl (if (stringp label) (string-trim label) (or (plist-get cur :label) sid)))
         (next-prof (if (stringp profile) (string-trim profile) (or (plist-get cur :profile) "")))
         (next-prx (if (stringp proxy) (string-trim proxy) (or (plist-get cur :proxy) "")))
         (next-col (if (stringp color) (string-trim color) (or (plist-get cur :color) "")))
         (next-ico (if (stringp icon) (string-trim icon) (or (plist-get cur :icon) "")))
         (now (float-time))
         (db (egfx-browser--store-db)))
    (if db
        (sqlite-execute
         db
         "UPDATE workspace_sessions
          SET label = ?, profile = ?, proxy = ?, color = ?, icon = ?, updated_at = ?
          WHERE session_id = ?"
         (list (if (string-empty-p next-lbl) sid next-lbl)
               next-prof next-prx next-col next-ico now sid))
      (let* ((mem (egfx-browser--store-mem-state (egfx-browser--store-path)))
             (tbl (plist-get mem :v4-sessions))
             (updated (copy-sequence cur)))
        (setq updated (plist-put updated :label (if (string-empty-p next-lbl) sid next-lbl)))
        (setq updated (plist-put updated :profile next-prof))
        (setq updated (plist-put updated :proxy next-prx))
        (setq updated (plist-put updated :color next-col))
        (setq updated (plist-put updated :icon next-ico))
        (setq updated (plist-put updated :updated-at now))
        (puthash sid updated tbl)))
    (egfx-browser--store-v4-ensure-session sid)))

(defun egfx-browser--store-groups-list (session-id)
  "Return ordered list of `tab_groups' plists for SESSION-ID."
  (let* ((egfx-browser--store-dir-override (egfx-browser--store-session-dir))
         (sid (or session-id "default"))
         (db (egfx-browser--store-db)))
    (if db
        (mapcar (lambda (r)
                  (list :group-id (nth 0 r)
                        :session-id (nth 1 r)
                        :title (or (nth 2 r) "")
                        :color (or (nth 3 r) "#38bdf8")
                        :collapsed (= (or (nth 4 r) 0) 1)
                        :auto-created (= (or (nth 5 r) 0) 1)
                        :position (or (nth 6 r) 0)
                        :updated-at (nth 7 r)))
                (sqlite-select
                 db
                 "SELECT group_id, session_id, title, color, collapsed, auto_created, position, updated_at
                  FROM tab_groups WHERE session_id = ? ORDER BY position ASC"
                 (list sid)))
      (let ((mem (egfx-browser--store-mem-state (egfx-browser--store-path))))
        (mapcar #'copy-sequence (gethash sid (plist-get mem :v4-groups)))))))

(defun egfx-browser--store-groups-sync (session-id groups)
  "Replace stored `tab_groups' for SESSION-ID with ordered plist list GROUPS."
  (let* ((egfx-browser--store-dir-override (egfx-browser--store-session-dir))
         (sid (or session-id "default"))
         (now (float-time))
         (db (egfx-browser--store-db)))
    (if db
        (progn
          (sqlite-transaction db)
          (condition-case err
              (let ((pos 0))
                (sqlite-execute db "DELETE FROM tab_groups WHERE session_id = ?" (list sid))
                (dolist (g groups)
                  (let ((gid (or (plist-get g :group-id) (egfx-browser--store-gen-id "grp"))))
                    (sqlite-execute
                     db
                     "INSERT OR REPLACE INTO tab_groups
                        (group_id, session_id, title, color, collapsed, auto_created, position, updated_at)
                      VALUES (?, ?, ?, ?, ?, ?, ?, ?)"
                     (list gid sid
                           (or (plist-get g :title) "")
                           (or (plist-get g :color) "#38bdf8")
                           (if (plist-get g :collapsed) 1 0)
                           (if (plist-get g :auto-created) 1 0)
                           pos now))
                    (cl-incf pos)))
                (sqlite-commit db))
            (error
             (ignore-errors (sqlite-rollback db))
             (signal (car err) (cdr err)))))
      (let ((mem (egfx-browser--store-mem-state (egfx-browser--store-path))))
        (puthash sid (mapcar #'copy-sequence groups) (plist-get mem :v4-groups))))
    (length groups)))

(defun egfx-browser--store-v4-list-sessions (&optional include-scratch)
  "Return list of metadata plists for known `workspace_sessions'.
Prunes dead `scratch-<pid>' sessions and excludes ephemeral scratch sessions
unless INCLUDE-SCRATCH is non-nil."
  (let* ((egfx-browser--store-dir-override (egfx-browser--store-session-dir))
         (db (egfx-browser--store-db)))
    (egfx-browser--store-prune-dead-scratch-sessions db)
    (let ((res
           (if db
               (mapcar (lambda (r)
                         (list :session-id (nth 0 r)
                               :label (nth 1 r)
                               :scope (nth 2 r)
                               :project-root (nth 3 r)
                               :active-tab-id (nth 4 r)
                               :parent-id (nth 5 r)
                               :profile (or (nth 6 r) "")
                               :proxy (or (nth 7 r) "")
                               :color (or (nth 8 r) "")
                               :icon (or (nth 9 r) "")
                               :created-at (nth 10 r)
                               :updated-at (nth 11 r)
                               :tab-count (or (nth 12 r) 0)
                               :blocked-count (or (nth 13 r) 0)))
                       (sqlite-select
                        db
                        "SELECT s.session_id, s.label, s.scope, s.project_root, s.active_tab_id,
                                s.parent_id, s.profile, s.proxy, s.color, s.icon,
                                s.created_at, s.updated_at,
                                (SELECT COUNT(*) FROM session_tabs t WHERE t.session_id = s.session_id),
                                (SELECT COUNT(*) FROM session_tabs t WHERE t.session_id = s.session_id AND t.need_human = 1)
                         FROM workspace_sessions s ORDER BY s.updated_at DESC"))
             (let ((mem (egfx-browser--store-mem-state (egfx-browser--store-path)))
                   (acc nil))
               (maphash (lambda (sid rec)
                          (let ((tabs (gethash sid (plist-get mem :v4-tabs))))
                            (push (append (copy-sequence rec)
                                          (list :tab-count (length tabs)
                                                :blocked-count
                                                (cl-count-if (lambda (e) (plist-get e :need-human)) tabs)))
                                  acc)))
                        (plist-get mem :v4-sessions))
               acc))))
      (if include-scratch
          res
        (cl-remove-if (lambda (s)
                        (egfx-browser--store-scratch-session-p (plist-get s :session-id)))
                      res)))))

(defun egfx-browser--store-v4-sync-tabs (session-id entries &optional active-tab-id scope project-root)
  "Atomically synchronize SESSION-ID's ordered tab ENTRIES into WAL (v4 + v3).
Enforces strict local vs remote isolation (never persists `remote-*' profile
tabs into local sessions) and never steals a `tab_id' owned by another session."
  (let* ((egfx-browser--store-dir-override (egfx-browser--store-session-dir))
         (sid (if (and (stringp session-id) (not (string-empty-p (string-trim session-id))))
                  (string-trim session-id)
                "default"))
         (clean-entries (egfx-browser--store-filter-entries-for-session sid entries))
         (eff-scope (or (and (stringp scope) (not (string-empty-p scope)) scope)
                        (egfx-browser--store-session-scope sid)))
         (now (float-time))
         (db (egfx-browser--store-db)))
    (if db
        (progn
          (sqlite-transaction db)
          (condition-case err
              (let ((pos 0)
                    (act (or active-tab-id ""))
                    (kept nil))
                (egfx-browser--store-v4-ensure-session sid sid eff-scope project-root)
                (sqlite-execute db "DELETE FROM sessions WHERE name = ?" (list sid))
                (dolist (e clean-entries)
                  (let* ((raw-tid (and (stringp (plist-get e :tab-id))
                                       (not (string-empty-p (plist-get e :tab-id)))
                                       (plist-get e :tab-id)))
                         (owner-sid (and raw-tid
                                         (caar (sqlite-select
                                                db
                                                "SELECT session_id FROM session_tabs WHERE tab_id = ?"
                                                (list raw-tid)))))
                         ;; Never steal a `tab_id' already owned by another session.
                         (tid (if (and raw-tid (or (null owner-sid) (equal owner-sid sid)))
                                  raw-tid
                                (egfx-browser--store-gen-id "tab")))
                         (was-act (and (not (string-empty-p act)) (equal raw-tid act)))
                         (is-act (or was-act
                                     (and (string-empty-p act) (plist-get e :active)))))
                    (when was-act
                      (setq act tid))
                    (when (and is-act (string-empty-p act))
                      (setq act tid))
                    (push tid kept)
                    (sqlite-execute
                     db
                     "INSERT OR REPLACE INTO session_tabs
                        (tab_id, session_id, position, url, title, profile, pinned, zoom,
                         scroll_x, scroll_y, scroll_ratio, muted, host_mode, owner_client,
                         act_state, act_kind, act_msg, need_human,
                         parent_tab_id, group_id, pinned_home_url, archived_earlier, last_active,
                         updated_at)
                      VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)"
                     (list tid sid pos
                           (or (plist-get e :url) "")
                           (or (plist-get e :title) "")
                           (or (plist-get e :profile) "default")
                           (if (plist-get e :pinned) 1 0)
                           (float (or (plist-get e :zoom) 1.0))
                           (or (plist-get e :scroll-x) 0)
                           (or (plist-get e :scroll-y) 0)
                           (float (or (plist-get e :scroll-ratio) 0.0))
                           (if (plist-get e :muted) 1 0)
                           (or (plist-get e :host-mode) "embedded")
                           (or (plist-get e :owner-client) "")
                           (or (plist-get e :act-state) "idle")
                           (or (plist-get e :act-kind) "")
                           (or (plist-get e :act-msg) "")
                           (if (plist-get e :need-human) 1 0)
                           (or (plist-get e :parent-tab-id) "")
                           (or (plist-get e :group-id) "")
                           (or (plist-get e :pinned-home-url) "")
                           (if (plist-get e :archived-earlier) 1 0)
                           (float (or (plist-get e :last-active) now))
                           now))
                    (when (or (plist-get e :drafts-json)
                              (plist-get e :history-json)
                              (plist-get e :anchor-json)
                              (and (numberp (plist-get e :media-time))
                                   (> (plist-get e :media-time) 0)))
                      (sqlite-execute
                       db
                       "INSERT OR REPLACE INTO tab_checkpoints
                          (tab_id, history_json, drafts_json, media_time, anchor_json, updated_at)
                        VALUES (?, ?, ?, ?, ?, ?)"
                       (list tid
                             (or (plist-get e :history-json) "[]")
                             (or (plist-get e :drafts-json) "{}")
                             (float (or (plist-get e :media-time) 0.0))
                             (or (plist-get e :anchor-json) "{}")
                             now)))
                    (sqlite-execute
                     db
                     "INSERT INTO sessions
                        (name, position, url, title, zoom, pinned, scroll_x, scroll_y, active, profile, saved_at)
                      VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)"
                     (list sid pos
                           (or (plist-get e :url) "")
                           (or (plist-get e :title) "")
                           (float (or (plist-get e :zoom) 1.0))
                           (if (plist-get e :pinned) 1 0)
                           (or (plist-get e :scroll-x) 0)
                           (or (plist-get e :scroll-y) 0)
                           (if is-act 1 0)
                           (or (plist-get e :profile) "default")
                           now))
                    (cl-incf pos)))
                ;; Prune tabs removed from this session.  Detached `'worker'`
                ;; rows not present in ENTRIES are preserved ONLY while a live
                ;; `egfx-browserd` broker exists (and re-indexed after POS so
                ;; positions never collide); when no broker is running, stale
                ;; `'worker'` rows from dead sessions are pruned cleanly.
                (let* ((broker-live-p
                        (and (fboundp 'egfx-browser--client-read-broker-info)
                             (egfx-browser--client-read-broker-info)
                             t))
                       (existing
                        (mapcar #'car
                                (sqlite-select
                                 db
                                 (if broker-live-p
                                     "SELECT tab_id FROM session_tabs WHERE session_id = ? AND owner_client != 'worker'"
                                   "SELECT tab_id FROM session_tabs WHERE session_id = ?")
                                 (list sid)))))
                  (dolist (old-tid existing)
                    (unless (member old-tid kept)
                      (sqlite-execute db "DELETE FROM session_tabs WHERE tab_id = ?" (list old-tid))
                      (sqlite-execute db "DELETE FROM tab_checkpoints WHERE tab_id = ?" (list old-tid))))
                  (when broker-live-p
                    (dolist (wr (sqlite-select
                                 db
                                 "SELECT tab_id, url, title, zoom, pinned, scroll_x, scroll_y, profile
                                  FROM session_tabs
                                  WHERE session_id = ? AND owner_client = 'worker'
                                  ORDER BY position ASC"
                                 (list sid)))
                      (let ((wtid (nth 0 wr)))
                        (unless (member wtid kept)
                          (sqlite-execute
                           db "UPDATE session_tabs SET position = ? WHERE tab_id = ?"
                           (list pos wtid))
                          (sqlite-execute
                           db
                           "INSERT INTO sessions
                              (name, position, url, title, zoom, pinned, scroll_x, scroll_y, active, profile, saved_at)
                            VALUES (?, ?, ?, ?, ?, ?, ?, ?, 0, ?, ?)"
                           (list sid pos (or (nth 1 wr) "") (or (nth 2 wr) "")
                                 (float (or (nth 3 wr) 1.0)) (or (nth 4 wr) 0)
                                 (or (nth 5 wr) 0) (or (nth 6 wr) 0)
                                 (or (nth 7 wr) "default") now))
                          (cl-incf pos))))))
                (sqlite-execute
                 db
                 "UPDATE workspace_sessions SET scope = ?, active_tab_id = ?, updated_at = ? WHERE session_id = ?"
                 (list eff-scope act now sid))
                (sqlite-commit db))
            (error
             (ignore-errors (sqlite-rollback db))
             (signal (car err) (cdr err)))))
      (let* ((mem (egfx-browser--store-mem-state (egfx-browser--store-path)))
             (copied (mapcar #'copy-sequence clean-entries)))
        (egfx-browser--store-v4-ensure-session sid sid eff-scope project-root)
        (puthash sid copied (plist-get mem :v4-tabs))
        (puthash sid copied (plist-get mem :sessions))))
    (length clean-entries)))

(defun egfx-browser--store-v4-fork-session (source-id new-id &optional new-label)
  "Clone all tabs, groups, and checkpoints from SOURCE-ID into NEW-ID in O(1) SQL."
  (let* ((egfx-browser--store-dir-override (egfx-browser--store-session-dir))
         (src (or source-id "default"))
         (dst (string-trim new-id))
         (lbl (or (and (stringp new-label) (not (string-empty-p new-label)) new-label) dst))
         (src-groups (egfx-browser--store-groups-list src))
         (gid-map (make-hash-table :test #'equal))
         (dst-groups
          (mapcar (lambda (g)
                    (let ((old-g (plist-get g :group-id))
                          (new-g (egfx-browser--store-gen-id "grp"))
                          (cg (copy-sequence g)))
                      (when (and (stringp old-g) (not (string-empty-p old-g)))
                        (puthash old-g new-g gid-map))
                      (setq cg (plist-put cg :group-id new-g))
                      (setq cg (plist-put cg :session-id dst))
                      cg))
                  src-groups))
         (entries (egfx-browser--store-session-load src)))
    (let ((cloned
           (mapcar (lambda (e)
                     (let* ((c (copy-sequence e))
                            (old-gid (or (plist-get c :group-id) "")))
                       (setq c (plist-put c :tab-id (egfx-browser--store-gen-id "tab")))
                       (setq c (plist-put c :group-id (or (gethash old-gid gid-map) "")))
                       (setq c (plist-put c :host-mode "embedded"))
                       (setq c (plist-put c :owner-client ""))
                       c))
                   entries)))
      (egfx-browser--store-v4-ensure-session dst lbl "named" "" src)
      (egfx-browser--store-groups-sync dst dst-groups)
      (egfx-browser--store-v4-sync-tabs dst cloned nil "named" "")
      (length cloned))))

(defun egfx-browser--store-v4-upsert-lease (client-id label kind host pid session-id remote-control)
  "Insert or refresh heartbeat for CLIENT-ID in `client_leases'."
  (let* ((egfx-browser--store-dir-override (egfx-browser--store-session-dir))
         (now (float-time))
         (rec (list :client-id client-id
                    :label (or label client-id)
                    :kind (or kind "emacs-gui")
                    :host (or host (system-name))
                    :pid (or pid (emacs-pid))
                    :session-id (or session-id "default")
                    :remote-control (and remote-control t)
                    :heartbeat-at now))
         (db (egfx-browser--store-db)))
    (if db
        (sqlite-execute
         db
         "INSERT OR REPLACE INTO client_leases
            (client_id, label, kind, host, pid, session_id, remote_control, heartbeat_at)
          VALUES (?, ?, ?, ?, ?, ?, ?, ?)"
         (list client-id (plist-get rec :label) (plist-get rec :kind)
               (plist-get rec :host) (plist-get rec :pid)
               (plist-get rec :session-id)
               (if remote-control 1 0) now))
      (puthash client-id rec
               (plist-get (egfx-browser--store-mem-state (egfx-browser--store-path))
                          :v4-leases)))
    rec))

(defun egfx-browser--store-v4-remove-lease (client-id)
  "Remove CLIENT-ID from `client_leases' and clear its non-worker tab ownership."
  (when (and (stringp client-id) (not (string-empty-p client-id)))
    (let* ((egfx-browser--store-dir-override (egfx-browser--store-session-dir))
           (db (egfx-browser--store-db)))
      (if db
          (progn
            (sqlite-execute db "DELETE FROM client_leases WHERE client_id = ?" (list client-id))
            (sqlite-execute
             db
             "UPDATE session_tabs SET owner_client = '' WHERE owner_client = ?"
             (list client-id)))
        (remhash client-id
                 (plist-get (egfx-browser--store-mem-state (egfx-browser--store-path))
                            :v4-leases))))))

(defun egfx-browser--store-pid-alive-p (host pid)
  "Return non-nil when PID on HOST appears alive."
  (cond
   ((not (and (integerp pid) (> pid 0))) nil)
   ((not (equal host (system-name))) t)
   ((= pid (emacs-pid)) t)
   (t
    (condition-case nil
        (or (eql (signal-process pid 0) 0)
            (and (fboundp 'list-system-processes)
                 (memql pid (list-system-processes))
                 t))
      (error nil)))))

(defun egfx-browser--store-v4-list-leases (&optional ttl-sec)
  "Prune dead/expired leases older than TTL-SEC (30s) and return live ones."
  (let* ((egfx-browser--store-dir-override (egfx-browser--store-session-dir))
         (ttl (float (or ttl-sec 30.0)))
         (cutoff (- (float-time) ttl))
         (db (egfx-browser--store-db)))
    (egfx-browser--store-prune-dead-scratch-sessions db)
    (if db
        (let ((rows (sqlite-select
                     db
                     "SELECT client_id, label, kind, host, pid, session_id, remote_control, heartbeat_at
                      FROM client_leases ORDER BY heartbeat_at DESC"))
              (live nil))
          (dolist (r rows)
            (let ((cid (nth 0 r))
                  (host (nth 3 r))
                  (pid (nth 4 r))
                  (hb (float (or (nth 7 r) 0.0))))
              (if (and (>= hb cutoff)
                       (egfx-browser--store-pid-alive-p host pid))
                  (push (list :client-id cid
                              :label (nth 1 r)
                              :kind (nth 2 r)
                              :host host
                              :pid pid
                              :session-id (nth 5 r)
                              :remote-control (= (or (nth 6 r) 0) 1)
                              :heartbeat-at hb)
                        live)
                (egfx-browser--store-v4-remove-lease cid))))
          (nreverse live))
      (let* ((tbl (plist-get (egfx-browser--store-mem-state (egfx-browser--store-path))
                             :v4-leases))
             (dead nil)
             (live nil))
        (maphash (lambda (cid rec)
                   (if (and (>= (plist-get rec :heartbeat-at) cutoff)
                            (egfx-browser--store-pid-alive-p
                             (plist-get rec :host) (plist-get rec :pid)))
                       (push (copy-sequence rec) live)
                     (push cid dead)))
                 tbl)
        (dolist (cid dead) (remhash cid tbl))
        live))))

(defun egfx-browser--store-v4-drain-pending (session-id)
  "Atomically read and delete queued offline actions for SESSION-ID."
  (let* ((egfx-browser--store-dir-override (egfx-browser--store-session-dir))
         (sid (or session-id "default"))
         (db (egfx-browser--store-db)))
    (if db
        (progn
          (sqlite-transaction db)
          (condition-case err
              (let ((rows (sqlite-select
                           db
                           "SELECT seq, action, payload_json, created_at
                            FROM pending_queue WHERE session_id = ? ORDER BY seq ASC"
                           (list sid))))
                (when rows
                  (sqlite-execute db "DELETE FROM pending_queue WHERE session_id = ?" (list sid)))
                (sqlite-commit db)
                (mapcar (lambda (r)
                          (list :seq (nth 0 r)
                                :action (nth 1 r)
                                :payload-json (nth 2 r)
                                :created-at (nth 3 r)))
                        rows))
            (error
             (ignore-errors (sqlite-rollback db))
             (signal (car err) (cdr err)))))
      nil)))

(defun egfx-browser--store-invalidate-caches (&optional path)
  "Drop O(1) in-memory SQLite caches for PATH (or all open stores when nil).
Forces bookmarks, meta, site overrides, and dark-mode overrides to reload
cleanly on next read after an external `egfx-meshd' CRDT sync commit."
  (if (and (stringp path) (not (string-empty-p path)))
      (let ((exp (expand-file-name path)))
        (remhash exp egfx-browser--store-bm-cache)
        (remhash exp egfx-browser--store-meta-cache)
        (remhash exp egfx-browser--store-site-cache)
        (remhash exp egfx-browser--store-dark-overrides-cache))
    (clrhash egfx-browser--store-bm-cache)
    (clrhash egfx-browser--store-meta-cache)
    (clrhash egfx-browser--store-site-cache)
    (clrhash egfx-browser--store-dark-overrides-cache))
  t)

(defun egfx-browser--store-record-forget-tombstone (domain)
  "Record a cross-device `Forget Site' tombstone for registrable DOMAIN."
  (let ((d (egfx-browser--store-host-of-url domain))
        (db (egfx-browser--store-db)))
    (when (and db (stringp d) (not (string-empty-p d)))
      (ignore-errors
        (sqlite-execute
         db
         "INSERT OR REPLACE INTO sync_forget_tombstones (domain, deleted_at, device_id)
          VALUES (?, ?, '')"
         (list d (float-time)))))))

(provide 'egfx-browser-store)
;;; egfx-browser-store.el ends here
