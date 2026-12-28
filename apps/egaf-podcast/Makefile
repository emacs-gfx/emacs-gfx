EGFX_DIR ?= $(firstword $(wildcard ../../packages/egfx ../egfx ../../egfx))
EGAF_DIR ?= $(firstword $(wildcard ../../packages/egaf ../egaf ../../egaf))
LOAD_PATH = -L . -L lisp -L tests -L $(EGFX_DIR) -L $(EGAF_DIR)
SOURCES = lisp/egaf-podcast-db.el lisp/egaf-podcast-api.el lisp/egaf-podcast-dom.el lisp/egaf-podcast-ui.el lisp/egaf-podcast-emacs.el egaf-podcast.el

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
	$(EMACS) -Q --batch $(LOAD_PATH) -l egaf-podcast.el -l tests/egaf-podcast-tests.el -f ert-run-tests-batch-and-exit
check: compile acceptance
test: acceptance
clean:
	rm -f *.elc lisp/*.elc tests/*.elc
endif
