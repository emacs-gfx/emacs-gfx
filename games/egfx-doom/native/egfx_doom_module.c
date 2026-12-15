/* egfx_doom_module.c --- Native 3D Doom FPS provider for egfx ABI v3  -*- c-file-style: "linux" -*-

   Wraps open-source `doomgeneric` behind `egfx_abi.h` v3 with:
     - Zero-copy RGBA8 presentation via `egfx` Metal / D3D11 / Vulkan blitter
     - Pointer Lock relative `(dx, dy)` mouse turning + mouse-click firing
     - Canonical USB HID (`EGFX_KEY_*`) modern WASD + classic Arrow controls
     - Native Gamepad (`EGFX_GP_BTN_*` + dual analog sticks)
     - Real DOOM DMX digital SFX via shared `packages/egfx-audio`
     - `setjmp`/`longjmp` safety barrier so `I_Error`/`I_Quit` never kills Emacs
     - Instant re-attachable pause/resume singleton engine

   Copyright (C) 2026  ETAF contributors
   SPDX-License-Identifier: GPL-3.0-or-later */

#ifndef _WIN32
#  ifndef _POSIX_C_SOURCE
#    define _POSIX_C_SOURCE 200809L
#  endif
#endif

#include <emacs-module.h>

#include "egfx_abi.h"
#include "doomgeneric/doomgeneric.h"
#include "doomgeneric/doomdef.h"
#include "doomgeneric/doomkeys.h"
#include "doomgeneric/d_event.h"

#include <ctype.h>
#include <math.h>
#include <setjmp.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef _WIN32
#  ifndef WIN32_LEAN_AND_MEAN
#    define WIN32_LEAN_AND_MEAN
#  endif
#  include <windows.h>
typedef CRITICAL_SECTION doom_mutex_t;
typedef HANDLE doom_thread_t;
static inline void doom_mutex_init (doom_mutex_t *m)    { InitializeCriticalSection(m); }
static inline void doom_mutex_lock (doom_mutex_t *m)    { EnterCriticalSection(m); }
static inline void doom_mutex_unlock (doom_mutex_t *m)  { LeaveCriticalSection(m); }
static void doom_sleep_ms (uint32_t ms) { Sleep((DWORD) (ms > 0 ? ms : 1)); }
#else
#  include <pthread.h>
#  include <time.h>
#  include <unistd.h>
typedef pthread_mutex_t doom_mutex_t;
typedef pthread_t doom_thread_t;
static inline void doom_mutex_init (doom_mutex_t *m)    { pthread_mutex_init(m, NULL); }
static inline void doom_mutex_lock (doom_mutex_t *m)    { pthread_mutex_lock(m); }
static inline void doom_mutex_unlock (doom_mutex_t *m)  { pthread_mutex_unlock(m); }
static void doom_sleep_ms (uint32_t ms)
{
	if (ms == 0) ms = 1;
	struct timespec ts;
	ts.tv_sec = ms / 1000u;
	ts.tv_nsec = (long) (ms % 1000u) * 1000000L;
	nanosleep(&ts, NULL);
}
#endif

int plugin_is_GPL_compatible;

#define EGFX_DOOM_NATIVE_VERSION 1
#define DOOM_KEYQ_CAP 256
#define DOOM_MAX_PWADS 8

/* Implemented in egfx_doom_sound.c */
extern void egfx_doom_audio_set_mute(bool muted);
extern void egfx_doom_audio_set_volume(float vol);
extern void egfx_doom_audio_clear(void);
extern void egfx_doom_audio_mix_tic(void);

/* Doom engine menu/state globals (read exclusively on Doom thread). */
extern boolean menuactive;
extern int messageToPrint;
extern boolean messageNeedsInput;
extern gamestate_t gamestate;

typedef struct {
	int pressed;
	unsigned char key;
} doom_key_ev_t;

/* Singleton Doom engine state (doomgeneric uses process-global C state). */
typedef struct {
	bool inited;
	doom_mutex_t mu;
	doom_mutex_t input_mu;
	doom_thread_t thread;
	bool thread_started;

	egfx_surface_t *surf;
	const egfx_host_api_t *host;

	atomic_int stop_thread;
	atomic_int visible;
	atomic_int paused;
	atomic_int engine_booted;
	atomic_int engine_failed;
	atomic_int want_boot;
	atomic_int fps_milli;
	atomic_uint_fast64_t frame_gen;
	atomic_uint_fast64_t presented_gen;

	char wad_path[1024];
	char save_dir[1024];
	char pwad_paths[DOOM_MAX_PWADS][1024];
	int  pwad_count;
	char title[256];
	char fatal_msg[512];

	bool muted_pref;
	float volume_pref;
	double mouse_sens;

	/* Input queue (protected by input_mu) */
	doom_key_ev_t keyq[DOOM_KEYQ_CAP];
	int keyq_head;
	int keyq_tail;
	int mouse_dx_acc;
	int mouse_dy_acc;
	int mouse_btn_mask;
	bool mouse_dirty;

	/* Gamepad analog/button state (protected by input_mu) */
	int gp_turn;
	int gp_fwd;
	int gp_strafe;
	int gp_btns;
	int gp_weapon_slot;
	bool gp_dirty;
	unsigned char gp_btn_active_key[EGFX_GP_BTN_COUNT];
	int gp_menu_dir_x;
	int gp_menu_dir_y;
	double gp_menu_rep_x;
	double gp_menu_rep_y;
	atomic_int menu_state;          /* bit1: menu/title, bit2: Y/N prompt, bit4: menuactive */
	atomic_int gp_nintendo;         /* 1 = Nintendo (East/A confirm, South/B back) */
	atomic_int gp_confirm_explicit; /* 1 = locked by set-confirm-style RPC */

	/* Timing & pixel conversion buffer (Doom thread only) */
	double start_sec;
	uint8_t rgba_buf[DOOMGENERIC_RESX * DOOMGENERIC_RESY * 4u];
	bool has_frame;
	jmp_buf fatal_jmp;
	bool jmp_armed;
	/* Dynamic HID (0..255) -> Doom key table (protected by input_mu) */
	unsigned char hid_map[256];
	bool hid_map_inited;
} doom_singleton_t;

static doom_singleton_t g_doom;

typedef struct {
	bool active_owner;
} doom_surface_handle_t;

static void
doom_ensure_mutexes (void)
{
	if (!g_doom.inited) {
		memset(&g_doom, 0, sizeof g_doom);
		doom_mutex_init(&g_doom.mu);
		doom_mutex_init(&g_doom.input_mu);
		atomic_init(&g_doom.stop_thread, 0);
		atomic_init(&g_doom.visible, 1);
		atomic_init(&g_doom.paused, 0);
		atomic_init(&g_doom.engine_booted, 0);
		atomic_init(&g_doom.engine_failed, 0);
		atomic_init(&g_doom.want_boot, 0);
		atomic_init(&g_doom.fps_milli, 0);
		atomic_init(&g_doom.frame_gen, 0u);
		atomic_init(&g_doom.presented_gen, 0u);
		g_doom.volume_pref = 0.8f;
		g_doom.mouse_sens = 3.5;
		snprintf(g_doom.title, sizeof g_doom.title, "DOOM");
		g_doom.inited = true;
	}
}

