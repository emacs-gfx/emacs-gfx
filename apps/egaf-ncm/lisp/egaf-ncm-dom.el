;;; egaf-ncm-dom.el --- Semantic Text-DOM reconcilers for NetEase Cloud Music -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Kinney Zhang

;;; Commentary:
;; Domain-specific Text-DOM formatters and `wdired'-style write-back reconcilers
;; for `egaf-ncm' built strictly on `egaf''s public `egaf-dom-*' protocol:
;; - Play Queue (`queue'): delete (`flush-lines'), arbitrary reorder
;;   (`sort-lines' / `reverse-region'), cross-view `M-w' / `C-y' song yank, and
;;   `+ 歌名' plain-text search insertion synced gaplessly to `mpv.sock' &
;;   `queue.json'.
;; - User-Owned Playlists (`playlist-tracks' + `Title' / `Description' fields):
;;   rename/describe, batch add/remove tracks, reorder tracks, optimistic commit
;;   with automatic snapshot rollback on API error.
;; - Subscribed Public Playlists (`Subscribed: yes/no' field toggle).
;; - Liked Music (`liked'), My Playlists directory (`my-playlists' create /
;;   rename / delete), Local Downloads (`downloads' delete with confirm + yank
;;   to batch-download FLAC), Synced Lyrics (`lyrics' + `Lyric Offset'), and
;;   Song Comments (`comments' + `New Comment' post).
;; - Optional zero-dependency `embark' target integration on song rows.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'egaf)
(require 'egaf-ncm-api)

(defvar egaf-ncm-dom-confirm-destructive t
  "When non-nil, prompt before deleting local audio files or user playlists.")

(declare-function egaf-ncm-ui--open-playlist "egaf-ncm-ui" (app pl))

(defun egaf-ncm-dom--confirm (prompt)
  "Confirm destructive action PROMPT (auto-accepted in batch ERT when configured)."
  (or (not egaf-ncm-dom-confirm-destructive)
      noninteractive
      (y-or-n-p prompt)))

(defun egaf-ncm-dom--pad (str width &optional right-p)
  "Pad or truncate single-line STR to display column WIDTH."
  (let* ((clean (string-trim (replace-regexp-in-string "[ \t\r\n]+" " " (or str ""))))
         (sw (string-width clean)))
    (cond
     ((= sw width) clean)
     ((< sw width)
      (let ((pad (make-string (- width sw) ?\s)))
        (if right-p (concat pad clean) (concat clean pad))))
     (t (truncate-string-to-width clean (max 1 (1- width)) 0 nil "…")))))

;;;; Row Formatters

(defun egaf-ncm-dom-format-song (song idx &optional current-id)
  "Format SONG plist at 0-based IDX as a rich propertized, aligned row.
Matches GPU visual column order (`#' -> `Title + Badges' -> `Artist' ->
`Album' -> `Duration') with pixel-aligned `(space :align-to COL)' tabstops
and zero ASCII `|' pipes or title truncation."
  (let* ((playing-p (and current-id
                         (egaf-ncm-api--id-equal current-id (plist-get song :id))))
         (clean (lambda (s)
                  (string-trim
                   (replace-regexp-in-string "[ \t\r\n]+" " " (or s "")))))
         (num (propertize (format "%02d" (1+ idx))
                          'face (if playing-p 'egaf-dom-active-face 'egaf-dom-muted-face)))
         (name (propertize (funcall clean (plist-get song :name))
                           'face (if playing-p 'egaf-dom-active-face 'egaf-dom-primary-face)))
         (artist (funcall clean (plist-get song :artist)))
         (album (funcall clean (plist-get song :album)))
         (dur (propertize (or (plist-get song :duration-str)
                              (egaf-ncm-api-format-ms (or (plist-get song :ms) 0)))
                          'face 'egaf-dom-muted-face))
         (lv (plist-get song :level))
         (qtag (cond ((equal lv "hires") "Hi-Res")
                     ((equal lv "lossless") "无损")
                     ((equal lv "exhigh") "HQ")
                     (t nil)))
         (vip (and (plist-get song :vip) "VIP"))
         (badges (delq nil (list qtag vip)))
         (badge-str (if badges
                        (concat "  "
                                (mapconcat
                                 (lambda (b)
                                   (propertize b 'face 'egaf-dom-badge-face))
                                 badges " "))
                      "")))
    (concat num
            (egaf-dom-align-space 9)
            name
            badge-str
            (if (string-empty-p artist)
                ""
              (concat (egaf-dom-align-space 46)
                      (propertize artist 'face 'egaf-dom-secondary-face)))
            (if (string-empty-p album)
                ""
              (concat (egaf-dom-align-space 68)
                      (propertize album 'face 'egaf-dom-muted-face)))
            (egaf-dom-align-space 96)
            dur)))

(defun egaf-ncm-dom-format-playlist-item (pl idx)
  "Format personal playlist entry PL at 0-based IDX with aligned metadata."
  (let* ((nm (propertize (or (plist-get pl :name) "未命名歌单")
                         'face 'egaf-dom-primary-face))
         (cnt (or (plist-get pl :track-count) 0))
         (special (equal (plist-get pl :special-type) 5))
         (meta (propertize (format "(%d 首%s)" cnt (if special " · 系统红心" ""))
                           'face 'egaf-dom-muted-face)))
    (concat (propertize (format "%02d" (1+ idx)) 'face 'egaf-dom-muted-face)
            (egaf-dom-align-space 9)
            nm
            (egaf-dom-align-space 42)
            meta)))

(defun egaf-ncm-dom--clean-playlist-rename (new-label)
  "Strip trailing `(N 首...)' metadata suffix from edited playlist NEW-LABEL."
  (string-trim
   (replace-regexp-in-string "[ \t]*([0-9]+[ \t]*首[^)]*)[ \t]*$" ""
                             (or new-label ""))))

;;;; Write-Back Reconcilers (`:on-dom-commit' Callbacks)

(defun egaf-ncm-dom-commit-queue (client app diff &optional _rollback)
  "Reconcile Text-DOM DIFF onto the NetEase Play Queue (`queue')."
  (let ((old-q (egaf-untracked (egaf-get app :queue)))
        (items (plist-get diff :items)))
    (egaf-ncm-api-queue-reconcile client app old-q items)))

(defun egaf-ncm-dom--build-optimistic-songs (client app items apply-resolved-fn)
  "Construct optimistic song list from DIFF `:items' and resolve `:inserted-text'."
  (let ((out nil)
        (added-objs nil)
        (pending-queries nil)
        (idx 0))
    (dolist (spec items)
      (pcase (plist-get spec :kind)
        (:existing
         (push (plist-put (copy-sequence (plist-get spec :object)) :idx idx) out)
         (setq idx (1+ idx)))
        (:inserted-object
         (let ((s (plist-put (copy-sequence (plist-get spec :object)) :idx idx)))
           (push s out)
           (push s added-objs)
           (setq idx (1+ idx))))
        (:inserted-text
         (let* ((qtxt (plist-get spec :text))
                (ph-id (- -2000 idx))
                (ph (list :id ph-id :idx idx
                          :name (format "正在检索：%s…" qtxt)
                          :artist "NetEase Search" :album ""
                          :ms 240000 :duration-str "--:--")))
           (push ph out)
           (push (list :ph-id ph-id :idx idx :query qtxt) pending-queries)
           (setq idx (1+ idx))))))
    (setq out (nreverse out)
          added-objs (nreverse added-objs)
          pending-queries (nreverse pending-queries))
    (dolist (pq pending-queries)
      (let ((ph-id (plist-get pq :ph-id))
            (qtxt (plist-get pq :query)))
        (egaf-ncm-api-resolve-song-query
         client app qtxt
         (lambda (hit err)
           (when (egaf-live-p app)
             (funcall apply-resolved-fn ph-id qtxt hit err))))))
    (cons out added-objs)))

(defun egaf-ncm-dom-commit-playlist (client app playlist-id playlist-name diff &optional rollback)
  "Reconcile Text-DOM DIFF onto user-owned playlist PLAYLIST-ID."
  (let* ((prev-det (copy-sequence (egaf-untracked (egaf-get app :detail))))
         (rolled-back nil)
         (do-rollback
          (lambda (&optional err)
            (unless rolled-back
              (setq rolled-back t)
              (when prev-det
                (egaf-set app :detail prev-det))
              (when (functionp rollback)
                (funcall rollback err)))))
         (deleted-songs (mapcar (lambda (d) (plist-get d :object))
                                (plist-get diff :deleted)))
         (built (egaf-ncm-dom--build-optimistic-songs
                 client app (plist-get diff :items)
                 (lambda (ph-id qtxt hit err)
                   (let* ((det (egaf-untracked (egaf-get app :detail)))
                          (cur-songs (plist-get det :songs)))
                     (if (or err (null hit))
                         (progn
                           (when (and det (egaf-ncm-api--id-equal (plist-get det :id) playlist-id))
                             (egaf-set app :detail
                                       (plist-put (copy-sequence det) :songs
                                                  (cl-remove ph-id cur-songs
                                                             :key (lambda (s) (plist-get s :id))
                                                             :test #'equal))))
                           (egaf-ncm-api-notify
                            app (format "未找到「%s」" qtxt) 'warning 2.2))
                       (when (and det (egaf-ncm-api--id-equal (plist-get det :id) playlist-id))
                         (egaf-set app :detail
                                   (plist-put (copy-sequence det) :songs
                                              (mapcar (lambda (s)
                                                        (if (equal (plist-get s :id) ph-id) hit s))
                                                      cur-songs))))
                       (egaf-ncm-api-playlist-add-song
                        client app playlist-id playlist-name hit))))))
         (next-songs (car built))
         (added-objs (cdr built)))
    (when (and prev-det (egaf-ncm-api--id-equal (plist-get prev-det :id) playlist-id))
      (egaf-set app :detail (plist-put (copy-sequence prev-det) :songs next-songs)))
    (when deleted-songs
      (egaf-ncm-api-playlist-remove-songs
       client app playlist-id deleted-songs do-rollback))
    (when added-objs
      (egaf-ncm-api-playlist-add-songs
       client app playlist-id playlist-name added-objs do-rollback))
    (when (plist-get diff :reordered)
      (egaf-ncm-api-playlist-reorder-songs
       client app playlist-id
       (cl-remove-if (lambda (s) (< (or (plist-get s :id) 0) 0)) next-songs)
       do-rollback))))

(defun egaf-ncm-dom-commit-liked (client app diff &optional rollback)
  "Reconcile Text-DOM DIFF onto Liked Music (`liked')."
  (let* ((prev-det (copy-sequence (egaf-untracked (egaf-get app :detail))))
         (prev-liked (copy-sequence (egaf-untracked (egaf-get app :liked-ids))))
         (rolled-back nil)
         (do-rollback
          (lambda (&optional err)
            (unless rolled-back
              (setq rolled-back t)
              (egaf-batch
                (egaf-set app :liked-ids prev-liked)
                (when prev-det (egaf-set app :detail prev-det)))
              (when (functionp rollback) (funcall rollback err)))))
         (del-songs (mapcar (lambda (d) (plist-get d :object))
                            (plist-get diff :deleted)))
         (del-ids (mapcar (lambda (s) (plist-get s :id)) del-songs))
         (built (egaf-ncm-dom--build-optimistic-songs
                 client app (plist-get diff :items)
                 (lambda (ph-id _qtxt hit err)
                   (let* ((det (egaf-untracked (egaf-get app :detail)))
                          (cur-songs (plist-get det :songs)))
                     (if (or err (null hit))
                         (when det
                           (egaf-set app :detail
                                     (plist-put (copy-sequence det) :songs
                                                (cl-remove ph-id cur-songs
                                                           :key (lambda (s) (plist-get s :id))
                                                           :test #'equal))))
                       (egaf-batch
                         (egaf-set app :liked-ids
                                   (cons (plist-get hit :id)
                                         (egaf-untracked (egaf-get app :liked-ids))))
                         (when det
                           (egaf-set app :detail
                                     (plist-put (copy-sequence det) :songs
                                                (mapcar (lambda (s)
                                                          (if (equal (plist-get s :id) ph-id) hit s))
                                                        cur-songs)))))
                       (egaf-ncm-api-set-liked-batch client app (list hit) t do-rollback))))))
         (next-songs (car built))
         (added-objs (cdr built))
         (added-ids (mapcar (lambda (s) (plist-get s :id)) added-objs))
         (next-liked (append added-ids
                             (cl-remove-if
                              (lambda (id)
                                (cl-member id del-ids :test #'egaf-ncm-api--id-equal))
                              prev-liked))))
    (egaf-batch
      (egaf-set app :liked-ids next-liked)
      (when (and prev-det (eq (egaf-untracked (egaf-get app :nav)) 'liked))
        (egaf-set app :detail (plist-put (copy-sequence prev-det) :songs next-songs))))
    (when del-songs
      (egaf-ncm-api-set-liked-batch client app del-songs nil do-rollback))
    (when added-objs
      (egaf-ncm-api-set-liked-batch client app added-objs t do-rollback))))

(defun egaf-ncm-dom-commit-downloads (client app diff &optional _rollback)
  "Reconcile Text-DOM DIFF onto Local Downloads (`downloads').
Deleting lines removes local FLAC/MP3 files after confirmation; yanking song
objects or typing `+ 歌名' triggers lossless batch downloads!"
  (let ((del-songs (mapcar (lambda (d) (plist-get d :object))
                           (plist-get diff :deleted)))
        (ins-specs (plist-get diff :inserted)))
    (when (and del-songs
               (egaf-ncm-dom--confirm
                (format "确认从本地下载目录永久删除 %d 个音频文件？ " (length del-songs))))
      (dolist (s del-songs)
        (egaf-ncm-api-delete-download client app s)))
    (when ins-specs
      (let ((objs nil))
        (dolist (sp ins-specs)
          (if-let* ((obj (plist-get sp :object)))
              (push obj objs)
            (when-let* ((qtxt (plist-get sp :text)))
              (egaf-ncm-api-resolve-song-query
               client app qtxt
               (lambda (hit err)
                 (when (and (null err) hit (egaf-live-p app))
                   (egaf-ncm-api-download client app hit)))))))
        (when objs
          (egaf-ncm-api-download-batch client app (nreverse objs)))))))

(defun egaf-ncm-dom-commit-my-playlists (client app diff &optional _rollback)
  "Reconcile Text-DOM DIFF onto user-owned playlists directory (`my-playlists')."
  (let ((deleted (plist-get diff :deleted))
        (updated (plist-get diff :updated))
        (inserted (plist-get diff :inserted)))
    ;; 1. Create new playlists (`+ 新歌单名')
    (dolist (ins inserted)
      (let ((nm (or (plist-get ins :text)
                    (and (listp (plist-get ins :object))
                         (plist-get (plist-get ins :object) :name)))))
        (when (and (stringp nm) (not (string-empty-p (string-trim nm))))
          (egaf-ncm-api-create-playlist client app (string-trim nm)))))
    ;; 2. Rename edited playlists in place
    (dolist (upd updated)
      (let* ((pl (plist-get upd :object))
             (pid (plist-get upd :id))
             (special (equal (plist-get pl :special-type) 5))
             (clean-nm (egaf-ncm-dom--clean-playlist-rename
                        (plist-get upd :new-label))))
        (if special
            (egaf-ncm-api-notify app "系统「我喜欢的音乐」歌单名称不可修改" 'warning 2.0)
          (when (not (string-empty-p clean-nm))
            (egaf-ncm-api-update-playlist
             client app pid clean-nm
             (or (plist-get pl :description) (plist-get pl :desc) ""))))))
    ;; 3. Delete removed playlists (with confirmation)
    (let ((deletable (cl-remove-if
                      (lambda (d)
                        (equal (plist-get (plist-get d :object) :special-type) 5))
                      deleted)))
      (when (and deletable
                 (egaf-ncm-dom--confirm
                  (format "确认永久删除 %d 个自建歌单？ " (length deletable))))
        (dolist (d deletable)
          (let ((pl (plist-get d :object)))
            (egaf-ncm-api-delete-playlist
             client app (plist-get d :id) (plist-get pl :name))))))))

;;;; Declarative Props & Nodes for `egaf-ncm-ui'

(defun egaf-ncm-dom-table-props (app &optional owned-playlist-id dl-mode
                                         kind title)
  "Build `egaf-ui-data-table' Text-DOM keyword arguments for a NetEase song table."
  (let* ((cl (egaf-untracked (egaf-get app :client)))
         (cur (egaf-untracked (egaf-get app :current-song)))
         (cur-id (and cur (plist-get cur :id)))
         (nav (egaf-untracked (egaf-get app :nav)))
         (eff-kind (or kind
                       (cond (owned-playlist-id 'owned-playlist)
                             (dl-mode 'downloads)
                             ((eq nav 'liked) 'liked)
                             (t nav))))
         (fmt (lambda (row idx)
                (egaf-ncm-dom-format-song row idx cur-id))))
    (cond
     (owned-playlist-id
      (list :dom-collection 'playlist-tracks
            :dom-title (format "自建歌单曲目 · %s" (or title "歌单"))
            :dom-editable '(:delete t :insert t :reorder t)
            :dom-format-row fmt
            :on-dom-commit
            (lambda (diff rb)
              (egaf-ncm-dom-commit-playlist
               cl app owned-playlist-id (or title "歌单") diff rb))))
     (dl-mode
      (list :dom-collection 'downloads
            :dom-title "本地与下载"
            :dom-editable '(:delete t :insert t :reorder nil)
            :dom-format-row fmt
            :on-dom-commit
            (lambda (diff rb)
              (egaf-ncm-dom-commit-downloads cl app diff rb))))
     ((eq eff-kind 'liked)
      (list :dom-collection 'liked
            :dom-title "我喜欢的音乐"
            :dom-editable '(:delete t :insert t :reorder nil)
            :dom-format-row fmt
            :on-dom-commit
            (lambda (diff rb)
              (egaf-ncm-dom-commit-liked cl app diff rb))))
     (t
      (let ((cname (pcase eff-kind
                     ('daily 'daily-songs)
                     ('recent 'recent-songs)
                     ('search 'search-songs)
                     ('rank 'rank-songs)
                     ('artist 'artist-songs)
                     ('album 'album-songs)
                     (_ 'playlist-tracks))))
        (list :dom-collection cname
              :dom-title (or title "歌曲列表")
              :dom-editable nil
              :dom-format-row fmt))))))

(defun egaf-ncm-dom-collection-header-nodes (app kind det-id title desc
                                                     owned-pl-p deletable-pl-p
                                                     sub-pl-p hero-cover songs)
  "Return zero-layout `egaf-dom-node' fields for collection metadata editing."
  (let ((cl (egaf-untracked (egaf-get app :client))))
    (cond
     ;; Custom user-owned playlist: editable Title & Description
     ((and (eq kind 'playlist) det-id deletable-pl-p)
      (list
       (egaf-dom-node
        :role 'field :field :playlist-title :label "Title"
        :value (or title "") :editable t
        :on-commit
        (lambda (new-title _rb)
          (let* ((det (egaf-untracked (egaf-get app :detail)))
                 (cur-desc (if (plist-member det :description)
                               (or (plist-get det :description) "")
                             (or desc ""))))
            (egaf-ncm-api-update-playlist cl app det-id new-title cur-desc))))
       (egaf-dom-node
        :role 'field :field :playlist-desc :label "Description"
        :value (or desc "") :editable t
        :on-commit
        (lambda (new-desc _rb)
          (let* ((det (egaf-untracked (egaf-get app :detail)))
                 (cur-title (or (plist-get det :title) title "")))
            (egaf-ncm-api-update-playlist cl app det-id cur-title new-desc))))))
     ;; Third-party public playlist: editable `Subscribed: yes/no'
     ((and (eq kind 'playlist) det-id (not owned-pl-p))
      (list
       (egaf-dom-node
        :role 'field :field :playlist-subscribed :label "Subscribed (yes/no)"
        :value (if sub-pl-p "yes" "no") :editable t
        :on-commit
        (lambda (new-val _rb)
          (let ((want-sub (member (downcase (string-trim new-val))
                                  '("yes" "true" "1" "on" "已收藏"))))
            (unless (eq (not (null want-sub)) (not (null sub-pl-p)))
              (egaf-ncm-api-toggle-subscribe-playlist
               cl app det-id sub-pl-p
               (list :title title :cover hero-cover :songs songs))))))))
     (t nil))))

(defun egaf-ncm-dom-lyrics-nodes (app &optional act-idx)
  "Return zero-layout `egaf-dom-node' descriptors for the Full-Screen Lyrics view.
When ACT-IDX is provided, avoids subscribing the caller directly to `:pos-sec'."
  (let* ((cl (egaf-untracked (egaf-get app :client)))
         (song (egaf-get app :current-song))
         (lines (egaf-get app :lyric-lines))
         (trans (egaf-get app :lyric-trans))
         (show-trans (egaf-get app :show-lyric-trans))
         (off (float (or (egaf-get app :lyric-offset) 0.0)))
         (act-i (if (integerp act-idx)
                    act-idx
                  (let ((pos (+ (float (or (egaf-get app :pos-sec) 0.0)) off)))
                    (egaf-ncm-api-active-lyric-index lines pos))))
         (items (cl-loop for ln in lines for li from 0
                         for sec = (car ln)
                         for txt = (cdr ln)
                         for tr = (and show-trans
                                       (egaf-ncm-api-lyric-trans-at trans sec))
                         collect (list :id li :index li :time sec
                                       :text txt :trans tr))))
    (list
     (egaf-dom-node
      :role 'banner
      :text (if song
                (format "正在播放：%s - %s  (%s)"
                        (or (plist-get song :name) "")
                        (or (plist-get song :artist) "")
                        (or (plist-get song :album) ""))
              "暂无播放曲目"))
     (egaf-dom-node
      :role 'field :field :lyric-offset :label "Lyric Offset (sec)"
      :value (format "%+.1f" off) :editable t
      :on-commit
      (lambda (new-val _rb)
        (let ((parsed (string-to-number (string-trim new-val))))
          (egaf-set app :lyric-offset (max -15.0 (min 15.0 (float parsed))))
          (egaf-set app :last-lyric-scroll-idx -1)
          (egaf-ncm-api-sync-lyric-scroll app)
          (egaf-ncm-api-notify
           app (format "歌词时间轴偏移：%+.1fs" (egaf-untracked (egaf-get app :lyric-offset)))
           'info 1.6))))
     (egaf-dom-node
      :role 'collection
      :collection 'lyrics
      :title (format "滚动歌词 · %s" (or (plist-get song :name) ""))
      :items items
      :get-id (lambda (it _i) (plist-get it :id))
      :selected-id (when (and (integerp act-i) (>= act-i 0)) act-i)
      :scroll-id 'ncm-lrc-scroll
      :item-height 46.0
      :editable nil
      :format-item
      (lambda (it _i)
        (let* ((sec (float (or (plist-get it :time) 0.0)))
               (mm (floor (/ sec 60.0)))
               (ss (mod sec 60.0))
               (tr (plist-get it :trans)))
          (if (and (stringp tr) (not (string-empty-p tr)))
              (format "[%02d:%05.2f] %s  //  %s" mm ss (plist-get it :text) tr)
            (format "[%02d:%05.2f] %s" mm ss (plist-get it :text)))))
      :on-activate
      (lambda (it _id _idx)
        (let ((sec (float (or (plist-get it :time) 0.0)))
              (cur-off (float (or (egaf-untracked (egaf-get app :lyric-offset)) 0.0))))
          (egaf-ncm-api-seek cl app (max 0.0 (- sec cur-off)))))))))

(defun egaf-ncm-dom-comments-nodes (app)
  "Return zero-layout `egaf-dom-node' descriptors for the Song Comments drawer."
  (let* ((cl (egaf-untracked (egaf-get app :client)))
         (song (egaf-get app :comments-song))
         (sid (and song (plist-get song :id)))
         (hots (egaf-get app :comments-hot))
         (latest (egaf-get app :comments-list))
         (reply-tgt (egaf-get app :comment-reply-target))
         (all (append (mapcar (lambda (c) (plist-put (copy-sequence c) :hot-p t)) hots)
                      latest)))
    (list
     (egaf-dom-node
      :role 'field :field :new-comment
      :label (if reply-tgt
                 (format "New Reply (@%s)" (or (plist-get reply-tgt :user) "乐迷"))
               "New Comment")
      :value (or (egaf-untracked (egaf-get app :comment-draft)) "")
      :editable t
      :on-commit
      (lambda (txt _rb)
        (when (and sid (not (string-empty-p (string-trim txt))))
          (egaf-ncm-api-post-comment
           cl app sid (string-trim txt)
           (egaf-untracked (egaf-get app :comment-reply-target))))))
     (egaf-dom-node
      :role 'collection
      :collection 'comments
      :title (format "歌曲评论 · %s" (or (plist-get song :name) ""))
      :items all
      :get-id (lambda (c i) (or (plist-get c :id) i))
      :scroll-id 'ncm-cmt-scroll
      :item-height 84.0
      :editable nil
      :format-item
      (lambda (c _i)
        (format "%s@%s [♥ %d · %s]: %s"
                (if (plist-get c :hot-p) "[热评] " "")
                (or (plist-get c :user-name) (plist-get c :user) "乐迷")
                (or (plist-get c :liked-count) 0)
                (or (plist-get c :time-str) "")
                (or (plist-get c :content) "")))
      :on-activate
      (lambda (c _id _idx)
        (let ((uname (or (plist-get c :user-name) (plist-get c :user) "乐迷")))
          (egaf-set app :comment-reply-target
                    (list :id (plist-get c :id) :user uname))
          (egaf-ncm-api-notify
           app (format "已选择回复 @%s（C-x C-q 填写 New Reply 提交）" uname)
           'info 2.0)))))))

(defun egaf-ncm-dom-background-nodes (app)
  "Return always-available Text-DOM nodes (`queue' and `my-playlists') for APP.
When `queue' drawer is already open at top, `egaf-dom' deduplicates `queue'
automatically so it never renders twice."
  (let* ((cl (egaf-untracked (egaf-get app :client)))
         (song (egaf-get app :current-song))
         (st-sym (egaf-get app :play-state))
         (q (egaf-get app :queue))
         (cur-id (and song (plist-get song :id)))
         (my-pls (cl-remove-if (lambda (p) (plist-get p :sub))
                               (egaf-get app :my-playlists))))
    (list
     (egaf-dom-node
      :role 'banner
      :text (if song
                (format "[%s] %s - %s  (%s)  |  队列 %d 首"
                        (if (eq st-sym 'playing) "▶ 播放中" "⏸ 已暂停")
                        (or (plist-get song :name) "")
                        (or (plist-get song :artist) "")
                        (or (plist-get song :album) "")
                        (length q))
              "[空闲] 当前未播放曲目"))
     ;; Background Play Queue (editable anytime via `C-x C-q' or `egaf-dom-apply-edit'!)
     (egaf-dom-node
      :role 'collection
      :collection 'queue
      :title "播放列表 (Play Queue)"
      :items q
      :get-id (lambda (s i) (or (plist-get s :id) i))
      :selected-id cur-id
      :scroll-id 'ncm-q-scroll
      :item-height 52.0
      :editable t
      :format-item (lambda (s idx) (egaf-ncm-dom-format-song s idx cur-id))
      :on-activate (lambda (_s _id idx) (egaf-ncm-api-queue-jump cl app idx))
      :on-commit (lambda (diff rb) (egaf-ncm-dom-commit-queue cl app diff rb)))
     ;; User-Owned Playlists directory (create `+ 新歌单', rename in place, delete)
     (when (consp my-pls)
       (egaf-dom-node
        :role 'collection
        :collection 'my-playlists
        :title "我创建的歌单 (My Playlists)"
        :items my-pls
        :get-id (lambda (p i) (or (plist-get p :id) i))
        :editable '(:delete t :insert t :rename t :reorder nil)
        :format-item #'egaf-ncm-dom-format-playlist-item
        :on-activate (lambda (pl _id _idx)
                       (when (fboundp 'egaf-ncm-ui--open-playlist)
                         (egaf-ncm-ui--open-playlist app pl)))
        :on-commit (lambda (diff rb)
                     (egaf-ncm-dom-commit-my-playlists cl app diff rb)))))))

;;;; Optional Zero-Glue `Embark' Target Integration

(defvar embark-keymap-alist)
(defvar embark-target-finders)

(defun egaf-ncm-dom--embark-target ()
  "Expose `'egaf-object' NetEase song plists at point as `egaf-ncm-song'."
  (when (derived-mode-p 'egaf-mode 'special-mode)
    (when-let* ((obj (get-text-property (line-beginning-position) 'egaf-object)))
      (when (and (listp obj) (plist-get obj :id) (plist-get obj :name)
                 (plist-member obj :artist))
        (cons 'egaf-ncm-song
              (format "%s - %s (#%s)"
                      (plist-get obj :name)
                      (or (plist-get obj :artist) "")
                      (plist-get obj :id)))))))

(with-eval-after-load 'embark
  (add-hook 'embark-target-finders #'egaf-ncm-dom--embark-target))

(provide 'egaf-ncm-dom)
;;; egaf-ncm-dom.el ends here
