/* egfx_gamepad_common.c --- Shared gamepad diffing and surface dispatch  -*- c-file-style: "linux" -*-

   Maintains zero-overhead lazy polling: the OS gamepad poller only runs while
   at least one live, visible surface wants raw game input.  Diffs canonical
   button bitmasks and deadzoned analog axes and pushes `EGFX_EV_GAMEPAD_*'
   events cleanly without ever holding locks across `egfx_surface_push_event'.

   Copyright (C) 2026  ETAF contributors
   SPDX-License-Identifier: GPL-3.0-or-later */

#include "egfx_gamepad.h"

#include <math.h>
#include <string.h>

#define EGFX_GP_MAX_SURFACES 64
#define EGFX_GP_AXIS_DEADZONE 0.08f
#define EGFX_GP_AXIS_EPSILON  0.015f

static egfx_mutex_t g_gp_mu;
static bool g_gp_inited = false;
static bool g_gp_running = false;
static egfx_surface_t *g_gp_surfs[EGFX_GP_MAX_SURFACES];
static int g_gp_surf_count = 0;
static egfx_surface_t *g_gp_focused = NULL;
static egfx_gamepad_pad_t g_gp_prev[EGFX_MAX_GAMEPADS];

static bool
gp_surface_is_raw_game (const egfx_surface_t *s)
{
	return s->cfg.keyboard_mode == EGFX_KEYBOARD_RAW
		|| s->cfg.pointer_mode == EGFX_POINTER_LOCK;
}

static bool
gp_surface_wants_gamepad (const egfx_surface_t *s)
{
	if (!s || atomic_load_explicit(&s->destroyed, memory_order_acquire))
		return false;
	return gp_surface_is_raw_game(s) || s->cfg.gamepad_enabled;
}

static bool
gp_any_active_locked (void)
{
	for (int i = 0; i < g_gp_surf_count; i++) {
		egfx_surface_t *s = g_gp_surfs[i];
		if (s && gp_surface_wants_gamepad(s)
		    && atomic_load_explicit(&s->visible, memory_order_acquire))
			return true;
	}
	return false;
}

static void
gp_sync_poller_locked (bool *out_start, bool *out_stop)
{
	*out_start = false;
	*out_stop = false;
	if (!egfx_gamepad_os_supported())
		return;
	bool want = gp_any_active_locked();
	if (want && !g_gp_running) {
		g_gp_running = true;
		*out_start = true;
	} else if (!want && g_gp_running) {
		g_gp_running = false;
		*out_stop = true;
	}
}

void
egfx_gamepad_init (void)
{
	if (g_gp_inited)
		return;
	egfx_mutex_init(&g_gp_mu);
	memset(g_gp_surfs, 0, sizeof g_gp_surfs);
	memset(g_gp_prev, 0, sizeof g_gp_prev);
	g_gp_surf_count = 0;
	g_gp_focused = NULL;
	g_gp_running = false;
	g_gp_inited = true;
}

void
egfx_gamepad_register_surface (egfx_surface_t *surf)
{
	if (!surf || !g_gp_inited)
		return;
	bool do_start = false, do_stop = false;
	egfx_mutex_lock(&g_gp_mu);
	bool exists = false;
	for (int i = 0; i < g_gp_surf_count; i++) {
		if (g_gp_surfs[i] == surf) {
			exists = true;
			break;
		}
	}
	if (!exists && g_gp_surf_count < EGFX_GP_MAX_SURFACES) {
		egfx_surface_retain(surf);
		g_gp_surfs[g_gp_surf_count++] = surf;
		if (gp_surface_wants_gamepad(surf))
			g_gp_focused = surf;
	}
	gp_sync_poller_locked(&do_start, &do_stop);
	egfx_mutex_unlock(&g_gp_mu);
	if (do_start) egfx_gamepad_os_start();
	if (do_stop)  egfx_gamepad_os_stop();
}

