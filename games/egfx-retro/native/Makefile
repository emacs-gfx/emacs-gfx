# Makefile for egfx-retro-native dynamic module
#
# Cross-platform Libretro console host + built-in demo core + OS-native PCM
# playback, registered via egfx ABI v3 with zero cross-library linking.
#
# Copyright (C) 2026 ETAF contributors
# SPDX-License-Identifier: GPL-3.0-or-later

ifeq ($(OS),Windows_NT)
    UNAME := Windows
else
    UNAME := $(shell uname -s 2>/dev/null || echo Unknown)
endif

PROFILE ?= portable
PORTABLE ?= 0
ARCH ?=
EMACS ?= emacs
CC ?= cc

BASE_CFLAGS := -std=c11 -Wall -Wextra
ifneq ($(UNAME),Windows)
    BASE_CFLAGS += -fPIC
endif

ifeq ($(PROFILE),portable)
    OPT_CFLAGS := -O2
else ifeq ($(PROFILE),native)
    OPT_CFLAGS := -O3 -march=native
else ifeq ($(PROFILE),debug)
    OPT_CFLAGS := -O0 -g3
else
    $(error Unknown PROFILE '$(PROFILE)')
endif

CFLAGS := $(BASE_CFLAGS) $(OPT_CFLAGS)
OBJ_DIR := build

EGFX_INCLUDE ?= $(firstword $(wildcard ../../../packages/egfx/native/include ../../packages/egfx/native/include ../../../libs/egfx/native/include ../../libs/egfx/native/include ../../egfx/native/include ../egfx/native/include))
EGFX_AUDIO_ROOT ?= $(firstword $(wildcard ../../../packages/egfx-audio/native ../../packages/egfx-audio/native ../../egfx-audio/native ../egfx-audio/native))

ifeq ($(UNAME),Darwin)
    MODULE_EXT := dylib
    LDFLAGS := -shared -Wl,-install_name,egfx-retro-native.dylib \
               -framework CoreAudio -framework AudioToolbox -framework CoreFoundation -lpthread -lm
    ifeq ($(PORTABLE),1)
        CFLAGS += -mmacosx-version-min=12.0
        LDFLAGS += -mmacosx-version-min=12.0
    endif
    ifneq ($(strip $(ARCH)),)
        CFLAGS += -arch $(ARCH)
        LDFLAGS += -arch $(ARCH)
    endif
    EMACS_INCLUDE ?= $(shell $(EMACS) -Q --batch --eval '(let ((f (locate-file "emacs-module.h" (list (expand-file-name "../include" invocation-directory) (expand-file-name "../Resources/include" invocation-directory) (expand-file-name "../../../include" invocation-directory) "/Applications/Emacs.app/Contents/Resources/include" "/opt/homebrew/include" "/usr/local/include" "/usr/include")))) (when f (princ (directory-file-name (file-name-directory f)))))' 2>/dev/null)
else ifeq ($(UNAME),Linux)
    MODULE_EXT := so
    LDFLAGS := -shared -ldl -lpthread -lm
    EMACS_INCLUDE ?= $(shell $(EMACS) -Q --batch --eval '(let ((f (locate-file "emacs-module.h" (list (expand-file-name "../include" invocation-directory) (expand-file-name "../../../include" invocation-directory) "/usr/include" "/usr/local/include")))) (when f (princ (directory-file-name (file-name-directory f)))))' 2>/dev/null)
else ifeq ($(UNAME),Windows)
    CC := gcc
    MODULE_EXT := dll
    LDFLAGS := -shared -lole32 -lwinmm -luuid -lm
    ifeq ($(PORTABLE),1)
        LDFLAGS := -static-libgcc $(LDFLAGS)
    endif
    ifneq ($(strip $(EMACS_ROOT)),)
        EMACS_INCLUDE ?= $(EMACS_ROOT)/include
    endif
    EMACS_INCLUDE ?= $(shell $(EMACS) -Q --batch --eval '(let ((f (locate-file "emacs-module.h" (list (expand-file-name "../include" invocation-directory) (expand-file-name "../../../include" invocation-directory) (expand-file-name "../include" data-directory) (expand-file-name "../../../../include" data-directory))))) (when f (princ (directory-file-name (file-name-directory f)))))' 2>/dev/null)
else
    MODULE_EXT := so
    LDFLAGS := -shared -lpthread -lm
endif

INC_FLAGS := -I.
ifneq ($(strip $(EGFX_INCLUDE)),)
    INC_FLAGS += -I$(EGFX_INCLUDE)
endif
ifneq ($(strip $(EGFX_AUDIO_ROOT)),)
    INC_FLAGS += -I$(EGFX_AUDIO_ROOT)/include
endif
ifneq ($(strip $(EMACS_INCLUDE)),)
    INC_FLAGS += -I$(EMACS_INCLUDE)
endif

MODULE := egfx-retro-native.$(MODULE_EXT)
OBJS := $(OBJ_DIR)/egfx_audio.o $(OBJ_DIR)/egfx_retro_demo.o $(OBJ_DIR)/egfx_retro_module.o

.PHONY: all clean

all: $(MODULE)

$(OBJ_DIR):
	mkdir -p $(OBJ_DIR)

$(OBJ_DIR)/egfx_audio.o: $(EGFX_AUDIO_ROOT)/src/egfx_audio.c $(EGFX_AUDIO_ROOT)/include/egfx_audio.h | $(OBJ_DIR)
	$(CC) $(CFLAGS) $(INC_FLAGS) -c $< -o $@

$(OBJ_DIR)/egfx_retro_demo.o: egfx_retro_demo.c egfx_retro_demo.h | $(OBJ_DIR)
	$(CC) $(CFLAGS) $(INC_FLAGS) -c $< -o $@

$(OBJ_DIR)/egfx_retro_module.o: egfx_retro_module.c $(EGFX_AUDIO_ROOT)/include/egfx_audio.h egfx_retro_demo.h libretro.h | $(OBJ_DIR)
	$(CC) $(CFLAGS) $(INC_FLAGS) -c $< -o $@

$(MODULE): $(OBJS)
	$(CC) $(OBJS) $(LDFLAGS) -o $@
	@echo "Built $@"

clean:
	rm -rf $(OBJ_DIR) egfx-retro-native.dylib egfx-retro-native.so egfx-retro-native.dll *.o
