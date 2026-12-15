/* egfx_gamepad.h --- L0 cross-platform native gamepad subsystem  -*- c-file-style: "linux" -*-

   Copyright (C) 2026  ETAF contributors
   SPDX-License-Identifier: GPL-3.0-or-later */

#ifndef EGFX_GAMEPAD_H
#define EGFX_GAMEPAD_H

#include "egfx_internal.h"

#define EGFX_MAX_GAMEPADS 4

typedef struct {
	bool connected;
	char name[64];
	uint32_t buttons; /* bit i = EGFX_GP_BTN_* */
	float axes[EGFX_GP_AXIS_COUNT];
} egfx_gamepad_pad_t;

/* Common lifecycle and surface routing (egfx_gamepad_common.c) */
void egfx_gamepad_init (void);
void egfx_gamepad_register_surface (egfx_surface_t *surf);
void egfx_gamepad_unregister_surface (egfx_surface_t *surf);
void egfx_gamepad_update_surface (egfx_surface_t *surf, bool became_visible);
void egfx_gamepad_mark_focused (egfx_surface_t *surf);
void egfx_gamepad_tick (void);
int  egfx_gamepad_snapshot (egfx_gamepad_pad_t out[EGFX_MAX_GAMEPADS]);

/* Platform OS backend hooks (egfx_gamepad_{macos.m,win32.c,linux.c,stub.c}) */
bool egfx_gamepad_os_supported (void);
void egfx_gamepad_os_start (void);
void egfx_gamepad_os_stop (void);
void egfx_gamepad_os_poll (egfx_gamepad_pad_t out[EGFX_MAX_GAMEPADS]);

#endif /* EGFX_GAMEPAD_H */
