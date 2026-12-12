EGFX_DIR      ?= $(firstword $(wildcard ../../packages/egfx ../egfx ../../egfx))
EGAF_DIR      ?= $(firstword $(wildcard ../../packages/egaf ../egaf ../../egaf))
EGFX_MESH_DIR ?= $(firstword $(wildcard ../../packages/egfx-mesh ../egfx-mesh ../../egfx-mesh))
LOAD_PATH = -L . -L lisp -L tests -L $(EGFX_DIR) -L $(EGAF_DIR) -L $(EGFX_MESH_DIR)
SOURCES = lisp/egaf-mesh-probe.el lisp/egaf-mesh-ui.el egaf-mesh.el

-include ../../mk/package.mk

ifndef EGFX_PACKAGE_MK
.DEFAULT_GOAL := check
.NOTPARALLEL:
EMACS ?= emacs
.PHONY: compile load check clean acceptance test
compile:
	rm -f *.elc lisp/*.elc tests/*.elc
	$(EMACS) -Q --batch $(LOAD_PATH) \
		--eval '(setq load-prefer-newer t byte-compile-error-on-warn t)' \
		-f batch-byte-compile $(SOURCES)
acceptance:
	$(EMACS) -Q --batch $(LOAD_PATH) -l egaf-mesh.el -l tests/egaf-mesh-tests.el -f ert-run-tests-batch-and-exit
check: compile acceptance
test: acceptance
clean:
	rm -f *.elc lisp/*.elc tests/*.elc
endif