static void
doom_add_pwad_locked (const char *start, size_t len)
{
	while (len > 0u && (*start == ' ' || *start == '\t' || *start == '\r' || *start == '\n')) {
		start++;
		len--;
	}
	while (len > 0u && (start[len - 1u] == ' ' || start[len - 1u] == '\t'
	                    || start[len - 1u] == '\r' || start[len - 1u] == '\n'))
		len--;
	if (len == 0u || g_doom.pwad_count >= DOOM_MAX_PWADS)
		return;
	size_t cap = sizeof g_doom.pwad_paths[0];
	if (len >= cap)
		len = cap - 1u;
	memcpy(g_doom.pwad_paths[g_doom.pwad_count], start, len);
	g_doom.pwad_paths[g_doom.pwad_count][len] = '\0';
	g_doom.pwad_count++;
}

static bool
doom_seg_has_kv_key (const char *s, size_t len)
{
	for (size_t i = 0; i < len; i++) {
		if (s[i] == '/' || s[i] == '\\')
			return false;
		if (s[i] == '=')
			return i > 0u;
	}
	return false;
}

static void
doom_parse_pwad_spec_locked (const char *spec, bool allow_bare)
{
	g_doom.pwad_count = 0;
	if (!spec || !spec[0])
		return;
	bool in_pwads = allow_bare;
	const char *p = spec;
	while (*p) {
		const char *seg = p;
		while (*p && *p != ';' && *p != '\n')
			p++;
		size_t len = (size_t) (p - seg);
		if (*p)
			p++;
		while (len > 0u && (*seg == ' ' || *seg == '\t' || *seg == '\r')) {
			seg++;
			len--;
		}
		if (len == 0u)
			continue;
		if (len > 6u && strncmp(seg, "pwads=", 6) == 0) {
			in_pwads = true;
			doom_add_pwad_locked(seg + 6, len - 6u);
		} else if (len > 5u && strncmp(seg, "pwad=", 5) == 0) {
			in_pwads = false;
			doom_add_pwad_locked(seg + 5, len - 5u);
		} else if (doom_seg_has_kv_key(seg, len)) {
			in_pwads = false;
		} else if (in_pwads) {
			doom_add_pwad_locked(seg, len);
		}
	}
}

/* -------------------------------------------------------------------------
   Input Queue & HID Mapping
   ------------------------------------------------------------------------- */

static bool
doom_str_contains_ci (const char *hay, const char *needle)
{
	if (!hay || !needle || !needle[0])
		return false;
	for (const char *p = hay; *p; p++) {
		const char *a = p, *b = needle;
		while (*a && *b && tolower((unsigned char) *a) == tolower((unsigned char) *b)) {
			a++;
			b++;
		}
		if (!*b)
			return true;
	}
	return false;
}

static bool
doom_name_is_nintendo (const char *name)
{
	return doom_str_contains_ci(name, "joy-con")
		|| doom_str_contains_ci(name, "pro controller")
		|| doom_str_contains_ci(name, "nintendo")
		|| doom_str_contains_ci(name, "switch")
		|| doom_str_contains_ci(name, "snes")
		|| doom_str_contains_ci(name, "famicom");
}

static double
doom_now_sec (void)
{
	const egfx_host_api_t *host = g_doom.host;
	return (host && host->now_sec) ? host->now_sec() : 0.0;
}

static void
doom_push_key (int pressed, unsigned char key)
{
	if (key == 0)
		return;
	doom_mutex_lock(&g_doom.input_mu);
	int next = (g_doom.keyq_tail + 1) % DOOM_KEYQ_CAP;
	if (next != g_doom.keyq_head) {
		g_doom.keyq[g_doom.keyq_tail].pressed = pressed;
		g_doom.keyq[g_doom.keyq_tail].key = key;
		g_doom.keyq_tail = next;
	}
	doom_mutex_unlock(&g_doom.input_mu);
}

static void
doom_init_default_keymap_locked (void)
{
	memset(g_doom.hid_map, 0, sizeof g_doom.hid_map);
	/* Arrow-key-first movement defaults (no WASD forced) */
	g_doom.hid_map[EGFX_KEY_UP]        = KEY_UPARROW;
	g_doom.hid_map[EGFX_KEY_DOWN]      = KEY_DOWNARROW;
	g_doom.hid_map[EGFX_KEY_LEFT]      = KEY_LEFTARROW;
	g_doom.hid_map[EGFX_KEY_RIGHT]     = KEY_RIGHTARROW;
	g_doom.hid_map[EGFX_KEY_COMMA]     = KEY_STRAFE_L;
	g_doom.hid_map[EGFX_KEY_PERIOD]    = KEY_STRAFE_R;
	/* Core actions */
	g_doom.hid_map[EGFX_KEY_SPACE]     = KEY_USE;
	g_doom.hid_map[EGFX_KEY_LCTRL]     = KEY_FIRE;
	g_doom.hid_map[EGFX_KEY_RCTRL]     = KEY_FIRE;
	g_doom.hid_map[EGFX_KEY_LSHIFT]    = KEY_RSHIFT;
	g_doom.hid_map[EGFX_KEY_RSHIFT]    = KEY_RSHIFT;
	g_doom.hid_map[EGFX_KEY_LALT]      = KEY_LALT;
	g_doom.hid_map[EGFX_KEY_RALT]      = KEY_LALT;
	g_doom.hid_map[EGFX_KEY_ENTER]     = KEY_ENTER;
	g_doom.hid_map[EGFX_KEY_TAB]       = KEY_TAB;
	g_doom.hid_map[EGFX_KEY_BACKSPACE] = KEY_BACKSPACE;
	g_doom.hid_map[EGFX_KEY_GRAVE]     = KEY_ESCAPE;
	g_doom.hid_map[EGFX_KEY_MINUS]     = KEY_MINUS;
	g_doom.hid_map[EGFX_KEY_EQUAL]     = KEY_EQUALS;
	/* Weapons 1..0, Y/N confirmations, F1..F11 */
	g_doom.hid_map[EGFX_KEY_1]  = '1';
	g_doom.hid_map[EGFX_KEY_2]  = '2';
	g_doom.hid_map[EGFX_KEY_3]  = '3';
	g_doom.hid_map[EGFX_KEY_4]  = '4';
	g_doom.hid_map[EGFX_KEY_5]  = '5';
	g_doom.hid_map[EGFX_KEY_6]  = '6';
	g_doom.hid_map[EGFX_KEY_7]  = '7';
	g_doom.hid_map[EGFX_KEY_8]  = '8';
	g_doom.hid_map[EGFX_KEY_9]  = '9';
	g_doom.hid_map[EGFX_KEY_0]  = '0';
	g_doom.hid_map[EGFX_KEY_Y]  = 'y';
	g_doom.hid_map[EGFX_KEY_N]  = 'n';
	g_doom.hid_map[EGFX_KEY_P]  = KEY_PAUSE;
	g_doom.hid_map[EGFX_KEY_F1] = KEY_F1;
	g_doom.hid_map[EGFX_KEY_F2] = KEY_F2;
	g_doom.hid_map[EGFX_KEY_F3] = KEY_F3;
	g_doom.hid_map[EGFX_KEY_F4] = KEY_F4;
	g_doom.hid_map[EGFX_KEY_F5] = KEY_F5;
	g_doom.hid_map[EGFX_KEY_F6] = KEY_F6;
	g_doom.hid_map[EGFX_KEY_F7] = KEY_F7;
	g_doom.hid_map[EGFX_KEY_F8] = KEY_F8;
	g_doom.hid_map[EGFX_KEY_F9] = KEY_F9;
	g_doom.hid_map[EGFX_KEY_F10] = KEY_F10;
	g_doom.hid_map[EGFX_KEY_F11] = KEY_F11;
	g_doom.hid_map_inited = true;
}

