# Native build for egfx-audio-native.{dylib,so,dll}
# Zero third-party dependencies (AudioToolbox / WinMM / dlopen libpulse-simple).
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

CFLAGS := -std=c11 -Wall -Wextra $(PIC_CFLAGS) $(OPT_CFLAGS) $(PORTABLE_CFLAGS) $(ARCH_FLAGS) -Iinclude
ifneq ($(strip $(EMACS_INCLUDE)),)
    CFLAGS += -I$(EMACS_INCLUDE)
endif

ifeq ($(UNAME),Darwin)
    LDFLAGS := -shared -Wl,-install_name,egfx-audio-native.dylib \
               -framework AudioToolbox -framework CoreFoundation -lpthread -lm \
               $(PORTABLE_LDFLAGS) $(ARCH_FLAGS)
else ifeq ($(UNAME),Windows)
    LDFLAGS := $(PORTABLE_LDFLAGS) -shared -lwinmm -lm
else ifeq ($(UNAME),Linux)
    LDFLAGS := -shared -ldl -lpthread -lrt -lm $(PORTABLE_LDFLAGS)
else
    LDFLAGS := -shared -ldl -lpthread -lm $(PORTABLE_LDFLAGS)
endif

TEST_BIN := $(OBJ_DIR)/test_audio_mixer
ifeq ($(UNAME),Windows)
    TEST_LDFLAGS := -lm
else
    TEST_LDFLAGS := -lpthread -lm
endif

OBJS   := $(OBJ_DIR)/egfx_audio.o $(OBJ_DIR)/egfx_audio_module.o
MODULE ?= egfx-audio-native.$(MODULE_EXT)

.PHONY: all test clean

all: $(MODULE)

$(OBJ_DIR):
	mkdir -p $(OBJ_DIR)

$(OBJ_DIR)/egfx_audio.o: src/egfx_audio.c src/stb_vorbis.c include/egfx_audio.h | $(OBJ_DIR)
	$(CC) $(CFLAGS) -c $< -o $@

$(OBJ_DIR)/egfx_audio_module.o: src/egfx_audio_module.c include/egfx_audio.h | $(OBJ_DIR)
	$(CC) $(CFLAGS) -c $< -o $@

$(MODULE): $(OBJS)
	$(CC) $(OBJS) $(LDFLAGS) -o $@
	@echo "Built $@"

$(TEST_BIN): tests/test_audio_mixer.c src/egfx_audio.c src/stb_vorbis.c include/egfx_audio.h | $(OBJ_DIR)
	$(CC) -std=c11 -Wall -Wextra $(OPT_CFLAGS) $(ARCH_FLAGS) -DEGFX_AUDIO_HEADLESS_TEST -Iinclude \
	      tests/test_audio_mixer.c src/egfx_audio.c $(TEST_LDFLAGS) -o $@

test: $(TEST_BIN)
	./$(TEST_BIN)

clean:
	rm -rf $(OBJ_DIR) egfx-audio-native.dylib egfx-audio-native.so egfx-audio-native.dll
