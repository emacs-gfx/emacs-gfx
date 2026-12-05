/* egfx_gamepad_stub.c --- Stub gamepad backend  -*- c-file-style: "linux" -*-

   Copyright (C) 2026  ETAF contributors
   SPDX-License-Identifier: GPL-3.0-or-later */

#include "egfx_gamepad.h"

bool egfx_gamepad_os_supported (void) { return false; }
void egfx_gamepad_os_start (void) {}
void egfx_gamepad_os_stop (void) {}
void egfx_gamepad_os_poll (egfx_gamepad_pad_t out[EGFX_MAX_GAMEPADS]) { (void) out; }
