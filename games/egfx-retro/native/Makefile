# Makefile for egfx-retro-native dynamic module
#
# Cross-platform Libretro console host + built-in demo core + OS-native PCM
# playback, registered via egfx ABI v3 with zero cross-library linking.
#
# Copyright (C) 2026 Emacs GFX contributors
# SPDX-License-Identifier: GPL-3.0-or-later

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
    ifeq ($(PROFILE),portable)
        OPT_CFLAGS := -O2
    else ifeq ($(PROFILE),release)
        OPT_CFLAGS := -O2
    else ifeq ($(PROFILE),native)
        OPT_CFLAGS := -O3 -march=native
    else ifeq ($(PROFILE),debug)
        OPT_CFLAGS := -O0 -g3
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
    EGFX_INCLUDE ?= $(firstword $(wildcard ../../../packages/egfx/native/include ../../packages/egfx/native/include ../../egfx/native/include ../../../egfx/native/include ../egfx/native/include))
    EGFX_AUDIO_ROOT ?= $(firstword $(wildcard ../../../packages/egfx-audio/native ../../packages/egfx-audio/native ../../egfx-audio/native ../../../egfx-audio/native ../egfx-audio/native))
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

CFLAGS := -std=c11 -Wall -Wextra $(PIC_CFLAGS) $(OPT_CFLAGS) $(PORTABLE_CFLAGS) $(ARCH_FLAGS)

ifeq ($(UNAME),Darwin)
    LDFLAGS := -shared -Wl,-install_name,egfx-retro-native.dylib \
               -framework CoreAudio -framework AudioToolbox -framework CoreFoundation -lpthread -lm \
               $(PORTABLE_LDFLAGS) $(ARCH_FLAGS)
else ifeq ($(UNAME),Linux)
    LDFLAGS := -shared -ldl -lpthread -lrt -lm $(PORTABLE_LDFLAGS)
else ifeq ($(UNAME),Windows)
    LDFLAGS := $(PORTABLE_LDFLAGS) -shared -lole32 -lwinmm -luuid -lm
else
    LDFLAGS := -shared -lpthread -lm $(PORTABLE_LDFLAGS)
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

MODULE ?= egfx-retro-native.$(MODULE_EXT)
OBJS   := $(OBJ_DIR)/egfx_audio.o $(OBJ_DIR)/egfx_retro_demo.o $(OBJ_DIR)/egfx_retro_module.o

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
