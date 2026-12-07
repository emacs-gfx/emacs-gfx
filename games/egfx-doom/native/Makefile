# Native build for egfx-doom (doomgeneric + egfx ABI v3 + shared egfx-audio)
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

MODULE ?= egfx-doom-native.$(MODULE_EXT)
DG_DIR := doomgeneric

OUR_PLAT_FLAGS :=
ifeq ($(UNAME),Darwin)
    LDFLAGS := -shared -Wl,-install_name,egfx-doom-native.dylib \
               -framework CoreAudio -framework AudioToolbox -framework CoreFoundation \
               -lpthread -lm $(PORTABLE_LDFLAGS) $(ARCH_FLAGS)
    DG_PLAT_FLAGS := -DNORMALUNIX -D_DEFAULT_SOURCE
else ifeq ($(UNAME),Windows)
    LDFLAGS := $(PORTABLE_LDFLAGS) -shared -lwinmm -lm
    DG_PLAT_FLAGS := -D_DEFAULT_SOURCE
else ifeq ($(UNAME),Linux)
    LDFLAGS := -shared -lpthread -ldl -lrt -lm $(PORTABLE_LDFLAGS)
    DG_PLAT_FLAGS := -DNORMALUNIX -DLINUX -D_DEFAULT_SOURCE
    OUR_PLAT_FLAGS := -D_POSIX_C_SOURCE=200809L
else
    LDFLAGS := -shared -lpthread -ldl -lm $(PORTABLE_LDFLAGS)
    DG_PLAT_FLAGS := -DNORMALUNIX -D_DEFAULT_SOURCE
endif

INC_FLAGS := -I. -I$(DG_DIR)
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
OUR_CFLAGS    := -std=c11 -Wall -Wextra $(OUR_PLAT_FLAGS) $(COMMON_CFLAGS) -DFEATURE_SOUND -DEGFX_DOOM_EMBEDDED
# Upstream 1993 Doom C core compiled cleanly with noise-free flags (-w works on clang & gcc)
DG_CFLAGS     := $(COMMON_CFLAGS) -DFEATURE_SOUND -DEGFX_DOOM_EMBEDDED -DSNDSERV $(DG_PLAT_FLAGS) -w

DG_NAMES := dummy am_map doomdef doomstat dstrings d_event d_items d_iwad d_loop d_main \
            d_mode d_net f_finale f_wipe g_game hu_lib hu_stuff info i_cdmus i_endoom \
            i_joystick i_scale i_sound i_system i_timer memio m_argv m_bbox m_cheat \
            m_config m_controls m_fixed m_menu m_misc m_random p_ceilng p_doors p_enemy \
            p_floor p_inter p_lights p_map p_maputl p_mobj p_plats p_pspr p_saveg p_setup \
            p_sight p_spec p_switch p_telept p_tick p_user r_bsp r_data r_draw r_main \
            r_plane r_segs r_sky r_things sha1 sounds statdump st_lib st_stuff s_sound \
            tables v_video wi_stuff w_checksum w_file w_main w_wad z_zone w_file_stdc \
            i_input i_video doomgeneric

DG_OBJS  := $(patsubst %,$(OBJ_DIR)/dg_%.o,$(DG_NAMES))
OUR_OBJS := $(OBJ_DIR)/egfx_audio.o $(OBJ_DIR)/egfx_doom_music.o $(OBJ_DIR)/egfx_doom_sound.o $(OBJ_DIR)/egfx_doom_module.o

.PHONY: all clean

all: $(MODULE)

$(OBJ_DIR):
	mkdir -p $(OBJ_DIR)

$(OBJ_DIR)/dg_%.o: $(DG_DIR)/%.c | $(OBJ_DIR)
	@$(CC) $(DG_CFLAGS) -c $< -o $@

$(OBJ_DIR)/egfx_audio.o: $(EGFX_AUDIO_SRC) $(EGFX_AUDIO_INC)/egfx_audio.h | $(OBJ_DIR)
	$(CC) $(OUR_CFLAGS) -c $< -o $@

$(OBJ_DIR)/egfx_doom_music.o: egfx_doom_music.c egfx_doom_music.h | $(OBJ_DIR)
	$(CC) $(OUR_CFLAGS) -c $< -o $@

$(OBJ_DIR)/egfx_doom_sound.o: egfx_doom_sound.c egfx_doom_music.h $(EGFX_AUDIO_INC)/egfx_audio.h | $(OBJ_DIR)
	$(CC) $(OUR_CFLAGS) -c $< -o $@

$(OBJ_DIR)/egfx_doom_module.o: egfx_doom_module.c $(wildcard $(EGFX_INCLUDE)/egfx_abi.h) | $(OBJ_DIR)
	$(CC) $(OUR_CFLAGS) -c $< -o $@

$(MODULE): $(DG_OBJS) $(OUR_OBJS)
	$(CC) $(DG_OBJS) $(OUR_OBJS) $(LDFLAGS) -o $@
	@echo "Built $@"

clean:
	rm -rf $(OBJ_DIR) egfx-doom-native.dylib egfx-doom-native.so egfx-doom-native.dll
