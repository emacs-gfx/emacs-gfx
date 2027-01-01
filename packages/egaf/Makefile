EGFX_DIR ?= $(firstword $(wildcard ../egfx ../../packages/egfx))
LOAD_PATH = -L . -L lisp -L tests -L $(EGFX_DIR)
SOURCES = lisp/egaf-signal.el lisp/egaf-store.el lisp/egaf-async.el lisp/egaf-nodejs.el \
          lisp/egaf-db.el lisp/egaf-animation.el lisp/egaf-theme.el \
          lisp/egaf-css-selector.el lisp/egaf-css-cascade.el lisp/egaf-css.el \
          lisp/egaf-style.el lisp/egaf-node.el \
          lisp/egaf-component.el lisp/egaf-layout.el lisp/egaf-motion.el \
          lisp/egaf-scene.el lisp/egaf-runtime.el lisp/egaf-popup.el lisp/egaf-headless.el \
          lisp/egaf-ui-controls.el lisp/egaf-ui-overlays.el lisp/egaf-ui-data.el lisp/egaf-ui.el \
          lisp/egaf-dom.el lisp/egaf-emacs.el lisp/egaf-bench.el \
          lisp/egaf-scaffold.el lisp/egaf-gallery.el lisp/egaf-remote.el egaf.el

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
	$(EMACS) -Q --batch $(LOAD_PATH) -l egaf.el -l tests/egaf-tests.el -f ert-run-tests-batch-and-exit
api-check:
	@true
check: compile acceptance api-check
test: acceptance
clean:
	rm -f *.elc lisp/*.elc tests/*.elc
endif

.PHONY: doc-check
check: doc-check

doc-check: compile
	@if test -f ../../scripts/check-egaf-docs.el; then \
	  $(EMACS) -Q --batch $(LOAD_PATH) -l ../../scripts/check-egaf-docs.el; \
	fi
