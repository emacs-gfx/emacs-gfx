.DEFAULT_GOAL := check
.NOTPARALLEL:
EMACS ?= emacs
PYTHON ?= python3
LOAD_PATH := -L . -L lisp -L tests
SOURCES := lisp/egfx-core.el lisp/egfx-anchor.el lisp/egfx-fallback.el \
           lisp/egfx-occlusion.el lisp/egfx-input.el lisp/egfx-sync.el \
           lisp/egfx-surface.el lisp/egfx-2d.el lisp/egfx-canvas.el \
           lisp/egfx-scene.el lisp/egfx-install.el egfx.el

.PHONY: all compile check clean native-build structure-check setup-hooks acceptance api-check test

all: check

compile: clean
	$(EMACS) -Q --batch $(LOAD_PATH) \
		--eval '(setq load-prefer-newer t byte-compile-error-on-warn t)' \
		-f batch-byte-compile $(SOURCES)

native-build:
	$(MAKE) -C native PROFILE=portable

check: compile acceptance api-check

test: acceptance

clean:
	rm -f *.elc lisp/*.elc tests/*.elc examples/*.elc scripts/*.elc

acceptance:
	@if test -f ../../scripts/run-acceptance.py; then \
	  $(PYTHON) ../../scripts/run-acceptance.py --root . --emacs "$(EMACS)"; \
	else \
	  $(EMACS) -Q --batch $(LOAD_PATH) -l egfx.el -l tests/egfx-tests.el -f ert-run-tests-batch-and-exit; \
	fi

api-check:
	@if test -f ../../scripts/check-api.el; then \
	  $(EMACS) -Q --batch -L . --eval '(setq load-prefer-newer t)' -l ../../scripts/check-api.el; \
	else \
	  echo "Skipping api-check (standalone checkout without ../../scripts/check-api.el)"; \
	fi
