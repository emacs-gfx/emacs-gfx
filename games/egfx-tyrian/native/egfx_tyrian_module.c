/* egfx_tyrian_module.c --- Native OpenTyrian vertical shoot-'em-up provider for egfx ABI v3  -*- c-file-style: "linux" -*-

   Embeds pure-C GPLv2 OpenTyrian (v2.1.20260913) directly behind `egfx_abi.h`
   v3 with zero external SDL2 dependency:
     - Crisp 320x200 VGA pixel-upload presentation via egfx Metal / D3D11 / Vulkan
     - Authentic AdLib OPL2 FM music + digital SFX via shared `packages/egfx-audio`
     - Canonical USB HID keyboard + remappable `egfx-game-keys` + text input
     - Native mouse & Gamepad (`EGFX_GP_BTN_*` + left stick) support
     - `setjmp`/`longjmp` safety barrier so `exit()` never terminates Emacs
     - Pause-compensated virtual clock + zero-CPU instant re-attachable pause

   Copyright (C) 2026  Emacs GFX contributors
   SPDX-License-Identifier: GPL-2.0-or-later */

#ifndef _WIN32
#  ifndef _POSIX_C_SOURCE
#    define _POSIX_C_SOURCE 200809L
#  endif
#endif

#include <emacs-module.h>

#include "egfx_tyrian_bridge.h"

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
#  include <direct.h>
typedef CRITICAL_SECTION tyr_mutex_t;
typedef CONDITION_VARIABLE tyr_cond_t;
typedef HANDLE tyr_thread_t;
static inline void tyr_mu_init (tyr_mutex_t *m)        { InitializeCriticalSection(m); }
static inline void tyr_mu_lock (tyr_mutex_t *m)        { EnterCriticalSection(m); }
static inline void tyr_mu_unlock (tyr_mutex_t *m)      { LeaveCriticalSection(m); }
static inline void tyr_cond_init (tyr_cond_t *c)       { InitializeConditionVariable(c); }
static inline void tyr_cond_signal (tyr_cond_t *c)     { WakeAllConditionVariable(c); }
static inline void tyr_cond_wait (tyr_cond_t *c, tyr_mutex_t *m) { SleepConditionVariableCS(c, m, 100); }
static void tyr_sleep_ms_impl (uint32_t ms)            { Sleep((DWORD) (ms > 0 ? ms : 1)); }
static double tyr_fallback_now_sec (void)
{
	static LARGE_INTEGER freq = {0};
	LARGE_INTEGER c;
	if (freq.QuadPart == 0) QueryPerformanceFrequency(&freq);
	QueryPerformanceCounter(&c);
	return freq.QuadPart ? (double) c.QuadPart / (double) freq.QuadPart : 0.0;
}
#else
#  include <pthread.h>
#  include <sys/stat.h>
#  include <time.h>
#  include <unistd.h>
typedef pthread_mutex_t tyr_mutex_t;
typedef pthread_cond_t tyr_cond_t;
typedef pthread_t tyr_thread_t;
static inline void tyr_mu_init (tyr_mutex_t *m)        { pthread_mutex_init(m, NULL); }
static inline void tyr_mu_lock (tyr_mutex_t *m)        { pthread_mutex_lock(m); }
static inline void tyr_mu_unlock (tyr_mutex_t *m)      { pthread_mutex_unlock(m); }
static inline void tyr_cond_init (tyr_cond_t *c)       { pthread_cond_init(c, NULL); }
static inline void tyr_cond_signal (tyr_cond_t *c)     { pthread_cond_broadcast(c); }
static inline void tyr_cond_wait (tyr_cond_t *c, tyr_mutex_t *m)
{
	struct timespec ts;
	clock_gettime(CLOCK_REALTIME, &ts);
	ts.tv_nsec += 100000000L;
	if (ts.tv_nsec >= 1000000000L) {
		ts.tv_sec += 1;
		ts.tv_nsec -= 1000000000L;
	}
	pthread_cond_timedwait(c, m, &ts);
}
static void tyr_sleep_ms_impl (uint32_t ms)
{
	if (ms == 0u) ms = 1u;
	struct timespec ts;
	ts.tv_sec = ms / 1000u;
	ts.tv_nsec = (long) (ms % 1000u) * 1000000L;
	nanosleep(&ts, NULL);
}
static double tyr_fallback_now_sec (void)
{
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (double) ts.tv_sec + (double) ts.tv_nsec * 1e-9;
}
#endif

int plugin_is_GPL_compatible;

#define EGFX_TYRIAN_NATIVE_VERSION 1
#define TYRIAN_EVQ_CAP 512

/* Entry point in vendored opentyrian/opentyr.c (compiled with -Dmain=opentyrian_main). */
extern int opentyrian_main (int argc, char *argv[]);
extern const char *customDataDirPath;

typedef struct {
	bool inited;
	tyr_mutex_t mu;
	tyr_cond_t  pause_cv;
	tyr_mutex_t ev_mu;
	tyr_thread_t thread;
	bool thread_started;

	egfx_surface_t *surf;
	const egfx_host_api_t *host;
	bool detaching;
	atomic_int host_inflight;

	atomic_int stop_thread;
	atomic_int visible;
	atomic_int paused;
	atomic_int engine_booted;
	atomic_int engine_failed;
	atomic_int engine_exited;
	atomic_int want_boot;
	atomic_int fps_milli;
	atomic_int text_input;
	atomic_uint_fast64_t frame_gen;
	atomic_uint_fast64_t presented_gen;

	char data_dir[1024];
	char save_dir[1024];
	char fatal_msg[512];

	bool muted_pref;
	float volume_pref;

	/* Cached last presented RGBA8 frame (supports instant re-attach & any scaler size). */
	uint8_t *rgba_buf;
	size_t rgba_cap;
	int frame_w;
	int frame_h;
	bool has_frame;

	/* Surface geometry (updated on resize) */
	int surf_phys_w;
	int surf_phys_h;
	double surf_scale;

	/* FPS & periodic stats event tracking (worker thread only) */
	double fps_win_sec;
	int fps_frames;
	double last_stats_emit;

	/* Delayed key-up slot for synthetic menu-key / pulse-key (protected by ev_mu) */
	SDL_Scancode pending_up_sc;
	double pending_up_at;

	/* SDL event ring queue (protected by ev_mu) */
	SDL_Event evq[TYRIAN_EVQ_CAP];
	int evq_head;
	int evq_tail;

	/* Dynamic HID -> SDL_Scancode map (protected by ev_mu) */
	SDL_Scancode hid_map[256];
	bool hid_map_inited;

	/* Gamepad axis digital edge state (protected by ev_mu) */
	bool gp_left;
	bool gp_right;
	bool gp_up;
	bool gp_down;

	/* Worker thread safety barrier */
	jmp_buf exit_jmp;
	bool jmp_armed;
	int exit_code;
} tyrian_singleton_t;

