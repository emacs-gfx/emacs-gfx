/* egfx_gamepad_linux.c --- Native Linux joystick (/dev/input/js*) backend  -*- c-file-style: "linux" -*-

   Zero external library dependencies: reads `/dev/input/js0..js3' directly
   using the standard Linux kernel joystick API (`<linux/joystick.h>').

   Copyright (C) 2026  ETAF contributors
   SPDX-License-Identifier: GPL-3.0-or-later */

#ifndef _POSIX_C_SOURCE
#  define _POSIX_C_SOURCE 200809L
#endif

#include "egfx_gamepad.h"

#include <errno.h>
#include <fcntl.h>
#include <linux/joystick.h>
#include <pthread.h>
#include <stdio.h>
#include <string.h>
#include <sys/ioctl.h>
#include <time.h>
#include <unistd.h>

typedef struct {
	int fd;
	egfx_gamepad_pad_t state;
} lx_js_slot_t;

static lx_js_slot_t g_lx_js[EGFX_MAX_GAMEPADS];
static bool g_lx_js_inited = false;
static pthread_t g_lx_gp_thread;
static bool g_lx_gp_started = false;
static atomic_int g_lx_gp_stop = 0;
static int g_lx_rescan_ticks = 0;

static void
lx_js_ensure_init (void)
{
	if (g_lx_js_inited)
		return;
	for (int i = 0; i < EGFX_MAX_GAMEPADS; i++) {
		g_lx_js[i].fd = -1;
		memset(&g_lx_js[i].state, 0, sizeof g_lx_js[i].state);
	}
	g_lx_js_inited = true;
}

static void
lx_js_close_slot (int idx)
{
	if (g_lx_js[idx].fd >= 0) {
		close(g_lx_js[idx].fd);
		g_lx_js[idx].fd = -1;
	}
	memset(&g_lx_js[idx].state, 0, sizeof g_lx_js[idx].state);
}

static void
lx_js_try_open (int idx)
{
	if (g_lx_js[idx].fd >= 0)
		return;
	char path[32];
	snprintf(path, sizeof path, "/dev/input/js%d", idx);
	int fd = open(path, O_RDONLY | O_NONBLOCK);
	if (fd < 0)
		return;
	g_lx_js[idx].fd = fd;
	memset(&g_lx_js[idx].state, 0, sizeof g_lx_js[idx].state);
	g_lx_js[idx].state.connected = true;
	char name[64];
	memset(name, 0, sizeof name);
	if (ioctl(fd, JSIOCGNAME(sizeof name - 1), name) >= 0 && name[0])
		strncpy(g_lx_js[idx].state.name, name, sizeof(g_lx_js[idx].state.name) - 1);
	else
		snprintf(g_lx_js[idx].state.name, sizeof g_lx_js[idx].state.name, "Gamepad %d", idx + 1);
}

bool
egfx_gamepad_os_supported (void)
{
	return true;
}

static void *
lx_gp_thread_main (void *raw)
{
	(void) raw;
	struct timespec ts = { 0, 8000000L };
	while (!atomic_load_explicit(&g_lx_gp_stop, memory_order_acquire)) {
		egfx_gamepad_tick();
		nanosleep(&ts, NULL);
	}
	return NULL;
}

void
egfx_gamepad_os_start (void)
{
	lx_js_ensure_init();
	if (g_lx_gp_started)
		return;
	atomic_store_explicit(&g_lx_gp_stop, 0, memory_order_release);
	if (pthread_create(&g_lx_gp_thread, NULL, lx_gp_thread_main, NULL) == 0)
		g_lx_gp_started = true;
}

void
egfx_gamepad_os_stop (void)
{
	if (!g_lx_gp_started)
		return;
	atomic_store_explicit(&g_lx_gp_stop, 1, memory_order_release);
	pthread_join(g_lx_gp_thread, NULL);
	g_lx_gp_started = false;
	for (int i = 0; i < EGFX_MAX_GAMEPADS; i++)
		lx_js_close_slot(i);
}

