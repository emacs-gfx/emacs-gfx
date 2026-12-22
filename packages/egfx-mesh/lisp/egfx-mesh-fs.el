;;; egfx-mesh-fs.el --- Zero-freeze `/mesh:<host>:<path>' Dired & remote file handler -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Native TRAMP-like Emacs `file-name-handler-alist' integration for
;; `/mesh:<host>:<path>' backed directly by `egfx-meshd''s persistent
;; multiplexed P2P/SSH fabric (zero shell prompt scraping, < 10 ms RPCs):
;;   - Native `Dired' (`M-x egfx-mesh-dired', `RET', `^', `g', `+', `R', `D',
;;     cross-host `C' copy, `M' chmod, and `C-x C-q' `wdired' batch rename)
;;   - Native `C-x C-f' (`find-file') with instant Tab / Vertico completion
;;   - Native `C-x C-s' (`save-buffer') writing atomically to the remote host
;;   - Remote `process-file' (`exec.once') and fast `ripgrep' (`egfx-mesh-rg').

;;; Code:

(require 'cl-lib)
(require 'dired)
(require 'ediff)
(require 'files-x)
(require 'subr-x)
(require 'egfx-mesh-client)

(declare-function egfx-mesh "egfx-mesh-hub" ())
(defvar egfx-mesh-file-mode)

(defconst egfx-mesh-file-name-regexp "\\`/mesh:\\([^:/]+\\):\\(.*\\)\\'"
  "Regexp matching `/mesh:<host>:<remote-path>' remote file names.")