static tyrian_singleton_t g_tyr;

typedef struct {
	bool active_owner;
} tyrian_surface_handle_t;

static void
tyr_ensure_init (void)
{
	if (!g_tyr.inited) {
		memset(&g_tyr, 0, sizeof g_tyr);
		tyr_mu_init(&g_tyr.mu);
		tyr_cond_init(&g_tyr.pause_cv);
		tyr_mu_init(&g_tyr.ev_mu);
		atomic_init(&g_tyr.host_inflight, 0);
		atomic_init(&g_tyr.stop_thread, 0);
		atomic_init(&g_tyr.visible, 1);
		atomic_init(&g_tyr.paused, 0);
		atomic_init(&g_tyr.engine_booted, 0);
		atomic_init(&g_tyr.engine_failed, 0);
		atomic_init(&g_tyr.engine_exited, 0);
		atomic_init(&g_tyr.want_boot, 0);
		atomic_init(&g_tyr.fps_milli, 0);
		atomic_init(&g_tyr.text_input, 0);
		atomic_init(&g_tyr.frame_gen, 0u);
		atomic_init(&g_tyr.presented_gen, 0u);
		g_tyr.volume_pref = 0.8f;
		g_tyr.frame_w = 320;
		g_tyr.frame_h = 200;
		g_tyr.surf_phys_w = 960;
		g_tyr.surf_phys_h = 600;
		g_tyr.surf_scale = 1.0;
		g_tyr.inited = true;
	}
}

/* -------------------------------------------------------------------------
   Bridge Callbacks Called by egfx_tyrian_shim.c & OpenTyrian
   ------------------------------------------------------------------------- */

double
egfx_tyrian_now_sec (void)
{
	const egfx_host_api_t *h = NULL;
	tyr_mu_lock(&g_tyr.mu);
	h = g_tyr.host;
	tyr_mu_unlock(&g_tyr.mu);
	if (h && h->now_sec)
		return h->now_sec();
	return tyr_fallback_now_sec();
}

bool
egfx_tyrian_is_paused (void)
{
	return atomic_load_explicit(&g_tyr.paused, memory_order_acquire) != 0
		|| atomic_load_explicit(&g_tyr.visible, memory_order_acquire) == 0;
}

bool
egfx_tyrian_should_stop (void)
{
	return atomic_load_explicit(&g_tyr.stop_thread, memory_order_acquire) != 0;
}

void
egfx_tyrian_wait_while_paused (void)
{
	tyr_mu_lock(&g_tyr.mu);
	while ((atomic_load_explicit(&g_tyr.paused, memory_order_acquire) != 0
	        || atomic_load_explicit(&g_tyr.visible, memory_order_acquire) == 0)
	       && !atomic_load_explicit(&g_tyr.stop_thread, memory_order_acquire)) {
		tyr_cond_wait(&g_tyr.pause_cv, &g_tyr.mu);
	}
	tyr_mu_unlock(&g_tyr.mu);
}

void
egfx_tyrian_sleep_ms (uint32_t ms)
{
	tyr_sleep_ms_impl(ms);
}

void
egfx_tyrian_get_save_dir (char *buf, size_t cap)
{
	if (!buf || cap == 0u) return;
	tyr_mu_lock(&g_tyr.mu);
	snprintf(buf, cap, "%s", g_tyr.save_dir);
	tyr_mu_unlock(&g_tyr.mu);
}

void
egfx_tyrian_record_fatal (const char *msg)
{
	if (!msg) return;
	tyr_mu_lock(&g_tyr.mu);
	snprintf(g_tyr.fatal_msg, sizeof g_tyr.fatal_msg, "%s", msg);
	tyr_mu_unlock(&g_tyr.mu);
}

void
egfx_tyrian_get_window_size (int *out_w, int *out_h)
{
	tyr_mu_lock(&g_tyr.mu);
	if (out_w) *out_w = g_tyr.frame_w > 0 ? g_tyr.frame_w : 320;
	if (out_h) *out_h = g_tyr.frame_h > 0 ? g_tyr.frame_h : 200;
	tyr_mu_unlock(&g_tyr.mu);
}

void
egfx_tyrian_set_text_input (bool active)
{
	atomic_store_explicit(&g_tyr.text_input, active ? 1 : 0, memory_order_release);
}

bool
egfx_tyrian_text_input_active (void)
{
	return atomic_load_explicit(&g_tyr.text_input, memory_order_acquire) != 0;
}

void
egfx_tyrian_enqueue_event (const SDL_Event *ev)
{
	if (!ev) return;
	tyr_mu_lock(&g_tyr.ev_mu);
	int next = (g_tyr.evq_tail + 1) % TYRIAN_EVQ_CAP;
	if (next != g_tyr.evq_head) {
		g_tyr.evq[g_tyr.evq_tail] = *ev;
		g_tyr.evq_tail = next;
	}
	tyr_mu_unlock(&g_tyr.ev_mu);
}

bool
egfx_tyrian_dequeue_event (SDL_Event *out_ev)
{
	if (!out_ev) return false;
	tyr_mu_lock(&g_tyr.ev_mu);
	if (g_tyr.pending_up_sc != SDL_SCANCODE_UNKNOWN
	    && egfx_tyrian_now_sec() >= g_tyr.pending_up_at) {
		SDL_Scancode sc = g_tyr.pending_up_sc;
		g_tyr.pending_up_sc = SDL_SCANCODE_UNKNOWN;
		g_tyr.pending_up_at = 0.0;
		memset(out_ev, 0, sizeof *out_ev);
		out_ev->type = SDL_KEYUP;
		out_ev->key.state = SDL_RELEASED;
		out_ev->key.keysym.scancode = sc;
		out_ev->key.keysym.sym = egfx_tyrian_scancode_to_keycode(sc);
		tyr_mu_unlock(&g_tyr.ev_mu);
		return true;
	}
	if (g_tyr.evq_head == g_tyr.evq_tail) {
		tyr_mu_unlock(&g_tyr.ev_mu);
		return false;
	}
	*out_ev = g_tyr.evq[g_tyr.evq_head];
	g_tyr.evq_head = (g_tyr.evq_head + 1) % TYRIAN_EVQ_CAP;
	tyr_mu_unlock(&g_tyr.ev_mu);
	return true;
}

