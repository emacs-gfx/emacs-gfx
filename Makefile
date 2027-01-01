.DEFAULT_GOAL := check
EMACS ?= emacs
PYTHON ?= python3
SITE_DIST ?= site/dist

# Derive package build order from workspace.json (single source of truth),
# with an explicit fallback when Python is unavailable.
PACKAGES_FROM_WS := $(shell $(PYTHON) -c 'import json; d = json.load(open("workspace.json", encoding="utf-8")); print(" ".join(m["path"] for m in d.get("packages", {}).values() if isinstance(m, dict) and m.get("path")))' 2>/dev/null)
PACKAGES := $(if $(strip $(PACKAGES_FROM_WS)),$(PACKAGES_FROM_WS),packages/egfx packages/egaf packages/egaf-web packages/evoke packages/egfx-audio packages/egfx-wgpu packages/egfx-mesh apps/egfx-browser apps/egaf-monitor apps/egaf-mesh apps/egaf-ncm games/egfx-game games/egfx-retro games/egfx-doom games/egfx-tyrian games/egfx-bevy games/egfx-arcade)
NATIVE_PACKAGES := $(strip $(foreach dir,$(PACKAGES),$(if $(wildcard $(dir)/native/Makefile),$(dir))))

.PHONY: all check compile test native clean autoloads archive archive-drift archive-bump site-build site-dev site-publish site-publish-preview

all: check

compile:
	@set -e; for dir in $(PACKAGES); do \
		echo "=== compile $$dir ==="; \
		$(MAKE) -C "$$dir" EMACS="$(EMACS)" PYTHON="$(PYTHON)" compile; \
	done

test:
	@set -e; for dir in $(PACKAGES); do \
		echo "=== test $$dir ==="; \
		$(MAKE) -C "$$dir" EMACS="$(EMACS)" PYTHON="$(PYTHON)" acceptance; \
	done

check:
	@set -e; for dir in $(PACKAGES); do \
		echo "=== check $$dir ==="; \
		$(MAKE) -C "$$dir" EMACS="$(EMACS)" PYTHON="$(PYTHON)" check; \
	done
	@echo "=== check hermeticity, Python 3.8 baseline & cold-boot isolation ==="
	@$(PYTHON) scripts/check-hermetic.py --root . --emacs "$(EMACS)"

native:
	@set -e; for dir in $(NATIVE_PACKAGES); do \
		echo "=== native $$dir ==="; \
		$(MAKE) -C "$$dir/native" EMACS="$(EMACS)"; \
	done

autoloads:
	$(PYTHON) scripts/dev-autoloads.py --root . --emacs "$(EMACS)"

archive:
	$(PYTHON) scripts/build-elpa-archive.py --out "$(SITE_DIST)/packages" --emacs "$(EMACS)" --verify

archive-drift:
	$(PYTHON) scripts/archive_release.py drift

archive-bump:
	$(PYTHON) scripts/archive_release.py bump --write

site-build:
	npm --prefix site run build
	$(PYTHON) scripts/build-elpa-archive.py --out "$(SITE_DIST)/packages" --emacs "$(EMACS)" --verify

site-dev:
	npm --prefix site run dev

site-publish-preview:
	$(PYTHON) scripts/publish-site.py --dist "$(SITE_DIST)" --emacs "$(EMACS)"

site-publish:
	$(PYTHON) scripts/publish-site.py --yes --verify-live --dist "$(SITE_DIST)" --emacs "$(EMACS)"

clean:
	@set -e; for dir in $(PACKAGES); do \
		$(MAKE) -C "$$dir" clean; \
	done
	@set -e; for dir in $(NATIVE_PACKAGES); do \
		$(MAKE) -C "$$dir/native" clean; \
	done