(defcustom egfx-mesh-shadow-directory
  (expand-file-name ".cache/egfx-mesh/vfs" "~")
  "Local cache directory for auto-save and staged local file copies."
  :type 'directory
  :group 'egfx-mesh)

(defcustom egfx-mesh-file-autosync-delay nil
  "Optional idle seconds before auto-saving remote Mesh buffers (nil = `C-x C-s')."
  :type '(choice (const :tag "Save on C-x C-s" nil) number)
  :group 'egfx-mesh)

(defvar egfx-mesh-fs--home-cache (make-hash-table :test #'equal)
  "Cached remote `$HOME' absolute path per connected host.")

(defvar egfx-mesh-fs--stat-cache (make-hash-table :test #'equal)
  "Short-lived `(TIMESTAMP . STAT-ALIST)' cache keyed by `NODE:ABS-PATH'.")

(defvar egfx-mesh-fs--dir-cache (make-hash-table :test #'equal)
  "Short-lived `(TIMESTAMP . LIST-DIR-RESP)' cache keyed by `NODE:ABS-DIR'.")

(defconst egfx-mesh-fs--cache-ttl 1.5
  "TTL in seconds for remote `stat' and `list_dir' metadata caches.")

;; ---------------------------------------------------------------------------
;; `/mesh:<host>:<path>' Path Parsing & Cache Helpers
;; ---------------------------------------------------------------------------

(defun egfx-mesh-fs--parse (filename)
  "Parse `/mesh:HOST:PATH' FILENAME into `(HOST . PATH)', or nil."
  (when (and (stringp filename)
             (string-match egfx-mesh-file-name-regexp filename))
    (cons (match-string 1 filename)
          (match-string 2 filename))))

(defun egfx-mesh-remote-path (node path)
  "Construct canonical `/mesh:NODE:PATH' (or local PATH when NODE is `\"local\"')."
  (let ((nd (if (or (null node) (string-empty-p node)) "local" node))
        (p (if (or (null path) (string-empty-p path)) "~" path)))
    (if (equal nd "local")
        (expand-file-name p)
      (format "/mesh:%s:%s" nd p))))

(defun egfx-mesh-fs--remote-home (node)
  "Resolve and cache remote `$HOME' directory on NODE."
  (or (gethash node egfx-mesh-fs--home-cache)
      (let* ((_ (egfx-mesh-ensure-connected t))
             (res (ignore-errors
                    (egfx-mesh-rpc-sync
                     "vfs.list_dir" `(("node" . ,node) ("path" . "~")) 6.0)))
             (p (or (alist-get 'path res) "/root")))
        (puthash node (directory-file-name p) egfx-mesh-fs--home-cache))))

(defun egfx-mesh-fs--normalize-localname (node localname)
  "Normalize remote LOCALNAME on NODE (supporting POSIX `/' and Windows `C:/')."
  (let* ((raw (replace-regexp-in-string "\\\\" "/" (or localname "")))
         (raw (if (string-match "\\`/\\([A-Za-z]:\\(?:/.*\\|\\'\\)\\)" raw)
                  (match-string 1 raw)
                raw))
         (abs-p (or (string-prefix-p "/" raw)
                    (string-match-p "\\`[A-Za-z]:\\(?:/\\|\\'\\)" raw)))
         (home (replace-regexp-in-string
                "\\\\" "/"
                (or (and (not abs-p) (egfx-mesh-fs--remote-home node)) "")))
         (expanded
          (cond
           ((or (string-empty-p raw) (equal raw "~"))
            home)
           ((string-prefix-p "~/" raw)
            (concat home (substring raw 1)))
           (abs-p raw)
           (t
            (concat home "/" raw))))
         (drive (and (string-match "\\`\\([A-Za-z]:\\)" expanded)
                     (match-string 1 expanded)))
         (rest (if drive (substring expanded (length drive)) expanded))
         (trailing-slash (and (> (length rest) 1)
                              (string-suffix-p "/" rest)))
         (parts (split-string rest "/" t))
         (stack nil))
    (dolist (seg parts)
      (cond
       ((equal seg ".") nil)
       ((equal seg "..") (pop stack))
       (t (push seg stack))))
    (let* ((joined (mapconcat #'identity (nreverse stack) "/"))
           (clean (if drive
                      (concat drive "/" joined)
                    (concat "/" joined))))
      (if (and trailing-slash
               (not (equal clean "/"))
               (not (and drive (string-empty-p joined))))
          (concat clean "/")
        clean))))

(defun egfx-mesh-fs--invalidate (node &optional abs-path)
  "Invalidate cached metadata for NODE (and ABS-PATH + its parent dir)."
  (if (null abs-path)
      (progn
        (clrhash egfx-mesh-fs--stat-cache)
        (clrhash egfx-mesh-fs--dir-cache))
    (let* ((clean (directory-file-name abs-path))
           (parent (directory-file-name (or (file-name-directory clean) "/"))))
      (remhash (format "%s:%s" node clean) egfx-mesh-fs--stat-cache)
      (remhash (format "%s:%s" node clean) egfx-mesh-fs--dir-cache)
      (remhash (format "%s:%s" node parent) egfx-mesh-fs--dir-cache))))

(defun egfx-mesh-fs--list-dir-cached (node abs-dir)
  "Return `vfs.list_dir' response for NODE and ABS-DIR with `1.5 s' cache."
  (let* ((clean (directory-file-name abs-dir))
         (key (format "%s:%s" node clean))
         (now (float-time))
         (hit (gethash key egfx-mesh-fs--dir-cache)))
    (if (and hit (< (- now (car hit)) egfx-mesh-fs--cache-ttl))
        (cdr hit)
      (egfx-mesh-ensure-connected t)
      (let* ((res (egfx-mesh-rpc-sync
                   "vfs.list_dir" `(("node" . ,node) ("path" . ,clean)) 10.0))
             (real-dir (directory-file-name
                        (replace-regexp-in-string
                         "\\\\" "/" (or (alist-get 'path res) clean))))
             (entries (append (alist-get 'entries res) nil)))
        (puthash key (cons now res) egfx-mesh-fs--dir-cache)
        (dolist (e entries)
          (let* ((nm (alist-get 'name e))
                 (ep (if (equal real-dir "/") (concat "/" nm) (concat real-dir "/" nm)))
                 (kd (alist-get 'kind e)))
            (puthash (format "%s:%s" node ep)
                     (cons now
                           `((exists . t)
                             (path . ,ep)
                             (is_dir . ,(equal kd "dir"))
                             (is_symlink . ,(alist-get 'is_symlink e))
                             (symlink_target . ,(alist-get 'symlink_target e))
                             (mode . ,(or (alist-get 'mode e)
                                          (if (equal kd "dir") #o755 #o644)))
                             (size . ,(or (alist-get 'size e) 0))
                             (mtime . ,(or (alist-get 'mtime e) 0.0))))
                     egfx-mesh-fs--stat-cache)))
        res))))

(defun egfx-mesh-fs--stat (node abs-path)
  "Return stat alist for ABS-PATH on NODE using short-lived cache."
  (let* ((clean (if (or (equal abs-path "/")
                        (string-match-p "\\`[A-Za-z]:/\\'" abs-path))
                    abs-path
                  (directory-file-name abs-path)))
         (key (format "%s:%s" node clean))
         (now (float-time))
         (hit (gethash key egfx-mesh-fs--stat-cache)))
    (if (and hit (< (- now (car hit)) egfx-mesh-fs--cache-ttl))
        (cdr hit)
      (egfx-mesh-ensure-connected t)
      (let* ((res (ignore-errors
                    (egfx-mesh-rpc-sync
                     "vfs.stat_batch"
                     `(("node" . ,node) ("paths" . ,(vector clean)))
                     8.0)))
             (item (car (append (alist-get 'items res) nil))))
        (when item
          (puthash key (cons now item) egfx-mesh-fs--stat-cache))
        item))))

(defun egfx-mesh-fs--mode-string (mode is-dir is-sym)
  "Format integer Unix MODE (`0o755') into 10-char `drwxr-xr-x' string."
  (let ((m (or mode (if is-dir #o755 #o644))))
    (string
     (cond (is-sym ?l) (is-dir ?d) (t ?-))
     (if (/= (logand m #o400) 0) ?r ?-)
     (if (/= (logand m #o200) 0) ?w ?-)
     (if (/= (logand m #o100) 0) ?x ?-)
     (if (/= (logand m #o040) 0) ?r ?-)
     (if (/= (logand m #o020) 0) ?w ?-)
     (if (/= (logand m #o010) 0) ?x ?-)
     (if (/= (logand m #o004) 0) ?r ?-)
     (if (/= (logand m #o002) 0) ?w ?-)
     (if (/= (logand m #o001) 0) ?x ?-))))

(defun egfx-mesh-fs--remote-owner (node)
  "Infer remote login name on NODE from cached home directory."
  (let ((hm (or (ignore-errors (egfx-mesh-fs--remote-home node)) "")))
    (cond
     ((string-match "\\`/\\(?:home\\|Users\\)/\\([^/]+\\)" hm)
      (match-string 1 hm))
     ((string-prefix-p "/root" hm) "root")
     (t (or (user-login-name) "user")))))

(defun egfx-mesh-fs--file-attributes (node abs-path &optional id-format)
  "Construct standard Emacs 11-element `file-attributes' list for ABS-PATH."
  (let ((st (egfx-mesh-fs--stat node abs-path)))
    (when (and st (eq (alist-get 'exists st) t))
      (let* ((is-dir (eq (alist-get 'is_dir st) t))
             (is-sym (eq (alist-get 'is_symlink st) t))
             (sym-t (or (alist-get 'symlink_target st) ""))
             (type-field (cond
                          ((and is-sym (not (string-empty-p sym-t))) sym-t)
                          (is-dir t)
                          (t nil)))
             (mtime (seconds-to-time (float (or (alist-get 'mtime st) 0.0))))
             (sz (or (alist-get 'size st) 0))
             (mode-str (egfx-mesh-fs--mode-string (alist-get 'mode st) is-dir is-sym))
             (uid (if (eq id-format 'string)
                      (egfx-mesh-fs--remote-owner node)
                    (user-uid)))
             (gid (if (eq id-format 'string) node (group-gid))))
        (list type-field 1 uid gid mtime mtime mtime sz mode-str nil (sxhash abs-path) 1)))))

(defun egfx-mesh-fs--format-dired-line
    (name mode is-dir is-sym sym-target size mtime &optional node human-p)
  "Format one `ls -la' line for Emacs `Dired' (`insert-directory')."
  (let* ((mstr (egfx-mesh-fs--mode-string mode is-dir is-sym))
         (sec (float (or mtime 0.0)))
         (tm (seconds-to-time sec))
         (recent-p (< (abs (- (float-time) sec)) (* 180 86400.0)))
         (tstr (let ((system-time-locale "C"))
                 (format-time-string (if recent-p "%b %e %H:%M" "%b %e  %Y") tm)))
         (owner (if node (egfx-mesh-fs--remote-owner node) (user-login-name)))
         (grp (or node "staff"))
         (sz-str (if human-p
                     (format "%7s" (file-size-human-readable (or size 0)))
                   (format "%9d" (or size 0))))
         (tail (if (and is-sym (stringp sym-target) (not (string-empty-p sym-target)))
                   (format "%s -> %s" name sym-target)
                 name)))
    (format "  %s  1 %-9s %-7s %s %s %s\n" mstr owner grp sz-str tstr tail)))

(defun egfx-mesh-fs--rpc-or-exec (node method params fallback-sh &optional timeout)
  "Call VFS METHOD on NODE, falling back to `exec.once' FALLBACK-SH on older peers."
  (condition-case err
      (egfx-mesh-rpc-sync method params (or timeout 10.0))
    (error
     (let ((msg (error-message-string err)))
       (if (string-match-p "未知 RPC 方法\\|Unknown\\|method" msg)
           (let ((res (egfx-mesh-rpc-sync
                       "exec.once"
                       `(("node" . ,node)
                         ("command" . ,fallback-sh)
                         ("cwd" . "/")
                         ("timeout_sec" . ,(float (or timeout 10.0))))
                       (+ (float (or timeout 10.0)) 3.0))))
             (unless (= (or (alist-get 'exit_code res) 0) 0)
               (error "Remote %s failed: %s"
                      method (string-trim (or (alist-get 'stderr res) ""))))
             res)
         (signal (car err) (cdr err)))))))

(defun egfx-mesh-fs--call-real (operation args)
  "Invoke standard Emacs handler for OPERATION and ARGS bypassing Mesh & Tramp."
  (let* ((has-mesh (cl-some (lambda (a)
                              (and (stringp a) (string-prefix-p "/mesh:" a)))
                            args))
         (blocked (if has-mesh
                      '(egfx-mesh-file-name-handler
                        tramp-file-name-handler
                        tramp-completion-file-name-handler
                        tramp-autoload-file-name-handler)
                    '(egfx-mesh-file-name-handler)))
         (inhibit-file-name-handlers
          (append blocked
                  (and (eq inhibit-file-name-operation operation)
                       inhibit-file-name-handlers)))
         (inhibit-file-name-operation operation))
    (apply operation args)))

;; ---------------------------------------------------------------------------
;; Complete Emacs `file-name-handler-alist' Implementation
;; ---------------------------------------------------------------------------

(defun egfx-mesh-file-name-handler (operation &rest args)
  "Emacs `file-name-handler-alist' dispatcher for `/mesh:<host>:<path>'."
  (pcase operation
    ('file-remote-p
     (let* ((fn (nth 0 args))
            (id (nth 1 args))
            (parsed (egfx-mesh-fs--parse fn)))
       (cond
        ((null parsed) nil)
        ((equal (car parsed) "local") nil)
        ((eq id 'method) "mesh")
        ((eq id 'user) nil)
        ((eq id 'host) (car parsed))
        ((eq id 'localname) (egfx-mesh-fs--normalize-localname (car parsed) (cdr parsed)))
        (t (format "/mesh:%s:" (car parsed))))))

    ('expand-file-name
     (let* ((name (nth 0 args))
            (def-dir (or (nth 1 args) default-directory))
            (p-name (egfx-mesh-fs--parse name))
            (p-dir (egfx-mesh-fs--parse def-dir)))
       (cond
        (p-name
         (let ((nd (car p-name))
               (ln (cdr p-name)))
           (if (equal nd "local")
               (expand-file-name (if (string-empty-p ln) "~" ln))
             (format "/mesh:%s:%s" nd (egfx-mesh-fs--normalize-localname nd ln)))))
        ((and p-dir (not (file-name-absolute-p name)) (not (string-prefix-p "~" name)))
         (let* ((nd (car p-dir))
                (base (file-name-as-directory
                       (egfx-mesh-fs--normalize-localname nd (cdr p-dir)))))
           (if (equal nd "local")
               (expand-file-name name base)
             (format "/mesh:%s:%s"
                     nd (egfx-mesh-fs--normalize-localname nd (concat base name))))))
        ((and p-dir (string-prefix-p "~" name))
         (egfx-mesh-fs--call-real 'expand-file-name (list name "/")))
        (t
         (let ((default-directory
                (if p-dir "/" (or def-dir default-directory))))
           (egfx-mesh-fs--call-real operation (list name default-directory)))))))

    ('file-truename
     (let* ((fn (nth 0 args))
            (parsed (egfx-mesh-fs--parse fn)))
       (if parsed
           (expand-file-name fn)
         (egfx-mesh-fs--call-real operation args))))

    ('file-name-directory
     (let* ((fn (nth 0 args))
            (parsed (egfx-mesh-fs--parse fn)))
       (if (not parsed)
           (egfx-mesh-fs--call-real operation args)
         (let* ((nd (car parsed))
                (ln (egfx-mesh-fs--normalize-localname nd (cdr parsed)))
                (d (file-name-directory ln)))
           (format "/mesh:%s:%s" nd (or d "/"))))))

    ('file-name-nondirectory
     (let* ((fn (nth 0 args))
            (parsed (egfx-mesh-fs--parse fn)))
       (if (not parsed)
           (egfx-mesh-fs--call-real operation args)
         (file-name-nondirectory (cdr parsed)))))

    ('file-name-as-directory
     (let* ((fn (nth 0 args))
            (parsed (egfx-mesh-fs--parse fn)))
       (if (not parsed)
           (egfx-mesh-fs--call-real operation args)
         (let* ((nd (car parsed))
                (ln (egfx-mesh-fs--normalize-localname nd (cdr parsed))))
           (format "/mesh:%s:%s" nd (file-name-as-directory ln))))))

    ('directory-file-name
     (let* ((fn (nth 0 args))
            (parsed (egfx-mesh-fs--parse fn)))
       (if (not parsed)
           (egfx-mesh-fs--call-real operation args)
         (let* ((nd (car parsed))
                (ln (egfx-mesh-fs--normalize-localname nd (cdr parsed))))
           (format "/mesh:%s:%s"
                   nd (if (or (equal ln "/")
                              (string-match-p "\\`[A-Za-z]:/\\'" ln))
                          ln
                        (directory-file-name ln)))))))

    ('substitute-in-file-name
     (let ((fn (nth 0 args)))
       (if (egfx-mesh-fs--parse fn)
           fn
         (egfx-mesh-fs--call-real operation args))))

    ('unhandled-file-name-directory
     temporary-file-directory)

    ('vc-registered
     nil)

    ('find-backup-file-name
     nil)

    ('make-auto-save-file-name
     (let* ((parsed (egfx-mesh-fs--parse (or buffer-file-name "")))
            (dir (expand-file-name "autosave" egfx-mesh-shadow-directory)))
       (make-directory dir t)
       (if parsed
           (expand-file-name
            (format "#%s!%s#"
                    (car parsed)
                    (replace-regexp-in-string "[/\\\\:]" "!" (cdr parsed)))
            dir)
         (egfx-mesh-fs--call-real operation args))))

    ((or 'file-exists-p 'file-readable-p)
     (let ((parsed (egfx-mesh-fs--parse (nth 0 args))))
       (if (not parsed)
           (egfx-mesh-fs--call-real operation args)
         (let* ((nd (car parsed))
                (ln (egfx-mesh-fs--normalize-localname nd (cdr parsed)))
                (st (egfx-mesh-fs--stat nd ln)))
           (not (null (and st (eq (alist-get 'exists st) t))))))))

    ('file-writable-p
     (let ((parsed (egfx-mesh-fs--parse (nth 0 args))))
       (if parsed t (egfx-mesh-fs--call-real operation args))))

    ('file-executable-p
     (let ((parsed (egfx-mesh-fs--parse (nth 0 args))))
       (if (not parsed)
           (egfx-mesh-fs--call-real operation args)
         (let* ((nd (car parsed))
                (ln (egfx-mesh-fs--normalize-localname nd (cdr parsed)))
                (st (egfx-mesh-fs--stat nd ln)))
           (and st (eq (alist-get 'exists st) t)
                (or (eq (alist-get 'is_dir st) t)
                    (/= (logand (or (alist-get 'mode st) 0) #o111) 0)))))))

    ('file-directory-p
     (let ((parsed (egfx-mesh-fs--parse (nth 0 args))))
       (if (not parsed)
           (egfx-mesh-fs--call-real operation args)
         (let* ((nd (car parsed))
                (ln (egfx-mesh-fs--normalize-localname nd (cdr parsed)))
                (st (egfx-mesh-fs--stat nd ln)))
           (not (null (and st (eq (alist-get 'exists st) t)
                           (eq (alist-get 'is_dir st) t))))))))

    ('file-regular-p
     (let ((parsed (egfx-mesh-fs--parse (nth 0 args))))
       (if (not parsed)
           (egfx-mesh-fs--call-real operation args)
         (let* ((nd (car parsed))
                (ln (egfx-mesh-fs--normalize-localname nd (cdr parsed)))
                (st (egfx-mesh-fs--stat nd ln)))
           (not (null (and st (eq (alist-get 'exists st) t)
                           (not (eq (alist-get 'is_dir st) t))
                           (not (eq (alist-get 'is_symlink st) t)))))))))

    ('file-symlink-p
     (let ((parsed (egfx-mesh-fs--parse (nth 0 args))))
       (if (not parsed)
           (egfx-mesh-fs--call-real operation args)
         (let* ((nd (car parsed))
                (ln (egfx-mesh-fs--normalize-localname nd (cdr parsed)))
                (st (egfx-mesh-fs--stat nd ln)))
           (and st (eq (alist-get 'is_symlink st) t)
                (or (alist-get 'symlink_target st) t))))))

    ('file-attributes
     (let ((parsed (egfx-mesh-fs--parse (nth 0 args))))
       (if (not parsed)
           (egfx-mesh-fs--call-real operation args)
         (egfx-mesh-fs--file-attributes
          (car parsed)
          (egfx-mesh-fs--normalize-localname (car parsed) (cdr parsed))
          (nth 1 args)))))

    ('file-modes
     (let ((parsed (egfx-mesh-fs--parse (nth 0 args))))
       (if (not parsed)
           (egfx-mesh-fs--call-real operation args)
         (let* ((nd (car parsed))
                (ln (egfx-mesh-fs--normalize-localname nd (cdr parsed)))
                (st (egfx-mesh-fs--stat nd ln)))
           (and st (eq (alist-get 'exists st) t)
                (or (alist-get 'mode st)
                    (if (eq (alist-get 'is_dir st) t) #o755 #o644)))))))

    ('set-file-modes
     (let* ((fn (nth 0 args))
            (mode (nth 1 args))
            (parsed (egfx-mesh-fs--parse fn)))
       (if (not parsed)
           (egfx-mesh-fs--call-real operation args)
         (let* ((nd (car parsed))
                (ln (egfx-mesh-fs--normalize-localname nd (cdr parsed))))
           (egfx-mesh-ensure-connected t)
           (egfx-mesh-fs--rpc-or-exec
            nd "vfs.chmod"
            `(("node" . ,nd) ("path" . ,ln) ("mode" . ,mode))
            (format "chmod %o %s" (logand mode #o7777) (shell-quote-argument ln))
            8.0)
           (egfx-mesh-fs--invalidate nd ln)
           nil))))

    ('file-newer-than-file-p
     (let* ((f1 (nth 0 args))
            (f2 (nth 1 args))
            (a1 (file-attributes f1))
            (a2 (file-attributes f2)))
       (cond
        ((null a1) nil)
        ((null a2) t)
        (t (time-less-p (nth 5 a2) (nth 5 a1))))))

    ((or 'verify-visited-file-modtime 'set-visited-file-modtime)
     t)

    ('directory-files
     (let* ((dir (nth 0 args))
            (full (nth 1 args))
            (match (nth 2 args))
            (nosort (nth 3 args))
            (count (nth 4 args))
            (parsed (egfx-mesh-fs--parse dir)))
       (if (not parsed)
           (egfx-mesh-fs--call-real operation args)
         (let* ((nd (car parsed))
                (ln (directory-file-name
                     (egfx-mesh-fs--normalize-localname nd (cdr parsed))))
                (res (egfx-mesh-fs--list-dir-cached nd ln))
                (names (append '("." "..")
                               (mapcar (lambda (e) (alist-get 'name e))
                                       (append (alist-get 'entries res) nil))))
                (filtered (if match
                              (cl-remove-if-not (lambda (n) (string-match-p match n)) names)
                            names))
                (sorted (if nosort filtered (sort filtered #'string<)))
                (limited (if (and (integerp count) (> count 0))
                             (seq-take sorted count)
                           sorted)))
           (if full
               (mapcar (lambda (n)
                         (cond
                          ((equal n ".") (format "/mesh:%s:%s/." nd (if (equal ln "/") "" ln)))
                          ((equal n "..") (format "/mesh:%s:%s/.." nd (if (equal ln "/") "" ln)))
                          (t (format "/mesh:%s:%s/%s" nd (if (equal ln "/") "" ln) n))))
                       limited)
             limited)))))

    ('directory-files-and-attributes
     (let* ((dir (nth 0 args))
            (full (nth 1 args))
            (match (nth 2 args))
            (nosort (nth 3 args))
            (id-fmt (nth 4 args))
            (count (nth 5 args))
            (files (directory-files dir nil match nosort count))
            (parsed (egfx-mesh-fs--parse dir)))
       (if (not parsed)
           (egfx-mesh-fs--call-real operation args)
         (let* ((nd (car parsed))
                (ln (directory-file-name
                     (egfx-mesh-fs--normalize-localname nd (cdr parsed)))))
           (mapcar (lambda (n)
                     (let* ((ap (cond
                                 ((equal n ".") ln)
                                 ((equal n "..")
                                  (directory-file-name (or (file-name-directory ln) "/")))
                                 (t (concat (if (equal ln "/") "" ln) "/" n))))
                            (key (if full (format "/mesh:%s:%s" nd ap) n)))
                       (cons key (egfx-mesh-fs--file-attributes nd ap id-fmt))))
                   files)))))

    ('file-name-all-completions
     (let* ((file (nth 0 args))
            (dir (nth 1 args))
            (parsed (egfx-mesh-fs--parse dir)))
       (cond
        ((and (stringp dir) (equal dir "/mesh:"))
         (all-completions
          file
          (mapcar (lambda (n) (concat n ":"))
                  (egfx-mesh--live-node-names))))
        ((not parsed)
         (egfx-mesh-fs--call-real operation args))
        (t
         (let* ((nd (car parsed))
                (ln (directory-file-name
                     (egfx-mesh-fs--normalize-localname nd (cdr parsed))))
                (res (ignore-errors (egfx-mesh-fs--list-dir-cached nd ln)))
                (cands (cons "./"
                             (cons "../"
                                   (mapcar (lambda (e)
                                             (let ((nm (alist-get 'name e))
                                                   (kd (alist-get 'kind e)))
                                               (if (equal kd "dir") (concat nm "/") nm)))
                                           (append (alist-get 'entries res) nil))))))
           (all-completions file cands))))))

    ('file-name-completion
     (let* ((file (nth 0 args))
            (dir (nth 1 args))
            (pred (nth 2 args))
            (all (file-name-all-completions file dir)))
       (try-completion file all pred)))

    ('insert-directory
     (let* ((file (nth 0 args))
            (switches (or (nth 1 args) "-la"))
            (_wildcard (nth 2 args))
            (full-dir-p (nth 3 args))
            (parsed (egfx-mesh-fs--parse file)))
       (if (not parsed)
           (egfx-mesh-fs--call-real operation args)
         (let* ((nd (car parsed))
                (ln (egfx-mesh-fs--normalize-localname nd (cdr parsed)))
                (human-p (and (stringp switches) (string-match-p "h" switches))))
           ;; Always refresh directory cache on explicit Dired listing / `g' revert!
           (egfx-mesh-fs--invalidate nd ln)
           (if (not full-dir-p)
               (let ((st (egfx-mesh-fs--stat nd ln)))
                 (when (and st (eq (alist-get 'exists st) t))
                   (insert (egfx-mesh-fs--format-dired-line
                            (file-name-nondirectory (directory-file-name ln))
                            (alist-get 'mode st)
                            (eq (alist-get 'is_dir st) t)
                            (eq (alist-get 'is_symlink st) t)
                            (alist-get 'symlink_target st)
                            (alist-get 'size st)
                            (alist-get 'mtime st)
                            nd human-p))))
             (let* ((res (egfx-mesh-fs--list-dir-cached nd ln))
                    (entries (append (alist-get 'entries res) nil))
                    (show-dots (or (not (stringp switches))
                                   (string-match-p "a" switches)))
                    (total 0))
               (dolist (e entries)
                 (setq total (+ total (or (alist-get 'size e) 0))))
               (insert (format "  total %d\n" (ceiling (/ (float total) 1024.0))))
               (when show-dots
                 (insert (egfx-mesh-fs--format-dired-line
                          "." #o755 t nil nil 4096 (float-time) nd human-p))
                 (insert (egfx-mesh-fs--format-dired-line
                          ".." #o755 t nil nil 4096 (float-time) nd human-p)))
               (dolist (e entries)
                 (let ((nm (alist-get 'name e)))
                   (when (or show-dots (not (string-prefix-p "." nm)))
                     (insert (egfx-mesh-fs--format-dired-line
                              nm
                              (alist-get 'mode e)
                              (equal (alist-get 'kind e) "dir")
                              (eq (alist-get 'is_symlink e) t)
                              (alist-get 'symlink_target e)
                              (alist-get 'size e)
                              (alist-get 'mtime e)
                              nd human-p)))))))))))

    ('insert-file-contents
     (let* ((filename (nth 0 args))
            (visit (nth 1 args))
            (beg (nth 2 args))
            (end (nth 3 args))
            (replace (nth 4 args))
            (parsed (egfx-mesh-fs--parse filename)))
       (if (not parsed)
           (egfx-mesh-fs--call-real operation args)
         (let* ((nd (car parsed))
                (ln (egfx-mesh-fs--normalize-localname nd (cdr parsed)))
                (canon (format "/mesh:%s:%s" nd ln))
                (_ (egfx-mesh-ensure-connected t))
                (res (egfx-mesh-rpc-sync
                      "vfs.read" `(("node" . ,nd) ("path" . ,ln)) 15.0))
                (exists (eq (alist-get 'exists res) t))
                (raw-str
                 (cond
                  ((not exists)
                   (if visit
                       ""
                     (signal 'file-missing
                             (list "Opening remote Mesh file" "No such file" canon))))
                  ((equal (alist-get 'encoding res) "base64")
                   (base64-decode-string (or (alist-get 'content_b64 res) "")))
                  (t
                   (or (alist-get 'text res) ""))))
                (sliced (if (or beg end)
                            (let* ((bytes (encode-coding-string raw-str 'utf-8))
                                   (b (max 0 (or beg 0)))
                                   (e (min (length bytes) (or end (length bytes)))))
                              (decode-coding-string (substring bytes b (max b e)) 'utf-8))
                          raw-str))
                (ins-pt (point)))
           (when replace
             (delete-region (point-min) (point-max))
             (setq ins-pt (point-min)))
           (save-excursion
             (goto-char ins-pt)
             (insert sliced))
           (when visit
             (setq buffer-file-name canon
                   default-directory (file-name-directory canon))
             (set-buffer-modified-p nil))
           (list canon (length sliced))))))

    ('write-region
     (let* ((start (nth 0 args))
            (end (nth 1 args))
            (filename (nth 2 args))
            (append-p (nth 3 args))
            (visit (nth 4 args))
            (parsed (egfx-mesh-fs--parse filename)))
       (if (not parsed)
           (egfx-mesh-fs--call-real operation args)
         (let* ((nd (car parsed))
                (ln (egfx-mesh-fs--normalize-localname nd (cdr parsed)))
                (canon (format "/mesh:%s:%s" nd ln))
                (chunk (cond
                        ((stringp start) start)
                        ((null start) (buffer-substring-no-properties (point-min) (point-max)))
                        (t (buffer-substring-no-properties start end))))
                (_ (egfx-mesh-ensure-connected t))
                (full-txt
                 (if (not append-p)
                     chunk
                   (let* ((old (ignore-errors
                                 (egfx-mesh-rpc-sync
                                  "vfs.read" `(("node" . ,nd) ("path" . ,ln)) 10.0)))
                          (prev (if (and old (eq (alist-get 'exists old) t))
                                    (or (alist-get 'text old) "")
                                  "")))
                     (concat prev chunk)))))
           (egfx-mesh-rpc-sync
            "vfs.write_atomic"
            `(("node" . ,nd)
              ("path" . ,ln)
              ("text" . ,full-txt)
              ("force" . t))
            15.0)
           (egfx-mesh-fs--invalidate nd ln)
           (when (or (eq visit t) (stringp visit))
             (when (stringp visit)
               (setq canon visit))
             (setq buffer-file-name canon)
             (set-buffer-modified-p nil)
             (unless (memq visit '(no-message silent))
               (message "Wrote %s" canon)))
           nil))))

    ('make-directory
     (let* ((dir (nth 0 args))
            (parents (nth 1 args))
            (parsed (egfx-mesh-fs--parse dir)))
       (if (not parsed)
           (egfx-mesh-fs--call-real operation args)
         (let* ((nd (car parsed))
                (ln (egfx-mesh-fs--normalize-localname nd (cdr parsed))))
           (egfx-mesh-ensure-connected t)
           (egfx-mesh-fs--rpc-or-exec
            nd "vfs.mkdir"
            `(("node" . ,nd) ("path" . ,ln) ("parents" . ,(if parents t :json-false)))
            (format "mkdir %s %s" (if parents "-p" "") (shell-quote-argument ln))
            10.0)
           (egfx-mesh-fs--invalidate nd ln)
           nil))))

    ('delete-file
     (let* ((fn (nth 0 args))
            (parsed (egfx-mesh-fs--parse fn)))
       (if (not parsed)
           (egfx-mesh-fs--call-real operation args)
         (let* ((nd (car parsed))
                (ln (egfx-mesh-fs--normalize-localname nd (cdr parsed))))
           (egfx-mesh-ensure-connected t)
           (egfx-mesh-fs--rpc-or-exec
            nd "vfs.delete"
            `(("node" . ,nd) ("path" . ,ln) ("recursive" . :json-false))
            (format "rm -f %s" (shell-quote-argument ln))
            10.0)
           (egfx-mesh-fs--invalidate nd ln)
           nil))))

    ('delete-directory
     (let* ((dir (nth 0 args))
            (rec (nth 1 args))
            (parsed (egfx-mesh-fs--parse dir)))
       (if (not parsed)
           (egfx-mesh-fs--call-real operation args)
         (let* ((nd (car parsed))
                (ln (egfx-mesh-fs--normalize-localname nd (cdr parsed))))
           (egfx-mesh-ensure-connected t)
           (egfx-mesh-fs--rpc-or-exec
            nd "vfs.delete"
            `(("node" . ,nd) ("path" . ,ln) ("recursive" . ,(if rec t :json-false)))
            (format "rm %s %s" (if rec "-rf" "-d") (shell-quote-argument ln))
            15.0)
           (egfx-mesh-fs--invalidate nd ln)
           nil))))

    ('rename-file
     (let* ((src (nth 0 args))
            (dst (nth 1 args))
            (ok-if-exists (nth 2 args))
            (p-src (egfx-mesh-fs--parse src))
            (p-dst (egfx-mesh-fs--parse dst)))
       (when (file-directory-p dst)
         (setq dst (expand-file-name (file-name-nondirectory (directory-file-name src)) dst))
         (setq p-dst (egfx-mesh-fs--parse dst)))
       (cond
        ((and p-src p-dst (equal (car p-src) (car p-dst)))
         (let* ((nd (car p-src))
                (s-ln (egfx-mesh-fs--normalize-localname nd (cdr p-src)))
                (d-ln (egfx-mesh-fs--normalize-localname nd (cdr p-dst))))
           (egfx-mesh-ensure-connected t)
           (egfx-mesh-fs--rpc-or-exec
            nd "vfs.rename"
            `(("node" . ,nd)
              ("from" . ,s-ln)
              ("to" . ,d-ln)
              ("overwrite" . ,(if ok-if-exists t :json-false)))
            (format "mv %s %s %s"
                    (if ok-if-exists "-f" "-n")
                    (shell-quote-argument s-ln)
                    (shell-quote-argument d-ln))
            15.0)
           (egfx-mesh-fs--invalidate nd s-ln)
           (egfx-mesh-fs--invalidate nd d-ln)
           nil))
        ((or p-src p-dst)
         (copy-file src dst ok-if-exists t)
         (if (file-directory-p src)
             (delete-directory src t)
           (delete-file src)))
        (t
         (egfx-mesh-fs--call-real operation args)))))

    ('copy-file
     (let* ((src (nth 0 args))
            (dst (nth 1 args))
            (ok-if-exists (nth 2 args))
            (p-src (egfx-mesh-fs--parse src))
            (p-dst (egfx-mesh-fs--parse dst)))
       (when (file-directory-p dst)
         (setq dst (expand-file-name (file-name-nondirectory (directory-file-name src)) dst))
         (setq p-dst (egfx-mesh-fs--parse dst)))
       (when (and (not ok-if-exists) (file-exists-p dst))
         (signal 'file-already-exists (list "File already exists" dst)))
       (if (not (or p-src p-dst))
           (egfx-mesh-fs--call-real operation args)
         (egfx-mesh-ensure-connected t)
         (let ((b64
                (if p-src
                    (let* ((nd (car p-src))
                           (ln (egfx-mesh-fs--normalize-localname nd (cdr p-src)))
                           (r (egfx-mesh-rpc-sync
                               "vfs.read" `(("node" . ,nd) ("path" . ,ln)) 15.0)))
                      (if (equal (alist-get 'encoding r) "base64")
                          (or (alist-get 'content_b64 r) "")
                        (base64-encode-string
                         (encode-coding-string (or (alist-get 'text r) "") 'utf-8) t)))
                  (with-temp-buffer
                    (set-buffer-multibyte nil)
                    (insert-file-contents-literally src)
                    (base64-encode-string (buffer-string) t)))))
           (if p-dst
               (let* ((nd (car p-dst))
                      (ln (egfx-mesh-fs--normalize-localname nd (cdr p-dst))))
                 (egfx-mesh-rpc-sync
                  "vfs.write_atomic"
                  `(("node" . ,nd)
                    ("path" . ,ln)
                    ("content_b64" . ,b64)
                    ("force" . t))
                  15.0)
                 (egfx-mesh-fs--invalidate nd ln))
             (make-directory (file-name-directory (expand-file-name dst)) t)
             (with-temp-file dst
               (set-buffer-multibyte nil)
               (insert (base64-decode-string b64))))
           nil))))

    ('file-local-copy
     (let* ((fn (nth 0 args))
            (parsed (egfx-mesh-fs--parse fn)))
       (if (not parsed)
           (egfx-mesh-fs--call-real operation args)
         (let ((tmp (make-temp-file "egfx-mesh-" nil
                                    (and (file-name-extension fn)
                                         (concat "." (file-name-extension fn))))))
           (copy-file fn tmp t)
           tmp))))

    ('process-file
     (let* ((program (nth 0 args))
            (infile (nth 1 args))
            (destination (nth 2 args))
            (display (nth 3 args))
            (prog-args (nthcdr 4 args))
            (parsed (egfx-mesh-fs--parse default-directory)))
       (ignore infile)
       (if (not parsed)
           (egfx-mesh-fs--call-real operation args)
         (let* ((nd (car parsed))
                (cwd (egfx-mesh-fs--normalize-localname nd (cdr parsed)))
                (cmdline (mapconcat #'shell-quote-argument (cons program prog-args) " "))
                (_ (egfx-mesh-ensure-connected t))
                (res (egfx-mesh-rpc-sync
                      "exec.once"
                      `(("node" . ,nd)
                        ("cwd" . ,cwd)
                        ("command" . ,cmdline)
                        ("timeout_sec" . 30.0))
                      35.0))
                (out (concat (or (alist-get 'stdout res) "")
                             (if (eq (cdr-safe destination) nil)
                                 ""
                               (or (alist-get 'stderr res) ""))))
                (dst-buf (cond
                          ((bufferp destination) destination)
                          ((eq destination t) (current-buffer))
                          ((and (consp destination) (bufferp (car destination))) (car destination))
                          ((and (consp destination) (eq (car destination) t)) (current-buffer))
                          ((stringp destination) (get-buffer-create destination))
                          (t nil))))
           (when (and dst-buf (not (string-empty-p out)))
             (with-current-buffer dst-buf
               (insert out)
               (when display (redisplay))))
           (or (alist-get 'exit_code res) 0)))))

    (_
     (egfx-mesh-fs--call-real operation args))))

(defun egfx-mesh-fs--install-handler (&rest _)
  "Keep `egfx-mesh-file-name-handler' ahead of Tramp in `file-name-handler-alist'."
  (setq file-name-handler-alist
        (cons '("\\`/mesh:" . egfx-mesh-file-name-handler)
              (rassq-delete-all 'egfx-mesh-file-name-handler
                                file-name-handler-alist))))

(defun egfx-mesh-fs--not-tramp-p (orig-fn name)
  "Ensure `tramp-tramp-file-p' never claims `/mesh:...' file names."
  (and (not (and (stringp name) (string-prefix-p "/mesh:" name)))
       (funcall orig-fn name)))

(egfx-mesh-fs--install-handler)
(with-eval-after-load 'tramp
  (egfx-mesh-fs--install-handler)
  (when (fboundp 'tramp-tramp-file-p)
    (advice-add 'tramp-tramp-file-p :around #'egfx-mesh-fs--not-tramp-p))
  (when (fboundp 'tramp-register-file-name-handlers)
    (advice-add 'tramp-register-file-name-handlers
                :after #'egfx-mesh-fs--install-handler)))

;; ---------------------------------------------------------------------------
;; Public Commands (`egfx-mesh-dired', `egfx-mesh-find-file', `egfx-mesh-rg')
;; ---------------------------------------------------------------------------

(defun egfx-mesh-fs--default-node-dir (node)
  "Resolve best initial directory on NODE from its active terminal `cwd' or `~'."
  (let ((found nil))
    (dolist (b (buffer-list))
      (when (and (null found) (buffer-live-p b))
        (with-current-buffer b
          (when (and (boundp 'egfx-mesh-term--node)
                     (equal (symbol-value 'egfx-mesh-term--node) node)
                     (boundp 'egfx-mesh-term--cwd)
                     (stringp (symbol-value 'egfx-mesh-term--cwd))
                     (not (string-empty-p (symbol-value 'egfx-mesh-term--cwd))))
            (setq found (symbol-value 'egfx-mesh-term--cwd))))))
    (or found "~")))

(defun egfx-mesh-dired (&optional node dir)
  "Open native Emacs `Dired' on NODE (`\"local\"' or remote host) at DIR."
  (interactive
   (let* ((nd (egfx-mesh-current-node))
          (def (egfx-mesh-fs--default-node-dir nd)))
     (list nd (if current-prefix-arg
                  (read-string (format "Dired directory on %s [%s]: " nd def) nil nil def)
                def))))
  (let* ((eff-node (if (or (null node) (string-empty-p node))
                       (egfx-mesh-current-node)
                     node))
         (eff-dir (or dir (egfx-mesh-fs--default-node-dir eff-node)))
         (target (egfx-mesh-remote-path eff-node eff-dir)))
    (dired target)))

(defun egfx-mesh-find-file (node path &optional line col)
  "Open local or remote `/mesh:NODE:PATH' directly in Emacs and jump to LINE:COL."
  (interactive
   (let* ((nd (egfx-mesh-current-node))
          (init (file-name-as-directory
                 (egfx-mesh-remote-path nd (egfx-mesh-fs--default-node-dir nd)))))
     (list nd (read-file-name (format "Find file [%s]: " nd) init) nil nil)))
  (let* ((eff-node (if (or (null node) (string-empty-p node)) "local" node))
         (target (if (or (egfx-mesh-fs--parse path) (equal eff-node "local"))
                     (expand-file-name path)
                   (egfx-mesh-remote-path eff-node path)))
         (buf (find-file target)))
    (when (integerp line)
      (goto-char (point-min))
      (forward-line (1- (max 1 line)))
      (when (integerp col)
        (move-to-column (max 0 (1- col)))))
    buf))

(defun egfx-mesh-open-files (&optional node)
  "Return open local or `/mesh:NODE:...' file buffers, filtered to NODE."
  (let ((items nil))
    (dolist (b (buffer-list))
      (when (buffer-live-p b)
        (with-current-buffer b
          (when (and buffer-file-name (not (string-prefix-p " " (buffer-name b))))
            (let ((parsed (egfx-mesh-fs--parse buffer-file-name)))
              (cond
               (parsed
                (when (or (null node) (equal (car parsed) node))
                  (push (list :node (car parsed)
                              :path (cdr parsed)
                              :name (file-name-nondirectory (cdr parsed))
                              :state (if (buffer-modified-p b) 'dirty 'synced)
                              :live t
                              :buffer b)
                        items)))
               ((or (null node) (equal node "local"))
                (let ((lp (expand-file-name buffer-file-name)))
                  (push (list :node "local"
                              :path lp
                              :name (file-name-nondirectory lp)
                              :state (if (buffer-modified-p b) 'dirty 'synced)
                              :live t
                              :buffer b)
                        items)))))))))
    (nreverse items)))

;; Compatibility aliases kept for existing callers
(defvar egfx-mesh-file-mode-map (make-sparse-keymap)
  "Compatibility keymap variable for `egfx-mesh-file-mode'.")

(define-minor-mode egfx-mesh-file-mode
  "Compatibility minor mode (superseded by `/mesh:<host>:<path>' handler)."
  :lighter ""
  :keymap egfx-mesh-file-mode-map)

(defun egfx-mesh-file-push (&optional force)
  "Save current `/mesh:<host>:<path>' buffer to its remote host."
  (interactive "P")
  (ignore force)
  (save-buffer))

(defun egfx-mesh-file-pull ()
  "Revert current `/mesh:<host>:<path>' buffer from its remote host."
  (interactive)
  (revert-buffer t t t))

(defun egfx-mesh-fs-flush-queue ()
  "Compatibility no-op (writes now execute directly via `write-region')."
  (interactive)
  0)

(defun egfx-mesh-file-show ()
  "Project current local or `/mesh:<host>:<path>' file into 120 FPS browser."
  (interactive)
  (unless buffer-file-name
    (user-error "Buffer is not visiting a file"))
  (when (buffer-modified-p) (save-buffer))
  (if-let* ((parsed (egfx-mesh-fs--parse buffer-file-name)))
      (egfx-mesh-show (cdr parsed) (car parsed))
    (egfx-mesh-show buffer-file-name "local")))

(defun egfx-mesh-file-beam (&optional dst-node dst-path)
  "Copy current file to DST-NODE via `/mesh:<dst-node>:<dst-path>'."
  (interactive)
  (unless buffer-file-name
    (user-error "Buffer is not visiting a file"))
  (when (buffer-modified-p) (save-buffer))
  (let* ((parsed (egfx-mesh-fs--parse buffer-file-name))
         (src-node (if parsed (car parsed) "local"))
         (all (egfx-mesh--live-node-names))
         (others (remove src-node all)))
    (unless others
      (user-error "Connect at least one other machine first"))
    (let* ((dn (or dst-node
                   (completing-read "Copy file to machine: " others nil t nil nil (car others))))
           (dp (or dst-path
                   (concat "~/" (file-name-nondirectory buffer-file-name)))))
      (copy-file buffer-file-name (egfx-mesh-remote-path dn dp) t)
      (message "Copied -> /mesh:%s:%s" dn dp))))

;; ---------------------------------------------------------------------------
;; Cross-Node Project Ripgrep (`egfx-mesh-rg')
;; ---------------------------------------------------------------------------

(defvar-local egfx-mesh-search--node "local")

(defun egfx-mesh-search-visit ()
  "Open the search hit at point via `egfx-mesh-find-file' at exact `line:col'."
  (interactive)
  (let ((hit (get-text-property (line-beginning-position) 'egfx-mesh-hit))
        (node egfx-mesh-search--node))
    (unless hit
      (user-error "No search result on this line"))
    (egfx-mesh-find-file node
                         (alist-get 'path hit)
                         (alist-get 'line hit)
                         (alist-get 'col hit))))

(defvar egfx-mesh-search-mode-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map special-mode-map)
    (define-key map (kbd "RET") #'egfx-mesh-search-visit)
    (define-key map (kbd "m") #'egfx-mesh)
    (define-key map (kbd "j") #'next-line)
    (define-key map (kbd "k") #'previous-line)
    map)
  "Keymap active in `egfx-mesh-search-mode' buffers.")

(define-derived-mode egfx-mesh-search-mode special-mode "Mesh-Search"
  "Major mode for navigating remote and local Mesh `ripgrep' results."
  (setq truncate-lines t))

(defun egfx-mesh-rg (query &optional node dir glob)
  "Search QUERY inside DIR on NODE (`ripgrep' + pure-Rust fallback)."
  (interactive
   (let* ((nd (egfx-mesh--target-node "Search code on node"))
          (q (string-trim (read-string (format "Search code on %s: " nd))))
          (def-d (egfx-mesh-fs--default-node-dir nd))
          (d (read-string (format "Directory on %s [%s]: " nd def-d) nil nil def-d)))
     (when (string-empty-p q)
       (user-error "Search query cannot be empty"))
     (list q nd d nil)))
  (let* ((eff-node (or node "local"))
         (eff-dir (let ((parsed (egfx-mesh-fs--parse dir)))
                    (cond
                     (parsed (cdr parsed))
                     ((and (stringp dir) (not (string-empty-p dir))) dir)
                     (t (egfx-mesh-fs--default-node-dir eff-node)))))
         (res (egfx-mesh-rpc-sync
               "vfs.search"
               `(("node" . ,eff-node)
                 ("root" . ,eff-dir)
                 ("query" . ,query)
                 ("glob" . ,(or glob ""))
                 ("limit" . 150))
               12.0))
         (hits (append (alist-get 'hits res) nil)))
    (when (called-interactively-p 'any)
      (let ((buf (get-buffer-create "*Mesh Search*")))
        (with-current-buffer buf
          (let ((inhibit-read-only t))
            (erase-buffer)
            (egfx-mesh-search-mode)
            (setq egfx-mesh-search--node eff-node)
            (insert (propertize
                     (format "Mesh Search [%s:%s] \"%s\" (%d hits, engine=%s)\n"
                             eff-node eff-dir query (length hits)
                             (or (alist-get 'engine res) "rg"))
                     'face 'bold))
            (insert (make-string 80 ?=) "\n")
            (if (null hits)
                (insert "  (no matches found)\n")
              (dolist (h hits)
                (let ((start (point)))
                  (insert (propertize (format "%s:%s:%s: "
                                              (or (alist-get 'rel_path h)
                                                  (alist-get 'path h) "")
                                              (or (alist-get 'line h) 1)
                                              (or (alist-get 'col h) 1))
                                      'face 'compilation-info)
                          (or (alist-get 'text h) "")
                          "\n")
                  (put-text-property start (1- (point)) 'egfx-mesh-hit h)))))
          (goto-char (point-min))
          (forward-line 2))
        (pop-to-buffer buf)))
    res))

(provide 'egfx-mesh-fs)
;;; egfx-mesh-fs.el ends here