void
egfx_tyrian_exit (int code)
{
	g_tyr.exit_code = code;
	if (g_tyr.jmp_armed)
		longjmp(g_tyr.exit_jmp, (code == 0) ? 1 : 2);
	/* Should never happen outside worker thread; never terminate Emacs. */
	for (;;)
		tyr_sleep_ms_impl(1000u);
}

int
egfx_tyrian_atexit (void (*func)(void))
{
	(void) func;
	return 0;
}

void
egfx_tyrian_present_rgb0 (const uint32_t *rgb0_pixels, int width, int height)
{
	if (!rgb0_pixels || width <= 0 || height <= 0)
		return;
	size_t n = (size_t) width * (size_t) height;
	size_t bytes = n * 4u;

	if (bytes > g_tyr.rgba_cap) {
		uint8_t *nb = (uint8_t *) realloc(g_tyr.rgba_buf, bytes);
		if (!nb) return;
		g_tyr.rgba_buf = nb;
		g_tyr.rgba_cap = bytes;
	}
	uint32_t *dst = (uint32_t *) g_tyr.rgba_buf;
	for (size_t i = 0; i < n; i++)
		dst[i] = rgb0_pixels[i] | 0xFF000000u;

	g_tyr.frame_w = width;
	g_tyr.frame_h = height;
	g_tyr.has_frame = true;

	if (!atomic_load_explicit(&g_tyr.engine_booted, memory_order_acquire))
		atomic_store_explicit(&g_tyr.engine_booted, 1, memory_order_release);

	/* FPS meter */
	double now = egfx_tyrian_now_sec();
	if (g_tyr.fps_win_sec <= 0.0)
		g_tyr.fps_win_sec = now;
	g_tyr.fps_frames++;
	if (now - g_tyr.fps_win_sec >= 0.5) {
		double fps = (double) g_tyr.fps_frames / (now - g_tyr.fps_win_sec);
		atomic_store_explicit(&g_tyr.fps_milli, (int) llround(fps * 1000.0), memory_order_relaxed);
		g_tyr.fps_frames = 0;
		g_tyr.fps_win_sec = now;
	}

	/* Acquire inflight token without holding mutex across host->request_redraw! */
	egfx_surface_t *surf = NULL;
	const egfx_host_api_t *host = NULL;
	bool emit_stats = false;
	double stats_fps = 0.0;
	bool stats_paused = false;
	bool stats_muted = false;
	tyr_mu_lock(&g_tyr.mu);
	if (g_tyr.surf && g_tyr.host && !g_tyr.detaching) {
		surf = g_tyr.surf;
		host = g_tyr.host;
		atomic_fetch_add_explicit(&g_tyr.host_inflight, 1, memory_order_acq_rel);
		if (now - g_tyr.last_stats_emit >= 1.0) {
			g_tyr.last_stats_emit = now;
			emit_stats = true;
			stats_fps = (double) atomic_load_explicit(&g_tyr.fps_milli, memory_order_relaxed) / 1000.0;
			stats_paused = atomic_load_explicit(&g_tyr.paused, memory_order_relaxed) != 0;
			stats_muted = g_tyr.muted_pref;
		}
	}
	tyr_mu_unlock(&g_tyr.mu);

	if (surf && host) {
		if (host->upload_pixels) {
			host->upload_pixels(surf, g_tyr.rgba_buf, width, height,
			                    width * 4, EGFX_PIXEL_RGBA8);
		}
		atomic_fetch_add_explicit(&g_tyr.frame_gen, 1u, memory_order_release);
		if (host->request_redraw)
			host->request_redraw(surf);
		if (emit_stats && host->emit_event) {
			egfx_kv_t kvs[3];
			memset(kvs, 0, sizeof kvs);
			kvs[0].key = "fps";    kvs[0].value.kind = EGFX_VAL_DOUBLE; kvs[0].value.as.d = stats_fps;
			kvs[1].key = "paused"; kvs[1].value.kind = EGFX_VAL_BOOL;   kvs[1].value.as.b = stats_paused;
			kvs[2].key = "muted";  kvs[2].value.kind = EGFX_VAL_BOOL;   kvs[2].value.as.b = stats_muted;
			host->emit_event(surf, "stats", kvs, 3u);
		}
		atomic_fetch_sub_explicit(&g_tyr.host_inflight, 1, memory_order_acq_rel);
	}
}

/* -------------------------------------------------------------------------
   HID Keymap & Input Translation
   ------------------------------------------------------------------------- */

static void
tyr_init_default_keymap_locked (void)
{
	for (int i = 0; i < 256; i++)
		g_tyr.hid_map[i] = (SDL_Scancode) i;
	/* Bare ESC returns OS focus to Emacs; map Grave (`) to Tyrian's in-game Escape/Menu. */
	g_tyr.hid_map[EGFX_KEY_GRAVE] = SDL_SCANCODE_ESCAPE;
	g_tyr.hid_map_inited = true;
}

static SDL_Scancode
tyr_action_to_scancode (const char *act)
{
	if (!act) return SDL_SCANCODE_UNKNOWN;
	if (strcmp(act, "up") == 0)             return SDL_SCANCODE_UP;
	if (strcmp(act, "down") == 0)           return SDL_SCANCODE_DOWN;
	if (strcmp(act, "left") == 0)           return SDL_SCANCODE_LEFT;
	if (strcmp(act, "right") == 0)          return SDL_SCANCODE_RIGHT;
	if (strcmp(act, "fire") == 0)           return SDL_SCANCODE_SPACE;
	if (strcmp(act, "change-fire") == 0)    return SDL_SCANCODE_RETURN;
	if (strcmp(act, "left-sidekick") == 0)  return SDL_SCANCODE_LCTRL;
	if (strcmp(act, "right-sidekick") == 0) return SDL_SCANCODE_LALT;
	if (strcmp(act, "menu") == 0)           return SDL_SCANCODE_ESCAPE;
	return SDL_SCANCODE_UNKNOWN;
}

static void
tyr_apply_keymap (const char *spec)
{
	tyr_mu_lock(&g_tyr.ev_mu);
	tyr_init_default_keymap_locked();
	if (spec && spec[0]) {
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
			const char *act_start = end1 + 1;
			const char *act_end = act_start;
			while (*act_end && *act_end != ',' && *act_end != ';' && *act_end != ' ')
				act_end++;
			char act[64];
			size_t alen = (size_t) (act_end - act_start);
			if (alen >= sizeof act) alen = sizeof(act) - 1u;
			memcpy(act, act_start, alen);
			act[alen] = '\0';
			SDL_Scancode sc = tyr_action_to_scancode(act);
			if (sc != SDL_SCANCODE_UNKNOWN && hid >= 0 && hid < 256)
				g_tyr.hid_map[hid] = sc;
			p = act_end;
		}
	}
	tyr_mu_unlock(&g_tyr.ev_mu);
}

