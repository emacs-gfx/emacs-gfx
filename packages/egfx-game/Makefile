.DEFAULT_GOAL := check
.NOTPARALLEL:
EMACS ?= emacs
EGFX_DIR ?= $(if $(wildcard ../egfx/egfx.el),../egfx,../../packages/egfx)
EGFX_WGPU_DIR ?= $(if $(wildcard ../egfx-wgpu/egfx-wgpu.el),../egfx-wgpu,../../packages/egfx-wgpu)
EGFX_AUDIO_DIR ?= $(if $(wildcard ../egfx-audio/egfx-audio.el),../egfx-audio,../../packages/egfx-audio)
LOAD_PATH = -L . -L lisp -L tests -L $(EGFX_DIR) -L $(EGFX_WGPU_DIR) -L $(EGFX_AUDIO_DIR)
SOURCES = lisp/egfx-game-input.el lisp/egfx-game-assets.el lisp/egfx-game-world.el lisp/egfx-game-draw.el lisp/egfx-game-host.el lisp/egfx-game-scaffold.el egfx-game.el

.PHONY: compile load check clean acceptance api-check test

compile:
	rm -f *.elc lisp/*.elc tests/*.elc
	$(EMACS) -Q --batch $(LOAD_PATH) \
		--eval '(setq load-prefer-newer t byte-compile-error-on-warn t)' \
		-f batch-byte-compile $(SOURCES)

load: compile
	$(EMACS) -Q --batch $(LOAD_PATH) --eval '(require (quote egfx-game))' --eval '(princ "egfx-game load OK\n")'

check: compile acceptance api-check

acceptance:
	@if test -f ../../scripts/run-acceptance.py; then \
	  python3 ../../scripts/run-acceptance.py --root . --emacs "$(EMACS)"; \
	else \
	  $(EMACS) -Q --batch $(LOAD_PATH) -l egfx-game.el -l tests/egfx-game-tests.el -f ert-run-tests-batch-and-exit; \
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