void
egfx_gamepad_unregister_surface (egfx_surface_t *surf)
{
	if (!surf || !g_gp_inited)
		return;
	bool do_start = false, do_stop = false;
	bool removed = false;
	egfx_mutex_lock(&g_gp_mu);
	for (int i = 0; i < g_gp_surf_count; i++) {
		if (g_gp_surfs[i] == surf) {
			g_gp_surfs[i] = g_gp_surfs[--g_gp_surf_count];
			g_gp_surfs[g_gp_surf_count] = NULL;
			removed = true;
			break;
		}
	}
	if (g_gp_focused == surf)
		g_gp_focused = NULL;
	gp_sync_poller_locked(&do_start, &do_stop);
	egfx_mutex_unlock(&g_gp_mu);
	if (do_start) egfx_gamepad_os_start();
	if (do_stop)  egfx_gamepad_os_stop();
	if (removed)
		egfx_surface_release(surf);
}

void
egfx_gamepad_update_surface (egfx_surface_t *surf, bool became_visible)
{
	if (!surf || !g_gp_inited)
		return;
	bool do_start = false, do_stop = false;
	egfx_mutex_lock(&g_gp_mu);
	bool wants = gp_surface_wants_gamepad(surf);
	bool vis = atomic_load_explicit(&surf->visible, memory_order_acquire) != 0;
	if (wants && vis) {
		bool focus_invalid = !g_gp_focused
			|| !gp_surface_wants_gamepad(g_gp_focused)
			|| !atomic_load_explicit(&g_gp_focused->visible, memory_order_acquire);
		if (became_visible || focus_invalid)
			g_gp_focused = surf;
	} else if (g_gp_focused == surf) {
		g_gp_focused = NULL;
	}
	gp_sync_poller_locked(&do_start, &do_stop);
	egfx_mutex_unlock(&g_gp_mu);
	if (do_start) egfx_gamepad_os_start();
	if (do_stop)  egfx_gamepad_os_stop();
}

void
egfx_gamepad_mark_focused (egfx_surface_t *surf)
{
	if (!surf || !g_gp_inited)
		return;
	egfx_mutex_lock(&g_gp_mu);
	if (gp_surface_wants_gamepad(surf))
		g_gp_focused = surf;
	egfx_mutex_unlock(&g_gp_mu);
}

static float
gp_apply_deadzone (float v, bool trigger)
{
	if (trigger) {
		if (v < 0.02f) return 0.0f;
		if (v > 1.0f)  return 1.0f;
		return v;
	}
	float av = fabsf(v);
	if (av < EGFX_GP_AXIS_DEADZONE)
		return 0.0f;
	float scaled = (av - EGFX_GP_AXIS_DEADZONE) / (1.0f - EGFX_GP_AXIS_DEADZONE);
	if (scaled > 1.0f) scaled = 1.0f;
	return v < 0.0f ? -scaled : scaled;
}

static egfx_surface_t *
gp_pick_target_locked (void)
{
	if (g_gp_focused && gp_surface_wants_gamepad(g_gp_focused)
	    && atomic_load_explicit(&g_gp_focused->visible, memory_order_acquire)) {
		egfx_surface_retain(g_gp_focused);
		return g_gp_focused;
	}
	/* Prefer live raw/pointer-lock game surfaces over emacs-mode hubs when both are visible. */
	for (int i = g_gp_surf_count - 1; i >= 0; i--) {
		egfx_surface_t *s = g_gp_surfs[i];
		if (s && gp_surface_wants_gamepad(s) && gp_surface_is_raw_game(s)
		    && atomic_load_explicit(&s->visible, memory_order_acquire)) {
			g_gp_focused = s;
			egfx_surface_retain(s);
			return s;
		}
	}
	for (int i = g_gp_surf_count - 1; i >= 0; i--) {
		egfx_surface_t *s = g_gp_surfs[i];
		if (s && gp_surface_wants_gamepad(s)
		    && atomic_load_explicit(&s->visible, memory_order_acquire)) {
			g_gp_focused = s;
			egfx_surface_retain(s);
			return s;
		}
	}
	return NULL;
}