static Uint16
tyr_mods_to_sdl (uint32_t m)
{
	Uint16 r = KMOD_NONE;
	if (m & EGFX_MOD_SHIFT) r |= KMOD_SHIFT;
	if (m & EGFX_MOD_CTRL)  r |= KMOD_CTRL;
	if (m & EGFX_MOD_ALT)   r |= KMOD_ALT;
	if (m & EGFX_MOD_SUPER) r |= KMOD_GUI;
	return r;
}

static void
tyr_push_scancode (bool down, SDL_Scancode sc, Uint16 mod, Uint8 repeat)
{
	if (sc == SDL_SCANCODE_UNKNOWN) return;
	SDL_Event ev;
	memset(&ev, 0, sizeof ev);
	ev.type = down ? SDL_KEYDOWN : SDL_KEYUP;
	ev.key.state = down ? SDL_PRESSED : SDL_RELEASED;
	ev.key.repeat = repeat;
	ev.key.keysym.scancode = sc;
	ev.key.keysym.sym = egfx_tyrian_scancode_to_keycode(sc);
	ev.key.keysym.mod = mod;
	egfx_tyrian_enqueue_event(&ev);
}

static void
tyr_map_surface_pointer (double lx, double ly, Sint32 *out_x, Sint32 *out_y)
{
	egfx_surface_t *surf = NULL;
	const egfx_host_api_t *host = NULL;
	int fw = 320, fh = 200;
	int pw = 960, ph = 600;
	double sc = 1.0;

	tyr_mu_lock(&g_tyr.mu);
	surf = g_tyr.surf;
	host = g_tyr.host;
	fw = g_tyr.frame_w > 0 ? g_tyr.frame_w : 320;
	fh = g_tyr.frame_h > 0 ? g_tyr.frame_h : 200;
	pw = g_tyr.surf_phys_w > 0 ? g_tyr.surf_phys_w : 960;
	ph = g_tyr.surf_phys_h > 0 ? g_tyr.surf_phys_h : 600;
	sc = g_tyr.surf_scale > 0.0 ? g_tyr.surf_scale : 1.0;
	tyr_mu_unlock(&g_tyr.mu);

	egfx_fit_mode_t fit = EGFX_FIT_CONTAIN;
	if (surf && host && host->get_surface_state) {
		egfx_surface_state_t st;
		memset(&st, 0, sizeof st);
		host->get_surface_state(surf, &st);
		if (st.phys_w > 0 && st.phys_h > 0) {
			pw = st.phys_w;
			ph = st.phys_h;
		}
		if (st.scale > 0.0) sc = st.scale;
		fit = st.fit_mode;
	}

	double lw = (double) pw / sc;
	double lh = (double) ph / sc;
	double rx = 0.0, ry = 0.0, rw = lw, rh = lh;
	if (fit == EGFX_FIT_CONTAIN || fit == EGFX_FIT_INTEGER) {
		double aspect = (double) fw / (double) fh;
		if (lw / lh > aspect) {
			rw = lh * aspect;
			rx = (lw - rw) * 0.5;
		} else {
			rh = lw / aspect;
			ry = (lh - rh) * 0.5;
		}
	}
	double nx = (rw > 0.0) ? ((lx - rx) / rw) : 0.0;
	double ny = (rh > 0.0) ? ((ly - ry) / rh) : 0.0;
	if (nx < 0.0) nx = 0.0;
	if (nx > 1.0) nx = 1.0;
	if (ny < 0.0) ny = 0.0;
	if (ny > 1.0) ny = 1.0;
	*out_x = (Sint32) llround(nx * (double) (fw - 1));
	*out_y = (Sint32) llround(ny * (double) (fh - 1));
}

/* -------------------------------------------------------------------------
   Portable Save/Config Bootstrap Helper
   ------------------------------------------------------------------------- */

static void
tyr_ensure_portable_cfg (const char *save_dir)
{
	if (!save_dir || !save_dir[0])
		return;
#ifdef _WIN32
	(void) _mkdir(save_dir);
#else
	(void) mkdir(save_dir, 0755);
#endif
	char cfg_path[1200];
	snprintf(cfg_path, sizeof cfg_path, "%s/opentyrian.cfg", save_dir);
	FILE *f = fopen(cfg_path, "rb");
	if (f) {
		fclose(f);
		return;
	}
	/* Seed crisp native 320x200 VGA output so egfx GPU handles HiDPI scaling. */
	f = fopen(cfg_path, "wb");
	if (f) {
		fputs("section 'video'\n\titem 'fullscreen' '-1'\n\titem 'scaler' 'None'\n\titem 'scaling_mode' 'Fit 8:5'\n\n", f);
		fclose(f);
	}
}

/* -------------------------------------------------------------------------
   OpenTyrian Worker Thread
   ------------------------------------------------------------------------- */

