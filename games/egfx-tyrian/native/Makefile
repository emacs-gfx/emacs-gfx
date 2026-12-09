# Native build for egfx-tyrian (OpenTyrian + zero-SDL shim + egfx ABI v3 + shared egfx-audio)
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

EGFX_AUDIO_INC := $(EGFX_AUDIO_ROOT)/include
EGFX_AUDIO_SRC := $(EGFX_AUDIO_ROOT)/src/egfx_audio.c

MODULE ?= egfx-tyrian-native.$(MODULE_EXT)
OT_DIR := opentyrian

OUR_PLAT_FLAGS :=
ifeq ($(UNAME),Darwin)
    LDFLAGS := -shared -Wl,-install_name,egfx-tyrian-native.dylib \
               -framework CoreAudio -framework AudioToolbox -framework CoreFoundation \
               -lpthread -lm $(PORTABLE_LDFLAGS) $(ARCH_FLAGS)
    OT_PLAT_FLAGS := -DTARGET_UNIX -D_DEFAULT_SOURCE
else ifeq ($(UNAME),Windows)
    LDFLAGS := $(PORTABLE_LDFLAGS) -shared -lwinmm -lm
    OT_PLAT_FLAGS := -DTARGET_WIN32 -D_DEFAULT_SOURCE
else ifeq ($(UNAME),Linux)
    LDFLAGS := -shared -lpthread -ldl -lrt -lm $(PORTABLE_LDFLAGS)
    OT_PLAT_FLAGS := -DTARGET_UNIX -D_DEFAULT_SOURCE
    OUR_PLAT_FLAGS := -D_POSIX_C_SOURCE=200809L
else
    LDFLAGS := -shared -lpthread -ldl -lm $(PORTABLE_LDFLAGS)
    OT_PLAT_FLAGS := -DTARGET_UNIX -D_DEFAULT_SOURCE
endif

INC_FLAGS := -I. -Isdl_shim -I$(OT_DIR)
ifneq ($(strip $(EGFX_INCLUDE)),)
    INC_FLAGS += -I$(EGFX_INCLUDE)
endif
ifneq ($(strip $(EGFX_AUDIO_ROOT)),)
    INC_FLAGS += -I$(EGFX_AUDIO_INC)
endif
ifneq ($(strip $(EMACS_INCLUDE)),)
    INC_FLAGS += -I$(EMACS_INCLUDE)
endif

COMMON_CFLAGS := $(OPT_CFLAGS) $(PIC_CFLAGS) $(PORTABLE_CFLAGS) $(ARCH_FLAGS) $(INC_FLAGS)
OUR_CFLAGS    := -std=c11 -Wall -Wextra $(OUR_PLAT_FLAGS) $(COMMON_CFLAGS)
# Upstream OpenTyrian C99 core with process-safe exit/atexit interception (-w silences vendor warnings)
OT_CFLAGS     := -std=gnu99 $(COMMON_CFLAGS) -DNDEBUG -DOPENTYRIAN_VERSION=\"2.1.20260913\" \
                 $(OT_PLAT_FLAGS) -include sdl_shim/egfx_tyrian_compat.h -w

OT_NAMES := animlib arg_parse backgrnd config config_file demo destruct editship \
            episodes file font fonthand game_menu helptext joystick jukebox \
            keyboard lds_play logging loudness lvllib lvlmast mainint memreader \
            memwriter menus mouse mtrand musmast network nortsong nortvars \
            opl palette params pcxload pcxmast picload player shots sndmast \
            sprite starlib tyrian2 varz vga256d vga_palette video video_scale \
            video_scale_hqNx xmas

OT_OBJS  := $(patsubst %,$(OBJ_DIR)/ot_%.o,$(OT_NAMES)) $(OBJ_DIR)/ot_opentyr.o
OUR_OBJS := $(OBJ_DIR)/egfx_audio.o $(OBJ_DIR)/egfx_tyrian_shim.o $(OBJ_DIR)/egfx_tyrian_module.o

.PHONY: all clean

all: $(MODULE)

$(OBJ_DIR):
	mkdir -p $(OBJ_DIR)

$(OBJ_DIR)/ot_opentyr.o: $(OT_DIR)/opentyr.c sdl_shim/egfx_tyrian_compat.h sdl_shim/SDL.h | $(OBJ_DIR)
	@$(CC) $(OT_CFLAGS) -Dmain=opentyrian_main -c $< -o $@

$(OBJ_DIR)/ot_%.o: $(OT_DIR)/%.c sdl_shim/egfx_tyrian_compat.h sdl_shim/SDL.h | $(OBJ_DIR)
	@$(CC) $(OT_CFLAGS) -c $< -o $@

$(OBJ_DIR)/egfx_audio.o: $(EGFX_AUDIO_SRC) $(EGFX_AUDIO_INC)/egfx_audio.h | $(OBJ_DIR)
	$(CC) $(OUR_CFLAGS) -c $< -o $@

$(OBJ_DIR)/egfx_tyrian_shim.o: egfx_tyrian_shim.c egfx_tyrian_bridge.h sdl_shim/SDL.h $(EGFX_AUDIO_INC)/egfx_audio.h | $(OBJ_DIR)
	$(CC) $(OUR_CFLAGS) -c $< -o $@

$(OBJ_DIR)/egfx_tyrian_module.o: egfx_tyrian_module.c egfx_tyrian_bridge.h sdl_shim/SDL.h $(wildcard $(EGFX_INCLUDE)/egfx_abi.h) | $(OBJ_DIR)
	$(CC) $(OUR_CFLAGS) -c $< -o $@

$(MODULE): $(OT_OBJS) $(OUR_OBJS)
	$(CC) $(OT_OBJS) $(OUR_OBJS) $(LDFLAGS) -o $@
	@echo "Built $@"

clean:
	rm -rf $(OBJ_DIR) egfx-tyrian-native.dylib egfx-tyrian-native.so egfx-tyrian-native.dll
