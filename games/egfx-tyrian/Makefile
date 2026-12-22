.DEFAULT_GOAL := check
.NOTPARALLEL:
EMACS ?= emacs
PYTHON ?= python3
EGFX_DIR ?= $(if $(wildcard ../../packages/egfx/egfx.el),../../packages/egfx,../egfx)
EGFX_GAME_DIR ?= $(if $(wildcard ../egfx-game/egfx-game.el),../egfx-game,../../games/egfx-game)
LOAD_PATH = -L . -L lisp -L tests -L $(EGFX_DIR) -L $(EGFX_GAME_DIR)
SOURCES = lisp/egfx-tyrian-backend.el lisp/egfx-tyrian-data.el lisp/egfx-tyrian-app.el egfx-tyrian.el

.PHONY: native compile load check clean acceptance api-check test

native:
	$(MAKE) -C native EMACS="$(EMACS)"

compile:
	rm -f *.elc lisp/*.elc tests/*.elc
	$(EMACS) -Q --batch $(LOAD_PATH) \
		--eval '(setq load-prefer-newer t byte-compile-error-on-warn t)' \
		-f batch-byte-compile $(SOURCES)

load: compile
	$(EMACS) -Q --batch $(LOAD_PATH) --eval '(require (quote egfx-tyrian))' --eval '(princ "egfx-tyrian load OK\n")'

check: compile acceptance api-check

acceptance:
	@if test -f ../../scripts/run-acceptance.py; then \
	  $(PYTHON) ../../scripts/run-acceptance.py --root . --emacs "$(EMACS)"; \
	else \
	  $(EMACS) -Q --batch $(LOAD_PATH) -l egfx-tyrian.el -l tests/egfx-tyrian-tests.el -f ert-run-tests-batch-and-exit; \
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
