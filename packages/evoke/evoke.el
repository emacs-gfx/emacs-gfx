;;; evoke.el --- Unified GPU search, completion, preview & action hub for Emacs -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Kinney Zhang
;; Author: Kinney Zhang <vhkdzszh@gmail.com>
;; Maintainer: Kinney Zhang <vhkdzszh@gmail.com>
;; Version: 0.1.3
;; URL: https://github.com/emacs-gfx/evoke
;; Keywords: convenience, matching, tools, gui
;; Package-Requires: ((emacs "29.1") (egfx "0.2.28") (egaf "0.1.21"))
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Evoke is a standalone GPU-accelerated floating search, live-preview,
;; completion, and action hub for GNU Emacs 29.1+, powered by EGAF and EGFX.
;;
;; One kernel (`evoke-item' + 4 category-decoupled protocols + unified session,
;; UI, and OS-IME-safe input pipeline) drives three cohesive frontdoors:
;; 1. Global & Domain Hubs (`M-x evoke', `evoke-ripgrep', `evoke-lines', ...)
;; 2. Transparent `completing-read' takeover (`evoke-completing-read-mode')
;; 3. Cursor-anchored actions at point (`M-x evoke-act')
;;
;; Public API
;;
;; Load this package with (require 'evoke).  Only the interfaces listed below
;; are supported for external consumers.  Do not require files under lisp/.
;;
;; --- Customization Variables ---
;;
;; Variable: evoke-default-palette
;; Default EGAF color palette used by Evoke (`emacs', `dark', or `light').
;;
;; Variable: evoke-placement
;; Default floating placement (`top-center' or `center').
;;
;; Variable: evoke-default-width
;; Preferred pixel width in two-pane rich layout.
;;
;; Variable: evoke-default-height
;; Preferred pixel height in two-pane rich layout.
;;
;; Variable: evoke-compact-width
;; Preferred pixel width in single-pane compact layout.
;;
;; Variable: evoke-compact-height
;; Preferred pixel height in single-pane compact layout.
;;
;; Variable: evoke-preview-debounce
;; Trailing debounce in seconds before loading rich preview content.
;;
;; Variable: evoke-frecency-file
;; SQLite database path storing Evoke frecency records, or nil for memory-only.
;;
;; Variable: evoke-default-sources
;; Ordered list of built-in source symbols opened by `M-x evoke'.
;;
;; Variable: evoke-embark-bridge
;; When non-nil and `embark' is loaded, merge `embark-*-map' into `:more' actions.
;;
;; Variable: evoke-completing-read-exclude-commands
;; Commands that bypass `evoke-completing-read-mode' and use standard minibuffer.
;;
;; Variable: evoke-completing-read-max-depth
;; Maximum nested `evoke-completing-read' depth before falling back to minibuffer.
;;
;; --- Candidate Items & Five Declarative Registries ---
;;
;; Function: evoke-item-p (cl-x)
;; Return non-nil when CL-X is an `evoke-item' struct.
;;;###autoload (autoload 'evoke-item-p "evoke" nil nil)
;;
;; Function: evoke-item-create (&key id title subtitle category source group value match-text icon badge badge-color match-spans (score 0.0) meta)
;; Construct a candidate `evoke-item' struct.
;;;###autoload (autoload 'evoke-item-create "evoke" nil nil)
;;
;; Function: evoke-item-id (cl-x)
;; Return unique identifier string of `evoke-item' CL-X.
;;;###autoload (autoload 'evoke-item-id "evoke" nil nil)
;;
;; Function: evoke-item-title (cl-x)
;; Return primary title string of `evoke-item' CL-X.
;;;###autoload (autoload 'evoke-item-title "evoke" nil nil)
;;
;; Function: evoke-item-subtitle (cl-x)
;; Return secondary subtitle string of `evoke-item' CL-X.
;;;###autoload (autoload 'evoke-item-subtitle "evoke" nil nil)
;;
;; Function: evoke-item-category (cl-x)
;; Return completion category symbol of `evoke-item' CL-X.
;;;###autoload (autoload 'evoke-item-category "evoke" nil nil)
;;
;; Function: evoke-item-source (cl-x)
;; Return source symbol of `evoke-item' CL-X.
;;;###autoload (autoload 'evoke-item-source "evoke" nil nil)
;;
;; Function: evoke-item-group (cl-x)
;; Return optional group heading string of `evoke-item' CL-X.
;;;###autoload (autoload 'evoke-item-group "evoke" nil nil)
;;
;; Function: evoke-item-value (cl-x)
;; Return underlying payload value of `evoke-item' CL-X.
;;;###autoload (autoload 'evoke-item-value "evoke" nil nil)
;;
;; Function: evoke-item-badge (cl-x)
;; Return right-aligned badge label of `evoke-item' CL-X.
;;;###autoload (autoload 'evoke-item-badge "evoke" nil nil)
;;
;; Function: evoke-item-meta (cl-x)
;; Return extension metadata plist of `evoke-item' CL-X.
;;;###autoload (autoload 'evoke-item-meta "evoke" nil nil)
;;
;; Function: evoke-item-match-string (item)
;; Return cached searchable text string for `evoke-item' ITEM.
;;;###autoload (autoload 'evoke-item-match-string "evoke" nil nil)
;;
;; Function: evoke-register-source (name &key title category narrow-key icon (priority 50) enabled-p items async (debounce 0.08) (min-query 0) (match-mode 'emacs) (default-limit 8) actions export)
;; Register or replace Evoke source NAME.
;;;###autoload (autoload 'evoke-register-source "evoke" nil nil)
;;
;; Macro: evoke-define-source (name &rest spec)
;; Declaratively register Evoke source NAME with keyword SPEC.
;;
;; Function: evoke-source-get (name)
;; Return registered source descriptor for NAME, or nil.
;;;###autoload (autoload 'evoke-source-get "evoke" nil nil)
;;
;; Function: evoke-sources (&optional names)
;; Return ordered list of registered source descriptors.
;;;###autoload (autoload 'evoke-sources "evoke" nil nil)
;;
;; Function: evoke-register-previewer (category &key debounce fast rich)
;; Register or replace Evoke previewer for CATEGORY.
;;;###autoload (autoload 'evoke-register-previewer "evoke" nil nil)
;;
;; Macro: evoke-define-previewer (category &rest spec)
;; Declaratively register Evoke previewer for CATEGORY with keyword SPEC.
;;
;; Function: evoke-previewer-get (category)
;; Return previewer descriptor for CATEGORY, falling back to `default'.
;;;###autoload (autoload 'evoke-previewer-get "evoke" nil nil)
;;
;; Function: evoke-has-rich-previewer-p (category)
;; Return non-nil when CATEGORY has a dedicated rich previewer.
;;;###autoload (autoload 'evoke-has-rich-previewer-p "evoke" nil nil)
;;
;; Function: evoke-register-actions (category &key primary quick more embark-map)
;; Register or replace Evoke action set for CATEGORY.
;;;###autoload (autoload 'evoke-register-actions "evoke" nil nil)
;;
;; Macro: evoke-define-actions (category &rest spec)
;; Declaratively register Evoke actions for CATEGORY with keyword SPEC.
;;
;; Function: evoke-actions-for (item)
;; Return resolved action plist `(:primary :quick :more :all)' for ITEM.
;;;###autoload (autoload 'evoke-actions-for "evoke" nil nil)
;;
;; Function: evoke-register-exporter (category fn)
;; Register native buffer exporter FN for CATEGORY.
;;;###autoload (autoload 'evoke-register-exporter "evoke" nil nil)
;;
;; Macro: evoke-define-exporter (category fn)
;; Declaratively register exporter FN for CATEGORY.
;;
;; Function: evoke-exporter-for (category &optional source-name)
;; Return exporter function for SOURCE-NAME or CATEGORY.
;;;###autoload (autoload 'evoke-exporter-for "evoke" nil nil)
;;
;; Function: evoke-register-profile (name &key title sources (initial-scope 'all) (layout 'rich) placement width height placeholder)
;; Register or replace declarative Evoke workspace profile NAME.
;;;###autoload (autoload 'evoke-register-profile "evoke" nil nil)
;;
;; Macro: evoke-define-profile (name &rest spec)
;; Declaratively register Evoke workspace profile NAME with keyword SPEC.
;;
;; Function: evoke-profile-get (name)
;; Return registered profile descriptor for NAME, or nil.
;;;###autoload (autoload 'evoke-profile-get "evoke" nil nil)
;;
;; Function: evoke-history-push (profile query)
;; Record non-empty QUERY into PROFILE's query history.
;;;###autoload (autoload 'evoke-history-push "evoke" nil nil)
;;
;; Function: evoke-history-get (profile)
;; Return list of recent queries recorded for PROFILE.
;;;###autoload (autoload 'evoke-history-get "evoke" nil nil)
;;
;; Function: evoke-record-visit (category key)
;; Record an interactive visit for `(CATEGORY . KEY)' in frecency storage.
;;;###autoload (autoload 'evoke-record-visit "evoke" nil nil)
;;
;; Function: evoke-frecency-score (category key)
;; Return current decayed frecency score for `(CATEGORY . KEY)'.
;;;###autoload (autoload 'evoke-frecency-score "evoke" nil nil)
;;
;; Function: evoke-split-async-query (query)
;; Split QUERY at the first `#' into `(PRIMARY . SECONDARY)'.
;;;###autoload (autoload 'evoke-split-async-query "evoke" nil nil)
;;
;; Function: evoke-match-items (items query &key (match-mode 'emacs) (frecency-p t) limit)
;; Filter, rank, and compute match highlight spans for ITEMS matching QUERY.
;;;###autoload (autoload 'evoke-match-items "evoke" nil nil)
;;
;; --- Unified Frontdoors & Interactive Commands ---
;;
;; Function: evoke-current-session ()
;; Return the topmost live `evoke-session', or nil.
;;;###autoload (autoload 'evoke-current-session "evoke" nil nil)
;;
;; Function: evoke-live-p ()
;; Return non-nil when an Evoke floating session is currently open.
;;;###autoload (autoload 'evoke-live-p "evoke" nil nil)
;;
;; Function: evoke-close (&optional abort)
;; Close the topmost active Evoke session if any.
;;;###autoload (autoload 'evoke-close "evoke" nil t)
;;
;; Function: evoke-open (&key profile (name 'evoke) (mode 'hub) title sources initial-scope (initial-query "") layout width height placement palette placeholder backend headless parent-frame on-close)
;; Open or switch an Evoke floating session for PROFILE or explicit SOURCES.
;;;###autoload (autoload 'evoke-open "evoke" nil nil)
;;
;; Function: evoke (&optional initial-scope)
;; Toggle the global Evoke floating search, preview, and action hub.
;;;###autoload (autoload 'evoke "evoke" nil t)
;;
;; Function: evoke-buffers ()
;; Open Evoke focused on live Emacs buffers.
;;;###autoload (autoload 'evoke-buffers "evoke" nil t)
;;
;; Function: evoke-files ()
;; Open Evoke focused on current project files.
;;;###autoload (autoload 'evoke-files "evoke" nil t)
;;
;; Function: evoke-recentf ()
;; Open Evoke focused on recent files.
;;;###autoload (autoload 'evoke-recentf "evoke" nil t)
;;
;; Function: evoke-bookmarks ()
;; Open Evoke focused on Emacs bookmarks.
;;;###autoload (autoload 'evoke-bookmarks "evoke" nil t)
;;
;; Function: evoke-org ()
;; Open Evoke focused on Org headings across open and agenda files.
;;;###autoload (autoload 'evoke-org "evoke" nil t)
;;
;; Function: evoke-kill-ring ()
;; Open Evoke focused on kill-ring and clipboard history.
;;;###autoload (autoload 'evoke-kill-ring "evoke" nil t)
;;
;; Function: evoke-ripgrep ()
;; Open Evoke for live async ripgrep project search (supports `#' refinement).
;;;###autoload (autoload 'evoke-ripgrep "evoke" nil t)
;;
;; Function: evoke-lines ()
;; Open Evoke for live GPU Swiper-style search over lines in the current buffer.
;;;###autoload (autoload 'evoke-lines "evoke" nil t)
;;
;; Function: evoke-git ()
;; Open Evoke focused on Git working-tree changes and branches.
;;;###autoload (autoload 'evoke-git "evoke" nil t)
;;
;; Function: evoke-symbols ()
;; Open Evoke focused on Emacs functions, variables, and faces.
;;;###autoload (autoload 'evoke-symbols "evoke" nil t)
;;
;; Function: evoke-commands ()
;; Open Evoke focused on interactive Emacs commands (`M-x').
;;;###autoload (autoload 'evoke-commands "evoke" nil t)
;;
;; Function: evoke-completing-read (prompt collection &optional predicate require-match initial-input hist def inherit-input-method)
;; GPU-accelerated `completing-read-function' backed by Evoke's unified kernel.
;;;###autoload (autoload 'evoke-completing-read "evoke" nil nil)
;;
;; Function: evoke-completing-read-mode (&optional arg)
;; Global minor mode routing `completing-read' through Evoke's GPU popup.
;;;###autoload (autoload 'evoke-completing-read-mode "evoke" nil t)
;;
;; Function: evoke-act (&optional target &key backend headless)
;; Open a cursor-anchored GPU action card for TARGET or thing at point.
;;;###autoload (autoload 'evoke-act "evoke" nil t)

;;; Code:

(eval-and-compile
  (let ((lisp-dir
         (catch 'found
           (dolist (file (list (bound-and-true-p byte-compile-current-file)
                               (and load-file-name
                                    (not (string-suffix-p ".eln" load-file-name))
                                    load-file-name)
                               (locate-library "evoke")
                               buffer-file-name))
             (when (stringp file)
               (let* ((dir (file-name-directory file))
                      (sub (and dir (expand-file-name "lisp" dir))))
                 (when (and sub
                            (file-directory-p sub)
                            (or (file-exists-p (expand-file-name "evoke.el" dir))
                                (file-exists-p (expand-file-name "evoke.elc" dir))))
                   (throw 'found sub)))))))
        (mods '(evoke-core evoke-match evoke-session evoke-preview
                evoke-actions evoke-sources evoke-ui evoke-input
                evoke-completing evoke-act)))
    (when lisp-dir
      (add-to-list 'load-path lisp-dir))
    (when (bound-and-true-p load-path-filter--cache)
      (set 'load-path-filter--cache nil))
    ;; During live in-session upgrades, scrub stale `evoke-*' `cl-defstruct'
    ;; slot inliners and reload the new `lisp/*.el' sources in dependency order
    ;; before `lisp/*.el' byte-compiles.
    (when (and lisp-dir
               (bound-and-true-p byte-compile-current-file)
               (catch 'stale
                 (dolist (m mods)
                   (when (featurep m)
                     (let ((loaded (catch 'lh
                                     (dolist (e load-history)
                                       (when (member (cons 'provide m) (cdr e))
                                         (throw 'lh (car e)))))))
                       (when (or (not (stringp loaded))
                                 (not (file-equal-p (file-name-directory loaded)
                                                    lisp-dir)))
                         (throw 'stale t)))))))
      (require 'cl-lib)
      (require 'egfx)
      (require 'egaf)
      (mapatoms
       (lambda (sym)
         (let ((cm (get sym 'compiler-macro)))
           (when (and (symbolp cm)
                      (string-prefix-p "evoke-" (symbol-name sym))
                      (string-suffix-p "--inliner" (symbol-name cm)))
             (put sym 'compiler-macro nil)
             (put sym 'byte-optimizer nil)
             (put sym 'side-effect-free nil)
             (put sym 'document-generalized-variable nil)))))
      (dolist (m mods)
        (let ((src (expand-file-name (concat (symbol-name m) ".el") lisp-dir)))
          (when (file-exists-p src)
            (load src nil t t)))))))

(require 'cl-lib)
(require 'egfx)
(require 'egaf)
(require 'evoke-core)
(require 'evoke-match)
(require 'evoke-session)
(require 'evoke-preview)
(require 'evoke-actions)
(require 'evoke-sources)
(require 'evoke-ui)
(require 'evoke-input)
(require 'evoke-completing)
(require 'evoke-act)

(defun evoke-live-p ()
  "Return non-nil when an Evoke floating session is currently open."
  (not (null (evoke-current-session))))

(defun evoke-close (&optional abort)
  "Close the topmost active Evoke floating session, if any."
  (interactive)
  (when-let* ((session (evoke-current-session)))
    (egaf-popup-close (evoke-session-popup session) abort)))

(cl-defun evoke-open (&key profile (name 'evoke) (mode 'hub) title sources
                           initial-scope (initial-query "")
                           layout width height placement palette placeholder
                           backend headless parent-frame on-close)
  "Open or switch an Evoke floating session for PROFILE or explicit SOURCES.
Returns the live `evoke-session' (or nil when toggling closed)."
  (let* ((pdef (and profile (evoke-profile-get profile)))
         (eff-name (or (and profile (eq name 'evoke) (intern (format "evoke-%s" profile)))
                       name))
         (eff-sources (or sources
                          (and pdef (evoke--profile-def-sources pdef))
                          evoke-default-sources))
         (target-scope (or initial-scope
                           (and pdef (evoke--profile-def-initial-scope pdef))
                           'all))
         (eff-layout (or layout (and pdef (evoke--profile-def-layout pdef)) 'rich))
         (eff-title (or title (and pdef (evoke--profile-def-title pdef))))
         (eff-ph (or placeholder (and pdef (evoke--profile-def-placeholder pdef))))
         (eff-place (or placement
                        (and pdef (evoke--profile-def-placement pdef))
                        evoke-placement))
         (eff-w (or width
                    (and pdef (evoke--profile-def-width pdef))
                    (if (eq eff-layout 'compact)
                        evoke-compact-width
                      evoke-default-width)))
         (eff-h (or height
                    (and pdef (evoke--profile-def-height pdef))
                    (if (eq eff-layout 'compact)
                        evoke-compact-height
                      evoke-default-height)))
         (existing (evoke-current-session)))
    (cond
     ((and existing
           (eq (evoke-session-name existing) eff-name)
           (eq (evoke-session-scope existing) target-scope)
           (null (evoke-session-narrow-source existing))
           (string-empty-p (or initial-query "")))
      (egaf-popup-close (evoke-session-popup existing) nil)
      nil)
     ((and existing (eq (evoke-session-name existing) eff-name))
      (when (assq target-scope (evoke-session-sections existing))
        (evoke--session-set-scope existing target-scope))
      existing)
     (t
      (let* ((win (selected-window))
             (buf (window-buffer win))
             (parent (or parent-frame (window-frame win)))
             (session (evoke--session-make
                       :id (cl-incf evoke--session-seq)
                       :name eff-name
                       :profile (or profile eff-name)
                       :mode mode
                       :outcome 'act
                       :title eff-title
                       :placeholder eff-ph
                       :caller-buffer buf
                       :caller-window win
                       :parent-frame parent
                       :sources eff-sources
                       :scope target-scope
                       :query (or initial-query "")
                       :layout-mode eff-layout
                       :on-close on-close)))
        (evoke--session-rebuild-sections session)
        (let ((popup
               (egaf-popup-open
                :name eff-name
                :parent-frame parent
                :anchor-window win
                :width eff-w
                :height eff-h
                :placement eff-place
                :palette (or palette evoke-default-palette)
                :backend backend
                :headless headless
                :state (list :rev 0 :query (or initial-query ""))
                :input-id 'evoke-search-input
                :on-self-insert (lambda (ch) (evoke--input-self-insert session ch))
                :keymap (lambda (_app _pop) (evoke--input-build-keymap session))
                :render (lambda (app st vw vh)
                          (evoke--ui-render session app st vw vh))
                :on-close (lambda (_pop aborted)
                            (evoke--session-cleanup session)
                            (when (functionp on-close)
                              (funcall on-close session aborted))))))
          (setf (evoke-session-popup session) popup)
          (push session evoke--session-stack)
          (when-let* ((app (egaf-popup-app popup)))
            (ignore-errors
              (egaf-app-set-input app 'evoke-search-input (or initial-query ""))))
          (evoke--session-refresh session t)
          session))))))

(defun evoke (&optional initial-scope)
  "Toggle the global Evoke floating search, preview, and action hub.
When INITIAL-SCOPE is a registered source symbol, start on that section."
  (interactive)
  (evoke-open :name 'evoke
              :profile 'default
              :sources evoke-default-sources
              :initial-scope (or initial-scope 'all)))

(defun evoke-buffers ()
  "Open Evoke focused on live Emacs buffers."
  (interactive)
  (evoke-open :name 'evoke :sources evoke-default-sources :initial-scope 'buffers))

(defun evoke-files ()
  "Open Evoke focused on current project files."
  (interactive)
  (evoke-open :name 'evoke :sources evoke-default-sources :initial-scope 'project-files))

(defun evoke-recentf ()
  "Open Evoke focused on recent files."
  (interactive)
  (evoke-open :name 'evoke :sources evoke-default-sources :initial-scope 'recentf))

(defun evoke-bookmarks ()
  "Open Evoke focused on Emacs bookmarks."
  (interactive)
  (evoke-open :name 'evoke :sources evoke-default-sources :initial-scope 'bookmarks))

(defun evoke-org ()
  "Open Evoke focused on Org headings across open and agenda files."
  (interactive)
  (evoke-open :profile 'org :mode 'domain))

(defun evoke-kill-ring ()
  "Open Evoke focused on kill-ring and clipboard history."
  (interactive)
  (evoke-open :profile 'kill-ring :mode 'domain))

(defun evoke-ripgrep ()
  "Open Evoke for live async ripgrep project search (supports `#' refinement)."
  (interactive)
  (evoke-open :profile 'ripgrep :mode 'domain))

(defun evoke-lines ()
  "Open Evoke for live GPU Swiper-style search over lines in the current buffer."
  (interactive)
  (evoke-open :profile 'lines :mode 'domain))

(defun evoke-git ()
  "Open Evoke focused on Git working-tree changes and branches."
  (interactive)
  (evoke-open :profile 'git :mode 'domain))

(defun evoke-symbols ()
  "Open Evoke focused on Emacs functions, variables, and faces."
  (interactive)
  (evoke-open :profile 'symbols :mode 'domain))

(defun evoke-commands ()
  "Open Evoke focused on interactive Emacs commands (`M-x')."
  (interactive)
  (evoke-open :name 'evoke :sources evoke-default-sources :initial-scope 'commands))

(provide 'evoke)
;;; evoke.el ends here
