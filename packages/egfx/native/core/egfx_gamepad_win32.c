/* egfx_gamepad_win32.c --- Native Windows XInput gamepad backend  -*- c-file-style: "linux" -*-

   Dynamically resolves `XInputGetState' from `xinput1_4.dll' (fallback
   `xinput1_3.dll' / `xinput9_1_0.dll') with zero link-time XInput library
   dependency.

   Copyright (C) 2026  ETAF contributors
   SPDX-License-Identifier: GPL-3.0-or-later */

#include "egfx_gamepad.h"

#include <stdio.h>
#include <string.h>

typedef struct {
	WORD  wButtons;
	BYTE  bLeftTrigger;
	BYTE  bRightTrigger;
	SHORT sThumbLX;
	SHORT sThumbLY;
	SHORT sThumbRX;
	SHORT sThumbRY;
} egfx_xi_gamepad_t;

typedef struct {
	DWORD             dwPacketNumber;
	egfx_xi_gamepad_t Gamepad;
} egfx_xi_state_t;

typedef DWORD (WINAPI *pfn_XInputGetState)(DWORD, egfx_xi_state_t *);

static INIT_ONCE g_xi_once = INIT_ONCE_STATIC_INIT;
static HMODULE g_xi_dll = NULL;
static pfn_XInputGetState g_xi_get_state = NULL;
static HANDLE g_xi_thread = NULL;
static atomic_int g_xi_stop = 0;

static BOOL CALLBACK
egfx_xi_load_cb (PINIT_ONCE once, PVOID p, PVOID *ctx)
{
	(void) once; (void) p; (void) ctx;
	static const char *const dlls[] = {
		"xinput1_4.dll", "xinput1_3.dll", "xinput9_1_0.dll"
	};
	for (size_t i = 0; i < sizeof(dlls) / sizeof(dlls[0]); i++) {
		g_xi_dll = LoadLibraryA(dlls[i]);
		if (g_xi_dll) {
			g_xi_get_state = (pfn_XInputGetState) (void *)
				GetProcAddress(g_xi_dll, "XInputGetState");
			if (g_xi_get_state)
				break;
			FreeLibrary(g_xi_dll);
			g_xi_dll = NULL;
		}
	}
	return TRUE;
}

static bool
egfx_xi_ensure (void)
{
	InitOnceExecuteOnce(&g_xi_once, egfx_xi_load_cb, NULL, NULL);
	return g_xi_get_state != NULL;
}

bool
egfx_gamepad_os_supported (void)
{
	return egfx_xi_ensure();
}

static DWORD WINAPI
egfx_xi_thread_main (LPVOID raw)
{
	(void) raw;
	while (!atomic_load_explicit(&g_xi_stop, memory_order_acquire)) {
		egfx_gamepad_tick();
		Sleep(8);
	}
	return 0;
}

void
egfx_gamepad_os_start (void)
{
	if (!egfx_xi_ensure() || g_xi_thread)
		return;
	atomic_store_explicit(&g_xi_stop, 0, memory_order_release);
	g_xi_thread = CreateThread(NULL, 0, egfx_xi_thread_main, NULL, 0, NULL);
}

void
egfx_gamepad_os_stop (void)
{
	if (!g_xi_thread)
		return;
	atomic_store_explicit(&g_xi_stop, 1, memory_order_release);
	WaitForSingleObject(g_xi_thread, 500);
	CloseHandle(g_xi_thread);
	g_xi_thread = NULL;
}

static float
xi_norm_stick (SHORT v)
{
	return (v < 0) ? ((float) v / 32768.0f) : ((float) v / 32767.0f);
}

void
egfx_gamepad_os_poll (egfx_gamepad_pad_t out[EGFX_MAX_GAMEPADS])
{
	if (!egfx_xi_ensure())
		return;
	for (DWORD i = 0; i < EGFX_MAX_GAMEPADS; i++) {
		egfx_xi_state_t st;
		memset(&st, 0, sizeof st);
		if (g_xi_get_state(i, &st) != ERROR_SUCCESS)
			continue;
		egfx_gamepad_pad_t *p = &out[i];
		p->connected = true;
		snprintf(p->name, sizeof p->name, "XInput Controller %u", (unsigned) (i + 1));

		WORD w = st.Gamepad.wButtons;
		uint32_t mask = 0u;
		if (w & 0x1000) mask |= (1u << EGFX_GP_BTN_SOUTH);      /* A */
		if (w & 0x2000) mask |= (1u << EGFX_GP_BTN_EAST);       /* B */
		if (w & 0x4000) mask |= (1u << EGFX_GP_BTN_WEST);       /* X */
		if (w & 0x8000) mask |= (1u << EGFX_GP_BTN_NORTH);      /* Y */
		if (w & 0x0100) mask |= (1u << EGFX_GP_BTN_L1);         /* LB */
		if (w & 0x0200) mask |= (1u << EGFX_GP_BTN_R1);         /* RB */
		if (st.Gamepad.bLeftTrigger > 90)  mask |= (1u << EGFX_GP_BTN_L2);
		if (st.Gamepad.bRightTrigger > 90) mask |= (1u << EGFX_GP_BTN_R2);
		if (w & 0x0020) mask |= (1u << EGFX_GP_BTN_SELECT);     /* Back */
		if (w & 0x0010) mask |= (1u << EGFX_GP_BTN_START);      /* Start */
		if (w & 0x0040) mask |= (1u << EGFX_GP_BTN_L3);         /* LS */
		if (w & 0x0080) mask |= (1u << EGFX_GP_BTN_R3);         /* RS */
		if (w & 0x0001) mask |= (1u << EGFX_GP_BTN_DPAD_UP);
		if (w & 0x0002) mask |= (1u << EGFX_GP_BTN_DPAD_DOWN);
		if (w & 0x0004) mask |= (1u << EGFX_GP_BTN_DPAD_LEFT);
		if (w & 0x0008) mask |= (1u << EGFX_GP_BTN_DPAD_RIGHT);
		p->buttons = mask;

		p->axes[EGFX_GP_AXIS_LEFT_X]  =  xi_norm_stick(st.Gamepad.sThumbLX);
		p->axes[EGFX_GP_AXIS_LEFT_Y]  = -xi_norm_stick(st.Gamepad.sThumbLY);
		p->axes[EGFX_GP_AXIS_RIGHT_X] =  xi_norm_stick(st.Gamepad.sThumbRX);
		p->axes[EGFX_GP_AXIS_RIGHT_Y] = -xi_norm_stick(st.Gamepad.sThumbRY);
		p->axes[EGFX_GP_AXIS_L2]      =  (float) st.Gamepad.bLeftTrigger / 255.0f;
		p->axes[EGFX_GP_AXIS_R2]      =  (float) st.Gamepad.bRightTrigger / 255.0f;
	}
}
