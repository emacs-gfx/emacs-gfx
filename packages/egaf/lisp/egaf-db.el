;;; egaf-db.el --- Dual-runtime SQLite WAL persistence & sync watermarks -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Kinney Zhang
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Universal local database foundation for EGAF applications, built directly on
;; GNU Emacs 29.1+ built-in C SQLite3 (`sqlite-*') and paired 1:1 with the
;; zero-dependency Node 22+ `packages/egaf/scripts/egaf-db.mjs' engine:
;;
;; - Pooled WAL (`journal_mode = WAL', `synchronous = NORMAL', `busy_timeout')
;;   connections allowing sub-millisecond (`< 0.4 ms') zero-IPC C reads on the
;;   Emacs main thread alongside concurrent background Node worker writes.
;; - Atomic versioned schema migrations (`:migrations' `((VER SQL-OR-FN) ...)').
;; - Built-in `_egaf_meta' JSON-aware key-value metadata table.
;; - Built-in `_egaf_watermarks' `(scope, series_key)' high/low cursor tracker
;;   powering "fetch immutable history once, delta-sync only missing gaps, and
;;   write settled live stream records immediately to disk" across any app
;;   (market OHLCV time-series, chat timelines, playlists, notes, telemetry).

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'sqlite)
(require 'subr-x)
(require 'egaf-nodejs)

(cl-defstruct (egaf-db (:constructor egaf-db--create))
  "Pooled EGAF SQLite WAL database handle."
  path
  conn
  readonly
  (schema-version 0))

(defvar egaf-db--pool (make-hash-table :test #'equal)
  "Pool mapping `(EXPANDED-PATH . READONLY-P)' to live `egaf-db' handles.")

(defconst egaf-db--package-root
  (let* ((here (or (bound-and-true-p byte-compile-current-file)
                   (and load-file-name
                        (not (string-suffix-p ".eln" load-file-name))
                        load-file-name)
                   buffer-file-name))
         (dir (and (stringp here) (file-name-directory (file-truename here)))))
    (and dir
         (if (equal (file-name-nondirectory (directory-file-name dir)) "lisp")
             (file-name-directory (directory-file-name dir))
           dir)))
  "Load-time `egaf' package root directory.")

(defun egaf-db-available-p ()
  "Return non-nil when GNU Emacs built-in C SQLite3 support is available."
  (and (fboundp 'sqlite-available-p)
       (sqlite-available-p)))

(defun egaf-db-default-path (app-slug &optional filename)
  "Return canonical `0700' SQLite file path for APP-SLUG and FILENAME."
  (let* ((slug (if (symbolp app-slug) (symbol-name app-slug) (format "%s" app-slug)))
         (dir (expand-file-name (locate-user-emacs-file slug)))
         (fname (or filename "data.sqlite")))
    (unless (file-directory-p dir)
      (make-directory dir t)
      (unless (eq system-type 'windows-nt)
        (ignore-errors (set-file-modes dir #o700))))
    (expand-file-name fname dir)))

(defun egaf-db-node-module ()
  "Return absolute path to EGAF's shared Node 22+ `scripts/egaf-db.mjs' module."
  (or (egaf-nodejs-locate-script 'egaf "scripts/egaf-db.mjs" egaf-db--package-root)
      (and egaf-db--package-root
           (expand-file-name "scripts/egaf-db.mjs" egaf-db--package-root))))

(defun egaf-db-live-p (db)
  "Return non-nil when DB is an open `egaf-db' backed by a live connection."
  (and (egaf-db-p db)
       (fboundp 'sqlitep)
       (sqlitep (egaf-db-conn db))))

(defun egaf-db--now-ms ()
  "Return current Unix epoch timestamp in integer milliseconds."
  (floor (* 1000.0 (float-time))))

(defun egaf-db--to-json (val)
  "Serialize Elisp plist/list/scalar VAL to a UTF-8 JSON string."
  (if (stringp val)
      val
    (json-serialize val :null-object nil :false-object :false)))

(defun egaf-db--from-json (raw &optional default)
  "Parse JSON string RAW into plist/list/scalar, or return RAW / DEFAULT."
  (if (or (null raw) (not (stringp raw)))
      (or raw default)
    (condition-case nil
        (json-parse-string raw
                           :object-type 'plist
                           :array-type 'list
                           :null-object nil
                           :false-object nil)
      (error raw))))

(defun egaf-db--init-core (conn busy-timeout readonly)
  "Configure WAL pragmas and `_egaf_meta' / `_egaf_watermarks' on CONN."
  (sqlite-pragma conn (format "busy_timeout = %d" (max 100 (or busy-timeout 3000))))
  (unless readonly
    (sqlite-pragma conn "journal_mode = WAL")
    (sqlite-pragma conn "synchronous = NORMAL")
    (sqlite-pragma conn "temp_store = MEMORY")
    (sqlite-pragma conn "foreign_keys = ON")
    (sqlite-execute
     conn
     "CREATE TABLE IF NOT EXISTS _egaf_meta (
        key TEXT PRIMARY KEY,
        value TEXT NOT NULL,
        updated_at INTEGER NOT NULL
      )")
    (sqlite-execute
     conn
     "CREATE TABLE IF NOT EXISTS _egaf_watermarks (
        scope TEXT NOT NULL,
        series_key TEXT NOT NULL,
        min_cursor TEXT DEFAULT '',
        max_cursor TEXT DEFAULT '',
        item_count INTEGER DEFAULT 0,
        exhausted_head INTEGER DEFAULT 0,
        meta_json TEXT DEFAULT '{}',
        updated_at INTEGER NOT NULL,
        PRIMARY KEY (scope, series_key)
      ) WITHOUT ROWID")))

(defmacro egaf-db-with-transaction (db &rest body)
  "Execute BODY atomically inside a SQLite transaction on `egaf-db' DB."
  (declare (indent 1) (debug (form body)))
  (let ((db-sym (make-symbol "db"))
        (conn-sym (make-symbol "conn"))
        (ok-sym (make-symbol "ok")))
    `(let* ((,db-sym ,db)
            (,conn-sym (and (egaf-db-live-p ,db-sym) (egaf-db-conn ,db-sym)))
            (,ok-sym nil))
       (unless ,conn-sym
         (error "egaf-db-with-transaction: invalid or closed database %S" ,db-sym))
       (sqlite-transaction ,conn-sym)
       (unwind-protect
           (prog1 (progn ,@body)
             (sqlite-commit ,conn-sym)
             (setq ,ok-sym t))
         (unless ,ok-sym
           (ignore-errors (sqlite-rollback ,conn-sym)))))))

(defun egaf-db--apply-migrations (db migrations)
  "Apply ordered `(VERSION SQL-OR-LIST-OR-FN)' MIGRATIONS on `egaf-db' DB."
  (when (and migrations (not (egaf-db-readonly db)))
    (let* ((conn (egaf-db-conn db))
           (cur-row (car (sqlite-select
                          conn "SELECT value FROM _egaf_meta WHERE key = 'schema_version'")))
           (cur-ver (if cur-row (string-to-number (or (car cur-row) "0")) 0))
           (sorted (sort (copy-sequence migrations)
                         (lambda (a b) (< (car a) (car b))))))
      (dolist (m sorted)
        (let ((ver (car m))
              (step (cadr m)))
          (when (and (integerp ver) (> ver cur-ver))
            (egaf-db-with-transaction db
              (cond
               ((functionp step)
                (funcall step db))
               ((stringp step)
                (sqlite-execute conn step))
               ((listp step)
                (dolist (stmt step)
                  (when (stringp stmt)
                    (sqlite-execute conn stmt)))))
              (sqlite-execute
               conn
               "INSERT OR REPLACE INTO _egaf_meta (key, value, updated_at) VALUES (?, ?, ?)"
               (list "schema_version" (number-to-string ver) (egaf-db--now-ms))))
            (setq cur-ver ver))))
      (setf (egaf-db-schema-version db) cur-ver))))

(cl-defun egaf-db-open (path &key migrations (busy-timeout 3000) readonly)
  "Open or reuse pooled SQLite WAL database at PATH and apply MIGRATIONS."
  (when (and (egaf-db-available-p) (stringp path) (not (string-empty-p path)))
    (let* ((full (expand-file-name path))
           (ro (not (null readonly)))
           (pkey (cons full ro))
           (existing (gethash pkey egaf-db--pool)))
      (when (and existing (not (egaf-db-live-p existing)))
        (remhash pkey egaf-db--pool)
        (setq existing nil))
      (if (and ro (not (file-exists-p full)))
          nil
        (unless existing
          (unless ro
            (let ((dir (file-name-directory full)))
              (unless (file-directory-p dir)
                (make-directory dir t)
                (unless (eq system-type 'windows-nt)
                  (ignore-errors (set-file-modes dir #o700))))))
          (let ((conn (sqlite-open full)))
            (when conn
              (when (and (not ro) (not (eq system-type 'windows-nt)) (file-exists-p full))
                (ignore-errors (set-file-modes full #o600)))
              (egaf-db--init-core conn busy-timeout ro)
              (setq existing (egaf-db--create :path full :conn conn :readonly ro))
              (puthash pkey existing egaf-db--pool))))
        (when (and existing migrations (not ro))
          (egaf-db--apply-migrations existing migrations))
        existing))))

(defun egaf-db-close (db-or-path)
  "Close pooled `egaf-db' handle or file path DB-OR-PATH."
  (let ((target-path (cond ((egaf-db-p db-or-path) (egaf-db-path db-or-path))
                           ((stringp db-or-path) (expand-file-name db-or-path))))
        (to-drop nil))
    (maphash (lambda (k v)
               (when (or (eq v db-or-path)
                         (and target-path (equal (car k) target-path)))
                 (push k to-drop)))
             egaf-db--pool)
    (dolist (k to-drop)
      (let ((h (gethash k egaf-db--pool)))
        (remhash k egaf-db--pool)
        (when (and (egaf-db-p h) (egaf-db-live-p h))
          (ignore-errors (sqlite-close (egaf-db-conn h))))
        (when (egaf-db-p h)
          (setf (egaf-db-conn h) nil)))))
  nil)

(defun egaf-db-close-all ()
  "Close all pooled `egaf-db' SQLite handles."
  (maphash (lambda (_k h)
             (when (and (egaf-db-p h) (egaf-db-live-p h))
               (ignore-errors (sqlite-close (egaf-db-conn h))))
             (when (egaf-db-p h)
               (setf (egaf-db-conn h) nil)))
           egaf-db--pool)
  (clrhash egaf-db--pool)
  nil)

(defun egaf-db-exec (db sql &optional params)
  "Execute DDL/DML statement SQL with PARAMS on `egaf-db' DB."
  (when (egaf-db-live-p db)
    (sqlite-execute (egaf-db-conn db) sql params)))

(cl-defun egaf-db-query (db sql &optional params &key columns plist)
  "Run SELECT query SQL with PARAMS on `egaf-db' DB.
When PLIST is non-nil, maps each row onto keyword COLUMNS (or SQLite's
returned column header names when COLUMNS is omitted)."
  (when (egaf-db-live-p db)
    (if (not plist)
        (sqlite-select (egaf-db-conn db) sql params)
      (if columns
          (let ((rows (sqlite-select (egaf-db-conn db) sql params))
                (kws (mapcar (lambda (c)
                               (if (keywordp c) c
                                 (intern (concat ":" (if (symbolp c) (symbol-name c) c)))))
                             columns)))
            (mapcar (lambda (row)
                      (let ((out nil)
                            (ks kws)
                            (vs row))
                        (while (and ks vs)
                          (push (pop ks) out)
                          (push (pop vs) out))
                        (nreverse out)))
                    rows))
        (let* ((full (sqlite-select (egaf-db-conn db) sql params 'full))
               (hdr (car full))
               (rows (cdr full))
               (kws (mapcar (lambda (h) (intern (concat ":" h))) hdr)))
          (mapcar (lambda (row)
                    (let ((out nil)
                          (ks kws)
                          (vs row))
                      (while (and ks vs)
                        (push (pop ks) out)
                        (push (pop vs) out))
                      (nreverse out)))
                  rows))))))

(cl-defun egaf-db-query-one (db sql &optional params &key columns plist)
  "Return the first row of SELECT query SQL with PARAMS on DB, or nil."
  (car (egaf-db-query db sql params :columns columns :plist plist)))

(defun egaf-db-get-meta (db key &optional default)
  "Read JSON-decoded metadata KEY from `_egaf_meta' on DB, or DEFAULT."
  (let ((row (and (egaf-db-live-p db)
                  (car (sqlite-select
                        (egaf-db-conn db)
                        "SELECT value FROM _egaf_meta WHERE key = ?"
                        (list (if (symbolp key) (symbol-name key) (format "%s" key))))))))
    (if row
        (egaf-db--from-json (car row) default)
      default)))

(defun egaf-db-put-meta (db key value)
  "Write JSON-encoded metadata VALUE under KEY in `_egaf_meta' on DB."
  (when (and (egaf-db-live-p db) (not (egaf-db-readonly db)))
    (sqlite-execute
     (egaf-db-conn db)
     "INSERT OR REPLACE INTO _egaf_meta (key, value, updated_at) VALUES (?, ?, ?)"
     (list (if (symbolp key) (symbol-name key) (format "%s" key))
           (egaf-db--to-json value)
           (egaf-db--now-ms)))
    value))

(defun egaf-db-get-watermark (db scope series-key)
  "Read incremental sync watermark plist for `(SCOPE, SERIES-KEY)' on DB."
  (when (egaf-db-live-p db)
    (let ((row (car (sqlite-select
                     (egaf-db-conn db)
                     "SELECT min_cursor, max_cursor, item_count, exhausted_head, meta_json, updated_at
                      FROM _egaf_watermarks WHERE scope = ? AND series_key = ?"
                     (list (format "%s" scope) (format "%s" series-key))))))
      (when row
        (list :scope (format "%s" scope)
              :series-key (format "%s" series-key)
              :min-cursor (or (nth 0 row) "")
              :max-cursor (or (nth 1 row) "")
              :item-count (or (nth 2 row) 0)
              :exhausted-head (not (zerop (or (nth 3 row) 0)))
              :meta (egaf-db--from-json (nth 4 row) nil)
              :updated-at (or (nth 5 row) 0))))))

(cl-defun egaf-db-put-watermark (db scope series-key
                                    &key min-cursor max-cursor item-count
                                    (exhausted-head nil exh-supplied-p)
                                    (meta nil meta-supplied-p))
  "Upsert incremental sync watermark `(SCOPE, SERIES-KEY)' on DB."
  (when (and (egaf-db-live-p db) (not (egaf-db-readonly db)))
    (let* ((s-str (format "%s" scope))
           (k-str (format "%s" series-key))
           (prev (egaf-db-get-watermark db s-str k-str))
           (n-min (or min-cursor (plist-get prev :min-cursor) ""))
           (n-max (or max-cursor (plist-get prev :max-cursor) ""))
           (n-cnt (or item-count (plist-get prev :item-count) 0))
           (n-exh (if exh-supplied-p
                      (if exhausted-head 1 0)
                    (if (plist-get prev :exhausted-head) 1 0)))
           (n-meta (if meta-supplied-p meta (plist-get prev :meta)))
           (now (egaf-db--now-ms)))
      (sqlite-execute
       (egaf-db-conn db)
       "INSERT OR REPLACE INTO _egaf_watermarks
        (scope, series_key, min_cursor, max_cursor, item_count, exhausted_head, meta_json, updated_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?)"
       (list s-str k-str n-min n-max n-cnt n-exh
             (egaf-db--to-json (or n-meta (make-hash-table :size 0)))
             now))
      (list :scope s-str :series-key k-str
            :min-cursor n-min :max-cursor n-max
            :item-count n-cnt :exhausted-head (= n-exh 1)
            :meta n-meta :updated-at now))))

(defun egaf-db-stats (db &optional tables)
  "Return storage and row-count diagnostics plist for `egaf-db' DB and TABLES."
  (if (not (egaf-db-live-p db))
      (list :available nil :path "" :size-kb 0 :schema-version 0 :watermarks 0)
    (let* ((p (egaf-db-path db))
           (wal (concat p "-wal"))
           (bytes (+ (or (and (file-exists-p p)
                              (file-attribute-size (file-attributes p)))
                         0)
                     (or (and (file-exists-p wal)
                              (file-attribute-size (file-attributes wal)))
                         0)))
           (wm-cnt (or (caar (sqlite-select
                              (egaf-db-conn db)
                              "SELECT COUNT(*) FROM _egaf_watermarks"))
                       0))
           (ver (or (egaf-db-get-meta db "schema_version" 0) 0))
           (tbl-counts nil))
      (dolist (tbl tables)
        (let ((tname (if (symbolp tbl) (symbol-name tbl) (format "%s" tbl))))
          (when (string-match-p "\\`[A-Za-z_][A-Za-z0-9_]*\\'" tname)
            (let ((cnt (ignore-errors
                         (caar (sqlite-select
                                (egaf-db-conn db)
                                (format "SELECT COUNT(*) FROM %s" tname))))))
              (setq tbl-counts
                    (plist-put tbl-counts
                               (intern (concat ":" tname))
                               (or cnt 0)))))))
      (list :available t
            :path p
            :size-kb (/ (round (* (/ (float bytes) 1024.0) 10.0)) 10.0)
            :schema-version (if (stringp ver) (string-to-number ver) ver)
            :watermarks wm-cnt
            :tables tbl-counts))))

(add-hook 'kill-emacs-hook #'egaf-db-close-all)

(provide 'egaf-db)
;;; egaf-db.el ends here
