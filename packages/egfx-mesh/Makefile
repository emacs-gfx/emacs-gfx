EGFX_DIR ?= $(if $(wildcard ../egfx/egfx.el),../egfx,../../packages/egfx)
EGAF_DIR ?= $(if $(wildcard ../egaf/egaf.el),../egaf,../../packages/egaf)
LOAD_PATH = -L . -L lisp -L tests -L $(EGFX_DIR) -L $(EGAF_DIR)
SOURCES = lisp/egfx-mesh-client.el lisp/egfx-mesh-fs.el lisp/egfx-mesh-term.el lisp/egfx-mesh-bridge.el lisp/egfx-mesh-inbox.el lisp/egfx-mesh-hub.el egfx-mesh.el

-include ../../mk/package.mk

.PHONY: kernel

native: kernel

kernel:
	@if command -v cargo >/dev/null 2>&1 || [ -x "$(HOME)/.cargo/bin/cargo" ]; then \
		$(MAKE) -C kernel all; \
	fi

ifndef EGFX_PACKAGE_MK
.DEFAULT_GOAL := check
.NOTPARALLEL:
EMACS ?= emacs
.PHONY: compile load check clean acceptance test
compile:
	rm -f *.elc lisp/*.elc tests/*.elc
	$(EMACS) -Q --batch $(LOAD_PATH) \
		--eval '(setq load-prefer-newer t byte-compile-error-on-warn t)' \
		-f batch-byte-compile $(SOURCES)
acceptance:
	$(EMACS) -Q --batch $(LOAD_PATH) -l egfx-mesh.el -l tests/egfx-mesh-tests.el -f ert-run-tests-batch-and-exit
check: compile acceptance
test: acceptance
clean:
	rm -f *.elc lisp/*.elc tests/*.elc
endif
