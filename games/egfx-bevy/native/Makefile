# Native Rust + C emacs-module build for games/egfx-bevy

EMACS ?= emacs
CARGO ?= cargo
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
  LDFLAGS   := -shared -Wl,-install_name,egfx-bevy-native.dylib -Wl,-dead_strip \
               -framework Metal -framework QuartzCore -framework CoreGraphics \
               -framework Foundation -framework AppKit -framework IOKit \
               -lobjc -lpthread -lm
  ifneq ($(strip $(ARCH)),)
    LDFLAGS += -arch $(ARCH)
  endif
else ifeq ($(PLATFORM),windows)
  CC := gcc
  SHLIB_EXT := dll
  EMACS_INC ?= $(if $(EMACS_ROOT),$(EMACS_ROOT)/include,$(shell $(EMACS) -Q --batch --eval '(let ((f (locate-file "emacs-module.h" (list (expand-file-name "../include" invocation-directory) (expand-file-name "../../../include" invocation-directory) (expand-file-name "../include" data-directory) (expand-file-name "../../../../include" data-directory))))) (when f (princ (directory-file-name (file-name-directory f)))))' 2>/dev/null))
  LDFLAGS   := -shared -ld3d12 -ldxgi -ld3dcompiler -luser32 -lgdi32 -lole32 -lws2_32 -luserenv -lbcrypt -lntdll -ladvapi32 -lopengl32 -lpropsys -lruntimeobject -lsynchronization -lm
else
  SHLIB_EXT := so
  EMACS_INC ?= $(shell \
    for d in /usr/include /usr/local/include; do \
      if [ -f "$$d/emacs-module.h" ]; then echo "$$d"; break; fi; \
    done)
  LDFLAGS   := -shared -lpthread -ldl -lm
endif

CARGO_TARGET_DIR ?= target
export CARGO_TARGET_DIR
CARGO_FLAGS := --release
RUST_TRIPLE ?=
ifeq ($(PLATFORM),macos)
  ifneq ($(strip $(ARCH)),)
    ifeq ($(ARCH),x86_64)
      RUST_TRIPLE := x86_64-apple-darwin
    else ifeq ($(ARCH),arm64)
      RUST_TRIPLE := aarch64-apple-darwin
    endif
  endif
else ifeq ($(PLATFORM),windows)
  ifeq ($(strip $(RUST_TRIPLE)),)
    RUST_TRIPLE := x86_64-pc-windows-gnu
  endif
endif

EGFX_INC ?= ../../../packages/egfx/native/include
TARGET   := egfx-bevy-native.$(SHLIB_EXT)
ifneq ($(strip $(RUST_TRIPLE)),)
  CARGO_FLAGS += --target $(RUST_TRIPLE)
  RUST_LIB := $(CARGO_TARGET_DIR)/$(RUST_TRIPLE)/release/libegfx_bevy_core.a
else
  RUST_LIB := $(CARGO_TARGET_DIR)/release/libegfx_bevy_core.a
endif
BUILD_DIR := build

CFLAGS := -std=c11 -Wall -Wextra -O2 -I$(EGFX_INC) -I$(EMACS_INC)
ifneq ($(PLATFORM),windows)
  CFLAGS += -fPIC
endif
ifeq ($(PLATFORM),macos)
  ifneq ($(strip $(ARCH)),)
    CFLAGS += -arch $(ARCH)
  endif
endif

.PHONY: all clean

all: $(TARGET)

$(BUILD_DIR):
	mkdir -p $(BUILD_DIR)

$(BUILD_DIR)/emacs_entry.o: csrc/emacs_entry.c $(EGFX_INC)/egfx_abi.h | $(BUILD_DIR)
	$(CC) $(CFLAGS) -c $< -o $@

$(RUST_LIB): Cargo.toml src/lib.rs ../../../packages/egfx-wgpu/native/src/lib.rs
	$(CARGO) build $(CARGO_FLAGS)

$(TARGET): $(BUILD_DIR)/emacs_entry.o $(RUST_LIB)
	$(CC) $(BUILD_DIR)/emacs_entry.o $(RUST_LIB) $(LDFLAGS) -o $@
	@echo "Built $(TARGET)"

clean:
	rm -rf $(BUILD_DIR) target egfx-bevy-native.dylib egfx-bevy-native.so egfx-bevy-native.dll
