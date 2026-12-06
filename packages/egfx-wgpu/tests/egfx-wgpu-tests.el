;;; egfx-wgpu-tests.el --- Public API acceptance tests for egfx-wgpu -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Public-behavior-only ERT acceptance tests for `egfx-wgpu' running against
;; `egfx''s deterministic `mock' backend.

;;; Code:

(require 'cl-lib)
(require 'ert)
(require 'egfx)
(require 'egfx-wgpu)

(ert-deftest egfx-wgpu-test-canvas-library-api-and-validation ()
  (let ((egfx-default-backend 'mock))
    (let ((cv (egfx-wgpu-canvas :in 'detached :width 640 :height 400
                                :preset 'crystal :pacing 'vsync :fps 60))
          (calls nil))
      (unwind-protect
          (progn
            (should (egfx-live-p cv))
            (let ((info (egfx-canvas-info cv)))
              (should (eq (plist-get info :backend) 'mock))
              (should (eq (plist-get info :pacing) 'vsync))
              (should (= (plist-get info :fps) 60.0))
              (should (eq (plist-get info :pointer) 'capture)))
            (let ((orig-call (symbol-function 'egfx-native-call)))
              (cl-letf (((symbol-function 'egfx-native-call)
                         (lambda (canvas method &rest args)
                           (push (cons method args) calls)
                           (pcase method
                             ('get-shader "@fragment fn fs_main(in: VsOut) -> @location(0) vec4<f32> { return vec4<f32>(1.0); }")
                             ('stats "adapter=TestGPU\nbackend=Metal\nmode=sprite2d\npostfx=crt\npreset=nebula\nfps=60.0\nframes=120\npaused=1\nspeed=1.50\nwidth=640\nheight=400\nsprites=3\ntextures=2\n")
                             (_ (apply orig-call canvas method args))))))
                ;; Preset selection accepts symbols and strings; unknown signals before dispatch.
                (setq calls nil)
                (should (egfx-wgpu-set-preset cv 'nebula))
                (should (egfx-wgpu-set-preset cv "terrain"))
                (should (egfx-wgpu-set-preset cv 'mesh3d))
                (should (egfx-wgpu-set-preset cv 'sprite2d))
                (should-error (egfx-wgpu-set-preset cv 'unknown-scene) :type 'user-error)
                (should (equal (nreverse calls)
                               '((set-preset "nebula")
                                 (set-preset "terrain")
                                 (set-preset "mesh3d")
                                 (set-preset "sprite2d"))))

                ;; Shader hot-reload + readback + empty validation.
                (setq calls nil)
                (let ((src "@fragment fn fs_main(in: VsOut) -> @location(0) vec4<f32> { return vec4<f32>(1.0); }"))
                  (should (egfx-wgpu-set-shader cv src))
                  (should (equal (egfx-wgpu-get-shader cv) src))
                  (should-error (egfx-wgpu-set-shader cv "") :type 'user-error)
                  (should (equal (nreverse calls)
                                 `((set-shader ,src)
                                   (get-shader)))))

                ;; `egfx-wgpu-set-params' preserves pause state when `:paused' is omitted.
                (setq calls nil)
                (should (egfx-wgpu-set-params cv :p0 1 :p2 0.75 :speed 2))
                (should-not (assq 'set-paused calls))
                (should (equal (nreverse calls)
                               '((set-params 1.0 nil 0.75 nil)
                                 (set-speed 2.0))))

                ;; Explicit `:paused t' and `:paused nil' both dispatch `set-paused'.
                (setq calls nil)
                (should (egfx-wgpu-set-params cv :paused t))
                (should (egfx-wgpu-set-params cv :paused nil))
                (should (equal (nreverse calls)
                               '((set-paused t)
                                 (set-paused nil))))

                ;; Speed bounds validation (0.0..8.0 inclusive).
                (should (egfx-wgpu-set-params cv :speed 0.0))
                (should (egfx-wgpu-set-params cv :speed 8.0))
                (should-error (egfx-wgpu-set-params cv :speed -0.1) :type 'user-error)
                (should-error (egfx-wgpu-set-params cv :speed 20.0) :type 'user-error)

                ;; Camera reset dispatches exact native command.
                (setq calls nil)
                (should (egfx-wgpu-reset-camera cv))
                (should (equal calls '((reset-camera))))

                ;; Stats parses native key=value payload into typed plist.
                (let ((st (egfx-wgpu-stats cv)))
                  (should (equal (plist-get st :adapter) "TestGPU"))
                  (should (equal (plist-get st :backend) "Metal"))
                  (should (equal (plist-get st :mode) "sprite2d"))
                  (should (equal (plist-get st :postfx) "crt"))
                  (should (equal (plist-get st :preset) "nebula"))
                  (should (= (plist-get st :fps) 60.0))
                  (should (= (plist-get st :frames) 120))
                  (should (eq (plist-get st :paused) t))
                  (should (= (plist-get st :speed) 1.5))
                  (should (= (plist-get st :width) 640))
                  (should (= (plist-get st :height) 400))
                  (should (= (plist-get st :sprites) 3))
                  (should (= (plist-get st :textures) 2)))))

            ;; 2.0 Texture, Sprite Batch, 3D Mesh, and Post-FX APIs.
            (let ((tex (egfx-wgpu-upload-texture cv "\xff\xff\xff\xff" 2 3 'nearest)))
              (should (= (plist-get tex :id) 1))
              (should (= (plist-get tex :width) 2))
              (should (= (plist-get tex :height) 3))
              (should (egfx-wgpu-destroy-texture cv tex))
              (should-error (egfx-wgpu-destroy-texture cv 0) :type 'user-error))
            (should (= (egfx-wgpu-set-mesh
                        cv [0.0 0.0 0.0 0.0 0.0 1.0 1.0 0.0 0.0
                            1.0 0.0 0.0 0.0 0.0 1.0 0.0 1.0 0.0
                            0.0 1.0 0.0 0.0 0.0 1.0 0.0 0.0 1.0]
                        [0 1 2])
                       1))
            (should-error (egfx-wgpu-set-mesh cv [0.0 1.0] [0 1 2]) :type 'user-error)
            (should-error (egfx-wgpu-set-mesh cv [0 0 0 0 0 1 1 0 0] [0 1]) :type 'user-error)
            (should (egfx-wgpu-set-postfx cv 'crt 0.7))
            (should (egfx-wgpu-set-postfx cv "bloom" 0.5))
            (should (egfx-wgpu-set-postfx cv 'vignette))
            (should (egfx-wgpu-set-postfx cv 'none))
            (should-error (egfx-wgpu-set-postfx cv 'invalid-fx) :type 'user-error))
        (egfx-close cv))
      ;; Closed canvas signals `egfx-wgpu-error'.
      (should-error (egfx-wgpu-reset-camera cv) :type 'egfx-wgpu-error))
    (should-error (egfx-wgpu-canvas :in 'detached :preset 'nonexistent)
                  :type 'user-error)))

(ert-deftest egfx-wgpu-test-sprite-frame-batch-encoding ()
  (let ((egfx-default-backend 'mock))
    (let ((cv (egfx-wgpu-canvas :in 'detached :width 320 :height 180 :preset 'sprite2d)))
      (unwind-protect
          (let ((hdr [0.0 0.0 0.0 0.0 0.0 1.0 320.0 180.0])
                (buf (make-vector (+ 8 (* 3 14)) 0.0))
                (partial (make-vector (+ 8 14 5) 0.0)))
            ;; Header-only, partial trailing sprite, and multi-sprite count calculation.
            (should (= (egfx-wgpu-sprite-frame cv hdr) 0))
            (should (= (egfx-wgpu-sprite-frame cv partial) 1))
            (should (= (egfx-wgpu-sprite-frame cv buf) 3))
            ;; Explicit `sprite-count' limits and clamps cleanly to [0, capacity].
            (should (= (egfx-wgpu-sprite-frame cv buf 2) 2))
            (should (= (egfx-wgpu-sprite-frame cv buf 0) 0))
            (should (= (egfx-wgpu-sprite-frame cv buf 99) 3))
            (should (= (egfx-wgpu-sprite-frame cv buf -4) 0))
            ;; Reject vectors shorter than the 8-float header or non-vectors.
            (should-error (egfx-wgpu-sprite-frame cv [0.0 1.0 2.0]) :type 'user-error)
            (should-error (egfx-wgpu-sprite-frame cv '(0.0 0.0 0.0 0.0 0.0 1.0 320.0 180.0))
                          :type 'user-error)
            ;; Verify native forwarding passes clamped sprite-count only when supplied.
            (let ((calls nil))
              (cl-letf (((symbol-function 'egfx-canvas-info)
                         (lambda (_c) '(:backend native-gpu)))
                        ((symbol-function 'egfx-native-call)
                         (lambda (_c method &rest args)
                           (push (cons method args) calls)
                           (pcase method
                             ('upload-texture "7:128:64")
                             ('sprite-frame (or (nth 1 args) 3))
                             (_ t)))))
                (let ((tex (egfx-wgpu-upload-texture cv "\xff\xff\xff\xff" 128 64 'linear)))
                  (should (equal tex '(:id 7 :width 128 :height 64))))
                (should (= (egfx-wgpu-sprite-frame cv buf) 3))
                (should (= (egfx-wgpu-sprite-frame cv buf 2) 2))
                (should (= (egfx-wgpu-sprite-frame cv buf 50) 3))
                (should (equal (nreverse calls)
                               `((upload-texture "\xff\xff\xff\xff" 128 64 "linear")
                                 (sprite-frame ,buf)
                                 (sprite-frame ,buf 2)
                                 (sprite-frame ,buf 3)))))))
        (egfx-close cv)))))

(ert-deftest egfx-wgpu-test-demo-viewer-and-live-editor ()
  (let ((egfx-default-backend 'mock)
        (buf nil)
        (ed-buf nil)
        (render-hl (lambda ()
                     (if (and (consp header-line-format)
                              (eq (car header-line-format) :eval))
                         (eval (cadr header-line-format))
                       (format-mode-line header-line-format)))))
    (unwind-protect
        (progn
          (setq buf (egfx-wgpu-demo 'crystal))
          (should (buffer-live-p buf))
          (with-current-buffer buf
            (should (derived-mode-p 'egfx-wgpu-mode))
            (should (string-match-p "Crystal" (funcall render-hl)))
            (should (eq (egfx-wgpu-pause) t))
            (should (string-match-p "Paused" (funcall render-hl)))
            (should (eq (egfx-wgpu-pause) nil))
            (should (string-match-p "fps" (funcall render-hl)))
            (should (eq (egfx-wgpu-cycle-preset) 'nebula))
            (should (string-match-p "Nebula" (funcall render-hl)))
            (should (eq (egfx-wgpu-cycle-preset) 'terrain))
            (should (eq (egfx-wgpu-cycle-preset) 'mesh3d))
            (should (eq (egfx-wgpu-cycle-preset) 'crystal))
            (setq ed-buf (egfx-wgpu-live-shader))
            (should (buffer-live-p ed-buf))))
      (when (buffer-live-p ed-buf) (kill-buffer ed-buf))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest egfx-wgpu-test-doctor-and-errors ()
  (let ((report (egfx-wgpu-doctor)))
    (should (plist-member report :egfx-gpu))
    (should (plist-member report :native-module))
    (should (plist-member report :presets)))
  (with-temp-buffer
    (should-error (egfx-wgpu-pause) :type 'user-error)
    (should-error (egfx-wgpu-cycle-preset) :type 'user-error)
    (should-error (egfx-wgpu-live-shader) :type 'user-error)))

(provide 'egfx-wgpu-tests)
;;; egfx-wgpu-tests.el ends here
