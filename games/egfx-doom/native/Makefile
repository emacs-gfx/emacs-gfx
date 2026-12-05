# Native build for egfx-doom (doomgeneric + egfx ABI v3 + shared egfx-audio)

EMACS ?= emacs
CC    ?= cc

UNAME_S := $(shell uname -s)
ifneq (,$(findstring MINGW,$(UNAME_S))$(findstring MSYS,$(UNAME_S))$(findstring CYGWIN,$(UNAME_S)))
  PLATFORM := windows
else ifeq ($(OS),Windows_NT)
  PLATFORM := windows
else ifeq ($(UNAME_S),Darwin)
  PLATFORM := macos
else
  PLATFORM := linux
endif

ifeq ($(PLATFORM),macos)
  SHLIB_EXT := dylib
  EMACS_INC ?= $(shell \
    if [ -f /Applications/Emacs.app/Contents/Resources/include/emacs-module.h ]; then \
      echo /Applications/Emacs.app/Contents/Resources/include; \
    elif [ -f /opt/homebrew/include/emacs-module.h ]; then \
      echo /opt/homebrew/include; \
    else \
      echo /usr/local/include; \
    fi)
  LDFLAGS   := -shared -Wl,-install_name,egfx-doom-native.dylib \
               -framework CoreAudio -framework AudioToolbox -framework CoreFoundation \
               -lpthread -lm
  ifeq ($(PORTABLE),1)
    LDFLAGS += -mmacosx-version-min=12.0
  endif
  ifneq ($(strip $(ARCH)),)
    LDFLAGS += -arch $(ARCH)
  endif
  DG_PLAT_FLAGS := -DNORMALUNIX -D_DEFAULT_SOURCE
else ifeq ($(PLATFORM),windows)
  CC        := gcc
  SHLIB_EXT := dll
  EMACS_INC ?= $(if $(EMACS_ROOT),$(EMACS_ROOT)/include,$(shell $(EMACS) -Q --batch --eval '(let ((f (locate-file "emacs-module.h" (list (expand-file-name "../include" invocation-directory) (expand-file-name "../../../include" invocation-directory) (expand-file-name "../include" data-directory) (expand-file-name "../../../../include" data-directory) "/ucrt64/include")))) (when f (princ (directory-file-name (file-name-directory f)))))' 2>/dev/null))
  LDFLAGS   := -shared -lwinmm -lm
  ifeq ($(PORTABLE),1)
    LDFLAGS := -static-libgcc $(LDFLAGS)
  endif
  DG_PLAT_FLAGS := -D_DEFAULT_SOURCE
else
  SHLIB_EXT := so
  EMACS_INC ?= $(shell \
    for d in /usr/include /usr/local/include; do \
      if [ -f "$$d/emacs-module.h" ]; then echo "$$d"; break; fi; \
    done)
  LDFLAGS   := -shared -lpthread -ldl -lm
  DG_PLAT_FLAGS := -DNORMALUNIX -DLINUX -D_DEFAULT_SOURCE
endif

EGFX_INC       ?= ../../../packages/egfx/native/include
EGFX_AUDIO_DIR ?= ../../../packages/egfx-audio/native
EGFX_AUDIO_INC := $(EGFX_AUDIO_DIR)/include
EGFX_AUDIO_SRC := $(EGFX_AUDIO_DIR)/src/egfx_audio.c

TARGET := egfx-doom-native.$(SHLIB_EXT)
BUILD_DIR := build
DG_DIR := doomgeneric

COMMON_CFLAGS := -O2 -I. -I$(DG_DIR) -I$(EGFX_INC) -I$(EGFX_AUDIO_INC) -I$(EMACS_INC)
ifneq ($(PLATFORM),windows)
  COMMON_CFLAGS += -fPIC
endif
ifeq ($(PLATFORM),macos)
  ifeq ($(PORTABLE),1)
    COMMON_CFLAGS += -mmacosx-version-min=12.0
  endif
  ifneq ($(strip $(ARCH)),)
    COMMON_CFLAGS += -arch $(ARCH)
  endif
endif
OUR_CFLAGS    := -std=c11 -Wall -Wextra $(COMMON_CFLAGS) -DFEATURE_SOUND -DEGFX_DOOM_EMBEDDED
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

DG_OBJS  := $(patsubst %,$(BUILD_DIR)/dg_%.o,$(DG_NAMES))
OUR_OBJS := $(BUILD_DIR)/egfx_audio.o $(BUILD_DIR)/egfx_doom_sound.o $(BUILD_DIR)/egfx_doom_module.o

.PHONY: all clean

all: $(TARGET)

$(BUILD_DIR):
	mkdir -p $(BUILD_DIR)

$(BUILD_DIR)/dg_%.o: $(DG_DIR)/%.c | $(BUILD_DIR)
	@$(CC) $(DG_CFLAGS) -c $< -o $@

$(BUILD_DIR)/egfx_audio.o: $(EGFX_AUDIO_SRC) $(EGFX_AUDIO_INC)/egfx_audio.h | $(BUILD_DIR)
	$(CC) $(OUR_CFLAGS) -c $< -o $@

$(BUILD_DIR)/egfx_doom_sound.o: egfx_doom_sound.c $(EGFX_AUDIO_INC)/egfx_audio.h | $(BUILD_DIR)
	$(CC) $(OUR_CFLAGS) -c $< -o $@

$(BUILD_DIR)/egfx_doom_module.o: egfx_doom_module.c $(EGFX_INC)/egfx_abi.h | $(BUILD_DIR)
	$(CC) $(OUR_CFLAGS) -c $< -o $@

$(TARGET): $(DG_OBJS) $(OUR_OBJS)
	$(CC) $(DG_OBJS) $(OUR_OBJS) $(LDFLAGS) -o $@
	@echo "Built $(TARGET)"

clean:
	rm -rf $(BUILD_DIR) egfx-doom-native.dylib egfx-doom-native.so egfx-doom-native.dll
