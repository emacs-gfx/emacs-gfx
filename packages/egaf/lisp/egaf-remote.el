;;; egaf-remote.el --- Host-agnostic remote projection SPI for EGAF -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Kinney Zhang
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Pure, transport-agnostic Remote Host Adapter SPI for EGAF.
;; Allows external display packages (such as `egaf-web' for Web browsers or
;; future standalone desktop/remote shells) to project `egaf-defapp'
;; applications, manage isolated multi-client sessions, virtualize `egaf-popup'
;; windows, and synchronize routes/appearance strictly via public `egaf' APIs
;; with zero Web or transport coupling inside `egaf' core.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'egfx)
(require 'egaf-signal)
(require 'egaf-theme)
(require 'egaf-style)
(require 'egaf-node)
(require 'egaf-layout)
(require 'egaf-scene)
(require 'egaf-runtime)
(require 'egaf-popup)
(require 'egaf-emacs)

(defvar egaf--remote-hosts (make-hash-table :test #'eq)
  "Registered remote host adapter plists keyed by host symbol (e.g. `web').")

(defun egaf--remote-host-for-session (sess)
  "Return registered host plist for session token SESS."
  (when (consp sess)
    (gethash (car sess) egaf--remote-hosts)))

(defun egaf--remote-dispatch-popup-session ()
  "Dispatch popup session lookup to active remote host adapter."
  (when-let* ((host (egaf--remote-host-for-session egaf--active-remote-session))
              (fn (plist-get host :popup-session)))
    (funcall fn egaf--active-remote-session)))

(defun egaf--remote-dispatch-popup-lifecycle (action popup &rest args)
  "Dispatch POPUP lifecycle ACTION with ARGS to its owning remote host."
  (let* ((sess (or (and (eq action :open) (car args))
                   (egaf--popup-remote-session popup)
                   egaf--active-remote-session))
         (host (egaf--remote-host-for-session sess))
         (fn (and host (plist-get host :popup-lifecycle))))
    (when (functionp fn)
      (apply fn action popup args))))

(defun egaf--remote-dispatch-popup-live-p (popup)
  "Ask POPUP's owning remote host adapter whether its session remains live."
  (let* ((sess (egaf--popup-remote-session popup))
         (host (egaf--remote-host-for-session sess))
         (fn (and host (plist-get host :popup-live))))
    (if (functionp fn)
        (funcall fn popup sess)
      nil)))

(defun egaf--remote-dispatch-minibuffer (sess app fn)
  "Dispatch async minibuffer callback FN on APP to SESS's remote host."
  (if-let* ((host (egaf--remote-host-for-session sess))
            (runner (plist-get host :minibuffer-runner)))
      (funcall runner sess app fn)
    (funcall fn)))

(defun egaf--remote-dispatch-text-view (sess buffer-name buf)
  "Dispatch read-only text/Org BUF viewer to SESS's remote host."
  (when-let* ((host (egaf--remote-host-for-session sess))
              (runner (plist-get host :text-view-runner)))
    (funcall runner sess buffer-name buf)))

(defun egaf--remote-sync-dispatchers ()
  "Install or clear core remote hook pointers based on `egaf--remote-hosts'."
  (if (> (hash-table-count egaf--remote-hosts) 0)
      (setq egaf--popup-remote-session-fn #'egaf--remote-dispatch-popup-session
            egaf--popup-remote-lifecycle-fn #'egaf--remote-dispatch-popup-lifecycle
            egaf--popup-remote-live-fn #'egaf--remote-dispatch-popup-live-p
            egaf--remote-minibuffer-runner #'egaf--remote-dispatch-minibuffer
            egaf--remote-text-view-runner #'egaf--remote-dispatch-text-view)
    (setq egaf--popup-remote-session-fn nil
          egaf--popup-remote-lifecycle-fn nil
          egaf--popup-remote-live-fn nil
          egaf--remote-minibuffer-runner nil
          egaf--remote-text-view-runner nil)))

(defun egaf-remote-active-session ()
  "Return the active `(HOST-KEY . ID)' remote session token, or nil."
  egaf--active-remote-session)

(cl-defun egaf-remote-with-session (session fn &key sync-input headless-theme)
  "Call zero-arg FN inside remote SESSION context.
When SYNC-INPUT is non-nil, flushes peer scene commits synchronously.
When HEADLESS-THEME is `light' or `dark', binds headless auto-theme mode."
  (let ((egaf--active-remote-session session)
        (egaf--sync-peer-input-p (or sync-input egaf--sync-peer-input-p))
        (egaf--headless-theme-mode
         (if (memq headless-theme '(light dark))
             headless-theme
           egaf--headless-theme-mode)))
    (funcall fn)))

(cl-defun egaf-remote-register-host (host-key &key popup-session
                                              popup-lifecycle
                                              popup-live
                                              minibuffer-runner
                                              text-view-runner)
  "Register external remote host adapter callbacks under symbol HOST-KEY."
  (unless (and (symbolp host-key) host-key)
    (user-error "egaf-remote-register-host: HOST-KEY must be a non-nil symbol"))
  (puthash host-key
           (list :popup-session popup-session
                 :popup-lifecycle popup-lifecycle
                 :popup-live popup-live
                 :minibuffer-runner minibuffer-runner
                 :text-view-runner text-view-runner)
           egaf--remote-hosts)
  (egaf--remote-sync-dispatchers)
  host-key)

(defun egaf-remote-unregister-host (host-key)
  "Unregister external remote host adapter HOST-KEY."
  (remhash host-key egaf--remote-hosts)
  (egaf--remote-sync-dispatchers)
  t)

(defun egaf-remote-app-catalog (&optional allowed-apps)
  "Return catalog plist list for registered EGAF apps (filtered by ALLOWED-APPS)."
  (let* ((syms (sort (copy-sequence (egaf-registered-apps))
                     (lambda (a b)
                       (let ((sa (string-suffix-p "-sidebar" (symbol-name a)))
                             (sb (string-suffix-p "-sidebar" (symbol-name b))))
                         (if (eq sa sb)
                             (string< (symbol-name a) (symbol-name b))
                           (not sa))))))
         (out nil))
    (dolist (sym syms)
      (when (or (null allowed-apps) (memq sym allowed-apps))
        (let* ((spec (gethash sym egaf--app-specs))
               (doc (or (plist-get spec :doc) ""))
               (side (not (null (plist-get spec :side))))
               (live (not (null (egaf-app-find sym)))))
          (push (list :name sym
                      :slug (symbol-name sym)
                      :doc doc
                      :side side
                      :live live)
                out))))
    (nreverse out)))

(cl-defun egaf-remote-open-session (app-name session-id &key isolate headless-theme)
  "Return or headlessly mount APP-NAME for remote SESSION-ID.
When ISOLATE is non-nil, mounts an independent session-scoped `egaf-app'
so concurrent tabs or devices never interfere with each other's view state."
  (unless (gethash app-name egaf--app-specs)
    (when (locate-library (symbol-name app-name))
      (require app-name nil t)))
  (unless (gethash app-name egaf--app-specs)
    (user-error "EGAF application `%s' is not registered" app-name))
  (let* ((egaf--headless-theme-mode
          (if (memq headless-theme '(light dark))
              headless-theme
            egaf--headless-theme-mode))
         (app (if isolate
                  (egaf--open-session-app app-name session-id)
                (egaf-app-ensure app-name :headless t))))
    (when (and (not (display-graphic-p))
               (memq headless-theme '(light dark))
               (eq (egaf-app-palette-spec app) 'emacs))
      (egaf--apply-style app))
    app))

(defun egaf-remote-live-apps (&optional app-name)
  "Return all live primary and session `egaf-app' instances (or for APP-NAME)."
  (egaf--all-live-apps app-name))

(cl-defun egaf-remote-attach-view (app &key id (width 1280.0) (height 800.0)
                                       scale on-scene)
  "Attach an external `'remote' viewport onto APP, returning `(VIEW . CANVAS)'."
  (egaf--attach-remote-peer
   app :id id :width width :height height :scale scale :on-scene on-scene))

(defun egaf-remote-detach-view (app view)
  "Detach and destroy external remote VIEW from APP."
  (egaf--detach-remote-peer app view))

(defun egaf--remote-lbox-has-wheel-p (lbox)
  "Return non-nil when LBOX or any descendant declares custom `:on-wheel'."
  (and (egaf-lbox-p lbox)
       (let ((node (egaf-lbox-node lbox)))
         (or (and node (functionp (plist-get (egaf-node-props node) :on-wheel)))
             (cl-some #'egaf--remote-lbox-has-wheel-p
                      (egaf-lbox-children lbox))))))

(defun egaf-remote-view-scroll-zones (view)
  "Collect scroll-zone descriptor plists from external VIEW's retained scene."
  (when-let* ((scene (and (egaf--peer-view-p view)
                          (egaf--peer-view-scene view)))
              (sg-ht (egaf--scene-scroll-groups scene)))
    (when (> (hash-table-count sg-ht) 0)
      (let ((zones nil))
        (maphash
         (lambda (_sid info)
           (let* ((gid (plist-get info :gid))
                  (lbox (plist-get info :lbox))
                  (node (and (egaf-lbox-p lbox) (egaf-lbox-node lbox)))
                  (props (and node (egaf-node-props node)))
                  (max-sx (float (or (and lbox (egaf-lbox-max-scroll-x lbox)) 0.0)))
                  (max-sy (float (or (and lbox (egaf-lbox-max-scroll-y lbox)) 0.0))))
             (when (and (integerp gid) (> gid 0) (egaf-lbox-p lbox)
                        (or (> max-sx 0.5) (> max-sy 0.5)))
               (let ((opt-ok (and (not (plist-get info :has-sticky))
                                  (not (plist-get props :virtual-scroll))
                                  (not (plist-get props :on-scroll))
                                  (not (egaf--remote-lbox-has-wheel-p lbox)))))
                 (push (list :gid gid
                             :flags (if opt-ok 1 0)
                             :ax (float (or (egaf-lbox-abs-x lbox) 0.0))
                             :ay (float (or (egaf-lbox-abs-y lbox) 0.0))
                             :vw (float (or (egaf-lbox-w lbox) 0.0))
                             :vh (float (or (egaf-lbox-h lbox) 0.0))
                             :sx (float (or (egaf-lbox-scroll-x lbox) 0.0))
                             :sy (float (or (egaf-lbox-scroll-y lbox) 0.0))
                             :max-sx max-sx
                             :max-sy max-sy)
                       zones)))))
         sg-ht)
        zones))))

(defun egaf-remote--app-style-fn (app)
  "Return `<app-name>-ui-apply-style' function for custom brand APP, or nil."
  (when-let* ((nm (and (egaf-app-p app) (egaf-app-name app)))
              (base (string-remove-suffix "-sidebar" (symbol-name nm)))
              (fn (intern-soft (concat base "-ui-apply-style"))))
    (and (fboundp fn) fn)))

(defun egaf-remote-app-appearance (app)
  "Return appearance snapshot plist `(:theme :font-preset :scale :bg)' for APP."
  (when (egaf-app-p app)
    (let* ((psrc (egaf-app-palette-source app))
           (st-th (let ((v (egaf-untracked (egaf-get app :theme 'egaf--none))))
                    (and (symbolp v) (not (eq v 'egaf--none)) v)))
           (theme (or (and (keywordp psrc)
                           (not (memq psrc '(:dark :light :emacs)))
                           (egaf-untracked (egaf-get app psrc)))
                      st-th
                      (and (symbolp (egaf-app-palette-spec app))
                           (egaf-app-palette-spec app))
                      'emacs))
           (tsrc (egaf-app-typography-source app))
           (st-fp (let ((v (egaf-untracked (egaf-get app :font-preset 'egaf--none))))
                    (and (not (eq v 'egaf--none)) v)))
           (raw-typo (or (and (keywordp tsrc)
                              (egaf-untracked (egaf-get app tsrc)))
                         st-fp
                         (egaf-app-typography-spec app)
                         'system))
           (font-id (egaf-normalize-typography-id raw-typo))
           (sc-spec (egaf-app-scale-spec app))
           (scale (cond
                   ((and (consp sc-spec)
                         (memq (car sc-spec) '(:fixed fixed))
                         (numberp (cdr sc-spec))
                         (> (cdr sc-spec) 0))
                    (float (cdr sc-spec)))
                   ((and (numberp sc-spec) (> sc-spec 0))
                    (float sc-spec))
                   (t 'auto))))
      (list :theme (if (symbolp theme) theme 'emacs)
            :font-preset font-id
            :scale scale
            :effective-scale (egaf-app-effective-scale app)
            :bg (plist-get (egaf-app-style app) :bg)))))

(cl-defun egaf-remote-apply-appearance (app &key theme font-preset scale
                                            headless-theme)
  "Apply per-device THEME, FONT-PRESET, SCALE, or HEADLESS-THEME onto APP."
  (when (and (egaf-app-p app) (egaf-live-p app))
    (let ((egaf--headless-theme-mode
           (if (memq headless-theme '(light dark))
               headless-theme
             egaf--headless-theme-mode))
          (style-fn (egaf-remote--app-style-fn app)))
      (cond
       ((and style-fn (or (and theme (symbolp theme))
                          (and font-preset (symbolp font-preset))))
        (funcall style-fn app
                 (and (symbolp theme) theme)
                 (and (symbolp font-preset) font-preset)))
       (t
        (when (and theme (symbolp theme))
          (let ((psrc (egaf-app-palette-source app)))
            (when (and (keywordp psrc) (not (memq psrc '(:dark :light :emacs))))
              (egaf-set app psrc theme)))
          (when (memq theme '(emacs dark light))
            (egaf-set-palette app theme)))
        (when (and font-preset (symbolp font-preset))
          (let ((tsrc (egaf-app-typography-source app)))
            (when (keywordp tsrc)
              (egaf-set app tsrc font-preset)))
          (egaf-set-typography app font-preset))))
      (when scale
        (let ((spec (cond
                     ((and (numberp scale) (>= scale 0.5) (<= scale 3.0))
                      (cons :fixed (float scale)))
                     ((eq scale 'auto) 'auto)
                     (t nil))))
          (when spec
            (unless (eq (egaf-untracked (egaf-get app :ui-scale-spec 'egaf--none))
                        'egaf--none)
              (egaf-set app :ui-scale-spec spec))
            (egaf-set-scale app spec))))
      (when (and headless-theme
                 (not theme)
                 (not (display-graphic-p))
                 (or (eq (egaf-app-palette-spec app) 'emacs)
                     (eq (egaf-untracked (egaf-get app :theme)) 'emacs)))
        (if style-fn
            (funcall style-fn app nil nil)
          (egaf--apply-style app)))
      (egaf-remote-app-appearance app))))

(defun egaf-remote-app-route (app)
  "Return `(TITLE . ALIST)' route record from APP's `:bookmark-make', or nil."
  (when (and (egaf-app-p app)
             (egaf-live-p app)
             (functionp (egaf-app-bookmark-make app)))
    (condition-case nil
        (funcall (egaf-app-bookmark-make app) app)
      (error nil))))

(defun egaf-remote-jump-route (app record)
  "Restore APP navigation state from RECORD alist via `:bookmark-jump'."
  (when (and (egaf-app-p app)
             (egaf-live-p app)
             (listp record)
             (functionp (egaf-app-bookmark-jump app)))
    (condition-case nil
        (progn
          (funcall (egaf-app-bookmark-jump app) app record)
          t)
      (error nil))))

(defun egaf-remote-popup-op (op popup &rest args)
  "Execute remote popup host operation OP on POPUP with ARGS.
Supported OP keywords:
- `:session': return POPUP's owning remote session token.
- `:scrim': `(STYLE)' -> resolve modal backdrop CSS RGBA string.
- `:focus-input': ensure POPUP's `:input-id' editable holds focus.
- `:dispatch-key': `(VIEW KEY-STR)' -> route key event inside POPUP's VIEW.
- `:reposition': `(VW VH)' -> recompute and store `(RX RY RW RH)' geometry.
- `:destroy-session': `(SESSION-ID)' -> destroy all popups owned by session."
  (pcase op
    (:session
     (egaf--popup-remote-session popup))
    (:scrim
     (let* ((st (car args))
            (host (and (egaf-popup-p popup) (egaf-popup-scrim-app popup)))
            (ovr (and (egaf-app-p host) (egaf-app-style-overrides host))))
       (if (and ovr (plist-member ovr :scrim))
           (plist-get st :scrim)
         (egaf--resolve-scrim (plist-get st :scrim)
                              (plist-get st :dark)))))
    (:focus-input
     (let* ((papp (and (egaf-popup-p popup) (egaf-popup-app popup)))
            (in-id (and (egaf-popup-p popup) (egaf-popup-input-id popup))))
       (when (and in-id (egaf-live-p papp)
                  (not (equal (egaf-app-focused-id papp) in-id)))
         (ignore-errors (egaf-focus papp in-id)))))
    (:dispatch-key
     (let ((view (nth 0 args))
           (kstr (nth 1 args))
           (papp (and (egaf-popup-p popup) (egaf-popup-app popup))))
       (when (and (egaf-live-p papp) (stringp kstr))
         (egaf--call-with-peer-view
          papp view
          (lambda ()
            (egaf--sync-editables papp (egaf-app-lbox papp))
            (egaf--popup-dispatch-key popup kstr)
            (when (egaf-live-p papp)
              (egaf--sync-ime-cursor-spot papp)))))))
    (:reposition
     (when (and (egaf-popup-p popup) (egaf-popup-live-p popup))
       (let ((vw (float (or (nth 0 args) 1280.0)))
             (vh (float (or (nth 1 args) 800.0))))
         (when-let* ((rm (gethash popup egaf--popup-remote-meta)))
           (plist-put rm :vw vw)
           (plist-put rm :vh vh)
           (let* ((geom (egaf--popup-compute-box-geometry
                         vw vh
                         (egaf-popup-width popup)
                         (egaf-popup-height popup)
                         (egaf-popup-placement popup)
                         (egaf-popup-margin popup)
                         (egaf-popup-top-ratio popup)))
                  (rx (nth 0 geom)) (ry (nth 1 geom))
                  (rw (nth 2 geom)) (rh (nth 3 geom)))
             (plist-put rm :x rx)
             (plist-put rm :y ry)
             (plist-put rm :w rw)
             (plist-put rm :h rh)
             geom)))))
    (:destroy-session
     (let ((sess (car args))
           (to-destroy nil))
       (maphash (lambda (k pop)
                  (when (or (equal (car-safe k) sess)
                            (equal (egaf--popup-remote-session pop) sess))
                    (cl-pushnew pop to-destroy :test #'eq)))
                egaf--popup-pool)
       (dolist (pop egaf--popup-stack)
         (when (equal (egaf--popup-remote-session pop) sess)
           (cl-pushnew pop to-destroy :test #'eq)))
       (dolist (pop to-destroy)
         (ignore-errors (egaf-popup-destroy pop)))
       t))))

(provide 'egaf-remote)
;;; egaf-remote.el ends here
