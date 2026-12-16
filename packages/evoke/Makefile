EGFX_DIR ?= $(firstword $(wildcard ../egfx ../../packages/egfx))
EGAF_DIR ?= $(firstword $(wildcard ../egaf ../../packages/egaf))
LOAD_PATH = -L . -L lisp -L tests -L $(EGFX_DIR) -L $(EGAF_DIR)
SOURCES = lisp/evoke-core.el lisp/evoke-match.el lisp/evoke-session.el \
          lisp/evoke-preview.el lisp/evoke-actions.el lisp/evoke-sources.el \
          lisp/evoke-ui.el lisp/evoke-input.el lisp/evoke-completing.el \
          lisp/evoke-act.el evoke.el

-include ../../mk/package.mk

ifndef EGFX_PACKAGE_MK
.DEFAULT_GOAL := check
.NOTPARALLEL:
EMACS ?= emacs
.PHONY: compile load check acceptance api-check test clean
compile:
	rm -f *.elc lisp/*.elc tests/*.elc
	$(EMACS) -Q --batch $(LOAD_PATH) \
		--eval '(setq load-prefer-newer t byte-compile-error-on-warn t)' \
		-f batch-byte-compile $(SOURCES)
load: compile
	$(EMACS) -Q --batch $(LOAD_PATH) \
		--eval '(require (quote evoke))' \
		--eval '(princ "evoke load OK\n")'
acceptance:
	$(EMACS) -Q --batch $(LOAD_PATH) -l evoke.el -l tests/evoke-tests.el -f ert-run-tests-batch-and-exit
api-check:
	@true
check: compile acceptance api-check
test: acceptance
clean:
	rm -f *.elc lisp/*.elc tests/*.elc
endif