static unsigned char
doom_action_to_key (const char *act)
{
	if (!act) return 0;
	if (strcmp(act, "forward") == 0)      return KEY_UPARROW;
	if (strcmp(act, "backward") == 0)     return KEY_DOWNARROW;
	if (strcmp(act, "turn-left") == 0)    return KEY_LEFTARROW;
	if (strcmp(act, "turn-right") == 0)   return KEY_RIGHTARROW;
	if (strcmp(act, "strafe-left") == 0)  return KEY_STRAFE_L;
	if (strcmp(act, "strafe-right") == 0) return KEY_STRAFE_R;
	if (strcmp(act, "fire") == 0)         return KEY_FIRE;
	if (strcmp(act, "use") == 0)          return KEY_USE;
	if (strcmp(act, "run") == 0)          return KEY_RSHIFT;
	if (strcmp(act, "map") == 0)          return KEY_TAB;
	if (strcmp(act, "menu") == 0)         return KEY_ESCAPE;
	return 0;
}

static void
doom_apply_keymap (const char *spec)
{
	doom_mutex_lock(&g_doom.input_mu);
	doom_init_default_keymap_locked();
	if (spec && spec[0]) {
		for (int i = 0; i < 256; i++) {
			unsigned char k = g_doom.hid_map[i];
			if (k == KEY_UPARROW || k == KEY_DOWNARROW
			    || k == KEY_LEFTARROW || k == KEY_RIGHTARROW
			    || k == KEY_STRAFE_L || k == KEY_STRAFE_R
			    || k == KEY_FIRE || k == KEY_USE
			    || k == KEY_RSHIFT || k == KEY_TAB || k == KEY_ESCAPE)
				g_doom.hid_map[i] = 0;
		}
		const char *p = spec;
		while (*p) {
			while (*p == ' ' || *p == ',' || *p == ';') p++;
			if (!*p) break;
			char *end1 = NULL;
			long hid = strtol(p, &end1, 10);
			if (!end1 || *end1 != ':') {
				while (*p && *p != ',' && *p != ';') p++;
				continue;
			}
			p = end1 + 1;
			char act[32];
			size_t alen = 0;
			while (*p && *p != ',' && *p != ';' && *p != ' ' && alen + 1 < sizeof act)
				act[alen++] = *p++;
			act[alen] = '\0';
			unsigned char dk = doom_action_to_key(act);
			if (hid >= 0 && hid < 256 && dk != 0)
				g_doom.hid_map[hid] = dk;
		}
	}
	doom_mutex_unlock(&g_doom.input_mu);
}

static unsigned char
doom_hid_to_key (uint32_t hid)
{
	if (hid >= 256u)
		return 0;
	doom_mutex_lock(&g_doom.input_mu);
	if (!g_doom.hid_map_inited)
		doom_init_default_keymap_locked();
	unsigned char k = g_doom.hid_map[hid];
	doom_mutex_unlock(&g_doom.input_mu);
	return k;
}

/* -------------------------------------------------------------------------
   doomgeneric Platform Callbacks (called on Doom worker thread)
   ------------------------------------------------------------------------- */

void
DG_Init (void)
{
	/* Nothing extra required; audio initializes via DG_sound_module. */
}

void
DG_DrawFrame (void)
{
	if (!DG_ScreenBuffer)
		return;
	const uint32_t *src = (const uint32_t *) DG_ScreenBuffer;
	uint8_t *dst = g_doom.rgba_buf;
	const size_t n = (size_t) DOOMGENERIC_RESX * (size_t) DOOMGENERIC_RESY;
	for (size_t i = 0; i < n; i++) {
		uint32_t p = src[i];
		dst[i * 4u + 0u] = (uint8_t) ((p >> 16) & 0xFFu);
		dst[i * 4u + 1u] = (uint8_t) ((p >> 8) & 0xFFu);
		dst[i * 4u + 2u] = (uint8_t) (p & 0xFFu);
		dst[i * 4u + 3u] = 255u;
	}
	g_doom.has_frame = true;

	egfx_surface_t *surf = NULL;
	const egfx_host_api_t *host = NULL;
	doom_mutex_lock(&g_doom.mu);
	surf = g_doom.surf;
	host = g_doom.host;
	doom_mutex_unlock(&g_doom.mu);

	if (surf && host && host->upload_pixels) {
		host->upload_pixels(surf, dst, DOOMGENERIC_RESX, DOOMGENERIC_RESY,
		                    DOOMGENERIC_RESX * 4, EGFX_PIXEL_RGBA8);
		atomic_fetch_add_explicit(&g_doom.frame_gen, 1, memory_order_release);
	}
}

void
DG_SleepMs (uint32_t ms)
{
	while (ms > 0u && !atomic_load_explicit(&g_doom.stop_thread, memory_order_acquire)) {
		uint32_t step = ms > 10u ? 10u : ms;
		doom_sleep_ms(step);
		ms -= step;
	}
}

uint32_t
DG_GetTicksMs (void)
{
	const egfx_host_api_t *host = g_doom.host;
	if (host && host->now_sec) {
		double dt = host->now_sec() - g_doom.start_sec;
		if (dt < 0.0) dt = 0.0;
		return (uint32_t) (dt * 1000.0);
	}
	return 0u;
}

int
DG_GetKey (int *pressed, unsigned char *key)
{
	int got = 0;
	doom_mutex_lock(&g_doom.input_mu);
	if (g_doom.keyq_head != g_doom.keyq_tail) {
		*pressed = g_doom.keyq[g_doom.keyq_head].pressed;
		*key = g_doom.keyq[g_doom.keyq_head].key;
		g_doom.keyq_head = (g_doom.keyq_head + 1) % DOOM_KEYQ_CAP;
		got = 1;
	}
	doom_mutex_unlock(&g_doom.input_mu);
	return got;
}

void
DG_SetWindowTitle (const char *title)
{
	if (!title || !title[0])
		return;
	doom_mutex_lock(&g_doom.mu);
	snprintf(g_doom.title, sizeof g_doom.title, "%s", title);
	doom_mutex_unlock(&g_doom.mu);
}

