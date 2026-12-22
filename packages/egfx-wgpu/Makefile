.DEFAULT_GOAL := check
.NOTPARALLEL:
EMACS ?= emacs
PYTHON ?= python3
EGFX_DIR ?= $(if $(wildcard ../egfx/egfx.el),../egfx,$(if $(wildcard ../../packages/egfx/egfx.el),../../packages/egfx,../../egfx))
LOAD_PATH = -L . -L lisp -L tests -L $(EGFX_DIR)
SOURCES = lisp/egfx-wgpu-backend.el lisp/egfx-wgpu-api.el lisp/egfx-wgpu-viewer.el egfx-wgpu.el

.PHONY: native compile load check clean acceptance api-check test

native:
	$(MAKE) -C native EMACS="$(EMACS)"

compile:
	rm -f *.elc lisp/*.elc tests/*.elc
	$(EMACS) -Q --batch $(LOAD_PATH) \
		--eval '(setq load-prefer-newer t byte-compile-error-on-warn t)' \
		-f batch-byte-compile $(SOURCES)

load: compile
	$(EMACS) -Q --batch $(LOAD_PATH) --eval '(require (quote egfx-wgpu))' --eval '(princ "egfx-wgpu load OK\n")'

check: compile acceptance api-check

acceptance:
	@if test -f ../../scripts/run-acceptance.py; then \
	  $(PYTHON) ../../scripts/run-acceptance.py --root . --emacs "$(EMACS)"; \
	else \
	  $(EMACS) -Q --batch $(LOAD_PATH) -l egfx-wgpu.el -l tests/egfx-wgpu-tests.el -f ert-run-tests-batch-and-exit; \
	fi

api-check:
	@if test -f ../../scripts/check-api.el; then \
	  $(EMACS) -Q --batch -L . $(LOAD_PATH) --eval '(setq load-prefer-newer t)' -l ../../scripts/check-api.el; \
	else \
	  echo "Skipping api-check (standalone checkout without ../../scripts/check-api.el)"; \
	fi

test: acceptance

clean:
	rm -f *.elc lisp/*.elc tests/*.elc
	$(MAKE) -C native clean
