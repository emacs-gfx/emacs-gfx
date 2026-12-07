# Native Rust + C emacs-module build for games/egfx-bevy
#
# Copyright (C) 2026 Emacs GFX contributors
# SPDX-License-Identifier: GPL-3.0-or-later

export PATH := $(HOME)/.cargo/bin:$(PATH)

-include ../../../mk/native-common.mk

ifndef EGFX_NATIVE_COMMON_MK
    ifeq ($(OS),Windows_NT)
        UNAME := Windows
    else
        _EGFX_UNAME_S := $(shell uname -s 2>/dev/null || echo Unknown)
        ifneq (,$(findstring MINGW,$(_EGFX_UNAME_S))$(findstring MSYS,$(_EGFX_UNAME_S))$(findstring CYGWIN,$(_EGFX_UNAME_S)))
            UNAME := Windows
        else
            UNAME := $(_EGFX_UNAME_S)
        endif
    endif
    EMACS ?= emacs
    CARGO ?= cargo
    ifeq ($(UNAME),Windows)
        ifeq ($(origin CC),default)
            CC := gcc
        endif
    else
        ifeq ($(origin CC),default)
            CC := cc
        endif
    endif
    PROFILE  ?= portable
    PORTABLE ?= 0
    ARCH     ?=
    OBJ_DIR  ?= build
    ifeq ($(PROFILE),debug)
        OPT_CFLAGS := -O0 -g3
    else
        OPT_CFLAGS := -O2
    endif
    ifneq ($(UNAME),Windows)
        PIC_CFLAGS := -fPIC
    else
        PIC_CFLAGS :=
    endif
    PORTABLE_CFLAGS  :=
    PORTABLE_LDFLAGS :=
    ARCH_FLAGS       :=
    ifeq ($(UNAME),Darwin)
        MODULE_EXT := dylib
        ifeq ($(PORTABLE),1)
            PORTABLE_CFLAGS  := -mmacosx-version-min=12.0
            PORTABLE_LDFLAGS := -mmacosx-version-min=12.0
            export MACOSX_DEPLOYMENT_TARGET ?= 12.0
        endif
        ifneq ($(strip $(ARCH)),)
            ARCH_FLAGS := -arch $(ARCH)
        endif
    else ifeq ($(UNAME),Windows)
        MODULE_EXT := dll
        ifeq ($(PORTABLE),1)
            PORTABLE_LDFLAGS := -static-libgcc -Wl,--no-insert-timestamp
        endif
    else
        MODULE_EXT := so
    endif
    RUST_TARGET ?=
    ifeq ($(strip $(RUST_TARGET)),)
        ifeq ($(UNAME),Darwin)
            ifeq ($(ARCH),x86_64)
                RUST_TARGET := x86_64-apple-darwin
            else ifeq ($(ARCH),arm64)
                RUST_TARGET := aarch64-apple-darwin
            endif
        else ifeq ($(UNAME),Windows)
            RUST_TARGET := x86_64-pc-windows-gnu
        endif
    endif
    EGFX_INCLUDE ?= $(firstword $(wildcard ../../../packages/egfx/native/include ../../packages/egfx/native/include ../../egfx/native/include ../../../egfx/native/include ../egfx/native/include))
    ifneq ($(MAKECMDGOALS),clean)
    ifeq ($(strip $(EMACS_INCLUDE)),)
        ifneq ($(strip $(EMACS_ROOT)),)
            EMACS_INCLUDE := $(EMACS_ROOT)/include
        else
            EMACS_INCLUDE := $(shell $(EMACS) -Q --batch --eval '(let ((f (locate-file "emacs-module.h" (list (expand-file-name "../include" invocation-directory) (expand-file-name "../Resources/include" invocation-directory) (expand-file-name "../../../include" invocation-directory) (expand-file-name "../include" data-directory) (expand-file-name "../../../../include" data-directory) "/Applications/Emacs.app/Contents/Resources/include" "/opt/homebrew/include" "/ucrt64/include" "/mingw64/include" "/usr/local/include" "/usr/include")))) (when f (princ (directory-file-name (file-name-directory f)))))' 2>/dev/null)
        endif
    endif
    endif
