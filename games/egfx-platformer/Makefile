.DEFAULT_GOAL := check
.NOTPARALLEL:
EMACS ?= emacs
EGFX_DIR ?= $(if $(wildcard ../../packages/egfx/egfx.el),../../packages/egfx,../egfx)
EGFX_WGPU_DIR ?= $(if $(wildcard ../../packages/egfx-wgpu/egfx-wgpu.el),../../packages/egfx-wgpu,../egfx-wgpu)
EGFX_AUDIO_DIR ?= $(if $(wildcard ../../packages/egfx-audio/egfx-audio.el),../../packages/egfx-audio,../egfx-audio)
EGFX_GAME_DIR ?= $(if $(wildcard ../../packages/egfx-game/egfx-game.el),../../packages/egfx-game,../egfx-game)
LOAD_PATH = -L . -L lisp -L tests -L $(EGFX_DIR) -L $(EGFX_WGPU_DIR) -L $(EGFX_AUDIO_DIR) -L $(EGFX_GAME_DIR)
SOURCES = lisp/egfx-platformer-app.el egfx-platformer.el

.PHONY: compile load check clean acceptance api-check test

compile:
	rm -f *.elc lisp/*.elc tests/*.elc
	$(EMACS) -Q --batch $(LOAD_PATH) \
		--eval '(setq load-prefer-newer t byte-compile-error-on-warn t)' \
		-f batch-byte-compile $(SOURCES)

load: compile
	$(EMACS) -Q --batch $(LOAD_PATH) --eval '(require (quote egfx-platformer))' --eval '(princ "egfx-platformer load OK\n")'

check: compile acceptance api-check

acceptance:
	@if test -f ../../scripts/run-acceptance.py; then \
	  python3 ../../scripts/run-acceptance.py --root . --emacs "$(EMACS)"; \
	else \
	  $(EMACS) -Q --batch $(LOAD_PATH) -l egfx-platformer.el -l tests/egfx-platformer-tests.el -f ert-run-tests-batch-and-exit; \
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
