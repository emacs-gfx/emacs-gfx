.DEFAULT_GOAL := check
.NOTPARALLEL:
EMACS ?= emacs
EGFX_DIR ?= $(if $(wildcard ../../packages/egfx),../../packages/egfx,$(if $(wildcard ../../libs/egfx),../../libs/egfx,$(if $(wildcard ../egfx/egfx.el),../egfx,../../egfx)))
LOAD_PATH = -L . -L lisp -L tests -L $(EGFX_DIR)
SOURCES = lisp/egfx-browser-backend.el lisp/egfx-browser-store.el lisp/egfx-browser-popup.el lisp/egfx-browser-downloads.el lisp/egfx-browser-privacy.el lisp/egfx-browser-import.el lisp/egfx-browser-omnibar.el lisp/egfx-browser-library.el lisp/egfx-browser-favicon.el lisp/egfx-browser-tabs.el lisp/egfx-browser-hub.el lisp/egfx-browser-hints.el lisp/egfx-browser-enhance.el lisp/egfx-browser-devtools.el lisp/egfx-browser-integrations.el lisp/egfx-browser-login.el lisp/egfx-browser-app.el lisp/egfx-browser-menu.el egfx-browser.el

.PHONY: native compile load check clean structure-check setup-hooks acceptance api-check test

native:
	$(MAKE) -C native EMACS="$(EMACS)"

compile:
	rm -f *.elc lisp/*.elc tests/*.elc
	$(EMACS) -Q --batch $(LOAD_PATH) \
		--eval '(setq load-prefer-newer t byte-compile-error-on-warn t)' \
		-f batch-byte-compile $(SOURCES)

load: compile
	$(EMACS) -Q --batch $(LOAD_PATH) --eval '(require (quote egfx-browser))' --eval '(princ "egfx-browser load OK\n")'

check: compile acceptance api-check

acceptance:
	@if test -f ../../scripts/run-acceptance.py; then \
	  python3 ../../scripts/run-acceptance.py --root . --emacs "$(EMACS)"; \
	else \
	  $(EMACS) -Q --batch $(LOAD_PATH) -l egfx-browser.el -l tests/egfx-browser-tests.el -f ert-run-tests-batch-and-exit; \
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