void
egfx_doom_poll_extra_events (void)
{
	int dx = 0, dy = 0, btns = 0;
	bool send_mouse = false;
	int g_turn = 0, g_fwd = 0, g_strafe = 0, g_btns = 0;
	bool send_gp = false;
	unsigned char rep_keys[4];
	int rep_pressed[4];
	int nrep = 0;

	int mstate = 0;
	if (menuactive || gamestate == GS_DEMOSCREEN)
		mstate |= 1;
	if (messageToPrint && messageNeedsInput)
		mstate |= 2;
	if (menuactive)
		mstate |= 4;
	atomic_store_explicit(&g_doom.menu_state, mstate, memory_order_release);

	double now = doom_now_sec();
	doom_mutex_lock(&g_doom.input_mu);
	if (mstate & 1) {
		if (g_doom.gp_menu_dir_y != 0 && now >= g_doom.gp_menu_rep_y && nrep + 2 <= 4) {
			unsigned char k = (g_doom.gp_menu_dir_y < 0) ? KEY_UPARROW : KEY_DOWNARROW;
			rep_pressed[nrep] = 0; rep_keys[nrep++] = k;
			rep_pressed[nrep] = 1; rep_keys[nrep++] = k;
			g_doom.gp_menu_rep_y = now + 0.16;
		}
		if (g_doom.gp_menu_dir_x != 0 && now >= g_doom.gp_menu_rep_x && nrep + 2 <= 4) {
			unsigned char k = (g_doom.gp_menu_dir_x < 0) ? KEY_LEFTARROW : KEY_RIGHTARROW;
			rep_pressed[nrep] = 0; rep_keys[nrep++] = k;
			rep_pressed[nrep] = 1; rep_keys[nrep++] = k;
			g_doom.gp_menu_rep_x = now + 0.16;
		}
	} else {
		if (g_doom.gp_menu_dir_y != 0 && nrep < 4) {
			rep_pressed[nrep] = 0;
			rep_keys[nrep++] = (g_doom.gp_menu_dir_y < 0) ? KEY_UPARROW : KEY_DOWNARROW;
			g_doom.gp_menu_dir_y = 0;
		}
		if (g_doom.gp_menu_dir_x != 0 && nrep < 4) {
			rep_pressed[nrep] = 0;
			rep_keys[nrep++] = (g_doom.gp_menu_dir_x < 0) ? KEY_LEFTARROW : KEY_RIGHTARROW;
			g_doom.gp_menu_dir_x = 0;
		}
	}
	if (g_doom.mouse_dirty) {
		dx = g_doom.mouse_dx_acc;
		dy = g_doom.mouse_dy_acc;
		btns = g_doom.mouse_btn_mask;
		g_doom.mouse_dx_acc = 0;
		g_doom.mouse_dy_acc = 0;
		g_doom.mouse_dirty = false;
		send_mouse = true;
	}
	if (g_doom.gp_dirty) {
		g_turn = g_doom.gp_turn;
		g_fwd = g_doom.gp_fwd;
		g_strafe = g_doom.gp_strafe;
		g_btns = g_doom.gp_btns;
		g_doom.gp_dirty = false;
		send_gp = true;
	}
	doom_mutex_unlock(&g_doom.input_mu);

	for (int i = 0; i < nrep; i++)
		doom_push_key(rep_pressed[i], rep_keys[i]);

	if (send_mouse) {
		event_t ev;
		memset(&ev, 0, sizeof ev);
		ev.type = ev_mouse;
		ev.data1 = btns;
		ev.data2 = dx;
		ev.data3 = dy; /* 0 for novert FPS turning */
		D_PostEvent(&ev);
	}
	if (send_gp) {
		event_t ev;
		memset(&ev, 0, sizeof ev);
		ev.type = ev_joystick;
		ev.data1 = g_btns;
		ev.data2 = g_turn;
		ev.data3 = g_fwd;
		ev.data4 = g_strafe;
		D_PostEvent(&ev);
	}
}

void
egfx_doom_on_quit (void)
{
	atomic_store_explicit(&g_doom.paused, 1, memory_order_release);
	egfx_doom_audio_clear();
	if (g_doom.jmp_armed)
		longjmp(g_doom.fatal_jmp, 2);
}

void
egfx_doom_on_fatal (const char *msg)
{
	doom_mutex_lock(&g_doom.mu);
	snprintf(g_doom.fatal_msg, sizeof g_doom.fatal_msg, "%s",
	         (msg && msg[0]) ? msg : "Doom engine fatal error");
	doom_mutex_unlock(&g_doom.mu);
	atomic_store_explicit(&g_doom.engine_failed, 1, memory_order_release);
	atomic_store_explicit(&g_doom.paused, 1, memory_order_release);
	egfx_doom_audio_clear();
	if (g_doom.jmp_armed)
		longjmp(g_doom.fatal_jmp, 1);
}

/* -------------------------------------------------------------------------
   Doom Worker Thread
   ------------------------------------------------------------------------- */

static void
doom_emit_stats (double fps)
{
	egfx_surface_t *surf = NULL;
	const egfx_host_api_t *host = NULL;
	bool muted = false;
	doom_mutex_lock(&g_doom.mu);
	surf = g_doom.surf;
	host = g_doom.host;
	muted = g_doom.muted_pref;
	doom_mutex_unlock(&g_doom.mu);
	if (!surf || !host || !host->emit_event)
		return;
	egfx_kv_t kvs[5];
	memset(kvs, 0, sizeof kvs);
	kvs[0].key = "fps";    kvs[0].value.kind = EGFX_VAL_DOUBLE; kvs[0].value.as.d = fps;
	kvs[1].key = "paused"; kvs[1].value.kind = EGFX_VAL_BOOL;   kvs[1].value.as.b = atomic_load(&g_doom.paused) != 0;
	kvs[2].key = "muted";  kvs[2].value.kind = EGFX_VAL_BOOL;   kvs[2].value.as.b = muted;
	kvs[3].key = "width";  kvs[3].value.kind = EGFX_VAL_INT;    kvs[3].value.as.i = DOOMGENERIC_RESX;
	kvs[4].key = "height"; kvs[4].value.kind = EGFX_VAL_INT;    kvs[4].value.as.i = DOOMGENERIC_RESY;
	host->emit_event(surf, "stats", kvs, 5u);
}