#ifdef _WIN32
static DWORD WINAPI
#else
static void *
#endif
tyrian_worker_fn (void *arg)
{
	(void) arg;
	while (!atomic_load_explicit(&g_tyr.stop_thread, memory_order_acquire)) {
		if (!atomic_load_explicit(&g_tyr.want_boot, memory_order_acquire)) {
			tyr_mu_lock(&g_tyr.mu);
			if (!atomic_load_explicit(&g_tyr.want_boot, memory_order_acquire)
			    && !atomic_load_explicit(&g_tyr.stop_thread, memory_order_acquire)) {
				tyr_cond_wait(&g_tyr.pause_cv, &g_tyr.mu);
			}
			tyr_mu_unlock(&g_tyr.mu);
			continue;
		}

		atomic_store_explicit(&g_tyr.want_boot, 0, memory_order_release);
		atomic_store_explicit(&g_tyr.engine_failed, 0, memory_order_release);
		atomic_store_explicit(&g_tyr.engine_exited, 0, memory_order_release);

		static char data_dir_copy[1024];
		tyr_mu_lock(&g_tyr.mu);
		snprintf(data_dir_copy, sizeof data_dir_copy, "%s", g_tyr.data_dir);
		tyr_ensure_portable_cfg(g_tyr.save_dir);
		tyr_mu_unlock(&g_tyr.mu);

		customDataDirPath = data_dir_copy;
		char prog_name[] = "opentyrian";
		char flag_noxmas[] = "-x";
		char *argv[3] = { prog_name, flag_noxmas, NULL };

		/* Focus gained so OpenTyrian accepts keyboard + mouse immediately. */
		SDL_Event fev;
		memset(&fev, 0, sizeof fev);
		fev.type = SDL_WINDOWEVENT;
		fev.window.event = SDL_WINDOWEVENT_FOCUS_GAINED;
		egfx_tyrian_enqueue_event(&fev);

		g_tyr.jmp_armed = true;
		int j = setjmp(g_tyr.exit_jmp);
		if (j == 0) {
			int rc = opentyrian_main(2, argv);
			g_tyr.jmp_armed = false;
			if (rc != 0) {
				tyr_mu_lock(&g_tyr.mu);
				if (!g_tyr.fatal_msg[0])
					snprintf(g_tyr.fatal_msg, sizeof g_tyr.fatal_msg,
					         "OpenTyrian failed to initialize (code %d)", rc);
				tyr_mu_unlock(&g_tyr.mu);
				atomic_store_explicit(&g_tyr.engine_failed, 1, memory_order_release);
			} else {
				atomic_store_explicit(&g_tyr.engine_exited, 1, memory_order_release);
			}
		} else {
			g_tyr.jmp_armed = false;
			if (j == 2 && !atomic_load_explicit(&g_tyr.stop_thread, memory_order_acquire)) {
				tyr_mu_lock(&g_tyr.mu);
				if (!g_tyr.fatal_msg[0])
					snprintf(g_tyr.fatal_msg, sizeof g_tyr.fatal_msg,
					         "OpenTyrian exited with error code %d", g_tyr.exit_code);
				tyr_mu_unlock(&g_tyr.mu);
				atomic_store_explicit(&g_tyr.engine_failed, 1, memory_order_release);
			} else {
				atomic_store_explicit(&g_tyr.engine_exited, 1, memory_order_release);
			}
		}
		egfx_tyrian_audio_suspend();
		atomic_store_explicit(&g_tyr.engine_booted, 0, memory_order_release);

		/* Notify Emacs when user chose Quit from inside Tyrian's menu. */
		if (atomic_load_explicit(&g_tyr.engine_exited, memory_order_acquire)
		    && !atomic_load_explicit(&g_tyr.stop_thread, memory_order_acquire)) {
			egfx_surface_t *surf = NULL;
			const egfx_host_api_t *host = NULL;
			tyr_mu_lock(&g_tyr.mu);
			if (g_tyr.surf && g_tyr.host && !g_tyr.detaching) {
				surf = g_tyr.surf;
				host = g_tyr.host;
				atomic_fetch_add_explicit(&g_tyr.host_inflight, 1, memory_order_acq_rel);
			}
			tyr_mu_unlock(&g_tyr.mu);
			if (surf && host && host->emit_event) {
				host->emit_event(surf, "tyrian-quit", NULL, 0u);
			}
			if (surf && host)
				atomic_fetch_sub_explicit(&g_tyr.host_inflight, 1, memory_order_acq_rel);
		}
	}

#ifdef _WIN32
	return 0;
#else
	return NULL;
#endif
}

/* -------------------------------------------------------------------------
   egfx Provider Vtable Implementation
   ------------------------------------------------------------------------- */

static void *
tyrian_create (egfx_surface_t *surf, const egfx_host_api_t *host,
               const egfx_gpu_desc_t *gpu, const char *init_args)
{
	(void) gpu; (void) init_args;
	tyr_ensure_init();
	tyrian_surface_handle_t *h = (tyrian_surface_handle_t *) calloc(1u, sizeof *h);
	if (!h) return NULL;

	tyr_mu_lock(&g_tyr.mu);
	g_tyr.surf = surf;
	g_tyr.host = host;
	g_tyr.detaching = false;
	atomic_store_explicit(&g_tyr.visible, 1, memory_order_release);
	atomic_store_explicit(&g_tyr.stop_thread, 0, memory_order_release);
	if (!g_tyr.thread_started) {
#ifdef _WIN32
		g_tyr.thread = CreateThread(NULL, 0, tyrian_worker_fn, NULL, 0, NULL);
		g_tyr.thread_started = (g_tyr.thread != NULL);
#else
		g_tyr.thread_started = (pthread_create(&g_tyr.thread, NULL, tyrian_worker_fn, NULL) == 0);
#endif
	}
	tyr_cond_signal(&g_tyr.pause_cv);
	tyr_mu_unlock(&g_tyr.mu);

	tyr_mu_lock(&g_tyr.ev_mu);
	if (!g_tyr.hid_map_inited)
		tyr_init_default_keymap_locked();
	tyr_mu_unlock(&g_tyr.ev_mu);

	h->active_owner = true;
	return h;
}

static void
tyrian_resize (void *user, int phys_w, int phys_h, double scale)
{
	(void) user;
	tyr_mu_lock(&g_tyr.mu);
	if (phys_w > 0) g_tyr.surf_phys_w = phys_w;
	if (phys_h > 0) g_tyr.surf_phys_h = phys_h;
	if (scale > 0.0) g_tyr.surf_scale = scale;
	tyr_mu_unlock(&g_tyr.mu);
}

static bool
tyrian_needs_redraw (void *user)
{
	(void) user;
	return atomic_load_explicit(&g_tyr.frame_gen, memory_order_acquire)
		!= atomic_load_explicit(&g_tyr.presented_gen, memory_order_relaxed);
}

static bool
tyrian_render (void *user, int phys_w, int phys_h, bool visible)
{
	(void) user; (void) phys_w; (void) phys_h;
	int prev = atomic_exchange_explicit(&g_tyr.visible, visible ? 1 : 0, memory_order_acq_rel);
	if (!visible && prev != 0) {
		egfx_tyrian_audio_set_host_paused(true);
	} else if (visible && prev == 0) {
		if (!atomic_load_explicit(&g_tyr.paused, memory_order_acquire))
			egfx_tyrian_audio_resume_if_open();
		tyr_cond_signal(&g_tyr.pause_cv);
	}
	if (visible) {
		uint64_t g = atomic_load_explicit(&g_tyr.frame_gen, memory_order_acquire);
		atomic_store_explicit(&g_tyr.presented_gen, g, memory_order_release);
	}
	return false; /* Let egfx L0 blitter present with :fit and :pixel-filter */
}

