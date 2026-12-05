.DEFAULT_GOAL := check
EMACS ?= emacs
PYTHON ?= python3

PACKAGES := packages/egfx packages/egfx-wgpu apps/egfx-browser apps/egfx-retro

.PHONY: all check compile test native clean autoloads site-build site-dev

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
	$(MAKE) -C packages/egfx-wgpu native EMACS="$(EMACS)"
	$(MAKE) -C apps/egfx-browser native EMACS="$(EMACS)"
	$(MAKE) -C apps/egfx-retro native EMACS="$(EMACS)"

autoloads:
	$(PYTHON) scripts/dev-autoloads.py --root . --emacs "$(EMACS)"

site-build:
	npm --prefix site run build

site-dev:
	npm --prefix site run dev

clean:
	@for dir in $(PACKAGES); do \
		$(MAKE) -C "$$dir" clean; \
	done
	$(MAKE) -C packages/egfx/native clean