#ifdef _WIN32
static DWORD WINAPI doom_worker_main (LPVOID raw)
#else
static void *doom_worker_main (void *raw)
#endif
{
	(void) raw;
	double fps_win_start = g_doom.host ? g_doom.host->now_sec() : 0.0;
	int fps_frames = 0;

	while (!atomic_load_explicit(&g_doom.stop_thread, memory_order_acquire)) {
		if (!atomic_load_explicit(&g_doom.engine_booted, memory_order_acquire)) {
			if (!atomic_load_explicit(&g_doom.want_boot, memory_order_acquire)) {
				doom_sleep_ms(10);
				continue;
			}
			char wad_copy[1024];
			char cfg_path[1100];
			char save_copy[1024];
			char pwad_copy[DOOM_MAX_PWADS][1024];
			int pwad_count = 0;
			doom_mutex_lock(&g_doom.mu);
			snprintf(wad_copy, sizeof wad_copy, "%s", g_doom.wad_path);
			snprintf(save_copy, sizeof save_copy, "%s", g_doom.save_dir);
			pwad_count = g_doom.pwad_count;
			if (pwad_count > DOOM_MAX_PWADS)
				pwad_count = DOOM_MAX_PWADS;
			for (int i = 0; i < pwad_count; i++)
				snprintf(pwad_copy[i], sizeof pwad_copy[i], "%s", g_doom.pwad_paths[i]);
			g_doom.start_sec = g_doom.host ? g_doom.host->now_sec() : 0.0;
			doom_mutex_unlock(&g_doom.mu);

			snprintf(cfg_path, sizeof cfg_path, "%s/doom.cfg",
			         save_copy[0] ? save_copy : ".");

			char *argv_buf[16 + DOOM_MAX_PWADS];
			volatile int argc_buf = 0;
			argv_buf[argc_buf++] = "egfx-doom";
			argv_buf[argc_buf++] = "-iwad";
			argv_buf[argc_buf++] = wad_copy;
			argv_buf[argc_buf++] = "-nogui";
			if (save_copy[0]) {
				argv_buf[argc_buf++] = "-config";
				argv_buf[argc_buf++] = cfg_path;
				argv_buf[argc_buf++] = "-savedir";
				argv_buf[argc_buf++] = save_copy;
			}
			if (pwad_count > 0) {
				argv_buf[argc_buf++] = "-file";
				for (int i = 0; i < pwad_count; i++)
					argv_buf[argc_buf++] = pwad_copy[i];
			}
			argv_buf[argc_buf] = NULL;

			g_doom.jmp_armed = true;
			int jrc = setjmp(g_doom.fatal_jmp);
			if (jrc == 0) {
				doomgeneric_Create(argc_buf, argv_buf);
				atomic_store_explicit(&g_doom.engine_booted, 1, memory_order_release);
				atomic_store_explicit(&g_doom.want_boot, 0, memory_order_release);
				fps_win_start = g_doom.host ? g_doom.host->now_sec() : 0.0;
				fps_frames = 0;
			} else {
				g_doom.jmp_armed = false;
				atomic_store_explicit(&g_doom.want_boot, 0, memory_order_release);
				continue;
			}
		}

		bool active = atomic_load_explicit(&g_doom.visible, memory_order_acquire) != 0
			&& atomic_load_explicit(&g_doom.paused, memory_order_acquire) == 0
			&& atomic_load_explicit(&g_doom.engine_failed, memory_order_acquire) == 0;

		egfx_surface_t *cur_surf = NULL;
		doom_mutex_lock(&g_doom.mu);
		cur_surf = g_doom.surf;
		doom_mutex_unlock(&g_doom.mu);

		if (!active || !cur_surf) {
			if (fps_frames > 0) {
				fps_frames = 0;
				atomic_store_explicit(&g_doom.fps_milli, 0, memory_order_relaxed);
			}
			doom_sleep_ms(10);
			fps_win_start = g_doom.host ? g_doom.host->now_sec() : 0.0;
			continue;
		}

		double t0 = g_doom.host ? g_doom.host->now_sec() : 0.0;
		g_doom.jmp_armed = true;
		int jrc = setjmp(g_doom.fatal_jmp);
		if (jrc == 0) {
			doomgeneric_Tick();
			egfx_doom_audio_mix_tic();
		} else {
			g_doom.jmp_armed = false;
			if (jrc == 2) {
				egfx_surface_t *qsurf = NULL;
				const egfx_host_api_t *qhost = NULL;
				doom_mutex_lock(&g_doom.mu);
				qsurf = g_doom.surf;
				qhost = g_doom.host;
				doom_mutex_unlock(&g_doom.mu);
				if (qsurf && qhost && qhost->emit_event)
					qhost->emit_event(qsurf, "doom-quit", NULL, 0u);
			}
			continue;
		}
		g_doom.jmp_armed = false;

		fps_frames++;
		double t1 = g_doom.host ? g_doom.host->now_sec() : t0;
		if (t1 - fps_win_start >= 0.5) {
			double measured = (double) fps_frames / (t1 - fps_win_start);
			atomic_store_explicit(&g_doom.fps_milli, (int) (measured * 1000.0 + 0.5),
			                      memory_order_relaxed);
			doom_emit_stats(measured);
			fps_win_start = t1;
			fps_frames = 0;
		}

		/* Pace to ~35 Hz Doom tic cadence (28.57 ms per tic) */
		double elapsed_ms = (t1 - t0) * 1000.0;
		if (!atomic_load_explicit(&g_doom.stop_thread, memory_order_acquire)
		    && elapsed_ms < 26.0)
			DG_SleepMs((uint32_t) (27.0 - elapsed_ms));
	}
#ifdef _WIN32
	return 0;
#else
	return NULL;
#endif
}

/* -------------------------------------------------------------------------
   egfx_provider_vtable_t ("egfx-doom")
   ------------------------------------------------------------------------- */

static void *
doom_create (egfx_surface_t *surf, const egfx_host_api_t *host,
             const egfx_gpu_desc_t *gpu, const char *init_args)
{
	(void) gpu;
	if (!surf || !host)
		return NULL;
	doom_ensure_mutexes();

	doom_surface_handle_t *h = calloc(1, sizeof *h);
	if (!h)
		return NULL;

	doom_mutex_lock(&g_doom.mu);
	if (g_doom.surf != NULL) {
		doom_mutex_unlock(&g_doom.mu);
		free(h);
		return NULL;
	}
	g_doom.surf = surf;
	g_doom.host = host;
	if (!atomic_load_explicit(&g_doom.engine_booted, memory_order_acquire))
		doom_parse_pwad_spec_locked(init_args, false);
	h->active_owner = true;
	if (!g_doom.thread_started) {
		atomic_store_explicit(&g_doom.stop_thread, 0, memory_order_release);
#ifdef _WIN32
		g_doom.thread = CreateThread(NULL, 0, doom_worker_main, NULL, 0, NULL);
		g_doom.thread_started = (g_doom.thread != NULL);
#else
		g_doom.thread_started = (pthread_create(&g_doom.thread, NULL, doom_worker_main, NULL) == 0);
#endif
		if (!g_doom.thread_started) {
			g_doom.surf = NULL;
			g_doom.host = NULL;
			doom_mutex_unlock(&g_doom.mu);
			free(h);
			return NULL;
		}
	}
	doom_mutex_unlock(&g_doom.mu);

	atomic_store_explicit(&g_doom.visible, 1, memory_order_release);
	return h;
}

static void
doom_resize (void *user, int phys_w, int phys_h, double scale)
{
	(void) user; (void) phys_w; (void) phys_h; (void) scale;
}

static bool
doom_needs_redraw (void *user)
{
	(void) user;
	return atomic_load_explicit(&g_doom.frame_gen, memory_order_acquire)
		!= atomic_load_explicit(&g_doom.presented_gen, memory_order_relaxed);
}

static bool
doom_render (void *user, int phys_w, int phys_h, bool visible)
{
	(void) user; (void) phys_w; (void) phys_h;
	int prev = atomic_exchange_explicit(&g_doom.visible, visible ? 1 : 0, memory_order_acq_rel);
	if (!visible && prev != 0)
		egfx_doom_audio_clear();
	if (visible) {
		uint64_t g = atomic_load_explicit(&g_doom.frame_gen, memory_order_acquire);
		atomic_store_explicit(&g_doom.presented_gen, g, memory_order_release);
	}
	return false; /* Let egfx L0 blitter present with :fit and :pixel-filter */
}