static void
tyrian_on_input (void *user, const egfx_input_event_t *ev)
{
	(void) user;
	if (!ev) return;

	switch (ev->type) {
	case EGFX_EV_KEY_DOWN:
	case EGFX_EV_KEY_UP: {
		bool down = (ev->type == EGFX_EV_KEY_DOWN);
		SDL_Scancode sc = SDL_SCANCODE_UNKNOWN;
		bool text_active = egfx_tyrian_text_input_active();
		tyr_mu_lock(&g_tyr.ev_mu);
		if (!g_tyr.hid_map_inited)
			tyr_init_default_keymap_locked();
		if (ev->code < 256u) {
			/* During text input (save/high-score names), use raw unmapped keys. */
			sc = text_active ? (SDL_Scancode) ev->code : g_tyr.hid_map[ev->code];
		}
		tyr_mu_unlock(&g_tyr.ev_mu);
		if (sc != SDL_SCANCODE_UNKNOWN)
			tyr_push_scancode(down, sc, tyr_mods_to_sdl(ev->modifiers), (Uint8) (ev->clicks > 0u));
		if (down && text_active && ev->key_utf8[0] != '\0') {
			unsigned char c0 = (unsigned char) ev->key_utf8[0];
			if (c0 >= 0x20u && c0 != 0x7Fu) {
				SDL_Event tev;
				memset(&tev, 0, sizeof tev);
				tev.type = SDL_TEXTINPUT;
				SDL_strlcpy(tev.text.text, ev->key_utf8, sizeof tev.text.text);
				egfx_tyrian_enqueue_event(&tev);
			}
		}
		break;
	}
	case EGFX_EV_POINTER_MOVE: {
		Sint32 mx = 0, my = 0;
		tyr_map_surface_pointer(ev->x, ev->y, &mx, &my);
		SDL_Event mev;
		memset(&mev, 0, sizeof mev);
		mev.type = SDL_MOUSEMOTION;
		mev.motion.x = mx;
		mev.motion.y = my;
		mev.motion.xrel = (Sint32) llround(ev->dx);
		mev.motion.yrel = (Sint32) llround(ev->dy);
		egfx_tyrian_enqueue_event(&mev);
		break;
	}
	case EGFX_EV_POINTER_DOWN:
	case EGFX_EV_POINTER_UP: {
		Uint8 btn = 0;
		if (ev->code == 1u) btn = SDL_BUTTON_LEFT;
		else if (ev->code == 3u) btn = SDL_BUTTON_RIGHT;
		else if (ev->code == 2u) btn = SDL_BUTTON_MIDDLE;
		if (btn) {
			Sint32 mx = 0, my = 0;
			tyr_map_surface_pointer(ev->x, ev->y, &mx, &my);
			SDL_Event bev;
			memset(&bev, 0, sizeof bev);
			bev.type = (ev->type == EGFX_EV_POINTER_DOWN) ? SDL_MOUSEBUTTONDOWN : SDL_MOUSEBUTTONUP;
			bev.button.button = btn;
			bev.button.state = (ev->type == EGFX_EV_POINTER_DOWN) ? SDL_PRESSED : SDL_RELEASED;
			bev.button.x = mx;
			bev.button.y = my;
			egfx_tyrian_enqueue_event(&bev);
		}
		break;
	}
	case EGFX_EV_GAMEPAD_BUTTON_DOWN:
	case EGFX_EV_GAMEPAD_BUTTON_UP: {
		bool down = (ev->type == EGFX_EV_GAMEPAD_BUTTON_DOWN);
		SDL_Scancode sc = SDL_SCANCODE_UNKNOWN;
		switch (ev->code) {
		case EGFX_GP_BTN_DPAD_UP:    sc = SDL_SCANCODE_UP; break;
		case EGFX_GP_BTN_DPAD_DOWN:  sc = SDL_SCANCODE_DOWN; break;
		case EGFX_GP_BTN_DPAD_LEFT:  sc = SDL_SCANCODE_LEFT; break;
		case EGFX_GP_BTN_DPAD_RIGHT: sc = SDL_SCANCODE_RIGHT; break;
		case EGFX_GP_BTN_SOUTH:
		case EGFX_GP_BTN_R2:         sc = SDL_SCANCODE_SPACE; break;
		case EGFX_GP_BTN_EAST:       sc = SDL_SCANCODE_RETURN; break;
		case EGFX_GP_BTN_WEST:
		case EGFX_GP_BTN_L1:         sc = SDL_SCANCODE_LCTRL; break;
		case EGFX_GP_BTN_NORTH:
		case EGFX_GP_BTN_R1:         sc = SDL_SCANCODE_LALT; break;
		case EGFX_GP_BTN_START:      sc = SDL_SCANCODE_RETURN; break;
		case EGFX_GP_BTN_SELECT:     sc = SDL_SCANCODE_ESCAPE; break;
		default: break;
		}
		if (sc != SDL_SCANCODE_UNKNOWN)
			tyr_push_scancode(down, sc, KMOD_NONE, 0);
		break;
	}
	case EGFX_EV_GAMEPAD_AXIS: {
		double v = ev->x;
		const double dz = 0.35;
		bool emit_l = false, val_l = false;
		bool emit_r = false, val_r = false;
		bool emit_u = false, val_u = false;
		bool emit_d = false, val_d = false;
		tyr_mu_lock(&g_tyr.ev_mu);
		if (ev->code == EGFX_GP_AXIS_LEFT_X) {
			bool nl = (v < -dz), nr = (v > dz);
			if (nl != g_tyr.gp_left)  { g_tyr.gp_left = nl;  emit_l = true; val_l = nl; }
			if (nr != g_tyr.gp_right) { g_tyr.gp_right = nr; emit_r = true; val_r = nr; }
		} else if (ev->code == EGFX_GP_AXIS_LEFT_Y) {
			bool nu = (v < -dz), nd = (v > dz);
			if (nu != g_tyr.gp_up)   { g_tyr.gp_up = nu;   emit_u = true; val_u = nu; }
			if (nd != g_tyr.gp_down) { g_tyr.gp_down = nd; emit_d = true; val_d = nd; }
		}
		tyr_mu_unlock(&g_tyr.ev_mu);
		if (emit_l) tyr_push_scancode(val_l, SDL_SCANCODE_LEFT, KMOD_NONE, 0);
		if (emit_r) tyr_push_scancode(val_r, SDL_SCANCODE_RIGHT, KMOD_NONE, 0);
		if (emit_u) tyr_push_scancode(val_u, SDL_SCANCODE_UP, KMOD_NONE, 0);
		if (emit_d) tyr_push_scancode(val_d, SDL_SCANCODE_DOWN, KMOD_NONE, 0);
		break;
	}
	case EGFX_EV_FOCUS_IN: {
		SDL_Event fev;
		memset(&fev, 0, sizeof fev);
		fev.type = SDL_WINDOWEVENT;
		fev.window.event = SDL_WINDOWEVENT_FOCUS_GAINED;
		egfx_tyrian_enqueue_event(&fev);
		break;
	}
	case EGFX_EV_FOCUS_OUT: {
		SDL_Event fev;
		memset(&fev, 0, sizeof fev);
		fev.type = SDL_WINDOWEVENT;
		fev.window.event = SDL_WINDOWEVENT_FOCUS_LOST;
		egfx_tyrian_enqueue_event(&fev);
		break;
	}
	default:
		break;
	}
}

