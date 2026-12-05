EMACS ?= emacs
LOAD_PATH := -L . -L lisp -L tests
EL_SRCS := lisp/egfx-audio-mixer.el egfx-audio.el

.PHONY: all check compile acceptance api-check native clean

all: check

compile:
	rm -f *.elc lisp/*.elc tests/*.elc
	$(EMACS) -Q --batch $(LOAD_PATH) \
		--eval '(setq load-prefer-newer t byte-compile-error-on-warn t)' \
		-f batch-byte-compile $(EL_SRCS)

acceptance:
	$(EMACS) -Q --batch $(LOAD_PATH) \
		-l tests/egfx-audio-tests.el \
		-f ert-run-tests-batch-and-exit

api-check:
	$(EMACS) -Q --batch $(LOAD_PATH) \
		-l ../../scripts/check-api.el \
		--eval '(egfx-check-api-file "egfx-audio.el")'

check: compile acceptance api-check

native:
	$(MAKE) -C native EMACS="$(EMACS)"

clean:
	rm -f *.elc lisp/*.elc tests/*.elc
	$(MAKE) -C native clean
