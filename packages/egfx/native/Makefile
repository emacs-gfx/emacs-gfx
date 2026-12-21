# Makefile for egfx-core native dynamic module (physically layered L0/L1)
#
# Physical boundary enforcement at compile time:
# - core/*      compiles with ONLY -Icore -Iinclude (-I$(EMACS_INCLUDE))
# - providers/* compiles with ONLY -Iinclude -Iproviders (NO core, NO emacs-module.h)
#
# Native GPU backends (zero OpenGL / WGL / EGL):
# - macOS:   Metal (CAMetalLayer + MSL)
# - Windows: Direct3D 11 + DXGI Flip Model + DirectComposition (HLSL SM 5.0)
# - Linux:   Vulkan 1.0+ WSI (X11 + Wayland, offline SPIR-V, runtime libvulkan)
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
    OBJ_DIR  ?= build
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

GLSLC ?= glslc

CFLAGS   := -std=c11 -Wall -Wextra $(PIC_CFLAGS) $(OPT_CFLAGS) $(PORTABLE_CFLAGS) $(ARCH_FLAGS)
CXXFLAGS := -std=c++17 -fno-exceptions -fno-rtti -Wall -Wextra $(OPT_CFLAGS) $(PORTABLE_CFLAGS) $(ARCH_FLAGS)

CORE_C_SRCS := core/egfx_module.c core/egfx_dispatch.c core/egfx_gamepad_common.c core/egfx_host_fsm.c
PROV_C_SRCS := \
    providers/egfx_providers_init.c \
    providers/egfx_platform_common.c \
    providers/egfx_provider_pixels.c \
    providers/egfx_provider_2d.c \
    providers/egfx_provider_term.c

TEXT_CC := $(CC)

ifeq ($(UNAME),Darwin)
    HOST_OBJ := $(OBJ_DIR)/core_host_macos.o
    HOST_SRC := core/egfx_host_macos.m
    HOST_CFLAGS := -fobjc-arc
    GP_OBJ := $(OBJ_DIR)/core_gamepad_macos.o
    GP_SRC := core/egfx_gamepad_macos.m
    GP_CFLAGS := -fobjc-arc
    TEXT_OBJ := $(OBJ_DIR)/prov_text_macos.o
    TEXT_SRC := providers/egfx_text_macos.m
    TEXT_CFLAGS := $(CFLAGS) -fobjc-arc
    EXTRA_PROV_OBJS := $(OBJ_DIR)/prov_metal_macos.o
    LDFLAGS := -shared -Wl,-install_name,egfx-core.dylib \
               -framework Cocoa -framework QuartzCore -framework Metal \
               -framework CoreText -framework CoreGraphics -framework ImageIO \
               -framework GameController -lm $(PORTABLE_LDFLAGS) $(ARCH_FLAGS)
else ifeq ($(UNAME),Linux)
    HOST_OBJ := $(OBJ_DIR)/core_host_linux.o
    HOST_SRC := core/egfx_host_linux.c
    HOST_CFLAGS :=
    GP_OBJ := $(OBJ_DIR)/core_gamepad_linux.o
    GP_SRC := core/egfx_gamepad_linux.c
    GP_CFLAGS :=
    TEXT_OBJ := $(OBJ_DIR)/prov_text_linux.o
    TEXT_SRC := providers/egfx_text_linux.c
    TEXT_CFLAGS := $(CFLAGS)
    EXTRA_PROV_OBJS := $(OBJ_DIR)/prov_vulkan_linux.o
    LDFLAGS := -shared -ldl -lpthread -lrt -lm $(PORTABLE_LDFLAGS)
else ifeq ($(UNAME),Windows)
    HOST_OBJ := $(OBJ_DIR)/core_host_win32.o
    HOST_SRC := core/egfx_host_win32.c
    HOST_CFLAGS :=
    GP_OBJ := $(OBJ_DIR)/core_gamepad_win32.o
    GP_SRC := core/egfx_gamepad_win32.c
    GP_CFLAGS :=
    TEXT_CC := $(CXX)
    TEXT_OBJ := $(OBJ_DIR)/prov_text_win32.o
    TEXT_SRC := providers/egfx_text_win32.cpp
    TEXT_CFLAGS := $(CXXFLAGS)
    EXTRA_PROV_OBJS := $(OBJ_DIR)/prov_d3d11_win32.o
    LDFLAGS := $(PORTABLE_LDFLAGS) -shared -lgdi32 -luser32 -lole32 -ld3d11 -ldxgi -lws2_32
