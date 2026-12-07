# Makefile for egfx-browser-webview native dynamic module
#
# Native multi-process OS WebViews mounted inside egfx native containers:
# - macOS:   WKWebView (WebKit.framework)
# - Linux:   WebKitGTK (runtime dlopen libwebkit2gtk-4.1.so.0, zero -dev headers)
# - Windows: Edge WebView2 (pure C COM + runtime loader / Registry discovery)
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
    BACKEND_SRC := egfx_webview_macos.m
    BACKEND_OBJ := $(OBJ_DIR)/egfx_webview_macos.o
    BACKEND_CFLAGS := -fobjc-arc
    LDFLAGS := -shared -Wl,-install_name,egfx-browser-webview.dylib \
               -framework Cocoa -framework WebKit -framework Foundation -framework Network -framework QuartzCore \
               $(PORTABLE_LDFLAGS) $(ARCH_FLAGS)
else ifeq ($(UNAME),Linux)
    BACKEND_SRC := egfx_webview_linux.c
    BACKEND_OBJ := $(OBJ_DIR)/egfx_webview_linux.o
    BACKEND_CFLAGS :=
    LDFLAGS := -shared -ldl -lpthread -lrt $(PORTABLE_LDFLAGS)
else ifeq ($(UNAME),Windows)
    BACKEND_SRC := egfx_webview_win32.c
    BACKEND_OBJ := $(OBJ_DIR)/egfx_webview_win32.o
    BACKEND_CFLAGS :=
    LDFLAGS := $(PORTABLE_LDFLAGS) -shared -luser32 -lole32 -ladvapi32 -lshlwapi -luuid
else
    BACKEND_SRC := egfx_webview_stub.c
    BACKEND_OBJ := $(OBJ_DIR)/egfx_webview_stub.o
    BACKEND_CFLAGS :=
    LDFLAGS := -shared $(PORTABLE_LDFLAGS)
endif

INC_FLAGS := -I.
ifneq ($(strip $(EGFX_INCLUDE)),)
    INC_FLAGS += -I$(EGFX_INCLUDE)
endif
ifneq ($(strip $(EMACS_INCLUDE)),)
    INC_FLAGS += -I$(EMACS_INCLUDE)
endif

MODULE ?= egfx-browser-webview.$(MODULE_EXT)
OBJS   := $(OBJ_DIR)/egfx_webview_module.o $(OBJ_DIR)/egfx_webview_common.o $(BACKEND_OBJ)
TEST_BIN := $(OBJ_DIR)/test_webview_common$(if $(filter Windows,$(UNAME)),.exe,)

.PHONY: all clean test test-native

all: $(MODULE)

$(OBJ_DIR):
	mkdir -p $(OBJ_DIR)

$(OBJ_DIR)/egfx_webview_module.o: egfx_webview_module.c egfx_webview_internal.h | $(OBJ_DIR)
	$(CC) $(CFLAGS) $(INC_FLAGS) -c $< -o $@

$(OBJ_DIR)/egfx_webview_common.o: egfx_webview_common.c egfx_webview_common.h egfx_webview_scripts.h | $(OBJ_DIR)
	$(CC) $(CFLAGS) $(INC_FLAGS) -c $< -o $@

$(BACKEND_OBJ): $(BACKEND_SRC) egfx_webview_internal.h egfx_webview_common.h | $(OBJ_DIR)
	$(CC) $(CFLAGS) $(INC_FLAGS) $(BACKEND_CFLAGS) -c $< -o $@

$(MODULE): $(OBJS)
	$(CC) $(OBJS) $(LDFLAGS) -o $@
	@echo "Built $@"

$(TEST_BIN): tests/test_webview_common.c egfx_webview_common.c egfx_webview_common.h egfx_webview_scripts.h | $(OBJ_DIR)
	$(CC) -std=c11 -Wall -Wextra -I. egfx_webview_common.c tests/test_webview_common.c -o $@

test-native: $(TEST_BIN)
	./$(TEST_BIN)

test: test-native

clean:
	rm -rf $(OBJ_DIR) egfx-browser-webview.dylib egfx-browser-webview.so egfx-browser-webview.dll *.o