static void
doom_on_input (void *user, const egfx_input_event_t *ev)
{
	(void) user;
	if (!ev)
		return;

	switch (ev->type) {
	case EGFX_EV_KEY_DOWN:
	case EGFX_EV_KEY_UP: {
		unsigned char dk = doom_hid_to_key(ev->code);
		if (dk != 0)
			doom_push_key(ev->type == EGFX_EV_KEY_DOWN ? 1 : 0, dk);
		break;
	}
	case EGFX_EV_POINTER_MOVE: {
		if (ev->dx != 0.0 || ev->dy != 0.0) {
			doom_mutex_lock(&g_doom.input_mu);
			double sens = g_doom.mouse_sens;
			g_doom.mouse_dx_acc += (int) llround(ev->dx * sens);
			g_doom.mouse_dirty = true;
			doom_mutex_unlock(&g_doom.input_mu);
		}
		break;
	}
	case EGFX_EV_POINTER_DOWN:
	case EGFX_EV_POINTER_UP: {
		int bit = 0;
		if (ev->code == 1u) bit = 1;       /* Left click -> Fire */
		else if (ev->code == 3u) bit = 2;  /* Right click -> Strafe/Use */
		else if (ev->code == 2u) bit = 4;  /* Middle click */
		if (bit) {
			doom_mutex_lock(&g_doom.input_mu);
			if (ev->type == EGFX_EV_POINTER_DOWN)
				g_doom.mouse_btn_mask |= bit;
			else
				g_doom.mouse_btn_mask &= ~bit;
			g_doom.mouse_dirty = true;
			doom_mutex_unlock(&g_doom.input_mu);
		}
		break;
	}
	case EGFX_EV_GAMEPAD_CONNECTED: {
		if (!atomic_load_explicit(&g_doom.gp_confirm_explicit, memory_order_acquire)
		    && ev->key_utf8[0]) {
			atomic_store_explicit(&g_doom.gp_nintendo,
			                      doom_name_is_nintendo(ev->key_utf8) ? 1 : 0,
			                      memory_order_release);
		}
		break;
	}
	case EGFX_EV_GAMEPAD_DISCONNECTED: {
		unsigned char rel[EGFX_GP_BTN_COUNT];
		int nrel = 0;
		doom_mutex_lock(&g_doom.input_mu);
		for (int i = 0; i < EGFX_GP_BTN_COUNT; i++) {
			if (g_doom.gp_btn_active_key[i]) {
				rel[nrel++] = g_doom.gp_btn_active_key[i];
				g_doom.gp_btn_active_key[i] = 0;
			}
		}
		g_doom.gp_fwd = 0;
		g_doom.gp_strafe = 0;
		g_doom.gp_turn = 0;
		g_doom.gp_dirty = true;
		g_doom.gp_menu_dir_x = 0;
		g_doom.gp_menu_dir_y = 0;
		doom_mutex_unlock(&g_doom.input_mu);
		for (int i = 0; i < nrel; i++)
			doom_push_key(0, rel[i]);
		break;
	}
	case EGFX_EV_GAMEPAD_BUTTON_DOWN:
	case EGFX_EV_GAMEPAD_BUTTON_UP: {
		if (ev->code >= EGFX_GP_BTN_COUNT)
			break;
		int down = (ev->type == EGFX_EV_GAMEPAD_BUTTON_DOWN) ? 1 : 0;
		if (!down) {
			unsigned char prev_dk = 0;
			doom_mutex_lock(&g_doom.input_mu);
			prev_dk = g_doom.gp_btn_active_key[ev->code];
			g_doom.gp_btn_active_key[ev->code] = 0;
			doom_mutex_unlock(&g_doom.input_mu);
			if (prev_dk != 0)
				doom_push_key(0, prev_dk);
			break;
		}
		int mstate = atomic_load_explicit(&g_doom.menu_state, memory_order_acquire);
		bool nintendo = atomic_load_explicit(&g_doom.gp_nintendo, memory_order_acquire) != 0;
		unsigned char dk = 0;
		if (mstate & 1) {
			/* Menu or title/demo screen: Nintendo A/East confirm, B/South back
			   (or Xbox South confirm, East back); Start/+ confirm, L2/ZL back. */
			bool is_confirm = (ev->code == EGFX_GP_BTN_START)
				|| (nintendo ? (ev->code == EGFX_GP_BTN_EAST)
				             : (ev->code == EGFX_GP_BTN_SOUTH));
			bool is_back = (ev->code == EGFX_GP_BTN_L2)
				|| (nintendo ? (ev->code == EGFX_GP_BTN_SOUTH)
				             : (ev->code == EGFX_GP_BTN_EAST));
			if (is_confirm) {
				dk = (mstate & 2) ? (unsigned char) 'y' : KEY_ENTER;
			} else if (is_back) {
				dk = (mstate & 2) ? (unsigned char) 'n' : KEY_ESCAPE;
			} else {
				switch (ev->code) {
				case EGFX_GP_BTN_DPAD_UP:    dk = KEY_UPARROW; break;
				case EGFX_GP_BTN_DPAD_DOWN:  dk = KEY_DOWNARROW; break;
				case EGFX_GP_BTN_DPAD_LEFT:
				case EGFX_GP_BTN_L1:         dk = KEY_LEFTARROW; break;
				case EGFX_GP_BTN_DPAD_RIGHT:
				case EGFX_GP_BTN_R1:         dk = KEY_RIGHTARROW; break;
				default: break;
				}
			}
		} else {
			/* Active FPS level controls. */
			switch (ev->code) {
			case EGFX_GP_BTN_R2:
			case EGFX_GP_BTN_EAST:       dk = KEY_FIRE; break;
			case EGFX_GP_BTN_SOUTH:      dk = KEY_USE; break;
			case EGFX_GP_BTN_WEST:       dk = KEY_RSHIFT; break;
			case EGFX_GP_BTN_NORTH: {
				int slot = g_doom.gp_weapon_slot;
				slot = (slot < 1 || slot >= 7) ? 2 : (slot + 1);
				g_doom.gp_weapon_slot = slot;
				dk = (unsigned char) ('0' + slot);
				break;
			}
			case EGFX_GP_BTN_L2:         dk = KEY_ESCAPE; break;
			case EGFX_GP_BTN_START:      dk = KEY_ENTER; break;
			case EGFX_GP_BTN_SELECT:     dk = KEY_TAB; break;
			case EGFX_GP_BTN_DPAD_UP:    dk = KEY_UPARROW; break;
			case EGFX_GP_BTN_DPAD_DOWN:  dk = KEY_DOWNARROW; break;
			case EGFX_GP_BTN_DPAD_LEFT:  dk = KEY_LEFTARROW; break;
			case EGFX_GP_BTN_DPAD_RIGHT: dk = KEY_RIGHTARROW; break;
			case EGFX_GP_BTN_L1:         dk = KEY_STRAFE_L; break;
			case EGFX_GP_BTN_R1:         dk = KEY_STRAFE_R; break;
			default: break;
			}
		}
		if (dk != 0) {
			doom_mutex_lock(&g_doom.input_mu);
			g_doom.gp_btn_active_key[ev->code] = dk;
			doom_mutex_unlock(&g_doom.input_mu);
			doom_push_key(1, dk);
		}
		break;
	}
	case EGFX_EV_GAMEPAD_AXIS: {
		double v = ev->x;
		int mstate = atomic_load_explicit(&g_doom.menu_state, memory_order_acquire);
		unsigned char up_k = 0, down_k = 0;
		double now = doom_now_sec();
		doom_mutex_lock(&g_doom.input_mu);
		if (mstate & 1) {
			if (ev->code == EGFX_GP_AXIS_LEFT_Y) {
				int old_d = g_doom.gp_menu_dir_y;
				int nd = (v < -0.5) ? -1 : (v > 0.5) ? 1 : (fabs(v) < 0.25 ? 0 : old_d);
				if (nd != old_d) {
					if (old_d != 0) up_k = (old_d < 0) ? KEY_UPARROW : KEY_DOWNARROW;
					if (nd != 0) down_k = (nd < 0) ? KEY_UPARROW : KEY_DOWNARROW;
					g_doom.gp_menu_dir_y = nd;
					g_doom.gp_menu_rep_y = now + 0.32;
				}
				g_doom.gp_fwd = 0;
				g_doom.gp_dirty = true;
			} else if (ev->code == EGFX_GP_AXIS_LEFT_X) {
				int old_d = g_doom.gp_menu_dir_x;
				int nd = (v < -0.5) ? -1 : (v > 0.5) ? 1 : (fabs(v) < 0.25 ? 0 : old_d);
				if (nd != old_d) {
					if (old_d != 0) up_k = (old_d < 0) ? KEY_LEFTARROW : KEY_RIGHTARROW;
					if (nd != 0) down_k = (nd < 0) ? KEY_LEFTARROW : KEY_RIGHTARROW;
					g_doom.gp_menu_dir_x = nd;
					g_doom.gp_menu_rep_x = now + 0.32;
				}
				g_doom.gp_strafe = 0;
				g_doom.gp_dirty = true;
			}
		} else {
			if (fabs(v) < 0.2) v = 0.0;
			if (ev->code == EGFX_GP_AXIS_LEFT_Y) {
				g_doom.gp_fwd = (int) llround(v * 2.0);
				g_doom.gp_dirty = true;
			} else if (ev->code == EGFX_GP_AXIS_LEFT_X) {
				g_doom.gp_strafe = (int) llround(v * 2.0);
				g_doom.gp_dirty = true;
			} else if (ev->code == EGFX_GP_AXIS_RIGHT_X) {
				g_doom.gp_turn = (int) llround(v * 2.0);
				g_doom.gp_dirty = true;
			}
		}
		doom_mutex_unlock(&g_doom.input_mu);
		if (up_k != 0) doom_push_key(0, up_k);
		if (down_k != 0) doom_push_key(1, down_k);
		break;
	}
	case EGFX_EV_FOCUS_OUT: {
		doom_mutex_lock(&g_doom.input_mu);
		g_doom.mouse_btn_mask = 0;
		g_doom.mouse_dx_acc = 0;
		g_doom.mouse_dy_acc = 0;
		g_doom.mouse_dirty = true;
		doom_mutex_unlock(&g_doom.input_mu);
		break;
	}
	default:
		break;
	}
}