else
    HOST_OBJ := $(OBJ_DIR)/core_host_stub.o
    HOST_SRC := core/egfx_host_stub.c
    HOST_CFLAGS :=
    GP_OBJ := $(OBJ_DIR)/core_gamepad_stub.o
    GP_SRC := core/egfx_gamepad_stub.c
    GP_CFLAGS :=
    TEXT_OBJ := $(OBJ_DIR)/prov_text_stub.o
    TEXT_SRC := providers/egfx_text_stub.c
    TEXT_CFLAGS := $(CFLAGS)
    EXTRA_PROV_OBJS := $(OBJ_DIR)/prov_gpu_stub.o
    LDFLAGS := -shared -lpthread -lm $(PORTABLE_LDFLAGS)
endif

CORE_INC := -Icore -Iinclude
ifneq ($(strip $(EMACS_INCLUDE)),)
    CORE_INC += -I$(EMACS_INCLUDE)
    ifeq ($(PORTABLE),0)
        HAS_CANVAS := $(shell grep -q "canvas_data" "$(EMACS_INCLUDE)/emacs-module.h" 2>/dev/null && echo 1 || echo 0)
        ifeq ($(HAS_CANVAS),1)
            CORE_INC += -DEGFX_EMACS_HAS_CANVAS=1
        endif
    endif
endif

# L1 providers MUST NOT see core/ or emacs-module.h.
PROV_INC := -Iinclude -Iproviders

CORE_OBJS := $(patsubst core/%.c,$(OBJ_DIR)/core_%.o,$(CORE_C_SRCS)) $(HOST_OBJ) $(GP_OBJ)
PROV_OBJS := $(patsubst providers/%.c,$(OBJ_DIR)/prov_%.o,$(PROV_C_SRCS)) $(TEXT_OBJ) $(EXTRA_PROV_OBJS)
ALL_OBJS  := $(CORE_OBJS) $(PROV_OBJS)

MODULE ?= egfx-core.$(MODULE_EXT)

.PHONY: all clean shaders

all: $(MODULE)

shaders:
	GLSLC="$(GLSLC)" python3 shaders/compile-spv.py

$(OBJ_DIR):
	mkdir -p $(OBJ_DIR)

$(OBJ_DIR)/core_%.o: core/%.c core/egfx_internal.h core/egfx_host_fsm.h include/egfx_abi.h | $(OBJ_DIR)
	$(CC) $(CFLAGS) $(CORE_INC) -c $< -o $@

$(HOST_OBJ): $(HOST_SRC) core/egfx_internal.h core/egfx_host_fsm.h core/egfx_gamepad.h include/egfx_abi.h include/egfx_vk_mini.h | $(OBJ_DIR)
	$(CC) $(CFLAGS) $(CORE_INC) $(HOST_CFLAGS) -c $< -o $@

$(GP_OBJ): $(GP_SRC) core/egfx_internal.h core/egfx_gamepad.h include/egfx_abi.h | $(OBJ_DIR)
	$(CC) $(CFLAGS) $(CORE_INC) $(GP_CFLAGS) -c $< -o $@

$(OBJ_DIR)/prov_%.o: providers/%.c providers/egfx_providers_internal.h include/egfx_abi.h | $(OBJ_DIR)
	$(CC) $(CFLAGS) $(PROV_INC) -c $< -o $@

$(OBJ_DIR)/prov_vulkan_linux.o: providers/egfx_vulkan_linux.c providers/egfx_providers_internal.h providers/egfx_vk_spv.h include/egfx_abi.h include/egfx_vk_mini.h | $(OBJ_DIR)
	$(CC) $(CFLAGS) $(PROV_INC) -c $< -o $@

$(OBJ_DIR)/prov_d3d11_win32.o: providers/egfx_d3d11_win32.c providers/egfx_providers_internal.h providers/egfx_shaders_hlsl.h include/egfx_abi.h | $(OBJ_DIR)
	$(CC) $(CFLAGS) $(PROV_INC) -c $< -o $@

$(OBJ_DIR)/prov_gpu_stub.o: providers/egfx_gpu_stub.c providers/egfx_providers_internal.h include/egfx_abi.h | $(OBJ_DIR)
	$(CC) $(CFLAGS) $(PROV_INC) -c $< -o $@

$(TEXT_OBJ): $(TEXT_SRC) providers/egfx_providers_internal.h include/egfx_abi.h | $(OBJ_DIR)
	$(TEXT_CC) $(TEXT_CFLAGS) $(PROV_INC) -c $< -o $@

$(OBJ_DIR)/prov_metal_macos.o: providers/egfx_metal_macos.m providers/egfx_providers_internal.h providers/egfx_shaders_msl.h include/egfx_abi.h | $(OBJ_DIR)
	$(CC) $(TEXT_CFLAGS) $(PROV_INC) -c $< -o $@

$(MODULE): $(ALL_OBJS)
	$(CC) $(ALL_OBJS) $(LDFLAGS) -o $@
	@echo "Built $@"

clean:
	rm -rf $(OBJ_DIR) egfx-core.dylib egfx-core.so egfx-core.dll *.o
