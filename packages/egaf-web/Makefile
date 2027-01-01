EGFX_DIR ?= $(firstword $(wildcard ../egfx ../../packages/egfx))
EGAF_DIR ?= $(firstword $(wildcard ../egaf ../../packages/egaf))
LOAD_PATH = -L . -L lisp -L tests -L $(EGFX_DIR) -L $(EGAF_DIR)
SOURCES = lisp/egaf-web-config.el lisp/egaf-web-protocol.el \
          lisp/egaf-web-bridge.el lisp/egaf-web-server.el egaf-web.el

-include ../../mk/package.mk

ifndef EGFX_PACKAGE_MK
.DEFAULT_GOAL := check
.NOTPARALLEL:
EMACS ?= emacs
.PHONY: compile load check clean acceptance api-check test
compile:
	rm -f *.elc lisp/*.elc tests/*.elc
	$(EMACS) -Q --batch $(LOAD_PATH) \
		--eval '(setq load-prefer-newer t byte-compile-error-on-warn t)' \
		-f batch-byte-compile $(SOURCES)
acceptance:
	$(EMACS) -Q --batch $(LOAD_PATH) -l egaf-web.el -l tests/egaf-web-tests.el -f ert-run-tests-batch-and-exit
api-check:
	@true
check: compile acceptance api-check
test: acceptance
clean:
	rm -f *.elc lisp/*.elc tests/*.elc
endif
