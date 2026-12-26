;;; egfx-browser-clip-tests.el --- Tests for the clip engine's code extractor -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Tests for the clip engine's shared code-text extractor and the `code'
;; Link Hints script that uses it, run in jsdom through
;; `egfx-clip-engine.js' over `fixtures/code-blocks.html'.

;;; Code:

(require 'cl-lib)
(require 'ert)
(require 'egfx-browser)

(defconst egfx-browser-clip-test--dir
  (file-name-directory (or load-file-name buffer-file-name))
  "Directory holding these tests.")

(defun egfx-browser-clip-test--asset ()
  "Return the clip engine asset's file name."
  (expand-file-name "../assets/egfx-clip-engine.js" egfx-browser-clip-test--dir))

(ert-deftest egfx-browser-clip-test-engine-parses ()
  (let ((node (executable-find "node")))
    (unless node (ert-skip "node not found"))
    (should (eql (call-process node nil nil nil "--check"
                               (egfx-browser-clip-test--asset))
                 0))))

(ert-deftest egfx-browser-clip-test-code-text-matches-clip ()
  ;; Runs the real engine in jsdom (found through NODE_PATH or a local
  ;; node_modules); skipped when node or jsdom is missing.  jsdom has no
  ;; layout, so this covers the extractor's structural walk only.
  (let ((node (executable-find "node"))
        (harness (expand-file-name "egfx-clip-engine.js"
                                   egfx-browser-clip-test--dir))
        (fixture (expand-file-name "fixtures/code-blocks.html"
                                   egfx-browser-clip-test--dir)))
    (unless node (ert-skip "node not found"))
    (with-temp-buffer
      (let ((status (call-process node nil (list t nil) nil harness
                                  (egfx-browser-clip-test--asset) fixture)))
        (when (eql status 3) (ert-skip "jsdom not found"))
        (should (eql status 0))
        (let* ((r (json-parse-string (buffer-string) :object-type 'alist
                                     :array-type 'list :false-object nil
                                     :null-object nil))
               ;; A missing key is an error, so a `should-not' below sees
               ;; a value the harness reported as false.
               (get (lambda (&rest keys)
                      (let ((v r))
                        (dolist (k keys v)
                          (setq v (cdr (or (assq k v)
                                           (error "No key %s" keys))))))))
               (expected
                '((plain . "    indented first line\nsecond line")
                  (nested . "const a = 1;\nconst b = 2;")
                  (hljs . "def f():\n    return x")
                  (rouge . "x = alpha\ny = beta\nz = gamma")
                  (linenos . "a = one\nb = two")
                  (unselectable . "foo()\nbar()")
                  (button . "echo hello")
                  (cm . "let q = 0;\nq += 1;"))))
          (should (eql (funcall get 'version)
                       (egfx-browser--asset-version "clip-engine")))
          ;; One preserved entry per case: the rouge gutter pre is not one.
          (should (eql (funcall get 'preservedCount) (length expected)))
          (pcase-dolist (`(,case . ,text) expected)
            ;; The text the clip keeps for the block, and the same text
            ;; from `codeText': no gutter digits, buttons or blank edges,
            ;; line-1 indentation kept.
            (should (equal (list case (funcall get 'cases case 'preserved))
                           (list case text)))
            (should (equal (list case (funcall get 'cases case 'codeText))
                           (list case text))))
          ;; A table is read through its code pre.
          (should (equal (funcall get 'tableCodeText)
                         "x = alpha\ny = beta\nz = gamma"))
          ;; Virtualized CodeMirror 5/6 editors prefer their full document API.
          (should (equal (funcall get 'cmApi 'cm5) "full cm5 line 1\nfull cm5 line 2"))
          (should (equal (funcall get 'cmApi 'cm6) "full cm6 line 1\nfull cm6 line 2"))
          (should (eq (funcall get 'gutter 'rougeGutter) t))
          (should-not (funcall get 'gutter 'rougeCode))
          (should-not (funcall get 'gutter 'plain))
          (should (equal (funcall get 'errors 'nullArg) ""))
          (should (equal (funcall get 'errors 'detached) ""))
          ;; Extraction writes nothing to the page, and a second load
          ;; keeps the live engine.
          (should (eq (funcall get 'unchanged) t))
          (should (eq (funcall get 'reloadSame) t)))))))

(defun egfx-browser-clip-test--hints (prelude &optional mode variant)
  "Run the MODE hint script with PRELUDE over the fixture; return the parse.
MODE defaults to `code'; VARIANT names another run of the harness's
`hints' form.  The script is the one `egfx-browser--hints-start' sends.
Skips when node or jsdom is missing."
  (let ((node (executable-find "node"))
        (harness (expand-file-name "egfx-clip-engine.js"
                                   egfx-browser-clip-test--dir))
        (fixture (expand-file-name "fixtures/code-blocks.html"
                                   egfx-browser-clip-test--dir))
        (file (make-temp-file "egfx-hints-" nil ".js")))
    (unless node (ert-skip "node not found"))
    (unwind-protect
        (progn
          (let ((coding-system-for-write 'utf-8-unix))
            (with-temp-file file
              (insert (egfx-browser--hints-script (or mode 'code) "asdf" prelude))))
          (with-temp-buffer
            (let ((status (apply #'call-process node nil (list t nil) nil harness
                                 (egfx-browser-clip-test--asset)
                                 fixture "hints" file
                                 (and variant (list variant)))))
              (when (eql status 3) (ert-skip "jsdom not found"))
              (should (eql status 0))
              (json-parse-string (buffer-string) :object-type 'alist
                                 :array-type 'list :false-object nil
                                 :null-object nil))))
      (delete-file file))))

(ert-deftest egfx-browser-clip-test-code-hints-in-dom ()
  ;; The engine rides in as the prelude, so a page never clipped badges
  ;; each code block once (no link, gutter pre or nested code) and copies
  ;; through the clip's extractor.
  (let* ((source (egfx-browser--clip-engine-source))
         (r (progn (should (stringp source))
                   (egfx-browser-clip-test--hints source))))
    (should (eq (alist-get 'engineLoaded r) t))
    (should (equal (alist-get 'badged r)
                   '("plain" "nested" "hljs" "rouge" "linenos"
                     "unselectable" "button" "cm")))
    (should (eql (alist-get 'badges r) 8))
    ;; jsdom has no innerText, so the reply's label text is empty there.
    (should (equal (assq-delete-all 'text (copy-alist (alist-get 'hljs r)))
                   '((ok . t) (action . "code") (code . "def f():\n    return x"))))
    (should (equal (alist-get 'code (alist-get 'rouge r)) "x = alpha\ny = beta\nz = gamma"))
    (should (eq (alist-get 'layerGone r) t))
    ;; No code on the page: no items and no badge layer.
    (should (equal (alist-get 'empty r) '((items) (layer)))))
  ;; Without the engine (its asset unreadable) activate falls back to the
  ;; block's own text.
  (let ((r (egfx-browser-clip-test--hints nil)))
    (should-not (alist-get 'engineLoaded r))
    ;; With no `isGutterCode' to ask, the rouge gutter is badged too.
    (should (member "gutter:rouge" (alist-get 'badged r)))
    (should (equal (alist-get 'code (alist-get 'rouge r)) "x = alpha\ny = beta\nz = gamma"))
    (should (string-match-p "def f():" (alist-get 'code (alist-get 'hljs r))))))

(ert-deftest egfx-browser-clip-test-follow-hints-in-dom ()
  ;; The collect script is one string for every mode, so run it in
  ;; `follow' mode too: links and the copy button are badged, code
  ;; blocks are not.
  (should (equal (alist-get 'tags (egfx-browser-clip-test--hints nil 'follow "follow"))
                 '("a" "a" "button"))))

(ert-deftest egfx-browser-clip-test-code-hints-degrade ()
  ;; An engine whose calls throw: every block is still badged (a throwing
  ;; `isGutterCode' counts as no gutter) and activate copies the block's
  ;; own text.
  (let ((r (egfx-browser-clip-test--hints nil nil "throwing")))
    (should (member "hljs" (alist-get 'badged r)))
    (should (member "gutter:rouge" (alist-get 'badged r)))
    (should (eq (alist-get 'ok (alist-get 'hljs r)) t))
    (should (string-match-p "def f():" (alist-get 'code (alist-get 'hljs r)))))
  ;; A prelude that throws still leaves the collect script to run.
  (let ((r (egfx-browser-clip-test--hints "throw new Error('boom');")))
    (should-not (alist-get 'engineLoaded r))
    (should (member "plain" (alist-get 'badged r)))))

(ert-deftest egfx-browser-clip-test-code-hints-skips ()
  ;; A pre inside a CodeMirror 5 block gets no badge of its own, and a
  ;; blank pre gets none at all.
  (let ((badged (alist-get 'badged (egfx-browser-clip-test--hints
                                    (egfx-browser--clip-engine-source)
                                    nil "skips"))))
    (should (eql (cl-count "cm5" badged :test #'equal) 1))
    (should-not (member "cm5-line" badged))
    (should-not (member "blank" badged))))

(ert-deftest egfx-browser-clip-test-code-hints-probe ()
  ;; With a function prelude the script asks the page first: without the
  ;; engine it answers the need-engine value, with it the items.
  (let ((r (egfx-browser-clip-test--hints #'ignore nil "raw")))
    (should (equal (alist-get 'bare r) egfx-browser--hints-need-engine))
    (should (eql (alist-get 'loadedItems r) 8))))

(provide 'egfx-browser-clip-tests)

;;; egfx-browser-clip-tests.el ends here