static const char *
tyr_arg_str (const egfx_val_t *args, size_t nargs, size_t idx)
{
	if (idx >= nargs) return NULL;
	if (args[idx].kind == EGFX_VAL_STRING || args[idx].kind == EGFX_VAL_SYMBOL)
		return args[idx].as.str.ptr;
	return NULL;
}

static double
tyr_arg_num (const egfx_val_t *args, size_t nargs, size_t idx, double def)
{
	if (idx >= nargs) return def;
	if (args[idx].kind == EGFX_VAL_DOUBLE) return args[idx].as.d;
	if (args[idx].kind == EGFX_VAL_INT)    return (double) args[idx].as.i;
	return def;
}

static bool
tyrian_call (void *user, const char *method,
             const egfx_val_t *args, size_t nargs,
             egfx_val_t *out, char *err_buf, size_t err_cap)
{
	(void) user;
	if (!method) return false;

	if (strcmp(method, "load") == 0) {
		const char *data_dir = tyr_arg_str(args, nargs, 0);
		const char *save_dir = tyr_arg_str(args, nargs, 1);
		if (!data_dir || !data_dir[0]) {
			snprintf(err_buf, err_cap, "Missing Tyrian 2.1 data directory path");
			return false;
		}
		/* Instant re-attach when singleton engine is already live. */
		if (atomic_load_explicit(&g_tyr.engine_booted, memory_order_acquire)) {
			tyr_mu_lock(&g_tyr.mu);
			atomic_store_explicit(&g_tyr.paused, 0, memory_order_release);
			egfx_surface_t *surf = g_tyr.surf;
			const egfx_host_api_t *host = g_tyr.host;
			bool has_frame = g_tyr.has_frame;
			int fw = g_tyr.frame_w, fh = g_tyr.frame_h;
			const uint8_t *buf = g_tyr.rgba_buf;
			tyr_cond_signal(&g_tyr.pause_cv);
			tyr_mu_unlock(&g_tyr.mu);

			egfx_tyrian_audio_resume_if_open();
			if (has_frame && buf && surf && host && host->upload_pixels) {
				host->upload_pixels(surf, buf, fw, fh, fw * 4, EGFX_PIXEL_RGBA8);
				atomic_fetch_add_explicit(&g_tyr.frame_gen, 1u, memory_order_release);
			}
			out->kind = EGFX_VAL_BOOL;
			out->as.b = true;
			return true;
		}

		tyr_mu_lock(&g_tyr.mu);
		snprintf(g_tyr.data_dir, sizeof g_tyr.data_dir, "%s", data_dir);
		if (save_dir && save_dir[0])
			snprintf(g_tyr.save_dir, sizeof g_tyr.save_dir, "%s", save_dir);
		else
			g_tyr.save_dir[0] = '\0';
		g_tyr.fatal_msg[0] = '\0';
		atomic_store_explicit(&g_tyr.engine_failed, 0, memory_order_release);
		atomic_store_explicit(&g_tyr.paused, 0, memory_order_release);
		atomic_store_explicit(&g_tyr.want_boot, 1, memory_order_release);
		tyr_cond_signal(&g_tyr.pause_cv);
		tyr_mu_unlock(&g_tyr.mu);

		for (int i = 0; i < 400; i++) {
			if (atomic_load_explicit(&g_tyr.engine_booted, memory_order_acquire))
				break;
			if (atomic_load_explicit(&g_tyr.engine_failed, memory_order_acquire)) {
				tyr_mu_lock(&g_tyr.mu);
				snprintf(err_buf, err_cap, "%s", g_tyr.fatal_msg);
				tyr_mu_unlock(&g_tyr.mu);
				return false;
			}
			tyr_sleep_ms_impl(10u);
		}
		if (!atomic_load_explicit(&g_tyr.engine_booted, memory_order_acquire)) {
			snprintf(err_buf, err_cap, "Timed out initializing OpenTyrian for %s", data_dir);
			return false;
		}
		out->kind = EGFX_VAL_BOOL;
		out->as.b = true;
		return true;
	}

	if (strcmp(method, "pause") == 0) {
		atomic_store_explicit(&g_tyr.paused, 1, memory_order_release);
		egfx_tyrian_audio_set_host_paused(true);
		out->kind = EGFX_VAL_BOOL;
		out->as.b = true;
		return true;
	}

	if (strcmp(method, "resume") == 0) {
		tyr_mu_lock(&g_tyr.mu);
		atomic_store_explicit(&g_tyr.paused, 0, memory_order_release);
		tyr_cond_signal(&g_tyr.pause_cv);
		tyr_mu_unlock(&g_tyr.mu);
		egfx_tyrian_audio_resume_if_open();
		out->kind = EGFX_VAL_BOOL;
		out->as.b = false;
		return true;
	}

	if (strcmp(method, "set-mute") == 0) {
		bool mute = (nargs >= 1)
			? (args[0].kind == EGFX_VAL_BOOL ? args[0].as.b
			   : (args[0].kind == EGFX_VAL_INT ? args[0].as.i != 0
			      : args[0].kind != EGFX_VAL_NIL))
			: !g_tyr.muted_pref;
		g_tyr.muted_pref = mute;
		egfx_tyrian_audio_set_mute(mute);
		out->kind = EGFX_VAL_BOOL;
		out->as.b = mute;
		return true;
	}

	if (strcmp(method, "set-volume") == 0) {
		float vol = (float) tyr_arg_num(args, nargs, 0, 0.8);
		if (vol < 0.0f) vol = 0.0f;
		if (vol > 1.0f) vol = 1.0f;
		g_tyr.volume_pref = vol;
		egfx_tyrian_audio_set_volume(vol);
		out->kind = EGFX_VAL_DOUBLE;
		out->as.d = (double) vol;
		return true;
	}

	if (strcmp(method, "set-keymap") == 0) {
		const char *spec = tyr_arg_str(args, nargs, 0);
		tyr_apply_keymap(spec);
		out->kind = EGFX_VAL_BOOL;
		out->as.b = true;
		return true;
	}

	if (strcmp(method, "menu-key") == 0) {
		tyr_mu_lock(&g_tyr.ev_mu);
		if (g_tyr.pending_up_sc != SDL_SCANCODE_UNKNOWN) {
			SDL_Scancode prev = g_tyr.pending_up_sc;
			g_tyr.pending_up_sc = SDL_SCANCODE_UNKNOWN;
			tyr_mu_unlock(&g_tyr.ev_mu);
			tyr_push_scancode(false, prev, KMOD_NONE, 0);
			tyr_mu_lock(&g_tyr.ev_mu);
		}
		g_tyr.pending_up_sc = SDL_SCANCODE_ESCAPE;
		g_tyr.pending_up_at = egfx_tyrian_now_sec() + 0.075;
		tyr_mu_unlock(&g_tyr.ev_mu);
		tyr_push_scancode(true, SDL_SCANCODE_ESCAPE, KMOD_NONE, 0);
		out->kind = EGFX_VAL_BOOL;
		out->as.b = true;
		return true;
	}

	if (strcmp(method, "pulse-key") == 0) {
		long hid = (long) tyr_arg_num(args, nargs, 0, 0.0);
		if (hid > 0 && hid < 256) {
			SDL_Scancode sc = (SDL_Scancode) hid;
			tyr_mu_lock(&g_tyr.ev_mu);
			if (g_tyr.pending_up_sc != SDL_SCANCODE_UNKNOWN) {
				SDL_Scancode prev = g_tyr.pending_up_sc;
				g_tyr.pending_up_sc = SDL_SCANCODE_UNKNOWN;
				tyr_mu_unlock(&g_tyr.ev_mu);
				tyr_push_scancode(false, prev, KMOD_NONE, 0);
				tyr_mu_lock(&g_tyr.ev_mu);
			}
			g_tyr.pending_up_sc = sc;
			g_tyr.pending_up_at = egfx_tyrian_now_sec() + 0.075;
			tyr_mu_unlock(&g_tyr.ev_mu);
			tyr_push_scancode(true, sc, KMOD_NONE, 0);
		}
		out->kind = EGFX_VAL_BOOL;
		out->as.b = true;
		return true;
	}

	if (strcmp(method, "stats") == 0) {
		char *buf = (char *) malloc(1024u);
		if (!buf) {
			snprintf(err_buf, err_cap, "Out of memory");
			return false;
		}
		tyr_mu_lock(&g_tyr.mu);
		double fps = (double) atomic_load_explicit(&g_tyr.fps_milli, memory_order_relaxed) / 1000.0;
		int paused = atomic_load_explicit(&g_tyr.paused, memory_order_relaxed) ? 1 : 0;
		int audio_ok = egfx_tyrian_audio_ready() ? 1 : 0;
		int n = snprintf(
			buf, 1024u,
			"fps=%.1f\npaused=%d\nmuted=%d\naudio_ready=%d\nwidth=%d\nheight=%d\ndata_dir=%s\n",
			fps, paused, g_tyr.muted_pref ? 1 : 0, audio_ok,
			g_tyr.frame_w, g_tyr.frame_h, g_tyr.data_dir);
		tyr_mu_unlock(&g_tyr.mu);
		out->kind = EGFX_VAL_STRING;
		out->as.str.ptr = buf;
		out->as.str.len = (n > 0) ? (size_t) n : 0u;
		out->owned = true;
		return true;
	}

	snprintf(err_buf, err_cap, "Unknown egfx-tyrian method: %s", method);
	return false;
}

