;;; egfx-wgpu-tests.el --- Public API acceptance tests for egfx-wgpu -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Public-behavior-only ERT acceptance tests for `egfx-wgpu' running against
;; `egfx''s deterministic `mock' backend.

;;; Code:

(require 'ert)
(require 'egfx)
(require 'egfx-wgpu)

(ert-deftest egfx-wgpu-test-canvas-library-api-and-validation ()
  (let ((egfx-default-backend 'mock))
    (let ((cv (egfx-wgpu-canvas :in 'detached :width 640 :height 400
                                :preset 'crystal :pacing 'vsync :fps 60)))
      (unwind-protect
          (progn
            (should (egfx-live-p cv))
            (let ((info (egfx-canvas-info cv)))
              (should (eq (plist-get info :backend) 'mock))
              (should (eq (plist-get info :pacing) 'vsync))
              (should (= (plist-get info :fps) 60.0))
              (should (eq (plist-get info :pointer) 'capture)))
            (should (egfx-wgpu-set-preset cv 'nebula))
            (should (egfx-wgpu-set-preset cv 'terrain))
            (should-error (egfx-wgpu-set-preset cv 'unknown-scene) :type 'user-error)
            (should (egfx-wgpu-set-shader
                     cv "@fragment fn fs_main(in: VsOut) -> @location(0) vec4<f32> { return vec4<f32>(1.0); }"))
            (should-error (egfx-wgpu-set-shader cv "") :type 'user-error)
            (should (egfx-wgpu-set-params cv :p0 0.25 :p1 0.75 :speed 1.5 :paused t))
            (should-error (egfx-wgpu-set-params cv :speed 20.0) :type 'user-error)
            (should (egfx-wgpu-reset-camera cv))
            (should (listp (egfx-wgpu-stats cv)))
            ;; 2.0 Texture, Sprite Batch, 3D Mesh, and Post-FX APIs
            (let ((tex (egfx-wgpu-upload-texture cv "\xff\xff\xff\xff" 1 1 'nearest)))
              (should (= (plist-get tex :id) 1))
              (should (= (egfx-wgpu-sprite-frame
                          cv [0.0 0.0 0.0 0.0 0.0 1.0 320.0 180.0
                              1.0 10.0 20.0 16.0 16.0 0.0 0.0 1.0 1.0 1.0 1.0 1.0 1.0 0.0])
                         1))
              (should (egfx-wgpu-destroy-texture cv tex)))
            (should (= (egfx-wgpu-set-mesh
                        cv [0.0 0.0 0.0 0.0 0.0 1.0 1.0 0.0 0.0
                            1.0 0.0 0.0 0.0 0.0 1.0 0.0 1.0 0.0
                            0.0 1.0 0.0 0.0 0.0 1.0 0.0 0.0 1.0]
                        [0 1 2])
                       1))
            (should (egfx-wgpu-set-postfx cv 'crt 0.7))
            (should (egfx-wgpu-set-postfx cv 'bloom 0.5))
            (should (egfx-wgpu-set-postfx cv 'none))
            (should-error (egfx-wgpu-set-postfx cv 'invalid-fx) :type 'user-error))
        (egfx-close cv)))
    (should-error (egfx-wgpu-canvas :in 'detached :preset 'nonexistent)
                  :type 'user-error)))

(ert-deftest egfx-wgpu-test-demo-viewer-and-live-editor ()
  (let ((egfx-default-backend 'mock)
        (buf nil)
        (ed-buf nil))
    (unwind-protect
        (progn
          (setq buf (egfx-wgpu-demo 'crystal))
          (should (buffer-live-p buf))
          (with-current-buffer buf
            (should (derived-mode-p 'egfx-wgpu-mode))
            (should (stringp (format-mode-line header-line-format)))
            (should (eq (egfx-wgpu-pause) t))
            (should (eq (egfx-wgpu-pause) nil))
            (should (eq (egfx-wgpu-cycle-preset) 'nebula))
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