static const char *
doom_arg_str (const egfx_val_t *args, size_t nargs, size_t idx)
{
	if (idx >= nargs) return NULL;
	if (args[idx].kind == EGFX_VAL_STRING || args[idx].kind == EGFX_VAL_SYMBOL)
		return args[idx].as.str.ptr;
	return NULL;
}

static double
doom_arg_num (const egfx_val_t *args, size_t nargs, size_t idx, double def)
{
	if (idx >= nargs) return def;
	if (args[idx].kind == EGFX_VAL_DOUBLE) return args[idx].as.d;
	if (args[idx].kind == EGFX_VAL_INT)    return (double) args[idx].as.i;
	return def;
}

static bool
doom_call (void *user, const char *method,
           const egfx_val_t *args, size_t nargs,
           egfx_val_t *out, char *err_buf, size_t err_cap)
{
	(void) user;
	if (!method) return false;

	if (strcmp(method, "load") == 0) {
		const char *wad = doom_arg_str(args, nargs, 0);
		const char *savedir = doom_arg_str(args, nargs, 1);
		const char *pwads = doom_arg_str(args, nargs, 2);
		if (!wad || !wad[0]) {
			snprintf(err_buf, err_cap, "Missing WAD file path");
			return false;
		}
		if (atomic_load_explicit(&g_doom.engine_booted, memory_order_acquire)) {
			doom_mutex_lock(&g_doom.mu);
			bool same = (strcmp(g_doom.wad_path, wad) == 0);
			doom_mutex_unlock(&g_doom.mu);
			if (!same) {
				snprintf(err_buf, err_cap,
				         "IWAD already booted (%s); resume it or restart Emacs to switch WADs",
				         g_doom.wad_path);
				return false;
			}
			atomic_store_explicit(&g_doom.paused, 0, memory_order_release);
			if (g_doom.has_frame && g_doom.surf && g_doom.host && g_doom.host->upload_pixels) {
				g_doom.host->upload_pixels(g_doom.surf, g_doom.rgba_buf,
				                           DOOMGENERIC_RESX, DOOMGENERIC_RESY,
				                           DOOMGENERIC_RESX * 4, EGFX_PIXEL_RGBA8);
				atomic_fetch_add_explicit(&g_doom.frame_gen, 1, memory_order_release);
			}
			out->kind = EGFX_VAL_BOOL;
			out->as.b = true;
			return true;
		}

		doom_mutex_lock(&g_doom.mu);
		snprintf(g_doom.wad_path, sizeof g_doom.wad_path, "%s", wad);
		if (savedir && savedir[0])
			snprintf(g_doom.save_dir, sizeof g_doom.save_dir, "%s", savedir);
		else
			g_doom.save_dir[0] = '\0';
		if (pwads && pwads[0])
			doom_parse_pwad_spec_locked(pwads, true);
		g_doom.fatal_msg[0] = '\0';
		doom_mutex_unlock(&g_doom.mu);

		atomic_store_explicit(&g_doom.engine_failed, 0, memory_order_release);
		atomic_store_explicit(&g_doom.paused, 0, memory_order_release);
		atomic_store_explicit(&g_doom.want_boot, 1, memory_order_release);

		/* Wait up to 4 seconds for WAD boot so Emacs gets immediate feedback */
		for (int i = 0; i < 400; i++) {
			if (atomic_load_explicit(&g_doom.engine_booted, memory_order_acquire))
				break;
			if (atomic_load_explicit(&g_doom.engine_failed, memory_order_acquire)) {
				doom_mutex_lock(&g_doom.mu);
				snprintf(err_buf, err_cap, "%s", g_doom.fatal_msg);
				doom_mutex_unlock(&g_doom.mu);
				return false;
			}
			doom_sleep_ms(10);
		}
		if (!atomic_load_explicit(&g_doom.engine_booted, memory_order_acquire)) {
			snprintf(err_buf, err_cap, "Timed out initializing DOOM engine for %s", wad);
			return false;
		}
		out->kind = EGFX_VAL_BOOL;
		out->as.b = true;
		return true;
	}

	if (strcmp(method, "pause") == 0) {
		atomic_store_explicit(&g_doom.paused, 1, memory_order_release);
		egfx_doom_audio_clear();
		out->kind = EGFX_VAL_BOOL;
		out->as.b = true;
		return true;
	}

	if (strcmp(method, "resume") == 0) {
		atomic_store_explicit(&g_doom.paused, 0, memory_order_release);
		out->kind = EGFX_VAL_BOOL;
		out->as.b = false;
		return true;
	}

	if (strcmp(method, "set-mute") == 0) {
		bool mute = (nargs >= 1)
			? (args[0].kind == EGFX_VAL_BOOL ? args[0].as.b
			   : (args[0].kind == EGFX_VAL_INT ? args[0].as.i != 0
			      : args[0].kind != EGFX_VAL_NIL))
			: !g_doom.muted_pref;
		g_doom.muted_pref = mute;
		egfx_doom_audio_set_mute(mute);
		out->kind = EGFX_VAL_BOOL;
		out->as.b = mute;
		return true;
	}

	if (strcmp(method, "set-volume") == 0) {
		float vol = (float) doom_arg_num(args, nargs, 0, 0.8);
		if (vol < 0.0f) vol = 0.0f;
		if (vol > 1.0f) vol = 1.0f;
		g_doom.volume_pref = vol;
		egfx_doom_audio_set_volume(vol);
		out->kind = EGFX_VAL_DOUBLE;
		out->as.d = (double) vol;
		return true;
	}

	if (strcmp(method, "set-mouse-sens") == 0) {
		double s = doom_arg_num(args, nargs, 0, 3.5);
		if (s < 0.2) s = 0.2;
		if (s > 20.0) s = 20.0;
		doom_mutex_lock(&g_doom.input_mu);
		g_doom.mouse_sens = s;
		doom_mutex_unlock(&g_doom.input_mu);
		out->kind = EGFX_VAL_DOUBLE;
		out->as.d = s;
		return true;
	}

	if (strcmp(method, "set-keymap") == 0) {
		const char *spec = doom_arg_str(args, nargs, 0);
		doom_apply_keymap(spec);
		out->kind = EGFX_VAL_BOOL;
		out->as.b = true;
		return true;
	}

	if (strcmp(method, "set-confirm-style") == 0) {
		const char *style = doom_arg_str(args, nargs, 0);
		if (style && strcmp(style, "nintendo") == 0) {
			atomic_store_explicit(&g_doom.gp_confirm_explicit, 1, memory_order_release);
			atomic_store_explicit(&g_doom.gp_nintendo, 1, memory_order_release);
		} else if (style && strcmp(style, "xbox") == 0) {
			atomic_store_explicit(&g_doom.gp_confirm_explicit, 1, memory_order_release);
			atomic_store_explicit(&g_doom.gp_nintendo, 0, memory_order_release);
		} else {
			atomic_store_explicit(&g_doom.gp_confirm_explicit, 0, memory_order_release);
			if (nargs >= 2) {
				bool det = (args[1].kind == EGFX_VAL_BOOL) ? args[1].as.b
					: (args[1].kind == EGFX_VAL_INT ? args[1].as.i != 0
					   : args[1].kind != EGFX_VAL_NIL);
				atomic_store_explicit(&g_doom.gp_nintendo, det ? 1 : 0, memory_order_release);
			}
		}
		out->kind = EGFX_VAL_BOOL;
		out->as.b = atomic_load_explicit(&g_doom.gp_nintendo, memory_order_acquire) != 0;
		return true;
	}

	if (strcmp(method, "menu-key") == 0) {
		/* Pulse KEY_ESCAPE into Doom so user can toggle Doom's in-game menu */
		doom_push_key(1, KEY_ESCAPE);
		doom_push_key(0, KEY_ESCAPE);
		out->kind = EGFX_VAL_BOOL;
		out->as.b = true;
		return true;
	}

	if (strcmp(method, "stats") == 0) {
		char *buf = malloc(1024u);
		if (!buf) {
			snprintf(err_buf, err_cap, "Out of memory");
			return false;
		}
		doom_mutex_lock(&g_doom.mu);
		double fps = (double) atomic_load_explicit(&g_doom.fps_milli, memory_order_relaxed) / 1000.0;
		int paused = atomic_load_explicit(&g_doom.paused, memory_order_relaxed) ? 1 : 0;
		int n = snprintf(
			buf, 1024u,
			"fps=%.1f\npaused=%d\nmuted=%d\nwidth=%d\nheight=%d\ntitle=%s\nwad=%s\n",
			fps, paused, g_doom.muted_pref ? 1 : 0,
			DOOMGENERIC_RESX, DOOMGENERIC_RESY,
			g_doom.title, g_doom.wad_path);
		doom_mutex_unlock(&g_doom.mu);
		out->kind = EGFX_VAL_STRING;
		out->as.str.ptr = buf;
		out->as.str.len = (n > 0) ? (size_t) n : 0u;
		out->owned = true;
		return true;
	}

	snprintf(err_buf, err_cap, "Unknown egfx-doom method: %s", method);
	return false;
}

