# Makefile for egfx-wgpu-native (Rust wgpu staticlib + thin C emacs-module entry)
#
# Zero-copy native GPU surface bridge connecting Rust `wgpu' (Metal / DX12 /
# Vulkan) directly to `egfx' via `egfx_abi.h' v3 with zero cross-linking.
#
# Copyright (C) 2026 ETAF contributors
# SPDX-License-Identifier: GPL-3.0-or-later

ifeq ($(OS),Windows_NT)
    UNAME := Windows
else
    UNAME := $(shell uname -s 2>/dev/null || echo Unknown)
endif

export PATH := $(HOME)/.cargo/bin:$(PATH)

PROFILE ?= release
EMACS ?= emacs
CC ?= cc
CARGO ?= cargo

OBJ_DIR := build
EGFX_INCLUDE ?= $(firstword $(wildcard ../../egfx/native/include ../../../packages/egfx/native/include ../egfx/native/include))

ifeq ($(PROFILE),debug)
    CARGO_FLAGS :=
    RUST_OUT_DIR := target/debug
    C_OPT := -O0 -g3
else
    CARGO_FLAGS := --release
    RUST_OUT_DIR := target/release
    C_OPT := -O2
endif

CFLAGS := -std=c11 -Wall -Wextra $(C_OPT)
ifneq ($(UNAME),Windows)
    CFLAGS += -fPIC
endif

ifeq ($(UNAME),Darwin)
    MODULE_EXT := dylib
    RUST_LIB := $(RUST_OUT_DIR)/libegfx_wgpu_core.a
    LDFLAGS := -shared -Wl,-install_name,egfx-wgpu-native.dylib -Wl,-dead_strip \
               -framework Metal -framework QuartzCore -framework CoreGraphics \
               -framework Foundation -framework AppKit -framework IOKit \
               -lobjc -lpthread -lm
    EMACS_INCLUDE ?= $(shell $(EMACS) -Q --batch --eval '(let ((f (locate-file "emacs-module.h" (list (expand-file-name "../include" invocation-directory) (expand-file-name "../Resources/include" invocation-directory) (expand-file-name "../../../include" invocation-directory) "/Applications/Emacs.app/Contents/Resources/include" "/opt/homebrew/include" "/usr/local/include" "/usr/include")))) (when f (princ (directory-file-name (file-name-directory f)))))' 2>/dev/null)
else ifeq ($(UNAME),Linux)
    MODULE_EXT := so
    RUST_LIB := $(RUST_OUT_DIR)/libegfx_wgpu_core.a
    LDFLAGS := -shared -ldl -lpthread -lm
    EMACS_INCLUDE ?= $(shell $(EMACS) -Q --batch --eval '(let ((f (locate-file "emacs-module.h" (list (expand-file-name "../include" invocation-directory) (expand-file-name "../../../include" invocation-directory) "/usr/include" "/usr/local/include")))) (when f (princ (directory-file-name (file-name-directory f)))))' 2>/dev/null)
else ifeq ($(UNAME),Windows)
    CC := gcc
    MODULE_EXT := dll
    RUST_LIB := $(RUST_OUT_DIR)/libegfx_wgpu_core.a
    LDFLAGS := -shared -luser32 -lole32 -lws2_32 -luserenv -lbcrypt -lntdll -ladvapi32 -ld3dcompiler -ldxgi -ld3d12 -lm
    EMACS_INCLUDE ?= $(shell $(EMACS) -Q --batch --eval '(let ((f (locate-file "emacs-module.h" (list (expand-file-name "../include" invocation-directory) (expand-file-name "../../../include" invocation-directory) (expand-file-name "../include" data-directory) (expand-file-name "../../../../include" data-directory))))) (when f (princ (directory-file-name (file-name-directory f)))))' 2>/dev/null)
else
    MODULE_EXT := so
    RUST_LIB := $(RUST_OUT_DIR)/libegfx_wgpu_core.a
    LDFLAGS := -shared -lpthread -lm
endif

INC_FLAGS := -I.
ifneq ($(strip $(EGFX_INCLUDE)),)
    INC_FLAGS += -I$(EGFX_INCLUDE)
endif
ifneq ($(strip $(EMACS_INCLUDE)),)
    INC_FLAGS += -I$(EMACS_INCLUDE)
endif

MODULE := egfx-wgpu-native.$(MODULE_EXT)
RUST_SRCS := Cargo.toml $(wildcard src/*.rs)

.PHONY: all rust clean

all: $(MODULE)

$(OBJ_DIR):
	mkdir -p $(OBJ_DIR)

$(RUST_LIB): $(RUST_SRCS)
	$(CARGO) build $(CARGO_FLAGS)

$(OBJ_DIR)/emacs_entry.o: csrc/emacs_entry.c | $(OBJ_DIR)
	$(CC) $(CFLAGS) $(INC_FLAGS) -c $< -o $@

$(MODULE): $(OBJ_DIR)/emacs_entry.o $(RUST_LIB)
	$(CC) $(OBJ_DIR)/emacs_entry.o $(RUST_LIB) $(LDFLAGS) -o $@
	@echo "Built $@"

clean:
	rm -rf $(OBJ_DIR) egfx-wgpu-native.dylib egfx-wgpu-native.so egfx-wgpu-native.dll
	$(CARGO) clean
