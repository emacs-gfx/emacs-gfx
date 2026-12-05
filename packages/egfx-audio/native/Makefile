# Native build for egfx-audio-native.{dylib,so,dll}
# Zero third-party dependencies (AudioToolbox / WinMM / dlopen libpulse-simple).

ifeq ($(OS),Windows_NT)
    UNAME := Windows
else
    UNAME := $(shell uname -s 2>/dev/null || echo Unknown)
endif

EMACS ?= emacs
CC ?= cc
CFLAGS := -std=c11 -Wall -Wextra -O2 -Iinclude
ifneq ($(UNAME),Windows)
    CFLAGS += -fPIC
endif

ifeq ($(UNAME),Darwin)
    EXT := dylib
    LDFLAGS := -shared -Wl,-install_name,egfx-audio-native.dylib \
               -framework AudioToolbox -framework CoreFoundation -lpthread -lm
    EMACS_INCLUDE ?= $(shell $(EMACS) -Q --batch --eval '(let ((f (locate-file "emacs-module.h" (list (expand-file-name "../include" invocation-directory) (expand-file-name "../Resources/include" invocation-directory) (expand-file-name "../../../include" invocation-directory) "/Applications/Emacs.app/Contents/Resources/include" "/opt/homebrew/include" "/usr/local/include" "/usr/include")))) (when f (princ (directory-file-name (file-name-directory f)))))' 2>/dev/null)
else ifeq ($(UNAME),Windows)
    CC := gcc
    EXT := dll
    LDFLAGS := -shared -lwinmm -lm
    ifneq ($(strip $(EMACS_ROOT)),)
        EMACS_INCLUDE ?= $(EMACS_ROOT)/include
    endif
    EMACS_INCLUDE ?= $(shell $(EMACS) -Q --batch --eval '(let ((f (locate-file "emacs-module.h" (list (expand-file-name "../include" invocation-directory) (expand-file-name "../../../include" invocation-directory) (expand-file-name "../include" data-directory) (expand-file-name "../../../../include" data-directory))))) (when f (princ (directory-file-name (file-name-directory f)))))' 2>/dev/null)
else
    EXT := so
    LDFLAGS := -shared -ldl -lpthread -lm
    EMACS_INCLUDE ?= $(shell $(EMACS) -Q --batch --eval '(let ((f (locate-file "emacs-module.h" (list (expand-file-name "../include" invocation-directory) (expand-file-name "../../../include" invocation-directory) "/usr/include" "/usr/local/include")))) (when f (princ (directory-file-name (file-name-directory f)))))' 2>/dev/null)
endif

ifneq ($(strip $(EMACS_INCLUDE)),)
    CFLAGS += -I$(EMACS_INCLUDE)
endif

OBJ_DIR := build
OBJS := $(OBJ_DIR)/egfx_audio.o $(OBJ_DIR)/egfx_audio_module.o
MODULE := egfx-audio-native.$(EXT)

.PHONY: all clean

all: $(MODULE)

$(OBJ_DIR):
	mkdir -p $(OBJ_DIR)

$(OBJ_DIR)/%.o: src/%.c include/egfx_audio.h | $(OBJ_DIR)
	$(CC) $(CFLAGS) -c $< -o $@

$(MODULE): $(OBJS)
	$(CC) $(OBJS) $(LDFLAGS) -o $@
	@echo "Built $@"

clean:
	rm -rf $(OBJ_DIR) egfx-audio-native.dylib egfx-audio-native.so egfx-audio-native.dll
