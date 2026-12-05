.DEFAULT_GOAL := check
.NOTPARALLEL:
EMACS ?= emacs
EGFX_DIR ?= $(if $(wildcard ../../packages/egfx/egfx.el),../../packages/egfx,../egfx)
EGFX_AUDIO_DIR ?= $(if $(wildcard ../../packages/egfx-audio/egfx-audio.el),../../packages/egfx-audio,../egfx-audio)
EGFX_BROWSER_DIR ?= $(if $(wildcard ../egfx-browser/egfx-browser.el),../egfx-browser,../../apps/egfx-browser)
LOAD_PATH = -L . -L lisp -L tests -L $(EGFX_DIR) -L $(EGFX_AUDIO_DIR) -L $(EGFX_BROWSER_DIR)
SOURCES = lisp/egfx-webgame-server.el lisp/egfx-webgame-catalog.el lisp/egfx-webgame-app.el egfx-webgame.el

.PHONY: compile load check clean acceptance api-check test

compile:
	rm -f *.elc lisp/*.elc tests/*.elc
	$(EMACS) -Q --batch $(LOAD_PATH) \
		--eval '(setq load-prefer-newer t byte-compile-error-on-warn t)' \
		-f batch-byte-compile $(SOURCES)

load: compile
	$(EMACS) -Q --batch $(LOAD_PATH) --eval '(require (quote egfx-webgame))' --eval '(princ "egfx-webgame load OK\n")'

check: compile acceptance api-check

acceptance:
	@if test -f ../../scripts/run-acceptance.py; then \
	  python3 ../../scripts/run-acceptance.py --root . --emacs "$(EMACS)"; \
	else \
	  $(EMACS) -Q --batch $(LOAD_PATH) -l egfx-webgame.el -l tests/egfx-webgame-tests.el -f ert-run-tests-batch-and-exit; \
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
