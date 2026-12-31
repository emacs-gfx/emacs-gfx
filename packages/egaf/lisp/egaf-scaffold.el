;;; egaf-scaffold.el --- Project generator `egaf-new-app' for EGAF -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Scaffolds a zero-warning, responsive, immediately runnable EGAF GUI
;; application package complete with Public API Commentary headers, split
;; model/UI modules, docked sidebar toggle, Makefile (`compile', `test',
;; `check', `api-check'), and an ERT acceptance suite testing real pointer
;; clicks and narrow 500px split-window responsiveness.

;;; Code:

(require 'lisp-mnt)
(require 'subr-x)

(defun egaf--library-version (lib-name fallback)
  "Read live `;; Version:' header from LIB-NAME `.el' source, or FALLBACK."
  (let* ((found (locate-library lib-name))
         (el (and found
                  (if (string-suffix-p ".elc" found)
                      (substring found 0 -1)
                    found))))
    (or (and el (file-readable-p el)
             (with-temp-buffer
               (insert-file-contents el nil 0 2048)
               (lm-header "version")))
        fallback)))

(defun egaf--sanitize-slug (name)
  "Normalize raw application NAME into a lowercase Lisp identifier slug."
  (let* ((s (downcase (string-trim (format "%s" name))))
         (s (replace-regexp-in-string "[^a-z0-9-]+" "-" s))
         (s (replace-regexp-in-string "\\`-+\\|-+\\'" "" s)))
    (when (string-empty-p s)
      (user-error "Application name must contain letters or digits: %S" name))
    s))

(defun egaf--default-apps-dir ()
  "Return monorepo `apps/' directory when detectable, else `default-directory'."
  (let* ((src (or (locate-library "egaf") load-file-name default-directory))
         (pkg-dir (and src (file-name-directory src)))
         (root (and pkg-dir
                    (locate-dominating-file pkg-dir "workspace.json")))
         (apps (and root (expand-file-name "apps" root))))
    (if (and apps (file-directory-p apps))
        apps
      default-directory)))

(defun egaf--scaffold-makefile (slug egfx-dir egaf-dir)
  "Render `Makefile' text for SLUG using fallback EGFX-DIR and EGAF-DIR."
  (concat
   (format "EGFX_DIR ?= $(if $(wildcard ../../packages/egfx/egfx.el),../../packages/egfx,%s)\n"
           egfx-dir)
   (format "EGAF_DIR ?= $(if $(wildcard ../../packages/egaf/egaf.el),../../packages/egaf,%s)\n"
           egaf-dir)
   "LOAD_PATH = -L . -L lisp -L tests -L $(EGFX_DIR) -L $(EGAF_DIR)\n"
   (format "SOURCES = lisp/%s-model.el lisp/%s-ui.el %s.el\n\n" slug slug slug)
   "-include ../../mk/package.mk\n\n"
   "ifndef EGFX_PACKAGE_MK\n"
   ".DEFAULT_GOAL := check\n"
   ".NOTPARALLEL:\n"
   "EMACS ?= emacs\n"
   ".PHONY: compile check clean acceptance test\n"
   "compile:\n"
   "\trm -f *.elc lisp/*.elc tests/*.elc\n"
   "\t$(EMACS) -Q --batch $(LOAD_PATH) \\\n"
   "\t\t--eval '(setq load-prefer-newer t byte-compile-error-on-warn t)' \\\n"
   "\t\t-f batch-byte-compile $(SOURCES)\n"
   "acceptance:\n"
   (format "\t$(EMACS) -Q --batch $(LOAD_PATH) -l %s.el -l tests/%s-tests.el -f ert-run-tests-batch-and-exit\n"
           slug slug)
   "check: compile acceptance\n"
   "test: acceptance\n"
   "clean:\n"
   "\trm -f *.elc lisp/*.elc tests/*.elc\n"
   "endif\n"))

(defun egaf--scaffold-model-el (slug title)
  "Render `lisp/<SLUG>-model.el' contents for TITLE."
  (concat
   (format ";;; %s-model.el --- Domain state and data model for %s -*- lexical-binding: t; -*-\n\n"
           slug title)
   ";; SPDX-License-Identifier: GPL-3.0-or-later\n\n"
   ";;; Commentary:\n"
   (format ";; Pure data structures and non-blocking async loaders for `%s'.\n\n" slug)
   ";;; Code:\n\n"
   (format "(defun %s--sample-items ()\n" slug)
   (format "  \"Return initial items for `%s'.\"\n" slug)
   "  '((:id 1 :title \"Declarative EGAF Shell\"    :category \"core\" :score 98 :status \"Ready\")\n"
   "    (:id 2 :title \"Responsive Split Toolbar\" :category \"ui\"   :score 95 :status \"Ready\")\n"
   "    (:id 3 :title \"Elastic Virtual Table\"    :category \"ui\"   :score 92 :status \"Active\")\n"
   "    (:id 4 :title \"Async Subprocess Probe\"   :category \"core\" :score 89 :status \"Idle\")))\n\n"
   (format "(defun %s--build-initial-state (theme &optional font-preset)\n" slug)
   "  \"Construct initial reactive state plist using THEME and FONT-PRESET.\"\n"
   "  (list :theme (if (memq theme '(dark light emacs)) theme 'emacs)\n"
   "        :font-preset (or font-preset 'wenkai)\n"
   "        :tab 'all\n"
   "        :query \"\"\n"
   "        :selected-id 1\n"
   "        :inspector-open nil\n"
   (format "        :items (%s--sample-items)))\n\n" slug)
   (format "(provide '%s-model)\n" slug)
   (format ";;; %s-model.el ends here\n" slug)))

(defun egaf--scaffold-ui-el (slug title)
  "Render `lisp/<SLUG>-ui.el' contents for TITLE."
  (concat
   (format ";;; %s-ui.el --- Responsive declarative views for %s -*- lexical-binding: t; -*-\n\n"
           slug title)
   ";; SPDX-License-Identifier: GPL-3.0-or-later\n\n"
   ";;; Commentary:\n"
   (format ";; Pure declarative EGAF views for `%s' and `%s-sidebar'.\n\n" slug slug)
   ";;; Code:\n\n"
   "(require 'cl-lib)\n"
   "(require 'egaf)\n"
   (format "(require '%s-model)\n\n" slug)
   (format "(defun %s--render-inspector (app st)\n" slug)
   "  \"Render collapsible detail inspector pane for selected item in APP.\"\n"
   "  (let* ((sel-id (egaf-get app :selected-id 1))\n"
   "         (item (cl-find sel-id (egaf-get app :items)\n"
   "                        :key (lambda (r) (plist-get r :id)))))\n"
   "    (egaf-vstack :width 'fill :height 'fill :padding 14.0 :gap 10.0\n"
   "                 :bg (egaf-style-get st :bg-subtle)\n"
   "      (egaf-hstack :width 'fill :justify 'between :align 'center\n"
   "        (egaf-text \"Inspector\" :size 12.0 :weight 'bold\n"
   "                   :color (egaf-style-get st :text-secondary))\n"
   "        (egaf-ui-icon-button 'close :size 24.0 :variant 'ghost\n"
   "                             :on-click (lambda (_e) (egaf-set app :inspector-open nil))))\n"
   "      (egaf-divider)\n"
   "      (if (null item)\n"
   "          (egaf-text \"Select a row to inspect.\"\n"
   "                     :size 12.0 :color (egaf-style-get st :text-muted))\n"
   "        (list\n"
   "         (egaf-text (plist-get item :title) :size 14.0 :weight 'bold :ellipsis t)\n"
   "         (egaf-ui-kv-list\n"
   "          `((\"ID\"       ,(number-to-string (plist-get item :id)))\n"
   "            (\"Category\" ,(plist-get item :category))\n"
   "            (\"Status\"   ,(plist-get item :status))\n"
   "            (\"Score\"    ,(number-to-string (plist-get item :score))))))))))\n\n"
   (format "(defun %s--render (app st vw _vh)\n" slug)
   (format "  \"Render responsive `%s' workspace at viewport width VW.\"\n" slug)
   "  (let* ((tab (egaf-get app :tab 'all))\n"
   "         (items (egaf-get app :items))\n"
   "         (table\n"
   "          (egaf-ui-data-table\n"
   (format "           :key 'main-dt :id '%s-table :scroll-id '%s-vlist :flex 1.0\n" slug slug)
   "           :row-id :id :bind :selected-id\n"
   "           :filter :query :filter-keys '(:title :category :status)\n"
   "           :where (unless (eq tab 'all)\n"
   "                    (lambda (r) (equal (plist-get r :category) (symbol-name tab))))\n"
   "           :sort-by :score\n"
   "           :rows items\n"
   "           :on-activate\n"
   "           (lambda (row _id _idx)\n"
   "             (egaf-ui-notify app (format \"Selected: %s\" (plist-get row :title))\n"
   "                             :variant 'success))\n"
   "           :columns\n"
   (format "           `((:key :title    :title \"Title\"    :width (:minmax 120.0 (:fr 1))\n              :header-id %s-col-title)\n" slug)
   (format "             (:key :category :title \"Category\" :width 92.0 :hide-below 580 :mono t\n              :header-id %s-col-cat)\n" slug)
   "             (:key :status   :title \"Status\"   :width 88.0 :hide-below 680)\n"
   (format "             (:key :score    :title \"Score\"    :width 80.0 :align right :format \"%%d\"\n              :header-id %s-col-score)))))\n" slug)
   "    (egaf-vstack :width 'fill :height 'fill :bg (egaf-style-get st :bg)\n"
   "      (egaf-ui-toolbar\n"
   (format "       :id '%s-toolbar :breakpoint 760.0\n" slug)
   "       :left\n"
   (format "       (egaf-ui-button \"Inspector\" :id '%s-btn-info :variant 'ghost :size 'xs\n" slug)
   "                       :icon 'info :active (egaf-get app :inspector-open)\n"
   "                       :on-click (lambda (_e) (egaf-update app :inspector-open #'not)))\n"
   "       :center\n"
   "       (egaf-ui-segmented '((all \"All\") (core \"Core\") (ui \"UI\"))\n"
   (format "                          :bind :tab :id '%s-tabs :item-width 72.0)\n" slug)
   "       :right\n"
   (format "       (list (egaf-ui-appearance-button\n              :app app :id '%s-btn-appearance\n" slug)
   "              :compact (< vw 680.0)\n"
   "              :on-open-settings (lambda () (egaf-ui-preferences-open app)))\n"
   "             (let ((th (egaf-get app :theme 'emacs)))\n"
   "               (egaf-ui-button (egaf-theme-label th)\n"
   (format "                               :id '%s-btn-theme :variant 'ghost :size 'xs\n" slug)
   "                               :icon (egaf-theme-icon th st)\n"
   "                               :on-click (lambda (_e) (egaf-cycle-palette app))))\n"
   (format "             (egaf-ui-icon-button 'settings :id '%s-btn-prefs :size 26.0 :variant 'ghost\n" slug)
   "                                  :tooltip \"偏好设置 (,)\"\n"
   "                                  :on-click (lambda (_e) (egaf-ui-preferences-open app)))\n"
   (format "             (egaf-ui-search-bar :bind :query :id '%s-search\n" slug)
   (format "                                 :input-id '%s-search-input\n" slug)
   "                                 :width (if (< vw 560.0) 128.0 172.0)\n"
   "                                 :placeholder \"Filter\")))\n"
   "      (egaf-box :flex 1.0 :width 'fill :height 'fill\n"
   "        (if (egaf-get app :inspector-open)\n"
   (format "            (egaf-ui-split-pane table (%s--render-inspector app st)\n" slug)
   (format "                                :id '%s-split\n" slug)
   "                                :orientation (if (< vw 720.0) 'vertical 'horizontal)\n"
   "                                :ratio (if (< vw 720.0) 0.58 0.72))\n"
   "          table))\n"
   "      (egaf-ui-statusbar\n"
   "       :left (egaf-text \"1-3 Tabs · j/k Select · i Inspector · / Filter · t Theme · ? Help\"\n"
   "                        :size 11.0 :color (egaf-style-get st :text-muted) :ellipsis t)\n"
   "       :right (egaf-text (format \"%d items\" (length items))\n"
   "                         :size 11.0 :font (egaf-style-get st :font-num \"tabular\") :ellipsis nil\n"
   "                         :color (egaf-style-get st :text-secondary))))))\n\n"
   (format "(defun %s--render-sidebar (app st _vw _vh)\n" slug)
   (format "  \"Render compact docked sidebar for `%s-sidebar'.\"\n" slug)
   "  (egaf-vstack :width 'fill :height 'fill :bg (egaf-style-get st :bg)\n"
   "    (egaf-hstack :width 'fill :height 36.0 :padding '(0 12)\n"
   "                 :align 'center :justify 'between\n"
   "                 :bg (egaf-style-get st :surface)\n"
   "                 :border-bottom (list 1.0 (egaf-style-get st :border))\n"
   (format "      (egaf-text %S :size 12.0 :weight 'bold)\n" title)
   "      (egaf-ui-button \"Expand\" :size 'xs :variant 'ghost\n"
   (format "                      :on-click (lambda (_e) (when (fboundp '%s)\n" slug)
   (format "                                               (call-interactively #'%s)))))\n" slug)
   "    (egaf-ui-data-table\n"
   "     :key 'side-dt :flex 1.0 :row-id :id :resizable nil\n"
   "     :bind :selected-id :sort-by :score\n"
   "     :rows (egaf-get app :items)\n"
   "     :columns '((:key :title :title \"Title\" :width (:minmax 96.0 (:fr 1)))\n"
   "                (:key :score :title \"Score\" :width 64.0 :align right :format \"%d\")))))\n\n"
   (format "(provide '%s-ui)\n" slug)
   (format ";;; %s-ui.el ends here\n" slug)))

(defun egaf--scaffold-entry-el (slug title)
  "Render root `<SLUG>.el' package entry for TITLE."
  (concat
   (format ";;; %s.el --- %s built on EGAF -*- lexical-binding: t; -*-\n\n" slug title)
   ";; Copyright (C) 2026\n"
   ";; Version: 0.1.0\n"
   (format ";; Package-Requires: ((emacs \"29.1\") (egfx %S) (egaf %S))\n"
           (egaf--library-version "egfx" "0.1.5")
           (egaf--library-version "egaf" "0.1.0"))
   ";; Keywords: applications, gui, graphics, tools\n\n"
   ";; SPDX-License-Identifier: GPL-3.0-or-later\n\n"
   ";;; Commentary:\n\n"
   (format ";; %s graphical workspace (`M-x %s') built declaratively on `egaf'.\n" title slug)
   ";;\n"
   ";; Public API\n"
   ";;\n"
   (format ";; Load this package with (require '%s).  Only the interfaces listed\n" slug)
   ";; below are supported for external consumers.\n"
   ";;\n"
   (format ";; Variable: %s-default-theme\n" slug)
   ";; Default appearance (`emacs', `dark', or `light').\n"
   ";;\n"
   (format ";; Variable: %s-default-font\n" slug)
   ";; Default CJK x Latin typography preset (`wenkai', `source-sans', `system', etc.).\n"
   ";;\n"
   (format ";; Variable: %s-sidebar-width\n" slug)
   (format ";; Width in character columns for `%s-sidebar' (default 36).\n" slug)
   ";;\n"
   (format ";; Variable: %s-map\n" slug)
   (format ";; User-customizable sparse keymap for `%s' buffers.\n" slug)
   ";;\n"
   (format ";; Function: %s ()\n" slug)
   (format ";; Open the `%s' graphical application.\n" slug)
   (format ";;;###autoload (autoload '%s \"%s\" nil t)\n" slug slug)
   ";;\n"
   (format ";; Function: %s-sidebar ()\n" slug)
   (format ";; Toggle the compact docked `%s' side-window strip.\n" slug)
   (format ";;;###autoload (autoload '%s-sidebar \"%s\" nil t)\n" slug slug)
   ";;\n"
   (format ";; Function: %s-dispatch ()\n" slug)
   (format ";; Open the interactive `transient' command panel for `%s'.\n" slug)
   (format ";;;###autoload (autoload '%s-dispatch \"%s\" nil t)\n\n" slug slug)
   ";;; Code:\n\n"
   "(eval-and-compile\n"
   "  (dolist (f (list (bound-and-true-p byte-compile-current-file)\n"
   "                   (and load-file-name (not (string-suffix-p \".eln\" load-file-name))\n"
   "                        load-file-name)\n"
   (format "                   (locate-library \"%s\") buffer-file-name))\n" slug)
   "    (when-let* ((d (and (stringp f) (expand-file-name \"lisp\" (file-name-directory f)))))\n"
   "      (when (file-directory-p d) (add-to-list 'load-path d)))))\n\n"
   "(require 'egaf)\n"
   (format "(require '%s-model)\n" slug)
   (format "(require '%s-ui)\n\n" slug)
   (format "(defgroup %s nil\n" slug)
   (format "  \"%s graphical workspace.\"\n" title)
   "  :group 'applications\n"
   (format "  :prefix \"%s-\")\n\n" slug)
   (format "(defcustom %s-default-theme 'emacs\n" slug)
   (format "  \"Default appearance for `%s' (`emacs', `dark', or `light').\"\n" slug)
   "  :type '(choice (const :tag \"原生（跟随 Emacs 主题）\" emacs)\n"
   "                 (const :tag \"深色（石墨暗夜）\" dark)\n"
   "                 (const :tag \"浅色（明亮桌面）\" light))\n"
   (format "  :group '%s)\n\n" slug)
   (format "(defcustom %s-default-font 'wenkai\n" slug)
   (format "  \"Default CJK x Latin typography preset for `%s'.\"\n" slug)
   "  :type '(choice (const :tag \"霞鹜文楷 (PragmataPro × 霞鹜文楷)\" wenkai)\n"
   "                 (const :tag \"思源黑体 (Inter × 思源黑体)\" source-sans)\n"
   "                 (const :tag \"思源宋体 (Charter × 思源宋体)\" source-serif)\n"
   "                 (const :tag \"更纱黑体 (JetBrains Mono × 更纱黑体)\" sarasa)\n"
   "                 (const :tag \"跟随 Emacs (同步当前 Frame 字体)\" emacs)\n"
   "                 (const :tag \"系统原生 (SF Pro × 苹方)\" system)\n"
   "                 symbol\n"
   "                 plist)\n"
   (format "  :group '%s)\n\n" slug)
   (format "(defcustom %s-sidebar-width 36\n" slug)
   (format "  \"Side-window width in character columns for `%s-sidebar'.\"\n" slug)
   "  :type 'integer\n"
   (format "  :group '%s)\n\n" slug)
   (format "(defvar-keymap %s-map\n" slug)
   (format "  :doc \"User-customizable keymap for `%s' buffers.\"\n" slug)
   (format "  \"?\" #'%s-dispatch\n" slug)
   (format "  \"s\" #'%s-sidebar)\n\n" slug)
   (format "(defun %s--initial-state ()\n" slug)
   (format "  \"Construct initial reactive state plist for `%s'.\"\n" slug)
   (format "  (%s--build-initial-state %s-default-theme %s-default-font))\n\n" slug slug slug)
   (format "(egaf-defapp %s\n" slug)
   (format "  :doc \"Open the `%s' graphical application.\"\n" slug)
   (format "  :buffer \"*%s*\"\n" slug)
   "  :width 1080 :height 720\n"
   "  :palette :theme\n"
   "  :typography :font-preset\n"
   "  :aesthetic 'modern\n"
   (format "  :keymap %s-map\n" slug)
   (format "  :state #'%s--initial-state\n" slug)
   (format "  :render #'%s--render\n" slug)
   "  :on-escape (lambda (a)\n"
   "               (when (egaf-untracked (egaf-get a :inspector-open))\n"
   "                 (egaf-set a :inspector-open nil)))\n"
   "  :actions\n"
   "  (list (list :tab (lambda (a tab) (egaf-set a :tab tab))\n"
   "              :doc \"Switch active category tab\")\n"
   "        (list :toggle-inspector (lambda (a) (egaf-update a :inspector-open #'not))\n"
   "              :doc \"Toggle detail inspector drawer\" :keys \"i\")\n"
   "        (list :filter (lambda (a q) (egaf-set a :query (or q \"\")))\n"
   "              :doc \"Set search filter query\")\n"
   (format "        (list :focus-filter (lambda (a) (egaf-focus a '%s-search-input))\n" slug)
   "              :doc \"Focus live in-canvas search bar\" :keys \"/\")\n"
   "        (list :cycle-theme #'egaf-cycle-palette\n"
   "              :doc \"Cycle Native / Dark / Light theme\" :keys \"t\")\n"
   "        (list :cycle-font #'egaf-cycle-typography\n"
   "              :doc \"Cycle curated CJK x Latin typography\" :keys \"F\")\n"
   "        (list :preferences #'egaf-ui-preferences-open\n"
   "              :doc \"Open appearance & typography preferences\" :keys \",\"))\n"
   "  :queries\n"
   "  (list (list :summary\n"
   "              (lambda (a)\n"
   "                (list :tab (egaf-untracked (egaf-get a :tab))\n"
   "                      :count (length (egaf-untracked (egaf-get a :items)))\n"
   "                      :selected-id (egaf-untracked (egaf-get a :selected-id))))\n"
   "              :doc \"Return current tab, item count, and selected ID\"))\n"
   "  :shortcuts\n"
   "  (list (cons \"1\" (lambda (a) (egaf-set a :tab 'all)))\n"
   "        (cons \"2\" (lambda (a) (egaf-set a :tab 'core)))\n"
   "        (cons \"3\" (lambda (a) (egaf-set a :tab 'ui)))))\n\n"
   (format "(egaf-ui-define-transient %s-dispatch %s\n" slug slug)
   (format "  \"Interactive command panel for `%s'.\"\n" slug)
   "  ((\"Tabs\"\n"
   "    (\"1\" \"All\"  :action :tab :args (all))\n"
   "    (\"2\" \"Core\" :action :tab :args (core))\n"
   "    (\"3\" \"UI\"   :action :tab :args (ui)))\n"
   "   (\"View\"\n"
   "    (\"/\" \"Filter Rows\"      :action :focus-filter)\n"
   "    (\"i\" \"Toggle Inspector\" :action :toggle-inspector)\n"
   (format "    (\"s\" \"Toggle Sidebar\"   #'%s-sidebar)\n" slug)
   "    (\"t\" \"Cycle Theme\"      :action :cycle-theme :transient t)\n"
   "    (\"F\" \"Cycle Font\"       :action :cycle-font :transient t)\n"
   "    (\",\" \"Preferences\"      :action :preferences))))\n\n"
   (format "(egaf-defapp %s-sidebar\n" slug)
   (format "  :doc \"Toggle the compact docked `%s' side-window strip.\"\n" slug)
   (format "  :buffer \"*%s-sidebar*\"\n" slug)
   "  :side 'right\n"
   (format "  :side-width %s-sidebar-width\n" slug)
   "  :toggle t\n"
   "  :palette :theme\n"
   "  :typography :font-preset\n"
   (format "  :state #'%s--initial-state\n" slug)
   (format "  :render #'%s--render-sidebar)\n\n" slug)
   (format "(provide '%s)\n" slug)
   (format ";;; %s.el ends here\n" slug)))

(defun egaf--scaffold-tests-el (slug)
  "Render `tests/<SLUG>-tests.el' exercising real pointer clicks & 500px resize."
  (concat
   (format ";;; %s-tests.el --- Acceptance tests for %s -*- lexical-binding: t; -*-\n\n"
           slug slug)
   ";; SPDX-License-Identifier: GPL-3.0-or-later\n\n"
   ";;; Code:\n\n"
   "(require 'ert)\n"
   "(require 'cl-lib)\n"
   "(require 'egfx)\n"
   "(require 'egaf)\n"
   (format "(require '%s)\n\n" slug)
   (format "(ert-deftest %s-test-clicks-filter-keys-and-responsive-split ()\n" slug)
   "  (let ((egfx-default-backend 'mock)\n"
   "        (egaf-motion-enabled nil)\n"
   "        (orig-canvas (symbol-function 'egfx-canvas))\n"
   "        (cap-down nil)\n"
   "        (cap-up nil)\n"
   "        (cap-click nil)\n"
   "        (cap-resize nil))\n"
   "    (save-window-excursion\n"
   "      ;; 0. Headless programmable Elisp API works BEFORE GUI window opens!\n"
   (format "      (egaf-app-call '%s :tab 'core)\n" slug)
   (format "      (should (eq (plist-get (egaf-app-query '%s :summary) :tab) 'core))\n" slug)
   (format "      (should (egaf-headless-p (egaf-app-find '%s)))\n" slug)
   (format "      (egaf-app-call '%s :tab 'all)\n" slug)
   "      (cl-letf (((symbol-function 'egfx-canvas)\n"
   "                 (lambda (&rest args)\n"
   "                   (setq cap-down (plist-get args :on-pointer-down)\n"
   "                         cap-up (plist-get args :on-pointer-up)\n"
   "                         cap-click (plist-get args :on-click)\n"
   "                         cap-resize (plist-get args :on-resize))\n"
   "                   (apply orig-canvas args))))\n"
   (format "        (let* ((buf (%s))\n" slug)
   "               (app (egaf-buffer-app buf)))\n"
   "          (unwind-protect\n"
   "              (cl-flet ((click-id (id)\n"
   "                          (let ((r (egaf-layout-rect app id)))\n"
   "                            (should r)\n"
   "                            (let ((cx (+ (nth 0 r) (* 0.5 (nth 2 r))))\n"
   "                                  (cy (+ (nth 1 r) (* 0.5 (nth 3 r)))))\n"
   "                              (funcall cap-down (list :type 'pointer-down :button 'left :x cx :y cy))\n"
   "                              (funcall cap-up (list :type 'pointer-up :button 'left :x cx :y cy))\n"
   "                              (funcall cap-click (list :type 'click :button 'left :x cx :y cy))))))\n"
   "                (should (egaf-live-p app))\n"
   "                (should (buffer-local-value 'mode-line-format buf))\n"
   "                (should (eq (egaf-get app :theme) 'emacs))\n"
   "                (should (eq (egaf-style-get (egaf-style app) :palette) 'emacs))\n"
   "                (should (stringp (egaf-style-get (egaf-style app) :surface-chrome)))\n"
   "                (should (stringp (egaf-style-get (egaf-style app) :track)))\n"
   "                ;; 1. Real mouse clicks on `:bind :tab', theme, and inspector!\n"
   (format "                (click-id '%s-tabs-core)\n" slug)
   "                (should (eq (egaf-get app :tab) 'core))\n"
   (format "                (click-id '%s-tabs-ui)\n" slug)
   "                (should (eq (egaf-get app :tab) 'ui))\n"
   (format "                (click-id '%s-tabs-all)\n" slug)
   "                (should (eq (egaf-get app :tab) 'all))\n"
   (format "                (click-id '%s-btn-info)\n" slug)
   "                (should (eq (egaf-get app :inspector-open) t))\n"
   "                ;; `q' dismisses open drawer via `:on-escape' before `quit-window'.\n"
   "                (should (egaf-dispatch-key app \"q\"))\n"
   "                (should-not (egaf-get app :inspector-open))\n"
   "                (should (egaf-live-p app))\n"
   (format "                (click-id '%s-btn-theme)\n" slug)
   (format "                (click-id '%s-btn-appearance)\n" slug)
   "                (should (egaf-layout-rect app 'egaf-appearance-popover))\n"
   "                (click-id 'egaf-app-typo-opt-source-serif)\n"
   "                (should (eq (egaf-get app :font-preset) 'source-serif))\n"
   "                (should (egaf-dismiss-or-escape app))\n"
   (format "                (click-id '%s-btn-prefs)\n" slug)
   "                (should (egaf-layout-rect app 'egaf-preferences-modal))\n"
   "                (should (egaf-dismiss-or-escape app))\n"
   "                ;; 2. Native Emacs cursor motion (`<right>`/`<left>`), `j' row nav & `:bind :query'.\n"
   "                (should (egaf-dispatch-key app \"j\"))\n"
   "                (with-current-buffer buf\n"
   "                  (let ((p0 (point)))\n"
   "                    (should (egaf-dispatch-key app \"<right>\"))\n"
   "                    (should (= (point) (1+ p0)))\n"
   "                    (should (egaf-dispatch-key app \"<left>\"))\n"
   "                    (should (= (point) p0))))\n"
   (format "                (egaf-focus app '%s-search-input)\n" slug)
   (format "                (egaf-editable-type app '%s-search-input \"Virtual\")\n" slug)
   "                (should (equal (egaf-get app :query) \"Virtual\"))\n"
   "                (egaf-set app :query \"\")\n"
   "                ;; 3. Narrow 500px split-window resize: 2-row toolbar & hidden columns.\n"
   "                (egfx-configure (egaf-canvas-of app) :width 500 :height 720)\n"
   "                (when (functionp cap-resize)\n"
   "                  (funcall cap-resize (egaf-canvas-of app) 500 720))\n"
   (format "                (let ((r-tabs (egaf-layout-rect app '%s-tabs))\n" slug)
   (format "                      (r-info (egaf-layout-rect app '%s-btn-info)))\n" slug)
   "                  (should (>= (nth 1 r-info) (+ (nth 1 r-tabs) (nth 3 r-tabs)))))\n"
   (format "                (should-not (egaf-layout-rect app '%s-col-cat)))\n" slug)
   "            (when (and app (egaf-live-p app)) (egaf-unmount app))\n"
   "            (when (buffer-live-p buf) (kill-buffer buf))))))))\n\n"
   (format "(ert-deftest %s-test-sidebar-toggle ()\n" slug)
   "  (let ((egfx-default-backend 'mock)\n"
   "        (egaf-motion-enabled nil))\n"
   "    (save-window-excursion\n"
   (format "      (let ((sbuf (%s-sidebar)))\n" slug)
   "        (unwind-protect\n"
   "            (progn\n"
   "              (should (buffer-live-p sbuf))\n"
   (format "              (should (null (%s-sidebar)))\n" slug)
   "              (should-not (buffer-live-p sbuf)))\n"
   "          (when (buffer-live-p sbuf) (kill-buffer sbuf)))))))\n\n"
   (format "(provide '%s-tests)\n" slug)
   (format ";;; %s-tests.el ends here\n" slug)))

(defun egaf--scaffold-readme (slug title)
  "Render `README.md' for SLUG and TITLE."
  (concat
   (format "# %s\n\n" slug)
   (format "%s graphical application (`M-x %s`) and docked sidebar (`M-x %s-sidebar`), "
           title slug slug)
   "scaffolded with `M-x egaf-new-app` on `egaf`.\n\n"
   "## Commands & Keys\n\n"
   (format "- `M-x %s`: Open responsive workspace\n" slug)
   (format "- `M-x %s-sidebar`: Toggle docked right-hand sidebar\n" slug)
   "- `1`–`3`: Switch tabs (`All`, `Core`, `UI`)\n"
   "- `j` / `k` / `<down>` / `<up>` / `<left>` / `<right>` / `RET`: Native Emacs buffer cursor & row activation\n"
   "- `TAB` / `S-TAB` / `C-v` / `M-v` / `C-l`: Jump interactive controls, scroll GPU pages, and recenter\n"
   "- `i`: Toggle detail inspector drawer (`q` / `ESC` closes drawer first, then `quit-window`)\n"
   "- `/`: Focus live in-canvas search bar\n"
   "- `t`: Cycle `原生` (Emacs), `深色`, and `浅色` appearance\n"
   "- `F` / `,`: Cycle CJK × Latin typography or open Preferences\n\n"
   "## Verify\n\n"
   "```sh\n"
   "make check\n"
   "```\n"))

(defun egaf-new-app (name &optional directory)
  "Scaffold a new responsive `egaf' GUI application NAME inside DIRECTORY.
DIRECTORY defaults to the monorepo `apps/' folder when detectable, or
`default-directory'.  Creates `DIRECTORY/<slug>/' with `<slug>.el',
`lisp/<slug>-model.el', `lisp/<slug>-ui.el', `tests/<slug>-tests.el',
`Makefile', and `README.md'.  Returns the created project directory path."
  (interactive
   (list (read-string "New EGAF app name (e.g. egaf-rss): ")
         (read-directory-name "Parent directory: " (egaf--default-apps-dir))))
  (let* ((slug (egaf--sanitize-slug name))
         (title (mapconcat #'capitalize (split-string slug "-" t) " "))
         (parent (expand-file-name (or directory (egaf--default-apps-dir))))
         (proj (expand-file-name slug parent))
         (lisp-dir (expand-file-name "lisp" proj))
         (tests-dir (expand-file-name "tests" proj))
         (egfx-src (locate-library "egfx"))
         (egaf-src (locate-library "egaf"))
         (egfx-dir (if egfx-src (directory-file-name (file-name-directory egfx-src)) "../egfx"))
         (egaf-dir (if egaf-src (directory-file-name (file-name-directory egaf-src)) "../egaf")))
    (when (file-exists-p proj)
      (user-error "Target project directory already exists: %s" proj))
    (make-directory lisp-dir t)
    (make-directory tests-dir t)
    (let ((coding-system-for-write 'utf-8-unix))
      (with-temp-file (expand-file-name "Makefile" proj)
        (insert (egaf--scaffold-makefile slug egfx-dir egaf-dir)))
      (with-temp-file (expand-file-name (format "%s-model.el" slug) lisp-dir)
        (insert (egaf--scaffold-model-el slug title)))
      (with-temp-file (expand-file-name (format "%s-ui.el" slug) lisp-dir)
        (insert (egaf--scaffold-ui-el slug title)))
      (with-temp-file (expand-file-name (format "%s.el" slug) proj)
        (insert (egaf--scaffold-entry-el slug title)))
      (with-temp-file (expand-file-name (format "%s-tests.el" slug) tests-dir)
        (insert (egaf--scaffold-tests-el slug)))
      (with-temp-file (expand-file-name "README.md" proj)
        (insert (egaf--scaffold-readme slug title))))
    (message "egaf: scaffolded %s in %s (run `make -C %s check` or load %s.el -> `M-x %s`)"
             slug proj proj slug slug)
    proj))

(provide 'egaf-scaffold)
;;; egaf-scaffold.el ends here