static void
tyrian_destroy (void *user)
{
	tyrian_surface_handle_t *h = (tyrian_surface_handle_t *) user;
	if (!h) return;
	if (h->active_owner) {
		/* Pause worker cleanly and wait for any in-flight host call before detaching surf. */
		tyr_mu_lock(&g_tyr.mu);
		g_tyr.detaching = true;
		g_tyr.surf = NULL;
		atomic_store_explicit(&g_tyr.paused, 1, memory_order_release);
		atomic_store_explicit(&g_tyr.visible, 0, memory_order_release);
		tyr_mu_unlock(&g_tyr.mu);

		while (atomic_load_explicit(&g_tyr.host_inflight, memory_order_acquire) > 0)
			tyr_sleep_ms_impl(1u);

		egfx_tyrian_audio_suspend();

		tyr_mu_lock(&g_tyr.mu);
		g_tyr.host = NULL;
		tyr_mu_unlock(&g_tyr.mu);
	}
	free(h);
}

static const egfx_provider_vtable_t g_tyrian_vtable = {
	.abi_version  = EGFX_ABI_VERSION,
	.name         = "egfx-tyrian",
	.create       = tyrian_create,
	.resize       = tyrian_resize,
	.render       = tyrian_render,
	.grab_rgba    = NULL,
	.on_input     = tyrian_on_input,
	.destroy      = tyrian_destroy,
	.needs_redraw = tyrian_needs_redraw,
	.call         = tyrian_call,
};

/* -------------------------------------------------------------------------
   Emacs Dynamic Module Entry Point
   ------------------------------------------------------------------------- */

static emacs_value
f_tyrian_version (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) nargs; (void) args; (void) data;
	return env->make_integer(env, EGFX_TYRIAN_NATIVE_VERSION);
}

static emacs_value
f_tyrian_available_p (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) nargs; (void) args; (void) data;
	return env->intern(env, "t");
}

static emacs_value
f_tyrian_register_egfx (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) data;
	if (nargs < 1 || !env->is_not_nil(env, args[0]))
		return env->intern(env, "nil");
	const egfx_host_api_t *host = (const egfx_host_api_t *) env->get_user_ptr(env, args[0]);
	if (!host || host->abi_version != EGFX_ABI_VERSION || !host->register_provider)
		return env->intern(env, "nil");
	bool ok = host->register_provider(&g_tyrian_vtable);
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
		{ "egfx-tyrian--native-version",       0, 0, f_tyrian_version },
		{ "egfx-tyrian--native-available-p",   0, 0, f_tyrian_available_p },
		{ "egfx-tyrian--native-register-egfx", 1, 1, f_tyrian_register_egfx },
	};
	for (size_t i = 0; i < sizeof(funcs) / sizeof(funcs[0]); i++) {
		emacs_value fn = env->make_function(
			env, funcs[i].min_args, funcs[i].max_args, funcs[i].fn, "", NULL);
		emacs_value a[2] = { env->intern(env, funcs[i].name), fn };
		env->funcall(env, defalias, 2, a);
	}
	emacs_value prov[1] = { env->intern(env, "egfx-tyrian-native") };
	env->funcall(env, env->intern(env, "provide"), 1, prov);
	return 0;
}