endif

CARGO_TARGET_DIR ?= target
export CARGO_TARGET_DIR

ifeq ($(PROFILE),debug)
    CARGO_FLAGS :=
    RUST_PROFILE_DIR := debug
else
    CARGO_FLAGS := --release
    RUST_PROFILE_DIR := release
endif

ifneq ($(strip $(RUST_TARGET)),)
    CARGO_FLAGS += --target $(RUST_TARGET)
    RUST_OUT_DIR := $(CARGO_TARGET_DIR)/$(RUST_TARGET)/$(RUST_PROFILE_DIR)
else
    RUST_OUT_DIR := $(CARGO_TARGET_DIR)/$(RUST_PROFILE_DIR)
endif

CFLAGS   := -std=c11 -Wall -Wextra $(PIC_CFLAGS) $(OPT_CFLAGS) $(PORTABLE_CFLAGS) $(ARCH_FLAGS)
RUST_LIB := $(RUST_OUT_DIR)/libegfx_bevy_core.a

ifeq ($(UNAME),Darwin)
    LDFLAGS := -shared -Wl,-install_name,egfx-bevy-native.dylib -Wl,-dead_strip \
               -framework Metal -framework QuartzCore -framework CoreGraphics \
               -framework Foundation -framework AppKit -framework IOKit \
               -lobjc -lpthread -lm $(PORTABLE_LDFLAGS) $(ARCH_FLAGS)
else ifeq ($(UNAME),Windows)
    LDFLAGS := $(PORTABLE_LDFLAGS) -shared -ld3d12 -ldxgi -ld3dcompiler -luser32 -lgdi32 -lole32 -lws2_32 -luserenv -lbcrypt -lntdll -ladvapi32 -lopengl32 -lpropsys -lruntimeobject -lsynchronization -lm
else ifeq ($(UNAME),Linux)
    LDFLAGS := -shared -lpthread -ldl -lrt -lm $(PORTABLE_LDFLAGS)
else
    LDFLAGS := -shared -lpthread -lm $(PORTABLE_LDFLAGS)
endif

INC_FLAGS := -I.
ifneq ($(strip $(EGFX_INCLUDE)),)
    INC_FLAGS += -I$(EGFX_INCLUDE)
endif
ifneq ($(strip $(EMACS_INCLUDE)),)
    INC_FLAGS += -I$(EMACS_INCLUDE)
endif

MODULE    ?= egfx-bevy-native.$(MODULE_EXT)
RUST_SRCS := Cargo.toml $(wildcard src/*.rs) $(wildcard ../../../packages/egfx-wgpu/native/src/*.rs)

.PHONY: all rust clean

all: $(MODULE)

rust: $(RUST_LIB)

$(OBJ_DIR):
	mkdir -p $(OBJ_DIR)

$(OBJ_DIR)/emacs_entry.o: csrc/emacs_entry.c $(wildcard $(EGFX_INCLUDE)/egfx_abi.h) | $(OBJ_DIR)
	$(CC) $(CFLAGS) $(INC_FLAGS) -c $< -o $@

$(RUST_LIB): $(RUST_SRCS)
	$(CARGO) build $(CARGO_FLAGS)

$(MODULE): $(OBJ_DIR)/emacs_entry.o $(RUST_LIB)
	$(CC) $(OBJ_DIR)/emacs_entry.o $(RUST_LIB) $(LDFLAGS) -o $@
	@echo "Built $@"

clean:
	rm -rf $(OBJ_DIR) $(CARGO_TARGET_DIR) egfx-bevy-native.dylib egfx-bevy-native.so egfx-bevy-native.dll
