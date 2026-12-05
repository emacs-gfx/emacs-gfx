.DEFAULT_GOAL := check
EMACS ?= emacs
PYTHON ?= python3

PACKAGES := packages/egfx apps/egfx-browser

.PHONY: all check compile test native clean autoloads

all: check

compile:
	@for dir in $(PACKAGES); do \
		echo "=== compile $$dir ==="; \
		$(MAKE) -C "$$dir" EMACS="$(EMACS)" compile; \
	done

test:
	@for dir in $(PACKAGES); do \
		echo "=== test $$dir ==="; \
		$(MAKE) -C "$$dir" EMACS="$(EMACS)" acceptance; \
	done

check:
	@for dir in $(PACKAGES); do \
		echo "=== check $$dir ==="; \
		$(MAKE) -C "$$dir" EMACS="$(EMACS)" check; \
	done

native:
	$(MAKE) -C packages/egfx native-build EMACS="$(EMACS)"
	$(MAKE) -C apps/egfx-browser native EMACS="$(EMACS)"

autoloads:
	$(PYTHON) scripts/dev-autoloads.py --root . --emacs "$(EMACS)"

clean:
	@for dir in $(PACKAGES); do \
		$(MAKE) -C "$$dir" clean; \
	done
	$(MAKE) -C packages/egfx/native clean
