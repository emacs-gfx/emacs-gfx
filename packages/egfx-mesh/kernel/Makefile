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
ARCH ?=
export CARGO_TARGET_DIR

EXE_EXT := $(if $(filter Windows,$(UNAME)),.exe,)
RUST_TARGET :=
ifeq ($(UNAME),Darwin)
    ifeq ($(ARCH),x86_64)
        RUST_TARGET := x86_64-apple-darwin
    else ifeq ($(ARCH),arm64)
        RUST_TARGET := aarch64-apple-darwin
    endif
else ifeq ($(UNAME),Windows)
    RUST_TARGET := x86_64-pc-windows-gnu
endif

TARGET_FLAG := $(if $(RUST_TARGET),--target $(RUST_TARGET),)
TARGET_SUBDIR := $(if $(RUST_TARGET),$(RUST_TARGET)/,)

ifeq ($(PROFILE),debug)
    CARGO_FLAGS := $(TARGET_FLAG)
    RUST_PROFILE_DIR := debug
else
    CARGO_FLAGS := --release $(TARGET_FLAG)
    RUST_PROFILE_DIR := release
endif

BUILT_BIN   := $(CARGO_TARGET_DIR)/$(TARGET_SUBDIR)$(RUST_PROFILE_DIR)/egfx-meshd$(EXE_EXT)
DEFAULT_DEST := ../native/egfx-meshd$(EXE_EXT)
DEST_BIN    ?= $(DEFAULT_DEST)
DEST_BIN_POSIX := $(subst \,/,$(DEST_BIN))
BROWSER_DIR := ../../../apps/egfx-browser
COMPAT_BIN  := $(BROWSER_DIR)/native/egfx-browserd$(EXE_EXT)

.PHONY: all build test clean

all: build

build:
	$(CARGO) build $(CARGO_FLAGS)
	mkdir -p "$(dir $(DEST_BIN_POSIX))"
	rm -f "$(DEST_BIN_POSIX).tmp"
	cp "$(BUILT_BIN)" "$(DEST_BIN_POSIX).tmp"
	chmod 755 "$(DEST_BIN_POSIX).tmp"
	@if [ "$(UNAME)" = "Darwin" ]; then codesign --force --sign - "$(DEST_BIN_POSIX).tmp" >/dev/null 2>&1 || true; fi
	mv -f "$(DEST_BIN_POSIX).tmp" "$(DEST_BIN_POSIX)"
	@if [ "$(DEST_BIN_POSIX)" = "$(DEFAULT_DEST)" ] && [ -d "$(BROWSER_DIR)" ]; then \
		mkdir -p "$(BROWSER_DIR)/native"; \
		rm -f "$(COMPAT_BIN).tmp"; \
		cp "$(BUILT_BIN)" "$(COMPAT_BIN).tmp"; \
		chmod 755 "$(COMPAT_BIN).tmp"; \
		if [ "$(UNAME)" = "Darwin" ]; then codesign --force --sign - "$(COMPAT_BIN).tmp" >/dev/null 2>&1 || true; fi; \
		mv -f "$(COMPAT_BIN).tmp" "$(COMPAT_BIN)"; \
	fi
	@echo "Built $(DEST_BIN_POSIX)"

test:
	$(CARGO) test

clean:
	rm -rf $(CARGO_TARGET_DIR) $(DEST_BIN)
