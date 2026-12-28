EGFX_DIR ?= $(firstword $(wildcard ../../packages/egfx ../egfx ../../egfx))
EGAF_DIR ?= $(firstword $(wildcard ../../packages/egaf ../egaf ../../egaf))
LOAD_PATH = -L . -L lisp -L tests -L $(EGFX_DIR) -L $(EGAF_DIR)
SOURCES = lisp/egaf-market-api.el lisp/egaf-market-dom.el \
	lisp/egaf-market-ui-core.el lisp/egaf-market-chart.el \
	lisp/egaf-market-ui-ai.el \
	lisp/egaf-market-ui-modals.el lisp/egaf-market-ui-terminal.el \
	lisp/egaf-market-ui-research.el lisp/egaf-market-ui-options.el \
	lisp/egaf-market-ui-portfolio.el lisp/egaf-market-ui.el \
	lisp/egaf-market-emacs.el egaf-market.el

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
	$(EMACS) -Q --batch $(LOAD_PATH) -l egaf-market.el -l tests/egaf-market-tests.el -f ert-run-tests-batch-and-exit
check: compile acceptance
test: acceptance
clean:
	rm -f *.elc lisp/*.elc tests/*.elc
endif
