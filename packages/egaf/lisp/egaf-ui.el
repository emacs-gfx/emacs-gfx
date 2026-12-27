;;; egaf-ui.el --- Modular Styled UI Component Suite (`egaf-ui-*') for EGAF -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Aggregator loading EGAF's modular `egaf-ui-*' component system:
;; - `egaf-ui-controls': atomic controls, inputs, progress ring, waveform,
;;   media cards, skeleton, responsive fold strip, and settings rows.
;; - `egaf-ui-overlays': toolbars, navigation bars, dropdowns, popovers,
;;   modals, drawers, safe-area toasts, typography switcher, and omnibox.
;; - `egaf-ui-data': virtualized lists, reorder lists, KV telemetry, sortable
;;   tree data tables, and pixel-exact GPU charts.

;;; Code:

(require 'egaf-ui-controls)
(require 'egaf-ui-overlays)
(require 'egaf-ui-data)

(provide 'egaf-ui)
;;; egaf-ui.el ends here