void
egfx_gamepad_tick (void)
{
	if (!g_gp_inited || !egfx_gamepad_os_supported())
		return;

	egfx_gamepad_pad_t curr[EGFX_MAX_GAMEPADS];
	memset(curr, 0, sizeof curr);
	egfx_gamepad_os_poll(curr);

	egfx_input_event_t evs[EGFX_MAX_GAMEPADS * (EGFX_GP_BTN_COUNT + EGFX_GP_AXIS_COUNT + 2)];
	int nev = 0;

	egfx_mutex_lock(&g_gp_mu);
	egfx_surface_t *target = gp_pick_target_locked();

	for (int p = 0; p < EGFX_MAX_GAMEPADS; p++) {
		egfx_gamepad_pad_t *prev = &g_gp_prev[p];
		egfx_gamepad_pad_t *now = &curr[p];

		for (int a = 0; a < EGFX_GP_AXIS_COUNT; a++) {
			bool trig = (a == EGFX_GP_AXIS_L2 || a == EGFX_GP_AXIS_R2);
			now->axes[a] = now->connected ? gp_apply_deadzone(now->axes[a], trig) : 0.0f;
		}

		if (now->connected && !prev->connected) {
			egfx_input_event_t ie;
			memset(&ie, 0, sizeof ie);
			ie.type = EGFX_EV_GAMEPAD_CONNECTED;
			ie.clicks = (uint32_t) p;
			if (now->name[0])
				strncpy(ie.key_utf8, now->name, sizeof(ie.key_utf8) - 1);
			evs[nev++] = ie;
		} else if (!now->connected && prev->connected) {
			/* Release any buttons still held before disconnect */
			uint32_t held = prev->buttons;
			for (uint32_t b = 0; b < EGFX_GP_BTN_COUNT; b++) {
				if (held & (1u << b)) {
					egfx_input_event_t ie;
					memset(&ie, 0, sizeof ie);
					ie.type = EGFX_EV_GAMEPAD_BUTTON_UP;
					ie.clicks = (uint32_t) p;
					ie.code = b;
					evs[nev++] = ie;
				}
			}
			egfx_input_event_t ie;
			memset(&ie, 0, sizeof ie);
			ie.type = EGFX_EV_GAMEPAD_DISCONNECTED;
			ie.clicks = (uint32_t) p;
			evs[nev++] = ie;
		}

		if (now->connected) {
			uint32_t changed = now->buttons ^ prev->buttons;
			for (uint32_t b = 0; b < EGFX_GP_BTN_COUNT; b++) {
				if (changed & (1u << b)) {
					bool down = (now->buttons & (1u << b)) != 0;
					egfx_input_event_t ie;
					memset(&ie, 0, sizeof ie);
					ie.type = down ? EGFX_EV_GAMEPAD_BUTTON_DOWN : EGFX_EV_GAMEPAD_BUTTON_UP;
					ie.clicks = (uint32_t) p;
					ie.code = b;
					ie.x = down ? 1.0 : 0.0;
					evs[nev++] = ie;
				}
			}
			for (uint32_t a = 0; a < EGFX_GP_AXIS_COUNT; a++) {
				float dv = fabsf(now->axes[a] - prev->axes[a]);
				bool snapped_zero = (now->axes[a] == 0.0f && prev->axes[a] != 0.0f);
				if (dv >= EGFX_GP_AXIS_EPSILON || snapped_zero) {
					egfx_input_event_t ie;
					memset(&ie, 0, sizeof ie);
					ie.type = EGFX_EV_GAMEPAD_AXIS;
					ie.clicks = (uint32_t) p;
					ie.code = a;
					ie.x = (double) now->axes[a];
					evs[nev++] = ie;
				}
			}
		}
		*prev = *now;
	}
	egfx_mutex_unlock(&g_gp_mu);

	if (target) {
		for (int i = 0; i < nev; i++)
			egfx_surface_push_event(target, &evs[i]);
		egfx_surface_release(target);
	}
}

int
egfx_gamepad_snapshot (egfx_gamepad_pad_t out[EGFX_MAX_GAMEPADS])
{
	if (!out)
		return 0;
	memset(out, 0, sizeof(egfx_gamepad_pad_t) * EGFX_MAX_GAMEPADS);
	if (!egfx_gamepad_os_supported())
		return 0;
	egfx_gamepad_os_poll(out);
	int count = 0;
	for (int p = 0; p < EGFX_MAX_GAMEPADS; p++) {
		if (!out[p].connected)
			continue;
		for (int a = 0; a < EGFX_GP_AXIS_COUNT; a++) {
			bool trig = (a == EGFX_GP_AXIS_L2 || a == EGFX_GP_AXIS_R2);
			out[p].axes[a] = gp_apply_deadzone(out[p].axes[a], trig);
		}
		count++;
	}
	return count;
}
