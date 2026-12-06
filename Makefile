.DEFAULT_GOAL := check
EMACS ?= emacs
PYTHON ?= python3

PACKAGES := packages/egfx packages/egfx-audio packages/egfx-wgpu apps/egfx-browser games/egfx-game games/egfx-retro games/egfx-doom games/egfx-bevy games/egfx-arcade

.PHONY: all check compile test native clean autoloads archive site-build site-dev

all: check

compile:
	@set -e; for dir in $(PACKAGES); do \
		echo "=== compile $$dir ==="; \
		$(MAKE) -C "$$dir" EMACS="$(EMACS)" compile; \
	done

test:
	@set -e; for dir in $(PACKAGES); do \
		echo "=== test $$dir ==="; \
		$(MAKE) -C "$$dir" EMACS="$(EMACS)" acceptance; \
	done

check:
	@set -e; for dir in $(PACKAGES); do \
		echo "=== check $$dir ==="; \
		$(MAKE) -C "$$dir" EMACS="$(EMACS)" check; \
	done

native:
	$(MAKE) -C packages/egfx native-build EMACS="$(EMACS)"
	$(MAKE) -C packages/egfx-audio native EMACS="$(EMACS)"
	$(MAKE) -C packages/egfx-wgpu native EMACS="$(EMACS)"
	$(MAKE) -C apps/egfx-browser native EMACS="$(EMACS)"
	$(MAKE) -C games/egfx-retro native EMACS="$(EMACS)"
	$(MAKE) -C games/egfx-doom native EMACS="$(EMACS)"
	$(MAKE) -C games/egfx-bevy native EMACS="$(EMACS)"

autoloads:
	$(PYTHON) scripts/dev-autoloads.py --root . --emacs "$(EMACS)"

archive:
	$(PYTHON) scripts/build-elpa-archive.py --out site/dist/packages --emacs "$(EMACS)" --verify

site-build:
	npm --prefix site run build
	$(PYTHON) scripts/build-elpa-archive.py --out site/dist/packages --emacs "$(EMACS)" --verify

site-dev:
	npm --prefix site run dev

clean:
	@set -e; for dir in $(PACKAGES); do \
		$(MAKE) -C "$$dir" clean; \
	done
	$(MAKE) -C packages/egfx/native clean
