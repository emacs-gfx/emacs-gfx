;;; evoke-match.el --- Completion-styles matcher, # two-stage query & group rows -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Filtering, ranking, `#` two-stage async query splitting, character-level
;; match-span computation, and virtualized group-header row construction.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'evoke-core)

(defun evoke-split-async-query (query)
  "Split QUERY at the first `#' into `(PRIMARY . SECONDARY)'.
PRIMARY feeds external async tools (e.g. `ripgrep'); optional SECONDARY
runs fast in-Emacs refinement filtering over streamed hits."
  (let* ((q (or query ""))
         (pos (string-search "#" q)))
    (if pos
        (cons (string-trim (substring q 0 pos))
              (string-trim (substring q (1+ pos))))
      (cons (string-trim q) nil))))

(defun evoke--tokenize-query (query)
  "Split QUERY into non-empty lowercase search tokens."
  (let ((trimmed (string-trim (or query ""))))
    (if (string-empty-p trimmed)
        nil
      (split-string (downcase trimmed) "[ \t]+" t))))

(defun evoke--merge-spans (spans)
  "Sort and coalesce overlapping or adjacent `(START . END)' SPANS."
  (when spans
    (let* ((sorted (sort (copy-sequence spans)
                         (lambda (a b)
                           (or (< (car a) (car b))
                               (and (= (car a) (car b))
                                    (< (cdr a) (cdr b)))))))
           (acc (list (car sorted))))
      (dolist (sp (cdr sorted))
        (let ((top (car acc)))
          (if (<= (car sp) (cdr top))
              (setcdr top (max (cdr top) (cdr sp)))
            (push sp acc))))
      (nreverse acc))))

(defun evoke--subsequence-spans (needle haystack)
  "Find greedy case-insensitive subsequence match spans of NEEDLE in HAYSTACK."
  (let ((nlen (length needle))
        (hlen (length haystack))
        (ni 0)
        (hi 0)
        (spans nil))
    (while (and (< ni nlen) (< hi hlen))
      (when (= (aref needle ni) (aref haystack hi))
        (push (cons hi (1+ hi)) spans)
        (setq ni (1+ ni)))
      (setq hi (1+ hi)))
    (when (= ni nlen)
      (evoke--merge-spans spans))))

(defun evoke--compute-match-spans (title tokens)
  "Compute merged `(START . END)' highlight spans of TOKENS inside TITLE."
  (when (and (stringp title) (not (string-empty-p title)) tokens)
    (let ((low (downcase title))
          (spans nil))
      (dolist (tok tokens)
        (let ((pos (string-search tok low)))
          (if pos
              (push (cons pos (+ pos (length tok))) spans)
            (when-let* ((sub (evoke--subsequence-spans tok low)))
              (setq spans (nconc sub spans))))))
      (evoke--merge-spans spans))))

(defun evoke--score-item (item tokens frecency-p)
  "Compute match score for ITEM against TOKENS, or nil when non-matching."
  (let* ((ttl (downcase (or (evoke-item-title item) "")))
         (full (downcase (evoke-item-match-string item)))
         (score 0.0)
         (matched t))
    (dolist (tok tokens)
      (when matched
        (let ((tpos (string-search tok ttl)))
          (cond
           ((and tpos (= tpos 0))
            (cl-incf score 120.0))
           ((and tpos
                 (memq (aref ttl (1- tpos)) '(?\s ?- ?_ ?/ ?. ?:)))
            (cl-incf score (- 95.0 (* 0.25 (float tpos)))))
           (tpos
            (cl-incf score (- 72.0 (* 0.20 (float tpos)))))
           (t
            (let ((fpos (string-search tok full)))
              (if fpos
                  (cl-incf score (- 44.0 (* 0.08 (float (min 300 fpos)))))
                (let ((sub (evoke--subsequence-spans tok ttl)))
                  (if sub
                      (let ((spread (- (cdr (car (last sub))) (caar sub))))
                        (cl-incf score (max 12.0 (- 38.0 (* 0.6 (float spread))))))
                    (setq matched nil))))))))))
    (when matched
      (cl-incf score (max 0.0 (- 10.0 (* 0.08 (float (length ttl))))))
      (when frecency-p
        (let ((fr (evoke-frecency-score (evoke-item-category item)
                                        (or (evoke-item-id item)
                                            (evoke-item-title item)))))
          (when (> fr 0.0)
            (cl-incf score (* 18.0 (log (1+ fr)))))))
      score)))

(defun evoke--match-via-completion-styles (items query)
  "Filter ITEMS through non-default Emacs `completion-styles' for QUERY."
  (when (and (listp completion-styles)
             (cl-some (lambda (st)
                        (not (memq st '(basic partial-completion emacs22 substring flex))))
                      completion-styles))
    (let* ((by-str (make-hash-table :test #'equal :size (max 16 (length items))))
           (table nil))
      (dolist (it items)
        (let ((ms (evoke-item-match-string it)))
          (push it (gethash ms by-str))
          (push ms table)))
      (let* ((completion-ignore-case t)
             (res (ignore-errors
                    (completion-all-completions query table nil (length query))))
             (keep (make-hash-table :test #'eq)))
        (when (consp res)
          (let ((tail res))
            (while (consp tail)
              (dolist (it (gethash (car tail) by-str))
                (puthash it t keep))
              (setq tail (cdr tail))))
          keep)))))

(cl-defun evoke-match-items (items query &key (match-mode 'emacs) (frecency-p t) limit)
  "Filter, rank, and annotate `evoke-item' list ITEMS for QUERY.
MATCH-MODE is `emacs' (default) or `passthrough' (preserve source order)."
  (let ((tokens (evoke--tokenize-query query)))
    (cond
     ((null tokens)
      (let ((out (mapcar (lambda (it)
                           (let ((sc (if frecency-p
                                         (evoke-frecency-score
                                          (evoke-item-category it)
                                          (or (evoke-item-id it)
                                              (evoke-item-title it)))
                                       0.0)))
                             (setf (evoke-item-match-spans it) nil
                                   (evoke-item-score it) sc)
                             it))
                         items)))
        (when (and frecency-p (cl-some (lambda (it) (> (evoke-item-score it) 0.0)) out))
          (setq out (cl-stable-sort out #'> :key #'evoke-item-score)))
        (if (and limit (> (length out) limit))
            (cl-subseq out 0 limit)
          out)))
     ((eq match-mode 'passthrough)
      (let ((out nil)
            (count 0))
        (dolist (it items)
          (when (or (null limit) (< count limit))
            (setf (evoke-item-match-spans it)
                  (evoke--compute-match-spans (evoke-item-title it) tokens))
            (push it out)
            (cl-incf count)))
        (nreverse out)))
     (t
      (let* ((cs-keep (evoke--match-via-completion-styles items query))
             (hits nil))
        (dolist (it items)
          (let ((sc (if cs-keep
                        (when (gethash it cs-keep)
                          (or (evoke--score-item it tokens frecency-p) 10.0))
                      (evoke--score-item it tokens frecency-p))))
            (when sc
              (setf (evoke-item-score it) sc
                    (evoke-item-match-spans it)
                    (evoke--compute-match-spans (evoke-item-title it) tokens))
              (push it hits))))
        (setq hits (cl-stable-sort hits #'> :key #'evoke-item-score))
        (if (and limit (> (length hits) limit))
            (cl-subseq hits 0 limit)
          hits))))))

;;;; Virtualized Group-Header Row Construction

(defun evoke--build-display-rows (items show-groups-p)
  "Construct `(DISPLAY-ROWS . ITEM-ROW-VECTOR)' from selectable ITEMS.
When SHOW-GROUPS-P is non-nil and ITEMS span 2+ non-empty groups, inserts
`(:evoke-group TITLE COUNT)' separator rows while keeping O(1) item-to-row
index mapping for virtual scrolling."
  (let* ((n (length items))
         (row-vec (make-vector n 0)))
    (if (or (not show-groups-p) (= n 0))
        (progn
          (dotimes (i n) (aset row-vec i i))
          (cons (mapcar (lambda (pair) pair)
                        (let ((idx -1))
                          (mapcar (lambda (it)
                                    (setq idx (1+ idx))
                                    (cons idx it))
                                  items)))
                row-vec))
      ;; Count distinct contiguous groups first.
      (let ((distinct (make-hash-table :test #'equal)))
        (dolist (it items)
          (when-let* ((g (evoke-item-group it)))
            (unless (string-empty-p g)
              (puthash g (1+ (gethash g distinct 0)) distinct))))
        (if (< (hash-table-count distinct) 2)
            (progn
              (dotimes (i n) (aset row-vec i i))
              (cons (let ((idx -1))
                      (mapcar (lambda (it)
                                (setq idx (1+ idx))
                                (cons idx it))
                              items))
                    row-vec))
          (let ((rows nil)
                (cur-g :none)
                (row-i 0)
                (item-i 0))
            (dolist (it items)
              (let ((g (or (evoke-item-group it) "")))
                (unless (equal g cur-g)
                  (setq cur-g g)
                  (unless (string-empty-p g)
                    (push (list :evoke-group g (gethash g distinct 0)) rows)
                    (cl-incf row-i)))
                (aset row-vec item-i row-i)
                (push (cons item-i it) rows)
                (cl-incf row-i)
                (cl-incf item-i)))
            (cons (nreverse rows) row-vec)))))))

(provide 'evoke-match)
;;; evoke-match.el ends here
