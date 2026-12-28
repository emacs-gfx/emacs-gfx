;;; egaf-podcast-db.el --- SQLite WAL local persistence for egaf-podcast -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Kinney Zhang
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Sub-millisecond zero-IPC C SQLite3 WAL persistence layer for `egaf-podcast',
;; built on `egaf-db' and paired 1:1 with `scripts/podcast-worker.mjs':
;; - Stores subscriptions, per-podcast preferences, RSS episode headers and
;;   HTML shownotes, Podlove/Podcasting 2.0 chapters, transcripts, timestamp
;;   bookmarks, daily listening statistics, and regional directory snapshots
;;   in `<egaf-podcast-state-dir>/podcast.sqlite'.
;; - Automatically migrates legacy `library.json', `queue.json',
;;   `downloads.json', `feeds/*.json', `transcripts/*.json', and
;;   `discovery-cache-*.json' on first open with zero data loss.
;; - Keeps list queries lightweight by omitting bulky HTML `shownotes' until
;;   an episode is played, opened, or searched via SQLite.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'subr-x)
(require 'egaf)

(defvar egaf-podcast-state-dir)

(declare-function egaf-podcast-api-format-sec "egaf-podcast-api" (sec))
(declare-function egaf-podcast-api--norm-chapters "egaf-podcast-api" (raw-chs))
(declare-function egaf-podcast-api-clean-shownotes "egaf-podcast-api" (html))

(defconst egaf-podcast-db--schema-v1
  '("CREATE TABLE IF NOT EXISTS podcasts (
       pid TEXT PRIMARY KEY,
       itunes_id TEXT NOT NULL DEFAULT '',
       feed_url TEXT NOT NULL DEFAULT '',
       title TEXT NOT NULL DEFAULT '',
       author TEXT NOT NULL DEFAULT '',
       brief TEXT NOT NULL DEFAULT '',
       description TEXT NOT NULL DEFAULT '',
       cover TEXT NOT NULL DEFAULT '',
       category TEXT NOT NULL DEFAULT '',
       color TEXT NOT NULL DEFAULT '',
       episode_count INTEGER NOT NULL DEFAULT 0,
       latest_pub_date TEXT NOT NULL DEFAULT '',
       subscribed INTEGER NOT NULL DEFAULT 0,
       starred INTEGER NOT NULL DEFAULT 0,
       subscribed_at INTEGER NOT NULL DEFAULT 0,
       seen_pub_date TEXT NOT NULL DEFAULT '',
       pref_speed REAL NOT NULL DEFAULT 0,
       pref_skip_intro INTEGER NOT NULL DEFAULT 0,
       pref_skip_outro INTEGER NOT NULL DEFAULT 0,
       etag TEXT NOT NULL DEFAULT '',
       last_modified TEXT NOT NULL DEFAULT '',
       fetched_at INTEGER NOT NULL DEFAULT 0,
       updated_at INTEGER NOT NULL DEFAULT 0
     )"
    "CREATE INDEX IF NOT EXISTS idx_podcasts_sub
       ON podcasts (subscribed, starred DESC, latest_pub_date DESC, subscribed_at DESC)"
    "CREATE INDEX IF NOT EXISTS idx_podcasts_feed
       ON podcasts (feed_url)"
    "CREATE TABLE IF NOT EXISTS episodes (
       eid TEXT PRIMARY KEY,
       pid TEXT NOT NULL DEFAULT '',
       feed_url TEXT NOT NULL DEFAULT '',
       title TEXT NOT NULL DEFAULT '',
       podcast_title TEXT NOT NULL DEFAULT '',
       podcast_color TEXT NOT NULL DEFAULT '',
       category TEXT NOT NULL DEFAULT '',
       author TEXT NOT NULL DEFAULT '',
       duration INTEGER NOT NULL DEFAULT 0,
       pub_date TEXT NOT NULL DEFAULT '',
       pub_ms INTEGER NOT NULL DEFAULT 0,
       cover TEXT NOT NULL DEFAULT '',
       audio_url TEXT NOT NULL DEFAULT '',
       share_url TEXT NOT NULL DEFAULT '',
       summary TEXT NOT NULL DEFAULT '',
       shownotes TEXT NOT NULL DEFAULT '',
       chapters_json TEXT NOT NULL DEFAULT '[]',
       transcript_url TEXT NOT NULL DEFAULT '',
       transcript_type TEXT NOT NULL DEFAULT '',
       has_transcript INTEGER NOT NULL DEFAULT 0,
       local_file TEXT NOT NULL DEFAULT '',
       bytes INTEGER NOT NULL DEFAULT 0,
       downloaded_at INTEGER NOT NULL DEFAULT 0,
       favorited INTEGER NOT NULL DEFAULT 0,
       favorited_at INTEGER NOT NULL DEFAULT 0,
       progress_sec INTEGER NOT NULL DEFAULT 0,
       is_finished INTEGER NOT NULL DEFAULT 0,
       is_played INTEGER NOT NULL DEFAULT 0,
       last_played_at INTEGER NOT NULL DEFAULT 0,
       pick_comment TEXT NOT NULL DEFAULT '',
       updated_at INTEGER NOT NULL DEFAULT 0
     )"
    "CREATE INDEX IF NOT EXISTS idx_episodes_pid_pub
       ON episodes (pid, pub_ms DESC, pub_date DESC)"
    "CREATE INDEX IF NOT EXISTS idx_episodes_pub
       ON episodes (pub_ms DESC, pub_date DESC)"
    "CREATE INDEX IF NOT EXISTS idx_episodes_fav
       ON episodes (favorited, favorited_at DESC)"
    "CREATE INDEX IF NOT EXISTS idx_episodes_hist
       ON episodes (last_played_at DESC)"
    "CREATE INDEX IF NOT EXISTS idx_episodes_dl
       ON episodes (downloaded_at DESC)"
    "CREATE TABLE IF NOT EXISTS transcripts (
       eid TEXT PRIMARY KEY,
       source TEXT NOT NULL DEFAULT '',
       segments_json TEXT NOT NULL DEFAULT '[]',
       updated_at INTEGER NOT NULL DEFAULT 0
     )"
    "CREATE TABLE IF NOT EXISTS bookmarks (
       id TEXT PRIMARY KEY,
       eid TEXT NOT NULL,
       pid TEXT NOT NULL DEFAULT '',
       sec INTEGER NOT NULL DEFAULT 0,
       label TEXT NOT NULL DEFAULT '',
       score INTEGER NOT NULL DEFAULT 25,
       created_at INTEGER NOT NULL DEFAULT 0
     )"
    "CREATE INDEX IF NOT EXISTS idx_bookmarks_eid
       ON bookmarks (eid, sec ASC)"
    "CREATE INDEX IF NOT EXISTS idx_bookmarks_created
       ON bookmarks (created_at DESC)"
    "CREATE TABLE IF NOT EXISTS listening_daily (
       day TEXT NOT NULL,
       pid TEXT NOT NULL,
       seconds INTEGER NOT NULL DEFAULT 0,
       PRIMARY KEY (day, pid)
     ) WITHOUT ROWID"
    "CREATE TABLE IF NOT EXISTS directory_cache (
       cache_key TEXT PRIMARY KEY,
       payload_json TEXT NOT NULL,
       updated_at INTEGER NOT NULL DEFAULT 0
     )")
  "Version 1 DDL statements for `podcast.sqlite'.")

(defconst egaf-podcast-db--migrations
  (list (list 1 egaf-podcast-db--schema-v1))
  "Ordered schema migrations for `egaf-podcast-db'.")

(defun egaf-podcast-db--state-dir ()
  "Return expanded state directory for `egaf-podcast'."
  (expand-file-name
   (or (and (boundp 'egaf-podcast-state-dir)
            (stringp egaf-podcast-state-dir)
            (not (string-empty-p egaf-podcast-state-dir))
            egaf-podcast-state-dir)
       (locate-user-emacs-file "egaf-podcast"))))

(defun egaf-podcast-db-path (&optional state-dir)
  "Return absolute path to `podcast.sqlite' inside STATE-DIR."
  (expand-file-name "podcast.sqlite"
                    (or state-dir (egaf-podcast-db--state-dir))))

(defun egaf-podcast-db--now-ms ()
  "Return current Unix epoch milliseconds."
  (floor (* 1000.0 (float-time))))

(defun egaf-podcast-db--read-json (path)
  "Safely parse UTF-8 JSON file PATH into plists/lists, or nil."
  (when (and (stringp path) (file-readable-p path))
    (condition-case nil
        (let ((coding-system-for-read 'utf-8))
          (with-temp-buffer
            (insert-file-contents path)
            (json-parse-buffer :object-type 'plist
                               :array-type 'list
                               :null-object nil
                               :false-object nil)))
      (error nil))))

(defun egaf-podcast-db--read-json-ht (path)
  "Safely parse UTF-8 JSON file PATH with hash-table objects for map iteration."
  (when (and (stringp path) (file-readable-p path))
    (condition-case nil
        (let ((coding-system-for-read 'utf-8))
          (with-temp-buffer
            (insert-file-contents path)
            (json-parse-buffer :object-type 'hash-table
                               :array-type 'list
                               :null-object nil
                               :false-object nil)))
      (error nil))))

(defun egaf-podcast-db--str (v)
  "Coerce scalar V to string (or empty string when nil)."
  (cond ((null v) "")
        ((stringp v) v)
        (t (format "%s" v))))

(defun egaf-podcast-db--int (v &optional default)
  "Coerce V to integer (or DEFAULT, 0)."
  (cond ((integerp v) v)
        ((numberp v) (round v))
        ((and (stringp v) (not (string-empty-p v))) (round (string-to-number v)))
        (t (or default 0))))

(defun egaf-podcast-db--float (v &optional default)
  "Coerce V to float (or DEFAULT, 0.0)."
  (cond ((numberp v) (float v))
        ((and (stringp v) (not (string-empty-p v))) (float (string-to-number v)))
        (t (float (or default 0.0)))))

(defun egaf-podcast-db--json-encode (val)
  "Encode VAL to compact UTF-8 JSON string."
  (json-serialize val :null-object :null :false-object :false))

(defun egaf-podcast-db--json-decode (str &optional fallback)
  "Decode JSON string STR into plist/list structure, or FALLBACK."
  (if (or (null str) (not (stringp str)) (string-empty-p str))
      fallback
    (condition-case nil
        (json-parse-string str
                           :object-type 'plist
                           :array-type 'list
                           :null-object nil
                           :false-object nil)
      (error fallback))))

;;;; Upsert Primitives (Preserving User Progress & Subscription Flags)

(defun egaf-podcast-db--upsert-podcast-raw (db pod &optional touch-sub)
  "Upsert podcast plist POD into `podcasts' on DB.
When TOUCH-SUB is non-nil, also updates `subscribed', `starred', and
`subscribed_at'."
  (let* ((pid (egaf-podcast-db--str (or (plist-get pod :pid) (plist-get pod :id))))
         (now (egaf-podcast-db--now-ms)))
    (when (not (string-empty-p pid))
      (let ((itunes-id (egaf-podcast-db--str
                        (or (plist-get pod :itunes-id) (plist-get pod :itunesId))))
            (feed-url (egaf-podcast-db--str
                       (or (plist-get pod :feed-url) (plist-get pod :feedUrl))))
            (title (egaf-podcast-db--str (plist-get pod :title)))
            (author (egaf-podcast-db--str (plist-get pod :author)))
            (brief (egaf-podcast-db--str (plist-get pod :brief)))
            (desc (egaf-podcast-db--str (plist-get pod :description)))
            (cover (egaf-podcast-db--str (plist-get pod :cover)))
            (cat (egaf-podcast-db--str (plist-get pod :category)))
            (color (egaf-podcast-db--str (plist-get pod :color)))
            (ep-cnt (egaf-podcast-db--int
                     (or (plist-get pod :episode-count) (plist-get pod :episodeCount))))
            (latest (egaf-podcast-db--str
                     (or (plist-get pod :latest-pub-date) (plist-get pod :latestPubDate))))
            (sub (if (plist-get pod :subscribed) 1 0))
            (star (if (plist-get pod :starred) 1 0))
            (sub-at (egaf-podcast-db--int
                     (or (plist-get pod :subscribed-at) (plist-get pod :subscribedAt)
                         (and (plist-get pod :subscribed) now))))
            (etag (egaf-podcast-db--str (plist-get pod :etag)))
            (lmod (egaf-podcast-db--str
                   (or (plist-get pod :last-modified) (plist-get pod :lastModified))))
            (fetched (egaf-podcast-db--int
                      (or (plist-get pod :fetched-at) (plist-get pod :fetchedAt)))))
        (egaf-db-exec
         db
         (if touch-sub
             "INSERT INTO podcasts
                (pid, itunes_id, feed_url, title, author, brief, description,
                 cover, category, color, episode_count, latest_pub_date,
                 subscribed, starred, subscribed_at, etag, last_modified,
                 fetched_at, updated_at)
              VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
              ON CONFLICT(pid) DO UPDATE SET
                itunes_id = CASE WHEN excluded.itunes_id != '' THEN excluded.itunes_id ELSE podcasts.itunes_id END,
                feed_url = CASE WHEN excluded.feed_url != '' THEN excluded.feed_url ELSE podcasts.feed_url END,
                title = CASE WHEN excluded.title != '' THEN excluded.title ELSE podcasts.title END,
                author = CASE WHEN excluded.author != '' THEN excluded.author ELSE podcasts.author END,
                brief = CASE WHEN excluded.brief != '' THEN excluded.brief ELSE podcasts.brief END,
                description = CASE WHEN excluded.description != '' THEN excluded.description ELSE podcasts.description END,
                cover = CASE WHEN excluded.cover != '' THEN excluded.cover ELSE podcasts.cover END,
                category = CASE WHEN excluded.category != '' THEN excluded.category ELSE podcasts.category END,
                color = CASE WHEN excluded.color != '' THEN excluded.color ELSE podcasts.color END,
                episode_count = MAX(podcasts.episode_count, excluded.episode_count),
                latest_pub_date = CASE WHEN excluded.latest_pub_date > podcasts.latest_pub_date THEN excluded.latest_pub_date ELSE podcasts.latest_pub_date END,
                subscribed = excluded.subscribed,
                starred = excluded.starred,
                subscribed_at = CASE WHEN excluded.subscribed = 1 AND podcasts.subscribed_at = 0 THEN excluded.subscribed_at WHEN excluded.subscribed = 0 THEN 0 ELSE podcasts.subscribed_at END,
                etag = CASE WHEN excluded.etag != '' THEN excluded.etag ELSE podcasts.etag END,
                last_modified = CASE WHEN excluded.last_modified != '' THEN excluded.last_modified ELSE podcasts.last_modified END,
                fetched_at = MAX(podcasts.fetched_at, excluded.fetched_at),
                updated_at = excluded.updated_at"
           "INSERT INTO podcasts
              (pid, itunes_id, feed_url, title, author, brief, description,
               cover, category, color, episode_count, latest_pub_date,
               subscribed, starred, subscribed_at, etag, last_modified,
               fetched_at, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(pid) DO UPDATE SET
              itunes_id = CASE WHEN excluded.itunes_id != '' THEN excluded.itunes_id ELSE podcasts.itunes_id END,
              feed_url = CASE WHEN excluded.feed_url != '' THEN excluded.feed_url ELSE podcasts.feed_url END,
              title = CASE WHEN excluded.title != '' THEN excluded.title ELSE podcasts.title END,
              author = CASE WHEN excluded.author != '' THEN excluded.author ELSE podcasts.author END,
              brief = CASE WHEN excluded.brief != '' THEN excluded.brief ELSE podcasts.brief END,
              description = CASE WHEN excluded.description != '' THEN excluded.description ELSE podcasts.description END,
              cover = CASE WHEN excluded.cover != '' THEN excluded.cover ELSE podcasts.cover END,
              category = CASE WHEN excluded.category != '' THEN excluded.category ELSE podcasts.category END,
              color = CASE WHEN excluded.color != '' THEN excluded.color ELSE podcasts.color END,
              episode_count = MAX(podcasts.episode_count, excluded.episode_count),
              latest_pub_date = CASE WHEN excluded.latest_pub_date > podcasts.latest_pub_date THEN excluded.latest_pub_date ELSE podcasts.latest_pub_date END,
              etag = CASE WHEN excluded.etag != '' THEN excluded.etag ELSE podcasts.etag END,
              last_modified = CASE WHEN excluded.last_modified != '' THEN excluded.last_modified ELSE podcasts.last_modified END,
              fetched_at = MAX(podcasts.fetched_at, excluded.fetched_at),
              updated_at = excluded.updated_at")
         (list pid itunes-id feed-url title author brief desc
               cover cat color ep-cnt latest sub star sub-at
               etag lmod fetched now))))))

(defun egaf-podcast-db--upsert-episode-raw (db ep)
  "Upsert episode plist EP into `episodes' on DB without clobbering user flags."
  (let* ((eid (egaf-podcast-db--str (or (plist-get ep :eid) (plist-get ep :id))))
         (now (egaf-podcast-db--now-ms)))
    (when (not (string-empty-p eid))
      (let* ((pid (egaf-podcast-db--str (plist-get ep :pid)))
             (furl (egaf-podcast-db--str
                    (or (plist-get ep :feed-url) (plist-get ep :feedUrl))))
             (title (egaf-podcast-db--str (plist-get ep :title)))
             (ptitle (egaf-podcast-db--str
                      (or (plist-get ep :podcast-title) (plist-get ep :podcastTitle))))
             (pcolor (egaf-podcast-db--str
                      (or (plist-get ep :podcast-color) (plist-get ep :podcastColor))))
             (cat (egaf-podcast-db--str (plist-get ep :category)))
             (author (egaf-podcast-db--str (plist-get ep :author)))
             (dur (egaf-podcast-db--int (plist-get ep :duration)))
             (pub (egaf-podcast-db--str
                   (or (plist-get ep :pub-date) (plist-get ep :pubDate))))
             (pub-ms (egaf-podcast-db--int
                      (or (plist-get ep :pub-ms) (plist-get ep :pubMs)
                          (and (not (string-empty-p pub))
                               (ignore-errors
                                 (floor (* 1000.0 (float-time (date-to-time (concat pub "T00:00:00Z"))))))))))
             (cover (egaf-podcast-db--str (plist-get ep :cover)))
             (aurl (egaf-podcast-db--str
                    (or (plist-get ep :audio-url) (plist-get ep :audioUrl))))
             (surl (egaf-podcast-db--str
                    (or (plist-get ep :share-url) (plist-get ep :shareUrl))))
             (sum (egaf-podcast-db--str (plist-get ep :summary)))
             (notes (egaf-podcast-db--str (plist-get ep :shownotes)))
             (chs (plist-get ep :chapters))
             (chs-json (if (and (consp chs) (listp chs))
                           (egaf-podcast-db--json-encode (vconcat chs))
                         "[]"))
             (tx-url (egaf-podcast-db--str
                      (or (plist-get ep :transcript-url) (plist-get ep :transcriptUrl))))
             (tx-type (egaf-podcast-db--str
                       (or (plist-get ep :transcript-type) (plist-get ep :transcriptType))))
             (has-tx (if (or (plist-get ep :has-transcript)
                             (plist-get ep :hasTranscript)
                             (not (string-empty-p tx-url)))
                         1 0))
             (lfile (egaf-podcast-db--str
                     (or (plist-get ep :local-file) (plist-get ep :localFile))))
             (bytes (egaf-podcast-db--int (plist-get ep :bytes)))
             (dl-at (egaf-podcast-db--int
                     (or (plist-get ep :downloaded-at) (plist-get ep :downloadedAt))))
             (fav (if (plist-get ep :favorited) 1 0))
             (fav-at (egaf-podcast-db--int
                      (or (plist-get ep :favorited-at)
                          (and (plist-get ep :favorited) now))))
             (prog (egaf-podcast-db--int
                    (or (plist-get ep :progress-sec) (plist-get ep :progressSec))))
             (fin (if (or (plist-get ep :is-finished) (plist-get ep :isFinished)) 1 0))
             (played (if (or (> prog 5) (= fin 1)
                             (plist-get ep :is-played) (plist-get ep :isPlayed))
                         1 0))
             (played-at (egaf-podcast-db--int
                         (or (plist-get ep :last-played-at) (plist-get ep :lastPlayedAt))))
             (pick (egaf-podcast-db--str
                    (or (plist-get ep :pick-comment) (plist-get ep :pickComment)))))
        (egaf-db-exec
         db
         "INSERT INTO episodes
            (eid, pid, feed_url, title, podcast_title, podcast_color, category,
             author, duration, pub_date, pub_ms, cover, audio_url, share_url,
             summary, shownotes, chapters_json, transcript_url, transcript_type,
             has_transcript, local_file, bytes, downloaded_at, favorited,
             favorited_at, progress_sec, is_finished, is_played, last_played_at,
             pick_comment, updated_at)
          VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
          ON CONFLICT(eid) DO UPDATE SET
            pid = CASE WHEN excluded.pid != '' THEN excluded.pid ELSE episodes.pid END,
            feed_url = CASE WHEN excluded.feed_url != '' THEN excluded.feed_url ELSE episodes.feed_url END,
            title = CASE WHEN excluded.title != '' THEN excluded.title ELSE episodes.title END,
            podcast_title = CASE WHEN excluded.podcast_title != '' THEN excluded.podcast_title ELSE episodes.podcast_title END,
            podcast_color = CASE WHEN excluded.podcast_color != '' THEN excluded.podcast_color ELSE episodes.podcast_color END,
            category = CASE WHEN excluded.category != '' THEN excluded.category ELSE episodes.category END,
            author = CASE WHEN excluded.author != '' THEN excluded.author ELSE episodes.author END,
            duration = CASE WHEN excluded.duration > 0 THEN excluded.duration ELSE episodes.duration END,
            pub_date = CASE WHEN excluded.pub_date != '' THEN excluded.pub_date ELSE episodes.pub_date END,
            pub_ms = CASE WHEN excluded.pub_ms > 0 THEN excluded.pub_ms ELSE episodes.pub_ms END,
            cover = CASE WHEN excluded.cover != '' THEN excluded.cover ELSE episodes.cover END,
            audio_url = CASE WHEN excluded.audio_url != '' THEN excluded.audio_url ELSE episodes.audio_url END,
            share_url = CASE WHEN excluded.share_url != '' THEN excluded.share_url ELSE episodes.share_url END,
            summary = CASE WHEN excluded.summary != '' THEN excluded.summary ELSE episodes.summary END,
            shownotes = CASE WHEN length(excluded.shownotes) >= length(episodes.shownotes) AND excluded.shownotes != '' THEN excluded.shownotes ELSE episodes.shownotes END,
            chapters_json = CASE WHEN excluded.chapters_json != '[]' AND excluded.chapters_json != '' THEN excluded.chapters_json ELSE episodes.chapters_json END,
            transcript_url = CASE WHEN excluded.transcript_url != '' THEN excluded.transcript_url ELSE episodes.transcript_url END,
            transcript_type = CASE WHEN excluded.transcript_type != '' THEN excluded.transcript_type ELSE episodes.transcript_type END,
            has_transcript = MAX(episodes.has_transcript, excluded.has_transcript),
            local_file = CASE WHEN excluded.local_file != '' THEN excluded.local_file ELSE episodes.local_file END,
            bytes = CASE WHEN excluded.bytes > 0 THEN excluded.bytes ELSE episodes.bytes END,
            downloaded_at = MAX(episodes.downloaded_at, excluded.downloaded_at),
            favorited = MAX(episodes.favorited, excluded.favorited),
            favorited_at = MAX(episodes.favorited_at, excluded.favorited_at),
            progress_sec = MAX(episodes.progress_sec, excluded.progress_sec),
            is_finished = MAX(episodes.is_finished, excluded.is_finished),
            is_played = MAX(episodes.is_played, excluded.is_played),
            last_played_at = MAX(episodes.last_played_at, excluded.last_played_at),
            pick_comment = CASE WHEN excluded.pick_comment != '' THEN excluded.pick_comment ELSE episodes.pick_comment END,
            updated_at = excluded.updated_at"
         (list eid pid furl title ptitle pcolor cat author dur pub pub-ms
               cover aurl surl sum notes chs-json tx-url tx-type has-tx
               lfile bytes dl-at fav fav-at prog fin played played-at pick now))))))

;;;; One-Time Idempotent Legacy JSON -> SQLite Migration

(defun egaf-podcast-db--migrate-legacy-files (db state-dir)
  "Import legacy JSON files in STATE-DIR into `podcast.sqlite' DB once."
  (when (and (egaf-db-live-p db)
             (not (egaf-db-get-meta db "legacy_migrated_v2")))
    (let ((lib-ht (egaf-podcast-db--read-json-ht
                   (expand-file-name "library.json" state-dir)))
          (lib-pl (egaf-podcast-db--read-json
                   (expand-file-name "library.json" state-dir)))
          (q-pl (egaf-podcast-db--read-json
                 (expand-file-name "queue.json" state-dir)))
          (q-ht (egaf-podcast-db--read-json-ht
                 (expand-file-name "queue.json" state-dir)))
          (dl-ht (egaf-podcast-db--read-json-ht
                  (expand-file-name "downloads.json" state-dir)))
          (feeds-dir (expand-file-name "feeds" state-dir))
          (tx-dir (expand-file-name "transcripts" state-dir))
          (now (egaf-podcast-db--now-ms)))
      (egaf-db-with-transaction db
        ;; 1. Cached RSS feeds (`feeds/*.json') first so full episodes exist.
        (when (file-directory-p feeds-dir)
          (dolist (f (directory-files feeds-dir t "\\.json\\'"))
            (when-let* ((fc (egaf-podcast-db--read-json f))
                        (fpod (plist-get fc :podcast)))
              (let ((fpid (egaf-podcast-db--str (plist-get fpod :pid))))
                (egaf-podcast-db--upsert-podcast-raw
                 db (append (list :fetched-at (or (plist-get fc :fetchedAt) 0)
                                  :etag (or (plist-get fc :etag) "")
                                  :last-modified (or (plist-get fc :lastModified) ""))
                            fpod)
                 nil)
                (dolist (fep (plist-get fc :episodes))
                  (egaf-podcast-db--upsert-episode-raw
                   db (if (plist-get fep :pid) fep (plist-put (copy-sequence fep) :pid fpid))))))))

        ;; 2. `library.json': podcastsMeta, subscriptions, episodesMeta, favorites, history, progress, bookmarks, listeningLog
        (when (hash-table-p lib-ht)
          (when-let* ((pmeta (gethash "podcastsMeta" lib-ht)))
            (when (hash-table-p pmeta)
              (maphash (lambda (pid raw-p)
                         (when (hash-table-p raw-p)
                           (egaf-podcast-db--upsert-podcast-raw
                            db (list :pid pid
                                     :itunes-id (gethash "itunesId" raw-p "")
                                     :feed-url (gethash "feedUrl" raw-p "")
                                     :title (gethash "title" raw-p "")
                                     :author (gethash "author" raw-p "")
                                     :brief (gethash "brief" raw-p "")
                                     :description (gethash "description" raw-p "")
                                     :cover (gethash "cover" raw-p "")
                                     :category (gethash "category" raw-p "")
                                     :color (gethash "color" raw-p "")
                                     :episode-count (gethash "episodeCount" raw-p 0)
                                     :latest-pub-date (gethash "latestPubDate" raw-p ""))
                            nil)))
                       pmeta)))
          (when-let* ((emeta (gethash "episodesMeta" lib-ht)))
            (when (hash-table-p emeta)
              (maphash (lambda (eid raw-e)
                         (when (hash-table-p raw-e)
                           (egaf-podcast-db--upsert-episode-raw
                            db (list :eid eid
                                     :pid (gethash "pid" raw-e "")
                                     :feed-url (gethash "feedUrl" raw-e "")
                                     :title (gethash "title" raw-e "")
                                     :podcast-title (gethash "podcastTitle" raw-e "")
                                     :podcast-color (gethash "podcastColor" raw-e "")
                                     :duration (gethash "duration" raw-e 0)
                                     :pub-date (gethash "pubDate" raw-e "")
                                     :cover (gethash "cover" raw-e "")
                                     :audio-url (gethash "audioUrl" raw-e "")
                                     :transcript-url (gethash "transcriptUrl" raw-e "")
                                     :transcript-type (gethash "transcriptType" raw-e "")
                                     :summary (gethash "summary" raw-e "")
                                     :shownotes (gethash "shownotes" raw-e "")))))
                       emeta))))

        (when lib-pl
          (let ((idx 0))
            (dolist (sub (plist-get lib-pl :subscriptions))
              (egaf-podcast-db--upsert-podcast-raw
               db (append (list :subscribed t
                                :starred (not (null (plist-get sub :starred)))
                                :subscribed-at (or (plist-get sub :subscribedAt)
                                                   (- now (* idx 1000))))
                          sub)
               t)
              (setq idx (1+ idx))))
          (let ((fidx 0))
            (dolist (fav (plist-get lib-pl :favorites))
              (egaf-podcast-db--upsert-episode-raw
               db (append (list :favorited t :favorited-at (- now (* fidx 1000)))
                          fav))
              (setq fidx (1+ fidx))))
          (let ((hidx 0))
            (dolist (hep (plist-get lib-pl :history))
              (egaf-podcast-db--upsert-episode-raw
               db (append (list :is-played t :last-played-at (- now (* hidx 1000)))
                          hep))
              (setq hidx (1+ hidx)))))

        (when (hash-table-p lib-ht)
          (when-let* ((prog-ht (gethash "progress" lib-ht)))
            (when (hash-table-p prog-ht)
              (maphash
               (lambda (eid rec)
                 (when (and (stringp eid) (hash-table-p rec))
                   (let ((pos (egaf-podcast-db--int
                               (or (gethash "pos" rec)
                                   (gethash "sec" rec)
                                   0)))
                         (fin (if (gethash "finished" rec) 1 0))
                         (uat (egaf-podcast-db--int (gethash "updatedAt" rec now))))
                     (egaf-db-exec
                      db
                      "UPDATE episodes SET
                         progress_sec = MAX(progress_sec, ?),
                         is_finished = MAX(is_finished, ?),
                         is_played = 1,
                         last_played_at = MAX(last_played_at, ?)
                       WHERE eid = ?"
                      (list pos fin uat eid)))))
               prog-ht)))
          (when-let* ((bm-ht (gethash "bookmarks" lib-ht)))
            (when (hash-table-p bm-ht)
              (maphash
               (lambda (eid arr)
                 (when (and (stringp eid) (listp arr))
                   (dolist (bm arr)
                     (when (hash-table-p bm)
                       (let* ((sec (egaf-podcast-db--int (gethash "sec" bm 0)))
                              (lbl (egaf-podcast-db--str (gethash "label" bm "")))
                              (sc (egaf-podcast-db--int (gethash "score" bm 25)))
                              (cat (egaf-podcast-db--int (gethash "createdAt" bm now)))
                              (id (format "%s@%d" eid sec)))
                         (egaf-db-exec
                          db
                          "INSERT OR REPLACE INTO bookmarks
                             (id, eid, pid, sec, label, score, created_at)
                           VALUES (?, ?, COALESCE((SELECT pid FROM episodes WHERE eid = ?), ''), ?, ?, ?, ?)"
                          (list id eid eid sec lbl sc cat)))))))
               bm-ht)))
          (when-let* ((log-ht (gethash "listeningLog" lib-ht)))
            (when (hash-table-p log-ht)
              (maphash
               (lambda (day per-pod)
                 (when (and (stringp day) (hash-table-p per-pod))
                   (maphash
                    (lambda (pid sec)
                      (let ((s (egaf-podcast-db--int sec)))
                        (when (> s 0)
                          (egaf-db-exec
                           db
                           "INSERT INTO listening_daily (day, pid, seconds)
                            VALUES (?, ?, ?)
                            ON CONFLICT(day, pid) DO UPDATE SET
                              seconds = MAX(listening_daily.seconds, excluded.seconds)"
                           (list day pid s)))))
                    per-pod)))
               log-ht))))

        ;; 3. `downloads.json'
        (when (hash-table-p dl-ht)
          (when-let* ((items (gethash "items" dl-ht)))
            (when (hash-table-p items)
              (maphash
               (lambda (eid rec)
                 (when (and (stringp eid) (hash-table-p rec))
                   (let ((f (egaf-podcast-db--str (gethash "file" rec ""))))
                     (when (and (not (string-empty-p f)) (file-exists-p f))
                       (egaf-podcast-db--upsert-episode-raw
                        db (list :eid eid
                                 :pid (gethash "pid" rec "")
                                 :title (gethash "title" rec "")
                                 :podcast-title (gethash "podcastTitle" rec "")
                                 :duration (gethash "duration" rec 0)
                                 :pub-date (gethash "pubDate" rec "")
                                 :cover (gethash "cover" rec "")
                                 :audio-url (gethash "audioUrl" rec "")
                                 :local-file f
                                 :bytes (or (file-attribute-size (file-attributes f))
                                            (gethash "bytes" rec 0))
                                 :downloaded-at (gethash "downloadedAt" rec now)))))))
               items))))

        ;; 4. `transcripts/*.json'
        (when (file-directory-p tx-dir)
          (dolist (tf (directory-files tx-dir t "\\.json\\'"))
            (when-let* ((td (egaf-podcast-db--read-json tf))
                        (teid (plist-get td :eid))
                        (segs (plist-get td :segments)))
              (when (and (stringp teid) (consp segs))
                (egaf-db-exec
                 db
                 "INSERT OR REPLACE INTO transcripts (eid, source, segments_json, updated_at)
                  VALUES (?, ?, ?, ?)"
                 (list teid
                       (egaf-podcast-db--str (or (plist-get td :source) "cache"))
                       (egaf-podcast-db--json-encode (vconcat segs))
                       (egaf-podcast-db--int (or (plist-get td :updatedAt) now))))
                (egaf-db-exec
                 db "UPDATE episodes SET has_transcript = 1 WHERE eid = ?"
                 (list teid))))))

        ;; 5. `queue.json' (queue episodes, seenPodcasts, podcastPrefs, searchHistory, country)
        (when q-pl
          (let ((q-eids nil))
            (dolist (qep (plist-get q-pl :episodes))
              (egaf-podcast-db--upsert-episode-raw db qep)
              (when-let* ((qeid (or (plist-get qep :eid) (plist-get qep :id))))
                (push (format "%s" qeid) q-eids)))
            (egaf-db-put-meta
             db "queue_state"
             (list :currentEid (or (plist-get q-pl :currentEid) "")
                   :directoryCountry (or (plist-get q-pl :directoryCountry) "CN")
                   :searchHistory (vconcat (or (plist-get q-pl :searchHistory) nil))
                   :eids (vconcat (nreverse q-eids))))))
        (when (hash-table-p q-ht)
          (when-let* ((seen-ht (gethash "seenPodcasts" q-ht)))
            (when (hash-table-p seen-ht)
              (maphash (lambda (pid stamp)
                         (when (and (stringp pid) (stringp stamp))
                           (egaf-db-exec
                            db "UPDATE podcasts SET seen_pub_date = ? WHERE pid = ?"
                            (list stamp pid))))
                       seen-ht)))
          (when-let* ((prefs-ht (gethash "podcastPrefs" q-ht)))
            (when (hash-table-p prefs-ht)
              (maphash (lambda (pid pr)
                         (when (and (stringp pid) (hash-table-p pr))
                           (egaf-db-exec
                            db
                            "UPDATE podcasts SET pref_speed = ?, pref_skip_intro = ?, pref_skip_outro = ? WHERE pid = ?"
                            (list (egaf-podcast-db--float (gethash "speed" pr 0))
                                  (egaf-podcast-db--int (gethash "skip-intro" pr 0))
                                  (egaf-podcast-db--int (gethash "skip-outro" pr 0))
                                  pid))))
                       prefs-ht))))

        ;; 6. `discovery-cache-cn.json' / `discovery-cache-us.json'
        (dolist (cc '("cn" "us"))
          (let ((df (expand-file-name (format "discovery-cache-%s.json" cc) state-dir)))
            (when (file-readable-p df)
              (when-let* ((raw-str (with-temp-buffer
                                     (let ((coding-system-for-read 'utf-8))
                                       (insert-file-contents df))
                                     (string-trim (buffer-string))))
                          ((not (string-empty-p raw-str)))
                          (parsed (egaf-podcast-db--json-decode raw-str)))
                (egaf-db-exec
                 db
                 "INSERT OR REPLACE INTO directory_cache (cache_key, payload_json, updated_at)
                  VALUES (?, ?, ?)"
                 (list (format "discover:%s" (upcase cc))
                       raw-str
                       (egaf-podcast-db--int (or (plist-get parsed :fetchedAt) now))))))))

        (egaf-db-put-meta db "legacy_migrated_v2" t)))))

(defun egaf-podcast-db-open (&optional state-dir)
  "Open pooled WAL `podcast.sqlite' handle in STATE-DIR and run migrations."
  (when (egaf-db-available-p)
    (let* ((dir (or state-dir (egaf-podcast-db--state-dir)))
           (db (egaf-db-open (egaf-podcast-db-path dir)
                             :migrations egaf-podcast-db--migrations
                             :busy-timeout 3000)))
      (when db
        (egaf-podcast-db--migrate-legacy-files db dir))
      db)))

;;;; Fast C Row Decoders

(defconst egaf-podcast-db--episode-list-cols
  "e.eid, e.pid, e.feed_url, e.title, e.podcast_title, e.podcast_color,
   e.category, e.author, e.duration, e.pub_date, e.cover, e.audio_url,
   e.share_url, e.summary, e.transcript_url, e.transcript_type,
   e.has_transcript, e.local_file, e.bytes, e.favorited, e.progress_sec,
   e.is_finished, e.is_played, e.pick_comment"
  "Lightweight SELECT columns for episode lists (omits bulky HTML `shownotes').")

(defun egaf-podcast-db--row-to-episode (row &optional idx include-shownotes)
  "Convert SQLite SELECT ROW into canonical Elisp episode plist."
  (when row
    (let* ((eid (or (nth 0 row) ""))
           (dur (max 0 (or (nth 8 row) 0)))
           (tx-url (or (nth 14 row) ""))
           (has-tx (or (not (zerop (or (nth 16 row) 0)))
                       (not (string-empty-p tx-url))))
           (prog (max 0 (or (nth 20 row) 0)))
           (fin (not (zerop (or (nth 21 row) 0))))
           (played (or fin (> prog 5) (not (zerop (or (nth 22 row) 0)))))
           (base (list :eid eid
                       :id eid
                       :idx (or idx 0)
                       :pid (or (nth 1 row) "")
                       :feed-url (or (nth 2 row) "")
                       :title (let ((s (or (nth 3 row) "")))
                                (if (string-empty-p s) "未命名单集" s))
                       :podcast-title (or (nth 4 row) "")
                       :podcast-color (or (nth 5 row) "")
                       :category (or (nth 6 row) "")
                       :author (or (nth 7 row) "")
                       :duration dur
                       :duration-str (egaf-podcast-api-format-sec dur)
                       :pub-date (or (nth 9 row) "")
                       :cover (or (nth 10 row) "")
                       :audio-url (or (nth 11 row) "")
                       :share-url (or (nth 12 row) "")
                       :summary (or (nth 13 row) "")
                       :shownotes (if include-shownotes (or (nth 24 row) "") "")
                       :chapters (when include-shownotes
                                   (egaf-podcast-api--norm-chapters
                                    (egaf-podcast-db--json-decode (nth 25 row))))
                       :transcript-url tx-url
                       :transcript-type (or (nth 15 row) "")
                       :has-transcript has-tx
                       :local-file (or (nth 17 row) "")
                       :bytes (or (nth 18 row) 0)
                       :favorited (not (zerop (or (nth 19 row) 0)))
                       :progress-sec prog
                       :is-finished fin
                       :is-played played
                       :pick-comment (or (nth 23 row) ""))))
      base)))

(defconst egaf-podcast-db--podcast-cols
  "p.pid, p.itunes_id, p.feed_url, p.title, p.author, p.brief, p.description,
   p.cover, p.category, p.color, p.episode_count, p.latest_pub_date,
   p.subscribed, p.starred, p.seen_pub_date, p.pref_speed, p.pref_skip_intro,
   p.pref_skip_outro, p.fetched_at"
  "SELECT column projection for `podcasts' rows.")

(defun egaf-podcast-db--row-to-podcast (row &optional played-sec)
  "Convert SQLite SELECT ROW into canonical Elisp podcast plist."
  (when row
    (let* ((pid (or (nth 0 row) ""))
           (latest (or (nth 11 row) ""))
           (seen (or (nth 14 row) ""))
           (sub (not (zerop (or (nth 12 row) 0))))
           (unread (and sub
                        (not (string-empty-p latest))
                        (or (string-empty-p seen) (string> latest seen)))))
      (list :pid pid
            :id pid
            :itunes-id (or (nth 1 row) "")
            :feed-url (or (nth 2 row) "")
            :title (let ((s (or (nth 3 row) "")))
                     (if (string-empty-p s) "未命名播客" s))
            :author (or (nth 4 row) "")
            :brief (or (nth 5 row) "")
            :description (let ((d (or (nth 6 row) "")))
                           (if (string-empty-p d) (or (nth 5 row) "") d))
            :cover (or (nth 7 row) "")
            :category (or (nth 8 row) "")
            :color (or (nth 9 row) "")
            :episode-count (or (nth 10 row) 0)
            :latest-pub-date latest
            :subscribed sub
            :starred (not (zerop (or (nth 13 row) 0)))
            :has-unread unread
            :played-seconds (and (numberp played-sec) (> played-sec 0) (round played-sec))
            :fetched-at (or (nth 18 row) 0)))))

;;;; Sub-Millisecond Zero-IPC C Read Queries

(defun egaf-podcast-db-subscriptions (&optional sort-mode state-dir)
  "Read subscribed podcasts from `podcast.sqlite' sorted by SORT-MODE (`< 0.3 ms')."
  (when-let* ((db (egaf-podcast-db-open state-dir)))
    (let* ((order-sql
            (pcase sort-mode
              ('subscribed "p.subscribed_at DESC, p.latest_pub_date DESC")
              ('starred    "p.starred DESC, p.latest_pub_date DESC, p.subscribed_at DESC")
              (_           "p.latest_pub_date DESC, p.subscribed_at DESC")))
           (rows (egaf-db-query
                  db (format "SELECT %s FROM podcasts p WHERE p.subscribed = 1 ORDER BY %s"
                             egaf-podcast-db--podcast-cols order-sql))))
      (mapcar #'egaf-podcast-db--row-to-podcast rows))))

(defun egaf-podcast-db-inbox (&optional limit state-dir)
  "Read chronological inbox episodes across subscribed podcasts (`< 0.5 ms')."
  (when-let* ((db (egaf-podcast-db-open state-dir)))
    (let ((rows (egaf-db-query
                 db
                 (format "SELECT %s
                          FROM episodes e
                          JOIN podcasts p ON e.pid = p.pid
                          WHERE p.subscribed = 1
                          ORDER BY e.pub_ms DESC, e.pub_date DESC
                          LIMIT ?"
                         egaf-podcast-db--episode-list-cols)
                 (list (or limit 120)))))
      (cl-loop for r in rows for i from 0
               collect (egaf-podcast-db--row-to-episode r i)))))

(defun egaf-podcast-db-favorites (&optional limit state-dir)
  "Read favorited episodes from `podcast.sqlite'."
  (when-let* ((db (egaf-podcast-db-open state-dir)))
    (let ((rows (egaf-db-query
                 db
                 (format "SELECT %s FROM episodes e
                          WHERE e.favorited = 1
                          ORDER BY e.favorited_at DESC, e.updated_at DESC
                          LIMIT ?"
                         egaf-podcast-db--episode-list-cols)
                 (list (or limit 200)))))
      (cl-loop for r in rows for i from 0
               collect (egaf-podcast-db--row-to-episode r i)))))

(defun egaf-podcast-db-history (&optional limit state-dir)
  "Read playback history episodes from `podcast.sqlite'."
  (when-let* ((db (egaf-podcast-db-open state-dir)))
    (let ((rows (egaf-db-query
                 db
                 (format "SELECT %s FROM episodes e
                          WHERE e.is_played = 1 OR e.last_played_at > 0 OR e.progress_sec > 5
                          ORDER BY e.last_played_at DESC, e.updated_at DESC
                          LIMIT ?"
                         egaf-podcast-db--episode-list-cols)
                 (list (or limit 200)))))
      (cl-loop for r in rows for i from 0
               collect (egaf-podcast-db--row-to-episode r i)))))

(defun egaf-podcast-db-downloads (&optional state-dir)
  "Read verified local offline downloaded episodes from `podcast.sqlite'."
  (when-let* ((db (egaf-podcast-db-open state-dir)))
    (let ((rows (egaf-db-query
                 db
                 (format "SELECT %s FROM episodes e
                          WHERE e.local_file != ''
                          ORDER BY e.downloaded_at DESC, e.updated_at DESC"
                         egaf-podcast-db--episode-list-cols)))
          (out nil)
          (idx 0))
      (dolist (r rows)
        (let ((ep (egaf-podcast-db--row-to-episode r idx)))
          (if (file-exists-p (plist-get ep :local-file))
              (progn
                (push ep out)
                (setq idx (1+ idx)))
            (egaf-db-exec db "UPDATE episodes SET local_file = '', downloaded_at = 0 WHERE eid = ?"
                          (list (plist-get ep :eid))))))
      (nreverse out))))

(defun egaf-podcast-db-all-bookmarks (&optional state-dir)
  "Read all cross-episode timestamp bookmarks joined with episode metadata."
  (when-let* ((db (egaf-podcast-db-open state-dir)))
    (let ((rows (egaf-db-query
                 db
                 (format "SELECT b.id, b.eid, b.sec, b.label, b.created_at, %s
                          FROM bookmarks b
                          LEFT JOIN episodes e ON e.eid = b.eid
                          ORDER BY b.created_at DESC, b.sec ASC"
                         egaf-podcast-db--episode-list-cols))))
      (cl-loop for r in rows
               for id = (nth 0 r)
               for eid = (nth 1 r)
               for sec = (or (nth 2 r) 0)
               for lbl = (or (nth 3 r) "")
               for cat = (or (nth 4 r) 0)
               for ep-row = (nthcdr 5 r)
               for ep = (if (car ep-row)
                            (egaf-podcast-db--row-to-episode ep-row 0)
                          (list :eid eid :id eid :title eid :podcast-title ""))
               collect (list :id id
                             :eid eid
                             :sec sec
                             :time (egaf-podcast-api-format-sec sec)
                             :label lbl
                             :created-at cat
                             :episode ep)))))

(defun egaf-podcast-db-episode-bookmarks (eid &optional state-dir)
  "Read ordered timestamp bookmarks for single episode EID."
  (when-let* ((db (and eid (egaf-podcast-db-open state-dir))))
    (let ((rows (egaf-db-query
                 db
                 "SELECT sec, score, label FROM bookmarks WHERE eid = ? ORDER BY sec ASC"
                 (list (format "%s" eid)))))
      (mapcar (lambda (r)
                (list :sec (or (nth 0 r) 0)
                      :score (or (nth 1 r) 25)
                      :label (or (nth 2 r) "")))
              rows))))

(defun egaf-podcast-db-episode-full (eid &optional state-dir)
  "Read single episode EID including full HTML `shownotes' and `chapters'."
  (when-let* ((db (and eid (egaf-podcast-db-open state-dir))))
    (let ((row (car (egaf-db-query
                     db
                     (format "SELECT %s, e.shownotes, e.chapters_json
                              FROM episodes e WHERE e.eid = ?"
                             egaf-podcast-db--episode-list-cols)
                     (list (format "%s" eid))))))
      (and row (egaf-podcast-db--row-to-episode row 0 t)))))

(defun egaf-podcast-db-transcript (eid &optional state-dir)
  "Read cached `((SEC . TEXT) ...)' transcript lines for EID, or nil."
  (when-let* ((db (and eid (egaf-podcast-db-open state-dir)))
              (row (car (egaf-db-query
                         db "SELECT segments_json FROM transcripts WHERE eid = ?"
                         (list (format "%s" eid)))))
              (segs (egaf-podcast-db--json-decode (car row))))
    (cl-loop for s in segs
             for sec = (cond ((listp s) (or (plist-get s :sec) (car-safe s)))
                             (t nil))
             for txt = (cond ((listp s) (or (plist-get s :text) (cadr s)))
                             (t nil))
             when (and (numberp sec) (stringp txt) (not (string-empty-p txt)))
             collect (cons (float sec) txt))))

(defun egaf-podcast-db-podcast-detail (pid &optional order state-dir)
  "Read cached podcast detail (`:podcast :episodes :related :fetched-at')."
  (when-let* ((db (and pid (egaf-podcast-db-open state-dir))))
    (let* ((pod-row (car (egaf-db-query
                          db
                          (format "SELECT %s FROM podcasts p WHERE p.pid = ?"
                                  egaf-podcast-db--podcast-cols)
                          (list (format "%s" pid)))))
           (pod (and pod-row (egaf-podcast-db--row-to-podcast pod-row)))
           (dir (if (equal order "asc") "ASC" "DESC"))
           (ep-rows (egaf-db-query
                     db
                     (format "SELECT %s FROM episodes e
                              WHERE e.pid = ?
                              ORDER BY e.pub_ms %s, e.pub_date %s"
                             egaf-podcast-db--episode-list-cols dir dir)
                     (list (format "%s" pid))))
           (eps (cl-loop for r in ep-rows for i from 0
                         collect (egaf-podcast-db--row-to-episode r i)))
           (cat (or (and pod (plist-get pod :category)) ""))
           (rel-rows (egaf-db-query
                      db
                      (format "SELECT %s FROM podcasts p
                               WHERE p.pid != ?
                               ORDER BY (CASE WHEN ? != '' AND p.category = ? THEN 0 ELSE 1 END),
                                        p.subscribed DESC, p.episode_count DESC
                               LIMIT 3"
                              egaf-podcast-db--podcast-cols)
                      (list (format "%s" pid) cat cat)))
           (related (mapcar #'egaf-podcast-db--row-to-podcast rel-rows)))
      (when (or pod eps)
        (list :podcast pod
              :episodes eps
              :related related
              :order (or order "desc")
              :fetched-at (or (and pod (plist-get pod :fetched-at)) 0))))))

(defun egaf-podcast-db-search-in-podcast (pid query &optional state-dir)
  "Search episodes (including `shownotes') inside PID via SQLite `LIKE'."
  (when-let* ((db (and pid query (egaf-podcast-db-open state-dir))))
    (let* ((pat (concat "%" (string-trim query) "%"))
           (rows (egaf-db-query
                  db
                  (format "SELECT %s FROM episodes e
                           WHERE e.pid = ?
                             AND (e.title LIKE ? OR e.summary LIKE ? OR e.shownotes LIKE ?)
                           ORDER BY e.pub_ms DESC, e.pub_date DESC"
                          egaf-podcast-db--episode-list-cols)
                  (list (format "%s" pid) pat pat pat))))
      (cl-loop for r in rows for i from 0
               collect (egaf-podcast-db--row-to-episode r i)))))

(defun egaf-podcast-db-listening-stats (&optional state-dir)
  "Compute `:stats' and `:mileage' (`total', `30d', `7d') via SQLite."
  (when-let* ((db (egaf-podcast-db-open state-dir)))
    (let* ((now (float-time))
           (d30 (format-time-string "%Y-%m-%d" (seconds-to-time (- now (* 30 86400)))))
           (d7  (format-time-string "%Y-%m-%d" (seconds-to-time (- now (* 7 86400)))))
           (sub-cnt (or (caar (egaf-db-query
                               db "SELECT COUNT(*) FROM podcasts WHERE subscribed = 1"))
                        0))
           (sums (car (egaf-db-query
                       db
                       "SELECT COALESCE(SUM(seconds), 0),
                               COALESCE(SUM(CASE WHEN day >= ? THEN seconds ELSE 0 END), 0),
                               COALESCE(SUM(CASE WHEN day >= ? THEN seconds ELSE 0 END), 0)
                        FROM listening_daily"
                       (list d30 d7))))
           (rank-fn
            (lambda (min-day)
              (let ((rows (egaf-db-query
                           db
                           (format "SELECT SUM(l.seconds) AS s, %s
                                    FROM listening_daily l
                                    LEFT JOIN podcasts p ON p.pid = l.pid
                                    %s
                                    GROUP BY l.pid
                                    HAVING s > 0
                                    ORDER BY s DESC
                                    LIMIT 24"
                                   egaf-podcast-db--podcast-cols
                                   (if min-day "WHERE l.day >= ?" ""))
                           (when min-day (list min-day)))))
                (cl-loop for r in rows
                         for psec = (or (car r) 0)
                         for prow = (cdr r)
                         when (car prow)
                         collect (egaf-podcast-db--row-to-podcast prow psec))))))
      (list :stats (list :total-played-seconds (or (nth 0 sums) 0)
                         :last-thirty-day-seconds (or (nth 1 sums) 0)
                         :last-seven-day-seconds (or (nth 2 sums) 0)
                         :subscription-count sub-cnt)
            :mileage-total (funcall rank-fn nil)
            :mileage-30d (funcall rank-fn d30)
            :mileage-7d (funcall rank-fn d7)))))

(defun egaf-podcast-db-prefs-and-seen (&optional state-dir)
  "Read `(:seen-alist ... :prefs-alist ...)' from `podcasts' table."
  (when-let* ((db (egaf-podcast-db-open state-dir)))
    (let ((rows (egaf-db-query
                 db
                 "SELECT pid, seen_pub_date, pref_speed, pref_skip_intro, pref_skip_outro
                  FROM podcasts
                  WHERE seen_pub_date != '' OR pref_speed > 0 OR pref_skip_intro > 0 OR pref_skip_outro > 0"))
          (seen nil)
          (prefs nil))
      (dolist (r rows)
        (let ((pid (nth 0 r))
              (sdate (or (nth 1 r) ""))
              (spd (float (or (nth 2 r) 0.0)))
              (sin (or (nth 3 r) 0))
              (sout (or (nth 4 r) 0))
              (pl nil))
          (unless (string-empty-p sdate)
            (push (cons pid sdate) seen))
          (when (> sout 0) (setq pl (append (list :skip-outro sout) pl)))
          (when (> sin 0)  (setq pl (append (list :skip-intro sin) pl)))
          (when (> spd 0.01) (setq pl (append (list :speed spd) pl)))
          (when pl (push (cons pid pl) prefs))))
      (list :seen seen :prefs prefs))))

(defun egaf-podcast-db-queue-state (&optional state-dir)
  "Hydrate saved queue episodes, `:current-eid', and `:search-history'."
  (when-let* ((db (egaf-podcast-db-open state-dir))
              (meta (egaf-db-get-meta db "queue_state")))
    (let* ((eids (plist-get meta :eids))
           (by-id (make-hash-table :test #'equal))
           (eps nil))
      (when (consp eids)
        (let* ((placeholders (mapconcat (lambda (_) "?") eids ","))
               (rows (egaf-db-query
                      db
                      (format "SELECT %s FROM episodes e WHERE e.eid IN (%s)"
                              egaf-podcast-db--episode-list-cols placeholders)
                      eids)))
          (dolist (r rows)
            (let ((ep (egaf-podcast-db--row-to-episode r 0)))
              (puthash (plist-get ep :eid) ep by-id)))
          (let ((idx 0))
            (dolist (id eids)
              (when-let* ((hit (gethash id by-id)))
                (push (plist-put (copy-sequence hit) :idx idx) eps)
                (setq idx (1+ idx)))))
          (setq eps (nreverse eps))))
      (list :current-eid (or (plist-get meta :currentEid) "")
            :country (or (plist-get meta :directoryCountry) "CN")
            :search-history (cl-remove-if-not #'stringp (plist-get meta :searchHistory))
            :episodes eps))))

(defun egaf-podcast-db-directory-cache (cache-key &optional state-dir)
  "Read `(UPDATED-AT-MS . PAYLOAD-PLIST)' from `directory_cache'."
  (when-let* ((db (and cache-key (egaf-podcast-db-open state-dir)))
              (row (car (egaf-db-query
                         db
                         "SELECT updated_at, payload_json FROM directory_cache WHERE cache_key = ?"
                         (list (format "%s" cache-key)))))
              (parsed (egaf-podcast-db--json-decode (nth 1 row))))
    (cons (or (nth 0 row) 0) parsed)))

(defun egaf-podcast-db-min-sub-fetched-at (&optional state-dir)
  "Return oldest `fetched_at' epoch ms among subscribed podcasts."
  (if-let* ((db (egaf-podcast-db-open state-dir))
            (row (car (egaf-db-query
                       db
                       "SELECT COUNT(*), COALESCE(MIN(fetched_at), 0)
                        FROM podcasts WHERE subscribed = 1"))))
      (if (zerop (or (nth 0 row) 0))
          -1
        (or (nth 1 row) 0))
    0))

;;;; Direct Sub-Millisecond Optimistic C Writes (Emacs Main Thread -> WAL)

(defun egaf-podcast-db-save-queue-state (current-eid country search-history queue-eps
                                                     &optional state-dir)
  "Persist active play queue EIDs, CURRENT-EID, COUNTRY, and SEARCH-HISTORY."
  (when-let* ((db (egaf-podcast-db-open state-dir)))
    (egaf-db-with-transaction db
      (dolist (ep queue-eps)
        (egaf-podcast-db--upsert-episode-raw db ep))
      (egaf-db-put-meta
       db "queue_state"
       (list :currentEid (or current-eid "")
             :directoryCountry (or country "CN")
             :searchHistory (vconcat (cl-remove-if-not #'stringp search-history))
             :eids (vconcat (delq nil (mapcar (lambda (e) (plist-get e :eid))
                                              queue-eps))))))))

(defun egaf-podcast-db-set-subscribed (podcast subscribed &optional state-dir)
  "Write subscription flag SUBSCRIBED for PODCAST plist to `podcast.sqlite'."
  (when-let* ((db (egaf-podcast-db-open state-dir))
              (pid (plist-get podcast :pid)))
    (let ((cp (copy-sequence podcast)))
      (plist-put cp :subscribed (not (null subscribed)))
      (unless subscribed (plist-put cp :starred nil))
      (egaf-podcast-db--upsert-podcast-raw db cp t))))

(defun egaf-podcast-db-set-starred (pid starred &optional state-dir)
  "Update `starred' flag for subscribed podcast PID in `podcast.sqlite'."
  (when-let* ((db (and pid (egaf-podcast-db-open state-dir))))
    (egaf-db-exec db "UPDATE podcasts SET starred = ?, updated_at = ? WHERE pid = ?"
                  (list (if starred 1 0) (egaf-podcast-db--now-ms) (format "%s" pid)))))

(defun egaf-podcast-db-mark-podcast-seen (pid stamp &optional state-dir)
  "Record `seen_pub_date' STAMP for podcast PID in `podcast.sqlite'."
  (when-let* ((db (and pid stamp (egaf-podcast-db-open state-dir))))
    (egaf-db-exec
     db "UPDATE podcasts SET seen_pub_date = MAX(seen_pub_date, ?) WHERE pid = ?"
     (list (format "%s" stamp) (format "%s" pid)))))

(defun egaf-podcast-db-set-podcast-pref (pid pref-plist &optional state-dir)
  "Write per-podcast speed/skip preferences PREF-PLIST for PID."
  (when-let* ((db (and pid (egaf-podcast-db-open state-dir))))
    (egaf-db-exec
     db
     "UPDATE podcasts SET pref_speed = ?, pref_skip_intro = ?, pref_skip_outro = ?, updated_at = ?
      WHERE pid = ?"
     (list (float (or (plist-get pref-plist :speed) 0.0))
           (round (float (or (plist-get pref-plist :skip-intro) 0)))
           (round (float (or (plist-get pref-plist :skip-outro) 0)))
           (egaf-podcast-db--now-ms)
           (format "%s" pid)))))

(defun egaf-podcast-db-set-favorited (episode favorited &optional state-dir)
  "Write favorite status FAVORITED for EPISODE plist to `podcast.sqlite'."
  (when-let* ((db (egaf-podcast-db-open state-dir))
              (eid (plist-get episode :eid)))
    (let ((now (egaf-podcast-db--now-ms)))
      (egaf-db-with-transaction db
        (egaf-podcast-db--upsert-episode-raw db episode)
        (egaf-db-exec
         db "UPDATE episodes SET favorited = ?, favorited_at = ?, updated_at = ? WHERE eid = ?"
         (list (if favorited 1 0) (if favorited now 0) now (format "%s" eid)))))))

(defun egaf-podcast-db-mark-finished (eids finished &optional state-dir)
  "Batch-update `is_finished' = FINISHED across EIDS in `podcast.sqlite'."
  (when-let* ((db (and eids (egaf-podcast-db-open state-dir))))
    (let ((now (egaf-podcast-db--now-ms)))
      (egaf-db-with-transaction db
        (dolist (eid eids)
          (if finished
              (egaf-db-exec
               db
               "UPDATE episodes SET
                  is_finished = 1, is_played = 1,
                  progress_sec = MAX(progress_sec, duration),
                  updated_at = ?
                WHERE eid = ?"
               (list now (format "%s" eid)))
            (egaf-db-exec
             db
             "UPDATE episodes SET is_finished = 0, progress_sec = 0, updated_at = ?
              WHERE eid = ?"
             (list now (format "%s" eid)))))))))

(defun egaf-podcast-db-add-bookmark (episode sec label &optional state-dir)
  "Upsert timestamp bookmark at SEC with LABEL on EPISODE in `podcast.sqlite'."
  (when-let* ((db (egaf-podcast-db-open state-dir))
              (eid (plist-get episode :eid)))
    (let* ((clean-sec (max 0 (round (float sec))))
           (now (egaf-podcast-db--now-ms))
           (id (format "%s@%d" eid clean-sec)))
      (egaf-db-with-transaction db
        (egaf-podcast-db--upsert-episode-raw db episode)
        (egaf-db-exec
         db "DELETE FROM bookmarks WHERE eid = ? AND ABS(sec - ?) <= 2"
         (list (format "%s" eid) clean-sec))
        (egaf-db-exec
         db
         "INSERT OR REPLACE INTO bookmarks (id, eid, pid, sec, label, score, created_at)
          VALUES (?, ?, ?, ?, ?, 25, ?)"
         (list id (format "%s" eid) (or (plist-get episode :pid) "")
               clean-sec (or label "") now))))))

(defun egaf-podcast-db-delete-bookmark (eid sec &optional state-dir)
  "Delete timestamp bookmark near SEC on EID from `podcast.sqlite'."
  (when-let* ((db (and eid (egaf-podcast-db-open state-dir))))
    (egaf-db-exec
     db "DELETE FROM bookmarks WHERE eid = ? AND ABS(sec - ?) <= 2"
     (list (format "%s" eid) (round (float sec))))))

(defun egaf-podcast-db-record-progress (episode pos-sec dur-sec &optional mark-played state-dir)
  "Persist playback progress POS-SEC and listening delta to `podcast.sqlite'."
  (when-let* ((db (egaf-podcast-db-open state-dir))
              (eid (plist-get episode :eid)))
    (let* ((pid (or (plist-get episode :pid) ""))
           (pos (max 0 (round (float (or pos-sec 0)))))
           (dur (max 0 (round (float (or dur-sec (plist-get episode :duration) 0)))))
           (now (egaf-podcast-db--now-ms))
           (day (format-time-string "%Y-%m-%d"))
           (prev-row (car (egaf-db-query
                           db "SELECT progress_sec, is_finished FROM episodes WHERE eid = ?"
                           (list (format "%s" eid)))))
           (prev-pos (if prev-row (or (nth 0 prev-row) 0) 0))
           (prev-fin (if prev-row (or (nth 1 prev-row) 0) 0))
           (delta (- pos prev-pos))
           (fin (if (or (= prev-fin 1) (and (> dur 30) (>= pos (- dur 15)))) 1 0))
           (played (if (or mark-played (> pos 5) (= fin 1)) 1 0)))
      (egaf-db-with-transaction db
        (unless prev-row
          (egaf-podcast-db--upsert-episode-raw db episode))
        (when (and (not (string-empty-p pid)) (> delta 0) (<= delta 180))
          (egaf-db-exec
           db
           "INSERT INTO listening_daily (day, pid, seconds) VALUES (?, ?, ?)
            ON CONFLICT(day, pid) DO UPDATE SET seconds = listening_daily.seconds + excluded.seconds"
           (list day pid delta)))
        (egaf-db-exec
         db
         "UPDATE episodes SET
            progress_sec = ?,
            duration = CASE WHEN ? > 0 THEN ? ELSE duration END,
            is_finished = ?,
            is_played = MAX(is_played, ?),
            last_played_at = CASE WHEN ? = 1 THEN ? ELSE last_played_at END,
            updated_at = ?
          WHERE eid = ?"
         (list pos dur dur fin played played now now (format "%s" eid)))))))

(provide 'egaf-podcast-db)
;;; egaf-podcast-db.el ends here
