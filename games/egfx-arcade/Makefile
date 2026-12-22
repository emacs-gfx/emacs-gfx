.DEFAULT_GOAL := check
.NOTPARALLEL:
EMACS ?= emacs
PYTHON ?= python3
EGFX_DIR ?= $(if $(wildcard ../../packages/egfx/egfx.el),../../packages/egfx,../egfx)
EGAF_DIR ?= $(if $(wildcard ../../packages/egaf/egaf.el),../../packages/egaf,../egaf)
EGFX_GAME_DIR ?= $(if $(wildcard ../egfx-game/egfx-game.el),../egfx-game,../../games/egfx-game)
LOAD_PATH = -L . -L lisp -L tests -L $(EGFX_DIR) -L $(EGAF_DIR) -L $(EGFX_GAME_DIR) \
            -L ../../packages/egfx-audio -L ../../apps/egfx-browser \
            -L ../egfx-retro -L ../egfx-doom -L ../egfx-tyrian
SOURCES = lisp/egfx-arcade-store.el lisp/egfx-arcade-webgame-server.el \
          lisp/egfx-arcade-webgame.el lisp/egfx-arcade-manifest.el \
          lisp/egfx-arcade-ui.el egfx-arcade.el

.PHONY: compile load check clean acceptance api-check test

compile:
	rm -f *.elc lisp/*.elc tests/*.elc
	$(EMACS) -Q --batch $(LOAD_PATH) \
		--eval '(setq load-prefer-newer t byte-compile-error-on-warn t)' \
		-f batch-byte-compile $(SOURCES)

load: compile
	$(EMACS) -Q --batch $(LOAD_PATH) --eval '(require (quote egfx-arcade))' --eval '(princ "egfx-arcade load OK\n")'

check: compile acceptance api-check

acceptance:
	@if test -f ../../scripts/run-acceptance.py; then \
	  $(PYTHON) ../../scripts/run-acceptance.py --root . --emacs "$(EMACS)"; \
	else \
	  $(EMACS) -Q --batch $(LOAD_PATH) -l egfx-arcade.el -l tests/egfx-arcade-tests.el -f ert-run-tests-batch-and-exit; \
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