static void
doom_destroy (void *user)
{
	doom_surface_handle_t *h = (doom_surface_handle_t *) user;
	if (!h)
		return;
	if (h->active_owner) {
		atomic_store_explicit(&g_doom.paused, 1, memory_order_release);
		atomic_store_explicit(&g_doom.visible, 0, memory_order_release);
		atomic_store_explicit(&g_doom.want_boot, 0, memory_order_release);
		atomic_store_explicit(&g_doom.stop_thread, 1, memory_order_release);

		bool join_it = false;
		doom_thread_t th;
		memset(&th, 0, sizeof th);
		doom_mutex_lock(&g_doom.mu);
		g_doom.surf = NULL;
		if (g_doom.thread_started) {
			th = g_doom.thread;
			g_doom.thread_started = false;
			join_it = true;
		}
		doom_mutex_unlock(&g_doom.mu);

		if (join_it) {
#ifdef _WIN32
			WaitForSingleObject(th, INFINITE);
			CloseHandle(th);
#else
			pthread_join(th, NULL);
#endif
		}

		doom_mutex_lock(&g_doom.mu);
		g_doom.host = NULL;
		doom_mutex_unlock(&g_doom.mu);
		egfx_doom_audio_clear();
	}
	free(h);
}

static const egfx_provider_vtable_t g_doom_vtable = {
	.abi_version  = EGFX_ABI_VERSION,
	.name         = "egfx-doom",
	.create       = doom_create,
	.resize       = doom_resize,
	.render       = doom_render,
	.grab_rgba    = NULL,
	.on_input     = doom_on_input,
	.destroy      = doom_destroy,
	.needs_redraw = doom_needs_redraw,
	.call         = doom_call,
};

/* -------------------------------------------------------------------------
   Emacs Dynamic Module Entry Point
   ------------------------------------------------------------------------- */

static emacs_value
f_doom_version (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) nargs; (void) args; (void) data;
	return env->make_integer(env, EGFX_DOOM_NATIVE_VERSION);
}

static emacs_value
f_doom_available_p (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) nargs; (void) args; (void) data;
	return env->intern(env, "t");
}

static emacs_value
f_doom_register_egfx (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) data;
	if (nargs < 1 || !env->is_not_nil(env, args[0]))
		return env->intern(env, "nil");
	const egfx_host_api_t *host = (const egfx_host_api_t *) env->get_user_ptr(env, args[0]);
	if (!host || host->abi_version != EGFX_ABI_VERSION || !host->register_provider)
		return env->intern(env, "nil");
	bool ok = host->register_provider(&g_doom_vtable);
	return env->intern(env, ok ? "t" : "nil");
}

int
emacs_module_init (struct emacs_runtime *runtime)
{
	emacs_env *env = runtime->get_environment(runtime);
	emacs_value defalias = env->intern(env, "defalias");
	struct {
		const char *name;
		ptrdiff_t min_args;
		ptrdiff_t max_args;
		emacs_value (*fn)(emacs_env *, ptrdiff_t, emacs_value *, void *);
	} funcs[] = {
		{ "egfx-doom--native-version",       0, 0, f_doom_version },
		{ "egfx-doom--native-available-p",   0, 0, f_doom_available_p },
		{ "egfx-doom--native-register-egfx", 1, 1, f_doom_register_egfx },
	};
	for (size_t i = 0; i < sizeof(funcs) / sizeof(funcs[0]); i++) {
		emacs_value fn = env->make_function(
			env, funcs[i].min_args, funcs[i].max_args, funcs[i].fn, "", NULL);
		emacs_value a[2] = { env->intern(env, funcs[i].name), fn };
		env->funcall(env, defalias, 2, a);
	}
	emacs_value prov[1] = { env->intern(env, "egfx-doom-native") };
	env->funcall(env, env->intern(env, "provide"), 1, prov);
	return 0;
}
