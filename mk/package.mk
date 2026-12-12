# Shared Elisp package build, test, and API-check rules for Emacs GFX.
#
# Intended for inclusion from `packages|apps|games/<pkg>/Makefile' via
# `-include ../../mk/package.mk' (guarded by `ifndef EGFX_PACKAGE_MK' for
# standalone projected repos that omit top-level `mk/').
#
# Expected package variables before including this file:
#   SOURCES         Ordered list of .el files to byte-compile.
#   LOAD_PATH       Optional Emacs `-L' flags (defaults to `-L . -L lisp -L tests').
#   PKG_NAME        Optional package feature name (defaults to directory basename).
#   PKG_ENTRY       Optional root entry file (defaults to `$(PKG_NAME).el').
#   PKG_TEST        Optional standalone ERT test file (defaults to `tests/$(PKG_NAME)-tests.el').
#   CLEAN_EXTRA     Optional extra glob/files to remove on `clean'.
#
# Copyright (C) 2026 Emacs GFX contributors
# SPDX-License-Identifier: GPL-3.0-or-later

EGFX_PACKAGE_MK := 1

.DEFAULT_GOAL := check
.NOTPARALLEL:

EMACS     ?= emacs
PYTHON    ?= python3
EGFX_ROOT ?= ../..

PKG_NAME  ?= $(notdir $(CURDIR))
PKG_ENTRY ?= $(PKG_NAME).el
PKG_TEST  ?= tests/$(PKG_NAME)-tests.el
LOAD_PATH ?= -L . -L lisp -L tests

# Shared dependency directory discovery (monorepo + standalone sibling checkouts).
EGFX_DIR         ?= $(firstword $(wildcard ../../packages/egfx ../egfx ../../egfx))
EGAF_DIR         ?= $(firstword $(wildcard ../../packages/egaf ../egaf ../../egaf))
EGFX_MESH_DIR    ?= $(firstword $(wildcard ../../packages/egfx-mesh ../egfx-mesh ../../egfx-mesh))
EGFX_AUDIO_DIR   ?= $(firstword $(wildcard ../../packages/egfx-audio ../egfx-audio ../../egfx-audio))
EGFX_WGPU_DIR    ?= $(firstword $(wildcard ../../packages/egfx-wgpu ../egfx-wgpu ../../egfx-wgpu))
EGFX_BROWSER_DIR ?= $(firstword $(wildcard ../../apps/egfx-browser ../egfx-browser ../../egfx-browser))
EGFX_GAME_DIR    ?= $(firstword $(wildcard ../egfx-game ../../games/egfx-game))

.PHONY: all compile load check acceptance api-check test clean native

all: check

compile:
	rm -f *.elc lisp/*.elc tests/*.elc $(CLEAN_EXTRA)
	$(EMACS) -Q --batch $(LOAD_PATH) \
		--eval '(setq load-prefer-newer t byte-compile-error-on-warn t)' \
		-f batch-byte-compile $(SOURCES)

load: compile
	$(EMACS) -Q --batch $(LOAD_PATH) \
		--eval '(require (quote $(PKG_NAME)))' \
		--eval '(princ "$(PKG_NAME) load OK\n")'

check: compile acceptance api-check

acceptance:
	@if test -f $(EGFX_ROOT)/scripts/run-acceptance.py; then \
	  $(PYTHON) $(EGFX_ROOT)/scripts/run-acceptance.py --root . --emacs "$(EMACS)"; \
	else \
	  $(EMACS) -Q --batch $(LOAD_PATH) -l $(PKG_ENTRY) -l $(PKG_TEST) -f ert-run-tests-batch-and-exit; \
	fi

api-check:
	@if test -f $(EGFX_ROOT)/scripts/check-api.el; then \
	  $(EMACS) -Q --batch -L . $(LOAD_PATH) --eval '(setq load-prefer-newer t)' -l $(EGFX_ROOT)/scripts/check-api.el; \
	else \
	  echo "Skipping api-check (standalone checkout without $(EGFX_ROOT)/scripts/check-api.el)"; \
	fi

test: acceptance

ifneq ($(wildcard native/Makefile),)
native:
	$(MAKE) -C native EMACS="$(EMACS)"
endif

clean:
	rm -f *.elc lisp/*.elc tests/*.elc $(CLEAN_EXTRA)
	@if test -f native/Makefile; then $(MAKE) -C native clean; fi
