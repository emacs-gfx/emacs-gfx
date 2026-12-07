# Shared native module build definitions for the Emacs GFX monorepo.
#
# Included via `-include ../../../mk/native-common.mk' from every
# `packages|apps|games/<pkg>/native/Makefile'.  Projected standalone repos
# omit top-level `mk/' and fall back to their `ifndef EGFX_NATIVE_COMMON_MK'
# blocks using the exact same variable dialect:
#   EMACS, EMACS_INCLUDE, EGFX_INCLUDE, EGFX_AUDIO_ROOT,
#   OBJ_DIR, MODULE, ARCH, PORTABLE, PROFILE, RUST_TARGET.
#
# Copyright (C) 2026 Emacs GFX contributors
# SPDX-License-Identifier: GPL-3.0-or-later

EGFX_NATIVE_COMMON_MK := 1

# --- Platform detection -----------------------------------------------------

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

# --- Toolchain & unified build dialect --------------------------------------

EMACS ?= emacs
CARGO ?= cargo

ifeq ($(UNAME),Windows)
    ifeq ($(origin CC),default)
        CC := gcc
    endif
    ifeq ($(origin CXX),default)
        CXX := g++
    endif
else
    ifeq ($(origin CC),default)
        CC := cc
    endif
    ifeq ($(origin CXX),default)
        CXX := c++
    endif
endif

PROFILE  ?= portable
PORTABLE ?= 0
ARCH     ?=

# One-line legacy variable aliases for external callers.
ifdef EMACS_INC
    EMACS_INCLUDE ?= $(EMACS_INC)
endif
ifdef EGFX_INC
    EGFX_INCLUDE ?= $(EGFX_INC)
endif
ifdef EGFX_AUDIO_DIR
    EGFX_AUDIO_ROOT ?= $(EGFX_AUDIO_DIR)
endif
ifdef BUILD_DIR
    OBJ_DIR ?= $(BUILD_DIR)
endif
ifdef TARGET
    MODULE ?= $(TARGET)
endif
ifdef RUST_TRIPLE
    RUST_TARGET ?= $(RUST_TRIPLE)
endif

OBJ_DIR ?= build

# --- Optimization & portability flags ---------------------------------------

ifeq ($(PROFILE),portable)
    OPT_CFLAGS := -O2
else ifeq ($(PROFILE),release)
    OPT_CFLAGS := -O2
else ifeq ($(PROFILE),native)
    OPT_CFLAGS := -O3 -march=native
else ifeq ($(PROFILE),debug)
    OPT_CFLAGS := -O0 -g3
else ifeq ($(PROFILE),sanitize)
    OPT_CFLAGS := -O1 -g3 -fno-omit-frame-pointer -fsanitize=address,undefined
else
    $(error Unknown PROFILE '$(PROFILE)')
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

# --- Rust target triple -----------------------------------------------------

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

# --- Include & header discovery ---------------------------------------------

EGFX_INCLUDE ?= $(firstword $(wildcard \
    ../../../packages/egfx/native/include \
    ../../packages/egfx/native/include \
    ../../egfx/native/include \
    ../../../egfx/native/include \
    ../egfx/native/include))

EGFX_AUDIO_ROOT ?= $(firstword $(wildcard \
    ../../../packages/egfx-audio/native \
    ../../packages/egfx-audio/native \
    ../../egfx-audio/native \
    ../../../egfx-audio/native \
    ../egfx-audio/native))

ifneq ($(MAKECMDGOALS),clean)
ifeq ($(strip $(EMACS_INCLUDE)),)
    ifneq ($(strip $(EMACS_ROOT)),)
        EMACS_INCLUDE := $(EMACS_ROOT)/include
    else
        EMACS_INCLUDE := $(shell $(EMACS) -Q --batch --eval '(let ((f (locate-file "emacs-module.h" (list (expand-file-name "../include" invocation-directory) (expand-file-name "../Resources/include" invocation-directory) (expand-file-name "../../../include" invocation-directory) (expand-file-name "../include" data-directory) (expand-file-name "../../../../include" data-directory) "/Applications/Emacs.app/Contents/Resources/include" "/opt/homebrew/include" "/ucrt64/include" "/mingw64/include" "/usr/local/include" "/usr/include")))) (when f (princ (directory-file-name (file-name-directory f)))))' 2>/dev/null)
    endif
endif
endif
