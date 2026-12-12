# Makefile for egfx-mesh-kernel (Unified Multi-Node Emacs Mesh Runtime Kernel)
#
# Produces `../native/egfx-meshd` (and atomically updates sibling
# `../../../apps/egfx-browser/native/egfx-browserd` inside the monorepo for
# 100% backward compatibility).
#
# Copyright (C) 2026 Emacs GFX contributors
# SPDX-License-Identifier: GPL-3.0-or-later

export PATH := $(HOME)/.cargo/bin:/opt/homebrew/bin:$(PATH)

ifeq ($(OS),Windows_NT)
    UNAME := Windows
else
    _UNAME_S := $(shell uname -s 2>/dev/null || echo Unknown)
    ifneq (,$(findstring MINGW,$(_UNAME_S))$(findstring MSYS,$(_UNAME_S))$(findstring CYGWIN,$(_UNAME_S)))
        UNAME := Windows
    else
        UNAME := $(_UNAME_S)
    endif
endif

CARGO ?= cargo
PROFILE ?= release
CARGO_TARGET_DIR ?= target
export CARGO_TARGET_DIR

EXE_EXT := $(if $(filter Windows,$(UNAME)),.exe,)
ifeq ($(PROFILE),debug)
    CARGO_FLAGS :=
    RUST_PROFILE_DIR := debug
else
    CARGO_FLAGS := --release
    RUST_PROFILE_DIR := release
endif

BUILT_BIN   := $(CARGO_TARGET_DIR)/$(RUST_PROFILE_DIR)/egfx-meshd$(EXE_EXT)
DEST_BIN    := ../native/egfx-meshd$(EXE_EXT)
BROWSER_DIR := ../../../apps/egfx-browser
COMPAT_BIN  := $(BROWSER_DIR)/native/egfx-browserd$(EXE_EXT)

.PHONY: all build test clean

all: build

build:
	$(CARGO) build $(CARGO_FLAGS)
	mkdir -p ../native
	rm -f $(DEST_BIN).tmp
	cp $(BUILT_BIN) $(DEST_BIN).tmp
	chmod 755 $(DEST_BIN).tmp
	@if [ "$(UNAME)" = "Darwin" ]; then codesign --force --sign - $(DEST_BIN).tmp >/dev/null 2>&1 || true; fi
	mv -f $(DEST_BIN).tmp $(DEST_BIN)
	@if [ -d "$(BROWSER_DIR)" ]; then \
		mkdir -p "$(BROWSER_DIR)/native"; \
		rm -f "$(COMPAT_BIN).tmp"; \
		cp "$(BUILT_BIN)" "$(COMPAT_BIN).tmp"; \
		chmod 755 "$(COMPAT_BIN).tmp"; \
		if [ "$(UNAME)" = "Darwin" ]; then codesign --force --sign - "$(COMPAT_BIN).tmp" >/dev/null 2>&1 || true; fi; \
		mv -f "$(COMPAT_BIN).tmp" "$(COMPAT_BIN)"; \
	fi
	@echo "Built $(DEST_BIN)"

test:
	$(CARGO) test

clean:
	rm -rf $(CARGO_TARGET_DIR) $(DEST_BIN)