static int
lx_map_button (uint8_t num)
{
	/* Standard Linux xpad / evdev joystick button layout */
	switch (num) {
	case 0:  return EGFX_GP_BTN_SOUTH;
	case 1:  return EGFX_GP_BTN_EAST;
	case 2:  return EGFX_GP_BTN_WEST;
	case 3:  return EGFX_GP_BTN_NORTH;
	case 4:  return EGFX_GP_BTN_L1;
	case 5:  return EGFX_GP_BTN_R1;
	case 6:  return EGFX_GP_BTN_SELECT;
	case 7:  return EGFX_GP_BTN_START;
	case 8:  return EGFX_GP_BTN_HOME;
	case 9:  return EGFX_GP_BTN_L3;
	case 10: return EGFX_GP_BTN_R3;
	default: return -1;
	}
}

void
egfx_gamepad_os_poll (egfx_gamepad_pad_t out[EGFX_MAX_GAMEPADS])
{
	lx_js_ensure_init();
	bool rescan = (g_lx_rescan_ticks++ % 32) == 0;
	for (int i = 0; i < EGFX_MAX_GAMEPADS; i++) {
		if (g_lx_js[i].fd < 0 && rescan)
			lx_js_try_open(i);
		if (g_lx_js[i].fd < 0)
			continue;

		struct js_event ev;
		for (;;) {
			ssize_t r = read(g_lx_js[i].fd, &ev, sizeof ev);
			if (r == (ssize_t) sizeof ev) {
				uint8_t ty = ev.type & ~JS_EVENT_INIT;
				if (ty == JS_EVENT_BUTTON) {
					int b = lx_map_button(ev.number);
					if (b >= 0) {
						if (ev.value)
							g_lx_js[i].state.buttons |= (1u << (uint32_t) b);
						else
							g_lx_js[i].state.buttons &= ~(1u << (uint32_t) b);
					}
				} else if (ty == JS_EVENT_AXIS) {
					float v = (float) ev.value / 32767.0f;
					if (v < -1.0f) v = -1.0f;
					if (v >  1.0f) v =  1.0f;
					switch (ev.number) {
					case 0: g_lx_js[i].state.axes[EGFX_GP_AXIS_LEFT_X] = v; break;
					case 1: g_lx_js[i].state.axes[EGFX_GP_AXIS_LEFT_Y] = v; break;
					case 2: {
						float t = (v + 1.0f) * 0.5f;
						g_lx_js[i].state.axes[EGFX_GP_AXIS_L2] = t;
						if (t > 0.35f) g_lx_js[i].state.buttons |=  (1u << EGFX_GP_BTN_L2);
						else           g_lx_js[i].state.buttons &= ~(1u << EGFX_GP_BTN_L2);
						break;
					}
					case 3: g_lx_js[i].state.axes[EGFX_GP_AXIS_RIGHT_X] = v; break;
					case 4: g_lx_js[i].state.axes[EGFX_GP_AXIS_RIGHT_Y] = v; break;
					case 5: {
						float t = (v + 1.0f) * 0.5f;
						g_lx_js[i].state.axes[EGFX_GP_AXIS_R2] = t;
						if (t > 0.35f) g_lx_js[i].state.buttons |=  (1u << EGFX_GP_BTN_R2);
						else           g_lx_js[i].state.buttons &= ~(1u << EGFX_GP_BTN_R2);
						break;
					}
					case 6:
						g_lx_js[i].state.buttons &= ~((1u << EGFX_GP_BTN_DPAD_LEFT) | (1u << EGFX_GP_BTN_DPAD_RIGHT));
						if (ev.value < -8000) g_lx_js[i].state.buttons |= (1u << EGFX_GP_BTN_DPAD_LEFT);
						if (ev.value >  8000) g_lx_js[i].state.buttons |= (1u << EGFX_GP_BTN_DPAD_RIGHT);
						break;
					case 7:
						g_lx_js[i].state.buttons &= ~((1u << EGFX_GP_BTN_DPAD_UP) | (1u << EGFX_GP_BTN_DPAD_DOWN));
						if (ev.value < -8000) g_lx_js[i].state.buttons |= (1u << EGFX_GP_BTN_DPAD_UP);
						if (ev.value >  8000) g_lx_js[i].state.buttons |= (1u << EGFX_GP_BTN_DPAD_DOWN);
						break;
					default:
						break;
					}
				}
			} else if (r < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
				break;
			} else {
				lx_js_close_slot(i);
				break;
			}
		}
		if (g_lx_js[i].fd >= 0)
			out[i] = g_lx_js[i].state;
	}
}
