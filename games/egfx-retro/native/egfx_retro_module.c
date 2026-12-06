/* egfx_retro_module.c --- Libretro console host + egfx ABI v3 module  -*- c-file-style: "linux" -*-

   Cross-platform dynamic module hosting any Libretro core (`dlopen' /
   `LoadLibrary') plus a built-in zero-ROM arcade demo (`"__builtin_demo__"`).
   Communicates with `egfx' purely through `egfx_abi.h' v3 with zero
   cross-library linking:
     - Video: 60 Hz sim thread -> `host->upload_pixels' -> egfx Metal/D3D11/Vulkan blitter
     - Audio: lock-free SPSC PCM ring -> shared `egfx-audio` OS-native sink
     - Input: canonical `EGFX_KEY_*' + native Gamepad (4 ports + analog sticks)

   Copyright (C) 2026  ETAF contributors
   SPDX-License-Identifier: GPL-3.0-or-later */

#ifndef _WIN32
#  ifndef _POSIX_C_SOURCE
#    define _POSIX_C_SOURCE 200809L
#  endif
#endif

#include <emacs-module.h>

#include "egfx_abi.h"
#include "egfx_audio.h"
#include "egfx_retro_demo.h"
#include "libretro.h"

#include <math.h>
#include <stdarg.h>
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
typedef CRITICAL_SECTION retro_mutex_t;
typedef HANDLE retro_thread_t;
typedef HMODULE retro_dl_t;
static inline void retro_mutex_init (retro_mutex_t *m)    { InitializeCriticalSection(m); }
static inline void retro_mutex_destroy (retro_mutex_t *m) { DeleteCriticalSection(m); }
static inline void retro_mutex_lock (retro_mutex_t *m)    { EnterCriticalSection(m); }
static inline void retro_mutex_unlock (retro_mutex_t *m)  { LeaveCriticalSection(m); }
static void retro_sleep_ms (int ms) { Sleep((DWORD) (ms > 0 ? ms : 1)); }
static retro_dl_t retro_dl_open (const char *path)
{
	int wlen = MultiByteToWideChar(CP_UTF8, 0, path, -1, NULL, 0);
	if (wlen <= 0) return NULL;
	wchar_t *wp = malloc((size_t) wlen * sizeof(wchar_t));
	if (!wp) return NULL;
	MultiByteToWideChar(CP_UTF8, 0, path, -1, wp, wlen);
	HMODULE h = LoadLibraryW(wp);
	free(wp);
	return h;
}
static void *retro_dl_sym (retro_dl_t h, const char *name) { return (void *) GetProcAddress(h, name); }
static void retro_dl_close (retro_dl_t h) { if (h) FreeLibrary(h); }
static FILE *retro_fopen (const char *path, const char *mode)
{
	int wlen = MultiByteToWideChar(CP_UTF8, 0, path, -1, NULL, 0);
	int mlen = MultiByteToWideChar(CP_UTF8, 0, mode, -1, NULL, 0);
	if (wlen <= 0 || mlen <= 0) return fopen(path, mode);
	wchar_t *wp = malloc((size_t) wlen * sizeof(wchar_t));
	wchar_t *wm = malloc((size_t) mlen * sizeof(wchar_t));
	FILE *fp = NULL;
	if (wp && wm) {
		MultiByteToWideChar(CP_UTF8, 0, path, -1, wp, wlen);
		MultiByteToWideChar(CP_UTF8, 0, mode, -1, wm, mlen);
		fp = _wfopen(wp, wm);
	}
	free(wp);
	free(wm);
	return fp;
}
#else
#  include <dlfcn.h>
#  include <pthread.h>
#  include <time.h>
#  include <unistd.h>
typedef pthread_mutex_t retro_mutex_t;
typedef pthread_t retro_thread_t;
typedef void *retro_dl_t;
static inline void retro_mutex_init (retro_mutex_t *m)    { pthread_mutex_init(m, NULL); }
static inline void retro_mutex_destroy (retro_mutex_t *m) { pthread_mutex_destroy(m); }
static inline void retro_mutex_lock (retro_mutex_t *m)    { pthread_mutex_lock(m); }
static inline void retro_mutex_unlock (retro_mutex_t *m)  { pthread_mutex_unlock(m); }
static void retro_sleep_ms (int ms)
{
	if (ms <= 0) ms = 1;
	struct timespec ts;
	ts.tv_sec = ms / 1000;
	ts.tv_nsec = (long) (ms % 1000) * 1000000L;
	nanosleep(&ts, NULL);
}
static retro_dl_t retro_dl_open (const char *path) { return dlopen(path, RTLD_LAZY | RTLD_LOCAL); }
static void *retro_dl_sym (retro_dl_t h, const char *name) { return dlsym(h, name); }
static void retro_dl_close (retro_dl_t h) { if (h) dlclose(h); }
static FILE *retro_fopen (const char *path, const char *mode) { return fopen(path, mode); }
#endif

int plugin_is_GPL_compatible;

#define EGFX_RETRO_NATIVE_VERSION 1
#define RETRO_BUILTIN_DEMO_CORE "__builtin_demo__"
#define RETRO_REWIND_MAX_SLOTS 90
#define RETRO_REWIND_STRIDE 10
#define RETRO_REWIND_MAX_STATE_BYTES (2u * 1024u * 1024u)
#define RETRO_REWIND_MAX_TOTAL_BYTES (64u * 1024u * 1024u)

/* Libretro function pointer table */
typedef struct {
	retro_dl_t handle;
	void     (*init)(void);
	void     (*deinit)(void);
	unsigned (*api_version)(void);
	void     (*get_system_info)(struct retro_system_info *info);
	void     (*get_system_av_info)(struct retro_system_av_info *info);
	void     (*set_environment)(retro_environment_t);
	void     (*set_video_refresh)(retro_video_refresh_t);
	void     (*set_audio_sample)(retro_audio_sample_t);
	void     (*set_audio_sample_batch)(retro_audio_sample_batch_t);
	void     (*set_input_poll)(retro_input_poll_t);
	void     (*set_input_state)(retro_input_state_t);
	void     (*set_controller_port_device)(unsigned port, unsigned device);
	void     (*reset)(void);
	void     (*run)(void);
	size_t   (*serialize_size)(void);
	bool     (*serialize)(void *data, size_t size);
	bool     (*unserialize)(const void *data, size_t size);
	bool     (*load_game)(const struct retro_game_info *game);
	void     (*unload_game)(void);
	void    *(*get_memory_data)(unsigned id);
	size_t   (*get_memory_size)(unsigned id);
} retro_core_api_t;

typedef struct {
	egfx_surface_t *surf;
	const egfx_host_api_t *host;

	retro_mutex_t core_mu;
	retro_mutex_t input_mu;
	retro_mutex_t audio_mu;
	retro_thread_t sim_thread;
	bool thread_started;

	atomic_int stop_thread;
	atomic_int visible;
	atomic_int paused;
	atomic_int loaded;
	atomic_int speed_milli;       /* 1000 = 1.0x */
	atomic_int fps_milli;         /* measured FPS * 1000 */
	atomic_uint_least16_t joypad_mask;
	atomic_uint_least16_t gp_mask[4];
	atomic_uint_least16_t gp_stick_dpad[4];
	atomic_int gp_axes[4][4]; /* [port][LX, LY, RX, RY] in -32767..32767 */
	atomic_uint_fast64_t frame_gen;
	atomic_uint_fast64_t presented_gen;
	atomic_int surf_w;
	atomic_int surf_h;
	atomic_int cur_frame_w;
	atomic_int cur_frame_h;
	atomic_int fit_mode;          /* 0=contain, 1=integer, 2=fill */
	atomic_int ptr_x;             /* Libretro pointer X in -32767..32767 */
	atomic_int ptr_y;             /* Libretro pointer Y in -32767..32767 */
	atomic_int ptr_in_bounds;
	atomic_int mouse_buttons;     /* bit0=left, bit1=middle, bit2=right */
	atomic_int mouse_dx;
	atomic_int mouse_dy;

	/* HID code (0..255) -> RETRO_DEVICE_ID_JOYPAD_* (0..15) or -1 */
	int8_t key_to_btn[256];

	/* Active core state (protected by core_mu) */
	bool is_demo;
	egfx_retro_demo_t *demo;
	retro_core_api_t core;
	bool core_inited;
	bool game_loaded;
	enum retro_pixel_format pix_fmt;
	double target_fps;
	uint32_t sample_rate;
	int frame_w;
	int frame_h;
	bool shutdown_req;
	bool skip_upload_this_frame;

	char core_name[128];
	char game_name[256];
	char system_dir[512];
	char save_dir[512];
	char sram_path[640];

	uint8_t *rgba_buf;
	size_t rgba_cap;
	int16_t demo_pcm[EGFX_DEMO_AUDIO_FRAMES * 2u];

	egfx_audio_stream_t *audio;
	bool muted_pref;
	float volume_pref;

	/* In-memory rewind ring buffer (protected by core_mu) */
	bool rewind_enabled;
	bool suppress_rewind_capture;
	uint8_t *rewind_slots[RETRO_REWIND_MAX_SLOTS];
	size_t rewind_sizes[RETRO_REWIND_MAX_SLOTS];
	int rewind_head;
	int rewind_count;
	int rewind_cap;
	int rewind_tick;
	size_t rewind_total_bytes;
} retro_ctx_t;

static _Thread_local retro_ctx_t *g_tls_ctx = NULL;

/* -------------------------------------------------------------------------
   Canonical HID keymap (EGFX_KEY_* -> RETRO_DEVICE_ID_JOYPAD_*)
   ------------------------------------------------------------------------- */

static void
retro_keymap_set_defaults (int8_t map[256])
{
	for (int i = 0; i < 256; i++)
		map[i] = -1;
	/* D-Pad: Arrow keys + WASD */
	map[EGFX_KEY_UP]        = RETRO_DEVICE_ID_JOYPAD_UP;
	map[EGFX_KEY_DOWN]      = RETRO_DEVICE_ID_JOYPAD_DOWN;
	map[EGFX_KEY_LEFT]      = RETRO_DEVICE_ID_JOYPAD_LEFT;
	map[EGFX_KEY_RIGHT]     = RETRO_DEVICE_ID_JOYPAD_RIGHT;
	map[EGFX_KEY_W]         = RETRO_DEVICE_ID_JOYPAD_UP;
	map[EGFX_KEY_S]         = RETRO_DEVICE_ID_JOYPAD_DOWN;
	map[EGFX_KEY_A]         = RETRO_DEVICE_ID_JOYPAD_LEFT;
	map[EGFX_KEY_D]         = RETRO_DEVICE_ID_JOYPAD_RIGHT;
	/* Face buttons: Z/X/C/V and J/K/U/I */
	map[EGFX_KEY_Z]         = RETRO_DEVICE_ID_JOYPAD_B;
	map[EGFX_KEY_J]         = RETRO_DEVICE_ID_JOYPAD_B;
	map[EGFX_KEY_X]         = RETRO_DEVICE_ID_JOYPAD_A;
	map[EGFX_KEY_K]         = RETRO_DEVICE_ID_JOYPAD_A;
	map[EGFX_KEY_C]         = RETRO_DEVICE_ID_JOYPAD_Y;
	map[EGFX_KEY_U]         = RETRO_DEVICE_ID_JOYPAD_Y;
	map[EGFX_KEY_V]         = RETRO_DEVICE_ID_JOYPAD_X;
	map[EGFX_KEY_I]         = RETRO_DEVICE_ID_JOYPAD_X;
	/* Shoulders */
	map[EGFX_KEY_Q]         = RETRO_DEVICE_ID_JOYPAD_L;
	map[EGFX_KEY_E]         = RETRO_DEVICE_ID_JOYPAD_R;
	/* Start / Select */
	map[EGFX_KEY_ENTER]     = RETRO_DEVICE_ID_JOYPAD_START;
	map[EGFX_KEY_SPACE]     = RETRO_DEVICE_ID_JOYPAD_START;
	map[EGFX_KEY_RSHIFT]    = RETRO_DEVICE_ID_JOYPAD_SELECT;
	map[EGFX_KEY_TAB]       = RETRO_DEVICE_ID_JOYPAD_SELECT;
	map[EGFX_KEY_BACKSPACE] = RETRO_DEVICE_ID_JOYPAD_SELECT;
}

static void
retro_keymap_parse (retro_ctx_t *ctx, const char *spec)
{
	int8_t next[256];
	for (int i = 0; i < 256; i++)
		next[i] = -1;
	if (!spec || !spec[0]) {
		retro_keymap_set_defaults(next);
	} else {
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
			char *end2 = NULL;
			long btn = strtol(end1 + 1, &end2, 10);
			if (hid >= 1 && hid < 256 && btn >= 0 && btn < 16)
				next[hid] = (int8_t) btn;
			p = end2 ? end2 : (end1 + 1);
			while (*p && *p != ',' && *p != ';') p++;
		}
	}
	retro_mutex_lock(&ctx->input_mu);
	memcpy(ctx->key_to_btn, next, sizeof ctx->key_to_btn);
	retro_mutex_unlock(&ctx->input_mu);
	atomic_store_explicit(&ctx->joypad_mask, 0u, memory_order_relaxed);
}

/* -------------------------------------------------------------------------
   Audio helpers (audio_mu protects ctx->audio & mute/volume across threads)
   ------------------------------------------------------------------------- */

static void
retro_audio_clear (retro_ctx_t *ctx)
{
	if (!ctx)
		return;
	retro_mutex_lock(&ctx->audio_mu);
	if (ctx->audio)
		egfx_audio_stream_clear(ctx->audio);
	retro_mutex_unlock(&ctx->audio_mu);
}

static void
retro_audio_push (retro_ctx_t *ctx, const int16_t *stereo_frames, size_t frames)
{
	if (!ctx || !stereo_frames || frames == 0u)
		return;
	retro_mutex_lock(&ctx->audio_mu);
	if (ctx->audio)
		egfx_audio_stream_push(ctx->audio, stereo_frames, frames);
	retro_mutex_unlock(&ctx->audio_mu);
}

static void
retro_ensure_audio (retro_ctx_t *ctx, uint32_t sample_rate)
{
	if (sample_rate < 8000u || sample_rate > 192000u)
		sample_rate = 48000u;
	retro_mutex_lock(&ctx->audio_mu);
	if (ctx->audio && egfx_audio_stream_sample_rate(ctx->audio) == sample_rate) {
		retro_mutex_unlock(&ctx->audio_mu);
		return;
	}
	egfx_audio_stream_t *old = ctx->audio;
	ctx->audio = NULL;
	bool muted = ctx->muted_pref;
	float vol = ctx->volume_pref;
	retro_mutex_unlock(&ctx->audio_mu);

	if (old)
		egfx_audio_stream_destroy(old);

	egfx_audio_stream_t *fresh = egfx_audio_stream_create(sample_rate);
	if (fresh) {
		egfx_audio_stream_set_mute(fresh, muted);
		egfx_audio_stream_set_volume(fresh, vol);
	}

	retro_mutex_lock(&ctx->audio_mu);
	if (atomic_load_explicit(&ctx->stop_thread, memory_order_acquire)) {
		retro_mutex_unlock(&ctx->audio_mu);
		if (fresh)
			egfx_audio_stream_destroy(fresh);
		return;
	}
	if (fresh) {
		egfx_audio_stream_set_mute(fresh, ctx->muted_pref);
		egfx_audio_stream_set_volume(fresh, ctx->volume_pref);
	}
	egfx_audio_stream_t *stale = ctx->audio;
	ctx->audio = fresh;
	ctx->sample_rate = sample_rate;
	retro_mutex_unlock(&ctx->audio_mu);

	if (stale)
		egfx_audio_stream_destroy(stale);
}

/* -------------------------------------------------------------------------
   Libretro Host Callbacks (dispatched via thread-local g_tls_ctx)
   ------------------------------------------------------------------------- */

static void
retro_log_noop (enum retro_log_level level, const char *fmt, ...)
{
	(void) level; (void) fmt;
}

static bool
retro_env_cb (unsigned cmd, void *data)
{
	retro_ctx_t *ctx = g_tls_ctx;
	if (!ctx)
		return false;

	switch (cmd) {
	case RETRO_ENVIRONMENT_SET_PIXEL_FORMAT: {
		const enum retro_pixel_format *fmt = (const enum retro_pixel_format *) data;
		if (!fmt) return false;
		if (*fmt == RETRO_PIXEL_FORMAT_XRGB8888
		    || *fmt == RETRO_PIXEL_FORMAT_RGB565
		    || *fmt == RETRO_PIXEL_FORMAT_0RGB1555) {
			ctx->pix_fmt = *fmt;
			return true;
		}
		return false;
	}
	case RETRO_ENVIRONMENT_GET_CAN_DUPE:
		if (data) *(bool *) data = true;
		return true;
	case RETRO_ENVIRONMENT_GET_SYSTEM_DIRECTORY:
		if (data) *(const char **) data = ctx->system_dir[0] ? ctx->system_dir : NULL;
		return true;
	case RETRO_ENVIRONMENT_GET_CORE_ASSETS_DIRECTORY:
		if (data) *(const char **) data = ctx->system_dir[0] ? ctx->system_dir : NULL;
		return true;
	case RETRO_ENVIRONMENT_GET_SAVE_DIRECTORY:
		if (data) *(const char **) data = ctx->save_dir[0] ? ctx->save_dir : NULL;
		return true;
	case RETRO_ENVIRONMENT_GET_OVERSCAN:
		if (data) *(bool *) data = false;
		return true;
	case RETRO_ENVIRONMENT_GET_LANGUAGE:
		if (data) *(unsigned *) data = RETRO_LANGUAGE_ENGLISH;
		return true;
	case RETRO_ENVIRONMENT_GET_AUDIO_VIDEO_ENABLE:
		if (data) *(int *) data = 3; /* video (1) | audio (2) */
		return true;
	case RETRO_ENVIRONMENT_SET_SUPPORT_NO_GAME:
	case RETRO_ENVIRONMENT_SET_ROTATION:
	case RETRO_ENVIRONMENT_SET_INPUT_DESCRIPTORS:
	case RETRO_ENVIRONMENT_SET_CONTROLLER_INFO:
		return true;
	case RETRO_ENVIRONMENT_GET_LOG_INTERFACE:
		if (data) {
			struct retro_log_callback *cb = (struct retro_log_callback *) data;
			cb->log = retro_log_noop;
		}
		return true;
	case RETRO_ENVIRONMENT_GET_VARIABLE:
		if (data) {
			struct retro_variable *v = (struct retro_variable *) data;
			v->value = NULL;
		}
		return false;
	case RETRO_ENVIRONMENT_GET_VARIABLE_UPDATE:
		if (data) *(bool *) data = false;
		return true;
	case RETRO_ENVIRONMENT_GET_INPUT_BITMASKS:
		return true;
	case RETRO_ENVIRONMENT_GET_INPUT_DEVICE_CAPABILITIES:
		if (data)
			*(uint64_t *) data = (1ULL << RETRO_DEVICE_JOYPAD)
				| (1ULL << RETRO_DEVICE_ANALOG)
				| (1ULL << RETRO_DEVICE_MOUSE)
				| (1ULL << RETRO_DEVICE_POINTER);
		return true;
	case RETRO_ENVIRONMENT_SET_SYSTEM_AV_INFO:
		if (data) {
			const struct retro_system_av_info *av =
				(const struct retro_system_av_info *) data;
			if (av->timing.fps >= 15.0 && av->timing.fps <= 120.0)
				ctx->target_fps = av->timing.fps;
			if (av->timing.sample_rate >= 8000.0 && av->timing.sample_rate <= 192000.0)
				retro_ensure_audio(ctx, (uint32_t) llround(av->timing.sample_rate));
		}
		return true;
	case RETRO_ENVIRONMENT_SET_GEOMETRY:
		return true;
	case RETRO_ENVIRONMENT_SHUTDOWN:
		ctx->shutdown_req = true;
		return true;
	default:
		return false;
	}
}

static bool
retro_ensure_rgba_buf (retro_ctx_t *ctx, int w, int h)
{
	if (w <= 0 || h <= 0 || w > 4096 || h > 4096)
		return false;
	size_t need = (size_t) w * (size_t) h * 4u;
	if (ctx->rgba_cap < need) {
		uint8_t *nb = realloc(ctx->rgba_buf, need);
		if (!nb)
			return false;
		ctx->rgba_buf = nb;
		ctx->rgba_cap = need;
	}
	return true;
}

static void
retro_video_refresh_cb (const void *data, unsigned width, unsigned height, size_t pitch)
{
	retro_ctx_t *ctx = g_tls_ctx;
	if (!ctx || !data || data == RETRO_HW_FRAME_BUFFER_VALID
	    || width == 0 || height == 0 || ctx->skip_upload_this_frame)
		return;
	int w = (int) width;
	int h = (int) height;
	if (!retro_ensure_rgba_buf(ctx, w, h))
		return;

	const uint8_t *src_bytes = (const uint8_t *) data;
	uint8_t *dst = ctx->rgba_buf;

	if (ctx->pix_fmt == RETRO_PIXEL_FORMAT_XRGB8888) {
		for (int y = 0; y < h; y++) {
			const uint32_t *row = (const uint32_t *) (src_bytes + (size_t) y * pitch);
			uint8_t *out = dst + (size_t) y * (size_t) w * 4u;
			for (int x = 0; x < w; x++) {
				uint32_t p = row[x];
				out[x * 4 + 0] = (uint8_t) ((p >> 16) & 0xFFu);
				out[x * 4 + 1] = (uint8_t) ((p >> 8) & 0xFFu);
				out[x * 4 + 2] = (uint8_t) (p & 0xFFu);
				out[x * 4 + 3] = 255u;
			}
		}
	} else if (ctx->pix_fmt == RETRO_PIXEL_FORMAT_RGB565) {
		for (int y = 0; y < h; y++) {
			const uint16_t *row = (const uint16_t *) (src_bytes + (size_t) y * pitch);
			uint8_t *out = dst + (size_t) y * (size_t) w * 4u;
			for (int x = 0; x < w; x++) {
				uint16_t p = row[x];
				uint8_t r5 = (uint8_t) ((p >> 11) & 0x1Fu);
				uint8_t g6 = (uint8_t) ((p >> 5) & 0x3Fu);
				uint8_t b5 = (uint8_t) (p & 0x1Fu);
				out[x * 4 + 0] = (uint8_t) ((r5 << 3) | (r5 >> 2));
				out[x * 4 + 1] = (uint8_t) ((g6 << 2) | (g6 >> 4));
				out[x * 4 + 2] = (uint8_t) ((b5 << 3) | (b5 >> 2));
				out[x * 4 + 3] = 255u;
			}
		}
	} else {
		/* RETRO_PIXEL_FORMAT_0RGB1555 */
		for (int y = 0; y < h; y++) {
			const uint16_t *row = (const uint16_t *) (src_bytes + (size_t) y * pitch);
			uint8_t *out = dst + (size_t) y * (size_t) w * 4u;
			for (int x = 0; x < w; x++) {
				uint16_t p = row[x];
				uint8_t r5 = (uint8_t) ((p >> 10) & 0x1Fu);
				uint8_t g5 = (uint8_t) ((p >> 5) & 0x1Fu);
				uint8_t b5 = (uint8_t) (p & 0x1Fu);
				out[x * 4 + 0] = (uint8_t) ((r5 << 3) | (r5 >> 2));
				out[x * 4 + 1] = (uint8_t) ((g5 << 3) | (g5 >> 2));
				out[x * 4 + 2] = (uint8_t) ((b5 << 3) | (b5 >> 2));
				out[x * 4 + 3] = 255u;
			}
		}
	}

	ctx->frame_w = w;
	ctx->frame_h = h;
	atomic_store_explicit(&ctx->cur_frame_w, w, memory_order_relaxed);
	atomic_store_explicit(&ctx->cur_frame_h, h, memory_order_relaxed);
	if (ctx->host && ctx->host->upload_pixels) {
		ctx->host->upload_pixels(ctx->surf, dst, w, h, w * 4, EGFX_PIXEL_RGBA8);
		atomic_fetch_add_explicit(&ctx->frame_gen, 1, memory_order_release);
	}
}

static void
retro_audio_sample_cb (int16_t left, int16_t right)
{
	retro_ctx_t *ctx = g_tls_ctx;
	if (!ctx || ctx->skip_upload_this_frame)
		return;
	int16_t pair[2] = { left, right };
	retro_audio_push(ctx, pair, 1u);
}

static size_t
retro_audio_batch_cb (const int16_t *data, size_t frames)
{
	retro_ctx_t *ctx = g_tls_ctx;
	if (ctx && data && frames > 0 && !ctx->skip_upload_this_frame)
		retro_audio_push(ctx, data, frames);
	return frames;
}

static void
retro_input_poll_cb (void)
{
	/* Input state is already updated asynchronously via `on_input'. */
}

static int16_t
retro_input_state_cb (unsigned port, unsigned device, unsigned index, unsigned id)
{
	retro_ctx_t *ctx = g_tls_ctx;
	if (!ctx || port >= 4u)
		return 0;
	if (device == RETRO_DEVICE_JOYPAD) {
		uint16_t mask = atomic_load_explicit(&ctx->gp_mask[port], memory_order_relaxed)
			| atomic_load_explicit(&ctx->gp_stick_dpad[port], memory_order_relaxed);
		if (port == 0u)
			mask |= atomic_load_explicit(&ctx->joypad_mask, memory_order_relaxed);
		if (id == RETRO_DEVICE_ID_JOYPAD_MASK)
			return (int16_t) mask;
		if (id < 16u)
			return (mask & (1u << id)) ? 1 : 0;
	} else if (device == RETRO_DEVICE_ANALOG) {
		if (index == RETRO_DEVICE_INDEX_ANALOG_LEFT && id <= 1u)
			return (int16_t) atomic_load_explicit(&ctx->gp_axes[port][id], memory_order_relaxed);
		if (index == RETRO_DEVICE_INDEX_ANALOG_RIGHT && id <= 1u)
			return (int16_t) atomic_load_explicit(&ctx->gp_axes[port][2u + id], memory_order_relaxed);
	} else if (device == RETRO_DEVICE_POINTER && port == 0u && index == 0u) {
		int inb = atomic_load_explicit(&ctx->ptr_in_bounds, memory_order_relaxed);
		int btns = atomic_load_explicit(&ctx->mouse_buttons, memory_order_relaxed);
		if (id == RETRO_DEVICE_ID_POINTER_X)
			return (int16_t) atomic_load_explicit(&ctx->ptr_x, memory_order_relaxed);
		if (id == RETRO_DEVICE_ID_POINTER_Y)
			return (int16_t) atomic_load_explicit(&ctx->ptr_y, memory_order_relaxed);
		if (id == RETRO_DEVICE_ID_POINTER_PRESSED)
			return (inb && (btns & 1)) ? 1 : 0;
		if (id == RETRO_DEVICE_ID_POINTER_COUNT)
			return (inb && (btns & 1)) ? 1 : 0;
	} else if (device == RETRO_DEVICE_MOUSE && port == 0u) {
		int btns = atomic_load_explicit(&ctx->mouse_buttons, memory_order_relaxed);
		if (id == RETRO_DEVICE_ID_MOUSE_X)
			return (int16_t) atomic_exchange_explicit(&ctx->mouse_dx, 0, memory_order_relaxed);
		if (id == RETRO_DEVICE_ID_MOUSE_Y)
			return (int16_t) atomic_exchange_explicit(&ctx->mouse_dy, 0, memory_order_relaxed);
		if (id == RETRO_DEVICE_ID_MOUSE_LEFT)
			return (btns & 1) ? 1 : 0;
		if (id == RETRO_DEVICE_ID_MOUSE_MIDDLE)
			return (btns & 2) ? 1 : 0;
		if (id == RETRO_DEVICE_ID_MOUSE_RIGHT)
			return (btns & 4) ? 1 : 0;
	}
	return 0;
}

/* -------------------------------------------------------------------------
   Core & Game Lifecycle (always called with ctx->core_mu held)
   ------------------------------------------------------------------------- */

static const char *
retro_basename (const char *path)
{
	if (!path) return "";
	const char *s1 = strrchr(path, '/');
	const char *s2 = strrchr(path, '\\');
	const char *s = s1 > s2 ? s1 : s2;
	return s ? (s + 1) : path;
}

static void
retro_flush_sram_locked (retro_ctx_t *ctx)
{
	if (!ctx || ctx->is_demo || !ctx->game_loaded || !ctx->sram_path[0]
	    || !ctx->core.get_memory_data || !ctx->core.get_memory_size)
		return;
	g_tls_ctx = ctx;
	size_t sz = ctx->core.get_memory_size(RETRO_MEMORY_SAVE_RAM);
	void *ptr = (sz > 0) ? ctx->core.get_memory_data(RETRO_MEMORY_SAVE_RAM) : NULL;
	g_tls_ctx = NULL;
	if (!ptr || sz == 0)
		return;
	FILE *fp = retro_fopen(ctx->sram_path, "wb");
	if (fp) {
		fwrite(ptr, 1, sz, fp);
		fclose(fp);
	}
}

static void
retro_load_sram_locked (retro_ctx_t *ctx)
{
	if (!ctx || ctx->is_demo || !ctx->game_loaded || !ctx->sram_path[0]
	    || !ctx->core.get_memory_data || !ctx->core.get_memory_size)
		return;
	g_tls_ctx = ctx;
	size_t sz = ctx->core.get_memory_size(RETRO_MEMORY_SAVE_RAM);
	void *ptr = (sz > 0) ? ctx->core.get_memory_data(RETRO_MEMORY_SAVE_RAM) : NULL;
	g_tls_ctx = NULL;
	if (!ptr || sz == 0)
		return;
	FILE *fp = retro_fopen(ctx->sram_path, "rb");
	if (fp) {
		size_t got = fread(ptr, 1, sz, fp);
		(void) got;
		fclose(fp);
	}
}

static void
retro_rewind_clear_locked (retro_ctx_t *ctx)
{
	if (!ctx)
		return;
	for (int i = 0; i < RETRO_REWIND_MAX_SLOTS; i++) {
		free(ctx->rewind_slots[i]);
		ctx->rewind_slots[i] = NULL;
		ctx->rewind_sizes[i] = 0;
	}
	ctx->rewind_head = 0;
	ctx->rewind_count = 0;
	ctx->rewind_cap = 0;
	ctx->rewind_tick = 0;
	ctx->rewind_total_bytes = 0;
}

static void
retro_rewind_capture_locked (retro_ctx_t *ctx)
{
	if (!ctx || !ctx->rewind_enabled || ctx->suppress_rewind_capture)
		return;
	ctx->rewind_tick++;
	if (ctx->rewind_tick < RETRO_REWIND_STRIDE)
		return;
	ctx->rewind_tick = 0;

	size_t sz = 0;
	if (ctx->is_demo && ctx->demo) {
		sz = egfx_retro_demo_serialize_size();
	} else if (ctx->game_loaded && ctx->core.serialize_size && ctx->core.serialize) {
		g_tls_ctx = ctx;
		sz = ctx->core.serialize_size();
		g_tls_ctx = NULL;
	}
	if (sz == 0 || sz > RETRO_REWIND_MAX_STATE_BYTES)
		return;

	int cap = (int) (RETRO_REWIND_MAX_TOTAL_BYTES / sz);
	if (cap > RETRO_REWIND_MAX_SLOTS) cap = RETRO_REWIND_MAX_SLOTS;
	if (cap < 2)
		return;
	ctx->rewind_cap = cap;
	if (ctx->rewind_head >= cap)
		ctx->rewind_head = 0;

	int idx = ctx->rewind_head;
	uint8_t *slot = ctx->rewind_slots[idx];
	size_t old_sz = ctx->rewind_sizes[idx];
	if (!slot || old_sz != sz) {
		uint8_t *nb = (uint8_t *) realloc(slot, sz);
		if (!nb)
			return;
		ctx->rewind_slots[idx] = nb;
		if (ctx->rewind_total_bytes >= old_sz)
			ctx->rewind_total_bytes -= old_sz;
		ctx->rewind_total_bytes += sz;
		ctx->rewind_sizes[idx] = sz;
		slot = nb;
	}

	bool ok = false;
	if (ctx->is_demo && ctx->demo) {
		ok = egfx_retro_demo_serialize(ctx->demo, slot, sz);
	} else {
		g_tls_ctx = ctx;
		ok = ctx->core.serialize(slot, sz);
		g_tls_ctx = NULL;
	}
	if (!ok)
		return;

	ctx->rewind_head = (idx + 1) % cap;
	if (ctx->rewind_count < cap)
		ctx->rewind_count++;
}

static void
retro_unload_locked (retro_ctx_t *ctx)
{
	if (!ctx)
		return;
	atomic_store_explicit(&ctx->loaded, 0, memory_order_release);
	retro_flush_sram_locked(ctx);
	retro_rewind_clear_locked(ctx);

	retro_audio_clear(ctx);

	if (ctx->is_demo) {
		egfx_retro_demo_destroy(ctx->demo);
		ctx->demo = NULL;
		ctx->is_demo = false;
	} else {
		g_tls_ctx = ctx;
		if (ctx->game_loaded && ctx->core.unload_game)
			ctx->core.unload_game();
		if (ctx->core_inited && ctx->core.deinit)
			ctx->core.deinit();
		g_tls_ctx = NULL;
		if (ctx->core.handle)
			retro_dl_close(ctx->core.handle);
		memset(&ctx->core, 0, sizeof ctx->core);
		ctx->core_inited = false;
		ctx->game_loaded = false;
	}
	ctx->core_name[0] = '\0';
	ctx->game_name[0] = '\0';
	ctx->sram_path[0] = '\0';
	ctx->shutdown_req = false;
}

static void
retro_step_one_locked (retro_ctx_t *ctx, bool present_av)
{
	if (ctx->is_demo && ctx->demo) {
		if (!retro_ensure_rgba_buf(ctx, EGFX_DEMO_W, EGFX_DEMO_H))
			return;
		uint16_t mask = atomic_load_explicit(&ctx->joypad_mask, memory_order_relaxed)
			| atomic_load_explicit(&ctx->gp_mask[0], memory_order_relaxed)
			| atomic_load_explicit(&ctx->gp_stick_dpad[0], memory_order_relaxed);
		egfx_retro_demo_step(ctx->demo, mask, ctx->rgba_buf,
		                     present_av ? ctx->demo_pcm : NULL);
		ctx->frame_w = EGFX_DEMO_W;
		ctx->frame_h = EGFX_DEMO_H;
		if (present_av) {
			if (ctx->host && ctx->host->upload_pixels) {
				ctx->host->upload_pixels(ctx->surf, ctx->rgba_buf,
				                         EGFX_DEMO_W, EGFX_DEMO_H,
				                         EGFX_DEMO_W * 4, EGFX_PIXEL_RGBA8);
				atomic_fetch_add_explicit(&ctx->frame_gen, 1, memory_order_release);
			}
			retro_audio_push(ctx, ctx->demo_pcm, EGFX_DEMO_AUDIO_FRAMES);
			retro_rewind_capture_locked(ctx);
		}
		return;
	}

	if (ctx->game_loaded && ctx->core.run) {
		ctx->skip_upload_this_frame = !present_av;
		g_tls_ctx = ctx;
		ctx->core.run();
		g_tls_ctx = NULL;
		ctx->skip_upload_this_frame = false;
		if (present_av)
			retro_rewind_capture_locked(ctx);
	}
}

static bool
retro_load_locked (retro_ctx_t *ctx, const char *core_path, const char *rom_path,
                   const char *system_dir, const char *save_dir,
                   char *err_buf, size_t err_cap)
{
	retro_unload_locked(ctx);

	if (system_dir && system_dir[0])
		snprintf(ctx->system_dir, sizeof ctx->system_dir, "%s", system_dir);
	else
		ctx->system_dir[0] = '\0';

	if (save_dir && save_dir[0])
		snprintf(ctx->save_dir, sizeof ctx->save_dir, "%s", save_dir);
	else
		ctx->save_dir[0] = '\0';

	/* Built-in playable zero-ROM arcade demo */
	if (!core_path || !core_path[0] || strcmp(core_path, RETRO_BUILTIN_DEMO_CORE) == 0) {
		ctx->demo = egfx_retro_demo_create();
		if (!ctx->demo) {
			snprintf(err_buf, err_cap, "Out of memory creating demo core");
			return false;
		}
		ctx->is_demo = true;
		ctx->target_fps = 60.0;
		ctx->frame_w = EGFX_DEMO_W;
		ctx->frame_h = EGFX_DEMO_H;
		snprintf(ctx->core_name, sizeof ctx->core_name, "egfx-retro demo");
		snprintf(ctx->game_name, sizeof ctx->game_name, "Retro Brick Breaker");
		retro_ensure_audio(ctx, EGFX_DEMO_AUDIO_RATE);
		atomic_store_explicit(&ctx->paused, 0, memory_order_release);
		atomic_store_explicit(&ctx->loaded, 1, memory_order_release);
		retro_step_one_locked(ctx, true);
		return true;
	}

	/* Load real Libretro dynamic core via dlopen / LoadLibrary */
	retro_dl_t dl = retro_dl_open(core_path);
	if (!dl) {
		snprintf(err_buf, err_cap, "Failed to open Libretro core: %s", core_path);
		return false;
	}

	retro_core_api_t c;
	memset(&c, 0, sizeof c);
	c.handle = dl;
#define LOAD_SYM(field, sym) \
	*(void **) (&c.field) = retro_dl_sym(dl, sym)
	LOAD_SYM(init, "retro_init");
	LOAD_SYM(deinit, "retro_deinit");
	LOAD_SYM(api_version, "retro_api_version");
	LOAD_SYM(get_system_info, "retro_get_system_info");
	LOAD_SYM(get_system_av_info, "retro_get_system_av_info");
	LOAD_SYM(set_environment, "retro_set_environment");
	LOAD_SYM(set_video_refresh, "retro_set_video_refresh");
	LOAD_SYM(set_audio_sample, "retro_set_audio_sample");
	LOAD_SYM(set_audio_sample_batch, "retro_set_audio_sample_batch");
	LOAD_SYM(set_input_poll, "retro_set_input_poll");
	LOAD_SYM(set_input_state, "retro_set_input_state");
	LOAD_SYM(set_controller_port_device, "retro_set_controller_port_device");
	LOAD_SYM(reset, "retro_reset");
	LOAD_SYM(run, "retro_run");
	LOAD_SYM(serialize_size, "retro_serialize_size");
	LOAD_SYM(serialize, "retro_serialize");
	LOAD_SYM(unserialize, "retro_unserialize");
	LOAD_SYM(load_game, "retro_load_game");
	LOAD_SYM(unload_game, "retro_unload_game");
	LOAD_SYM(get_memory_data, "retro_get_memory_data");
	LOAD_SYM(get_memory_size, "retro_get_memory_size");
#undef LOAD_SYM

	if (!c.init || !c.deinit || !c.set_environment || !c.set_video_refresh
	    || !c.set_audio_sample || !c.set_audio_sample_batch
	    || !c.set_input_poll || !c.set_input_state
	    || !c.load_game || !c.run) {
		retro_dl_close(dl);
		snprintf(err_buf, err_cap, "Library is not a valid Libretro core: %s", core_path);
		return false;
	}

	ctx->core = c;
	ctx->pix_fmt = RETRO_PIXEL_FORMAT_0RGB1555;
	ctx->target_fps = 60.0;

	g_tls_ctx = ctx;
	c.set_environment(retro_env_cb);
	c.set_video_refresh(retro_video_refresh_cb);
	c.set_audio_sample(retro_audio_sample_cb);
	c.set_audio_sample_batch(retro_audio_batch_cb);
	c.set_input_poll(retro_input_poll_cb);
	c.set_input_state(retro_input_state_cb);
	c.init();
	ctx->core_inited = true;

	struct retro_system_info sinfo;
	memset(&sinfo, 0, sizeof sinfo);
	if (c.get_system_info)
		c.get_system_info(&sinfo);
	snprintf(ctx->core_name, sizeof ctx->core_name, "%s",
	         (sinfo.library_name && sinfo.library_name[0])
	         ? sinfo.library_name : retro_basename(core_path));

	/* Load ROM (in-memory buffer unless core requires fullpath) */
	struct retro_game_info ginfo;
	memset(&ginfo, 0, sizeof ginfo);
	uint8_t *rom_data = NULL;
	if (rom_path && rom_path[0]) {
		ginfo.path = rom_path;
		if (!sinfo.need_fullpath) {
			FILE *fp = retro_fopen(rom_path, "rb");
			if (!fp) {
				g_tls_ctx = NULL;
				retro_unload_locked(ctx);
				snprintf(err_buf, err_cap, "Cannot open ROM file: %s", rom_path);
				return false;
			}
			fseek(fp, 0, SEEK_END);
			long fsz = ftell(fp);
			fseek(fp, 0, SEEK_SET);
			if (fsz <= 0 || fsz > 256L * 1024L * 1024L) {
				fclose(fp);
				g_tls_ctx = NULL;
				retro_unload_locked(ctx);
				snprintf(err_buf, err_cap, "ROM file empty or exceeds 256 MB: %s", rom_path);
				return false;
			}
			rom_data = malloc((size_t) fsz);
			if (!rom_data) {
				fclose(fp);
				g_tls_ctx = NULL;
				retro_unload_locked(ctx);
				snprintf(err_buf, err_cap, "Out of memory reading ROM");
				return false;
			}
			ginfo.size = fread(rom_data, 1, (size_t) fsz, fp);
			ginfo.data = rom_data;
			fclose(fp);
		}
	}

	bool loaded = c.load_game((rom_path && rom_path[0]) ? &ginfo : NULL);
	free(rom_data);
	if (!loaded) {
		g_tls_ctx = NULL;
		retro_unload_locked(ctx);
		snprintf(err_buf, err_cap, "Core %s failed to load ROM: %s",
		         ctx->core_name, rom_path ? rom_path : "(none)");
		return false;
	}
	ctx->game_loaded = true;

	if (c.set_controller_port_device)
		c.set_controller_port_device(0, RETRO_DEVICE_JOYPAD);

	struct retro_system_av_info av;
	memset(&av, 0, sizeof av);
	if (c.get_system_av_info)
		c.get_system_av_info(&av);
	g_tls_ctx = NULL;

	if (av.timing.fps >= 15.0 && av.timing.fps <= 120.0)
		ctx->target_fps = av.timing.fps;
	uint32_t sr = (av.timing.sample_rate >= 8000.0 && av.timing.sample_rate <= 192000.0)
		? (uint32_t) llround(av.timing.sample_rate) : 48000u;
	retro_ensure_audio(ctx, sr);

	snprintf(ctx->game_name, sizeof ctx->game_name, "%s",
	         (rom_path && rom_path[0]) ? retro_basename(rom_path) : ctx->core_name);
	if (ctx->save_dir[0] && rom_path && rom_path[0]) {
		snprintf(ctx->sram_path, sizeof ctx->sram_path, "%s/%s.srm",
		         ctx->save_dir, retro_basename(rom_path));
		retro_load_sram_locked(ctx);
	}

	atomic_store_explicit(&ctx->paused, 0, memory_order_release);
	atomic_store_explicit(&ctx->loaded, 1, memory_order_release);
	retro_step_one_locked(ctx, true);
	return true;
}

/* -------------------------------------------------------------------------
   60 Hz Simulation Thread (0% idle CPU when paused or hidden)
   ------------------------------------------------------------------------- */

static void
retro_emit_stats (retro_ctx_t *ctx, double fps)
{
	if (!ctx || !ctx->host || !ctx->host->emit_event)
		return;
	egfx_kv_t kvs[5];
	memset(kvs, 0, sizeof kvs);
	kvs[0].key = "fps";
	kvs[0].value.kind = EGFX_VAL_DOUBLE;
	kvs[0].value.as.d = fps;
	kvs[1].key = "paused";
	kvs[1].value.kind = EGFX_VAL_BOOL;
	kvs[1].value.as.b = atomic_load_explicit(&ctx->paused, memory_order_relaxed) != 0;
	retro_mutex_lock(&ctx->audio_mu);
	bool muted = ctx->muted_pref;
	retro_mutex_unlock(&ctx->audio_mu);
	kvs[2].key = "muted";
	kvs[2].value.kind = EGFX_VAL_BOOL;
	kvs[2].value.as.b = muted;
	kvs[3].key = "width";
	kvs[3].value.kind = EGFX_VAL_INT;
	kvs[3].value.as.i = ctx->frame_w;
	kvs[4].key = "height";
	kvs[4].value.kind = EGFX_VAL_INT;
	kvs[4].value.as.i = ctx->frame_h;
	ctx->host->emit_event(ctx->surf, "stats", kvs, 5u);
}

#ifdef _WIN32
static DWORD WINAPI retro_sim_main (LPVOID raw)
#else
static void *retro_sim_main (void *raw)
#endif
{
	retro_ctx_t *ctx = (retro_ctx_t *) raw;
	double next_tick = ctx->host->now_sec();
	double fps_win_start = next_tick;
	int fps_frames = 0;

	while (!atomic_load_explicit(&ctx->stop_thread, memory_order_acquire)) {
		bool active = atomic_load_explicit(&ctx->loaded, memory_order_acquire) != 0
			&& atomic_load_explicit(&ctx->visible, memory_order_acquire) != 0
			&& atomic_load_explicit(&ctx->paused, memory_order_acquire) == 0;

		if (!active) {
			if (fps_frames > 0) {
				fps_frames = 0;
				atomic_store_explicit(&ctx->fps_milli, 0, memory_order_relaxed);
			}
			retro_sleep_ms(20);
			next_tick = ctx->host->now_sec();
			fps_win_start = next_tick;
			continue;
		}

		double now = ctx->host->now_sec();
		if (now + 0.001 < next_tick) {
			int sleep_ms = (int) ((next_tick - now) * 1000.0);
			if (sleep_ms > 20) sleep_ms = 20;
			retro_sleep_ms(sleep_ms > 0 ? sleep_ms : 1);
			continue;
		}

		int spd_m = atomic_load_explicit(&ctx->speed_milli, memory_order_relaxed);
		if (spd_m < 250) spd_m = 250;
		if (spd_m > 8000) spd_m = 8000;
		int substeps = (spd_m >= 1500) ? ((spd_m + 500) / 1000) : 1;
		if (substeps > 6) substeps = 6;

		double base_fps = 60.0;
		retro_mutex_lock(&ctx->core_mu);
		if (atomic_load_explicit(&ctx->loaded, memory_order_acquire)) {
			base_fps = ctx->target_fps > 10.0 ? ctx->target_fps : 60.0;
			for (int s = 0; s < substeps; s++)
				retro_step_one_locked(ctx, s == substeps - 1);
			if (ctx->shutdown_req) {
				atomic_store_explicit(&ctx->paused, 1, memory_order_release);
				ctx->shutdown_req = false;
			}
		}
		retro_mutex_unlock(&ctx->core_mu);

		double step_sec = (substeps > 1)
			? (1.0 / base_fps)
			: (1.0 / (base_fps * ((double) spd_m / 1000.0)));
		next_tick += step_sec;
		double after = ctx->host->now_sec();
		if (after - next_tick > 0.1)
			next_tick = after;

		fps_frames++;
		if (after - fps_win_start >= 0.5) {
			double measured = (double) fps_frames / (after - fps_win_start);
			atomic_store_explicit(&ctx->fps_milli, (int) (measured * 1000.0 + 0.5),
			                      memory_order_relaxed);
			retro_emit_stats(ctx, measured);
			fps_win_start = after;
			fps_frames = 0;
		}
	}
#ifdef _WIN32
	return 0;
#else
	return NULL;
#endif
}

/* -------------------------------------------------------------------------
   egfx_provider_vtable_t implementation ("egfx-retro")
   ------------------------------------------------------------------------- */

static void *
retro_create (egfx_surface_t *surf, const egfx_host_api_t *host,
              const egfx_gpu_desc_t *gpu, const char *init_args)
{
	(void) gpu; (void) init_args;
	if (!surf || !host)
		return NULL;
	retro_ctx_t *ctx = calloc(1, sizeof *ctx);
	if (!ctx)
		return NULL;
	ctx->surf = surf;
	ctx->host = host;
	ctx->target_fps = 60.0;
	ctx->sample_rate = 48000u;
	ctx->volume_pref = 0.8f;
	ctx->rewind_enabled = true;

	retro_mutex_init(&ctx->core_mu);
	retro_mutex_init(&ctx->input_mu);
	retro_mutex_init(&ctx->audio_mu);
	atomic_init(&ctx->stop_thread, 0);
	atomic_init(&ctx->visible, 1);
	atomic_init(&ctx->paused, 0);
	atomic_init(&ctx->loaded, 0);
	atomic_init(&ctx->speed_milli, 1000);
	atomic_init(&ctx->fps_milli, 0);
	atomic_init(&ctx->joypad_mask, 0u);
	for (int p = 0; p < 4; p++) {
		atomic_init(&ctx->gp_mask[p], 0u);
		atomic_init(&ctx->gp_stick_dpad[p], 0u);
		for (int a = 0; a < 4; a++)
			atomic_init(&ctx->gp_axes[p][a], 0);
	}
	atomic_init(&ctx->frame_gen, 0u);
	atomic_init(&ctx->presented_gen, 0u);
	atomic_init(&ctx->surf_w, 0);
	atomic_init(&ctx->surf_h, 0);
	atomic_init(&ctx->cur_frame_w, 0);
	atomic_init(&ctx->cur_frame_h, 0);
	atomic_init(&ctx->fit_mode, 0);
	atomic_init(&ctx->ptr_x, 0);
	atomic_init(&ctx->ptr_y, 0);
	atomic_init(&ctx->ptr_in_bounds, 0);
	atomic_init(&ctx->mouse_buttons, 0);
	atomic_init(&ctx->mouse_dx, 0);
	atomic_init(&ctx->mouse_dy, 0);

	retro_keymap_set_defaults(ctx->key_to_btn);

#ifdef _WIN32
	ctx->sim_thread = CreateThread(NULL, 0, retro_sim_main, ctx, 0, NULL);
	ctx->thread_started = (ctx->sim_thread != NULL);
#else
	ctx->thread_started = (pthread_create(&ctx->sim_thread, NULL, retro_sim_main, ctx) == 0);
#endif
	return ctx;
}

static void
retro_resize (void *user, int phys_w, int phys_h, double scale)
{
	retro_ctx_t *ctx = (retro_ctx_t *) user;
	if (!ctx)
		return;
	double s = (scale > 0.0) ? scale : 1.0;
	atomic_store_explicit(&ctx->surf_w, (int) llround((double) phys_w / s), memory_order_relaxed);
	atomic_store_explicit(&ctx->surf_h, (int) llround((double) phys_h / s), memory_order_relaxed);
}

static bool
retro_needs_redraw (void *user)
{
	retro_ctx_t *ctx = (retro_ctx_t *) user;
	if (!ctx)
		return false;
	return atomic_load_explicit(&ctx->frame_gen, memory_order_acquire)
		!= atomic_load_explicit(&ctx->presented_gen, memory_order_relaxed);
}

static bool
retro_render (void *user, int phys_w, int phys_h, bool visible)
{
	(void) phys_w; (void) phys_h;
	retro_ctx_t *ctx = (retro_ctx_t *) user;
	if (!ctx)
		return false;
	int prev = atomic_exchange_explicit(&ctx->visible, visible ? 1 : 0, memory_order_acq_rel);
	if (!visible && prev != 0)
		retro_audio_clear(ctx);
	if (visible) {
		uint64_t g = atomic_load_explicit(&ctx->frame_gen, memory_order_acquire);
		atomic_store_explicit(&ctx->presented_gen, g, memory_order_release);
	}
	/* Always return false so egfx L0's native Metal/D3D11/Vulkan blitter
	   presents staged pixels honoring :fit and :pixel-filter. */
	return false;
}

static int
retro_gamepad_btn_to_joypad (uint32_t code)
{
	switch (code) {
	case EGFX_GP_BTN_SOUTH:      return RETRO_DEVICE_ID_JOYPAD_B;
	case EGFX_GP_BTN_EAST:       return RETRO_DEVICE_ID_JOYPAD_A;
	case EGFX_GP_BTN_WEST:       return RETRO_DEVICE_ID_JOYPAD_Y;
	case EGFX_GP_BTN_NORTH:      return RETRO_DEVICE_ID_JOYPAD_X;
	case EGFX_GP_BTN_L1:         return RETRO_DEVICE_ID_JOYPAD_L;
	case EGFX_GP_BTN_R1:         return RETRO_DEVICE_ID_JOYPAD_R;
	case EGFX_GP_BTN_L2:         return RETRO_DEVICE_ID_JOYPAD_L2;
	case EGFX_GP_BTN_R2:         return RETRO_DEVICE_ID_JOYPAD_R2;
	case EGFX_GP_BTN_SELECT:     return RETRO_DEVICE_ID_JOYPAD_SELECT;
	case EGFX_GP_BTN_START:      return RETRO_DEVICE_ID_JOYPAD_START;
	case EGFX_GP_BTN_L3:         return RETRO_DEVICE_ID_JOYPAD_L3;
	case EGFX_GP_BTN_R3:         return RETRO_DEVICE_ID_JOYPAD_R3;
	case EGFX_GP_BTN_DPAD_UP:    return RETRO_DEVICE_ID_JOYPAD_UP;
	case EGFX_GP_BTN_DPAD_DOWN:  return RETRO_DEVICE_ID_JOYPAD_DOWN;
	case EGFX_GP_BTN_DPAD_LEFT:  return RETRO_DEVICE_ID_JOYPAD_LEFT;
	case EGFX_GP_BTN_DPAD_RIGHT: return RETRO_DEVICE_ID_JOYPAD_RIGHT;
	default:                     return -1;
	}
}

static void
retro_on_input (void *user, const egfx_input_event_t *ev)
{
	retro_ctx_t *ctx = (retro_ctx_t *) user;
	if (!ctx || !ev)
		return;
	if (ev->type == EGFX_EV_FOCUS_OUT) {
		atomic_store_explicit(&ctx->joypad_mask, 0u, memory_order_relaxed);
		atomic_store_explicit(&ctx->mouse_buttons, 0, memory_order_relaxed);
		return;
	}
	if (ev->type == EGFX_EV_FOCUS_IN) {
		return;
	}
	if (ev->type == EGFX_EV_POINTER_MOVE || ev->type == EGFX_EV_POINTER_DOWN
	    || ev->type == EGFX_EV_POINTER_UP || ev->type == EGFX_EV_POINTER_LEAVE) {
		if (ev->type == EGFX_EV_POINTER_LEAVE) {
			atomic_store_explicit(&ctx->ptr_in_bounds, 0, memory_order_relaxed);
			atomic_store_explicit(&ctx->mouse_buttons, 0, memory_order_relaxed);
			return;
		}
		int sw = atomic_load_explicit(&ctx->surf_w, memory_order_relaxed);
		int sh = atomic_load_explicit(&ctx->surf_h, memory_order_relaxed);
		int fw = atomic_load_explicit(&ctx->cur_frame_w, memory_order_relaxed);
		int fh = atomic_load_explicit(&ctx->cur_frame_h, memory_order_relaxed);
		if (sw > 0 && sh > 0) {
			double rx = 0.0, ry = 0.0, rw = (double) sw, rh = (double) sh;
			int fit = atomic_load_explicit(&ctx->fit_mode, memory_order_relaxed);
			if (fw > 0 && fh > 0 && fit != 2) {
				double sx = (double) sw / (double) fw;
				double sy = (double) sh / (double) fh;
				double sc = sx < sy ? sx : sy;
				if (fit == 1 && sc >= 1.0)
					sc = floor(sc);
				rw = (double) fw * sc;
				rh = (double) fh * sc;
				rx = ((double) sw - rw) * 0.5;
				ry = ((double) sh - rh) * 0.5;
			}
			double nx = (rw > 0.0) ? (ev->x - rx) / rw : -1.0;
			double ny = (rh > 0.0) ? (ev->y - ry) / rh : -1.0;
			bool inb = (nx >= 0.0 && nx <= 1.0 && ny >= 0.0 && ny <= 1.0);
			atomic_store_explicit(&ctx->ptr_in_bounds, inb ? 1 : 0, memory_order_relaxed);
			if (inb) {
				int px = (int) llround((nx * 2.0 - 1.0) * 32767.0);
				int py = (int) llround((ny * 2.0 - 1.0) * 32767.0);
				if (px < -32767) px = -32767;
				if (px >  32767) px =  32767;
				if (py < -32767) py = -32767;
				if (py >  32767) py =  32767;
				atomic_store_explicit(&ctx->ptr_x, px, memory_order_relaxed);
				atomic_store_explicit(&ctx->ptr_y, py, memory_order_relaxed);
			}
		}
		if (ev->type == EGFX_EV_POINTER_MOVE) {
			if (ev->dx != 0.0)
				atomic_fetch_add_explicit(&ctx->mouse_dx, (int) llround(ev->dx), memory_order_relaxed);
			if (ev->dy != 0.0)
				atomic_fetch_add_explicit(&ctx->mouse_dy, (int) llround(ev->dy), memory_order_relaxed);
		} else {
			int bit = 0;
			if (ev->code == 1u) bit = 1;
			else if (ev->code == 2u) bit = 2;
			else if (ev->code == 3u) bit = 4;
			if (bit != 0) {
				if (ev->type == EGFX_EV_POINTER_DOWN)
					atomic_fetch_or_explicit(&ctx->mouse_buttons, bit, memory_order_relaxed);
				else
					atomic_fetch_and_explicit(&ctx->mouse_buttons, ~bit, memory_order_relaxed);
			}
		}
		return;
	}
	if (ev->type == EGFX_EV_GAMEPAD_BUTTON_DOWN || ev->type == EGFX_EV_GAMEPAD_BUTTON_UP) {
		unsigned port = ev->clicks;
		if (port >= 4u)
			return;
		int jid = retro_gamepad_btn_to_joypad(ev->code);
		if (jid < 0 || jid >= 16)
			return;
		uint16_t bit = (uint16_t) (1u << jid);
		if (ev->type == EGFX_EV_GAMEPAD_BUTTON_DOWN)
			atomic_fetch_or_explicit(&ctx->gp_mask[port], bit, memory_order_relaxed);
		else
			atomic_fetch_and_explicit(&ctx->gp_mask[port], (uint16_t) (~bit), memory_order_relaxed);
		return;
	}
	if (ev->type == EGFX_EV_GAMEPAD_AXIS) {
		unsigned port = ev->clicks;
		if (port >= 4u)
			return;
		double v = ev->x;
		if (v < -1.0) v = -1.0;
		if (v >  1.0) v =  1.0;
		int iv = (int) llround(v * 32767.0);
		if (ev->code <= EGFX_GP_AXIS_RIGHT_Y)
			atomic_store_explicit(&ctx->gp_axes[port][ev->code], iv, memory_order_relaxed);
		if (ev->code == EGFX_GP_AXIS_LEFT_X) {
			uint16_t clr = (uint16_t) ~((1u << RETRO_DEVICE_ID_JOYPAD_LEFT)
			                            | (1u << RETRO_DEVICE_ID_JOYPAD_RIGHT));
			uint16_t cur = atomic_load_explicit(&ctx->gp_stick_dpad[port], memory_order_relaxed) & clr;
			if (v < -0.35) cur |= (uint16_t) (1u << RETRO_DEVICE_ID_JOYPAD_LEFT);
			if (v >  0.35) cur |= (uint16_t) (1u << RETRO_DEVICE_ID_JOYPAD_RIGHT);
			atomic_store_explicit(&ctx->gp_stick_dpad[port], cur, memory_order_relaxed);
		} else if (ev->code == EGFX_GP_AXIS_LEFT_Y) {
			uint16_t clr = (uint16_t) ~((1u << RETRO_DEVICE_ID_JOYPAD_UP)
			                            | (1u << RETRO_DEVICE_ID_JOYPAD_DOWN));
			uint16_t cur = atomic_load_explicit(&ctx->gp_stick_dpad[port], memory_order_relaxed) & clr;
			if (v < -0.35) cur |= (uint16_t) (1u << RETRO_DEVICE_ID_JOYPAD_UP);
			if (v >  0.35) cur |= (uint16_t) (1u << RETRO_DEVICE_ID_JOYPAD_DOWN);
			atomic_store_explicit(&ctx->gp_stick_dpad[port], cur, memory_order_relaxed);
		}
		return;
	}
	if (ev->type == EGFX_EV_GAMEPAD_DISCONNECTED) {
		unsigned port = ev->clicks;
		if (port < 4u) {
			atomic_store_explicit(&ctx->gp_mask[port], 0u, memory_order_relaxed);
			atomic_store_explicit(&ctx->gp_stick_dpad[port], 0u, memory_order_relaxed);
			for (int a = 0; a < 4; a++)
				atomic_store_explicit(&ctx->gp_axes[port][a], 0, memory_order_relaxed);
		}
		return;
	}
	if (ev->type != EGFX_EV_KEY_DOWN && ev->type != EGFX_EV_KEY_UP)
		return;
	if (ev->code >= 256u)
		return;
	retro_mutex_lock(&ctx->input_mu);
	int8_t btn = ctx->key_to_btn[ev->code];
	retro_mutex_unlock(&ctx->input_mu);
	if (btn < 0 || btn >= 16)
		return;
	uint16_t bit = (uint16_t) (1u << btn);
	if (ev->type == EGFX_EV_KEY_DOWN)
		atomic_fetch_or_explicit(&ctx->joypad_mask, bit, memory_order_relaxed);
	else
		atomic_fetch_and_explicit(&ctx->joypad_mask, (uint16_t) (~bit), memory_order_relaxed);
}

static const char *
retro_arg_str (const egfx_val_t *args, size_t nargs, size_t idx)
{
	if (idx >= nargs)
		return NULL;
	if (args[idx].kind == EGFX_VAL_STRING || args[idx].kind == EGFX_VAL_SYMBOL)
		return args[idx].as.str.ptr;
	return NULL;
}

static double
retro_arg_num (const egfx_val_t *args, size_t nargs, size_t idx, double def)
{
	if (idx >= nargs)
		return def;
	if (args[idx].kind == EGFX_VAL_DOUBLE) return args[idx].as.d;
	if (args[idx].kind == EGFX_VAL_INT)    return (double) args[idx].as.i;
	return def;
}

static bool
retro_save_state_locked (retro_ctx_t *ctx, const char *path,
                         char *err_buf, size_t err_cap)
{
	if (!path || !path[0]) {
		snprintf(err_buf, err_cap, "Missing save-state file path");
		return false;
	}
	size_t sz = 0;
	if (ctx->is_demo && ctx->demo) {
		sz = egfx_retro_demo_serialize_size();
	} else if (ctx->game_loaded && ctx->core.serialize_size && ctx->core.serialize) {
		g_tls_ctx = ctx;
		sz = ctx->core.serialize_size();
		g_tls_ctx = NULL;
	}
	if (sz == 0 || sz > 128u * 1024u * 1024u) {
		snprintf(err_buf, err_cap, "Active core does not support save states");
		return false;
	}
	void *buf = malloc(sz);
	if (!buf) {
		snprintf(err_buf, err_cap, "Out of memory allocating save state");
		return false;
	}
	bool ok = false;
	if (ctx->is_demo && ctx->demo) {
		ok = egfx_retro_demo_serialize(ctx->demo, buf, sz);
	} else {
		g_tls_ctx = ctx;
		ok = ctx->core.serialize(buf, sz);
		g_tls_ctx = NULL;
	}
	if (!ok) {
		free(buf);
		snprintf(err_buf, err_cap, "Core failed to serialize state");
		return false;
	}
	FILE *fp = retro_fopen(path, "wb");
	if (!fp) {
		free(buf);
		snprintf(err_buf, err_cap, "Cannot write state file: %s", path);
		return false;
	}
	size_t wrote = fwrite(buf, 1, sz, fp);
	fclose(fp);
	free(buf);
	if (wrote != sz) {
		snprintf(err_buf, err_cap, "Short write saving state: %s", path);
		return false;
	}
	return true;
}

static bool
retro_load_state_locked (retro_ctx_t *ctx, const char *path,
                         char *err_buf, size_t err_cap)
{
	if (!path || !path[0]) {
		snprintf(err_buf, err_cap, "Missing load-state file path");
		return false;
	}
	FILE *fp = retro_fopen(path, "rb");
	if (!fp) {
		snprintf(err_buf, err_cap, "State file not found: %s", path);
		return false;
	}
	fseek(fp, 0, SEEK_END);
	long fsz = ftell(fp);
	fseek(fp, 0, SEEK_SET);
	if (fsz <= 0 || fsz > 128L * 1024L * 1024L) {
		fclose(fp);
		snprintf(err_buf, err_cap, "Invalid state file size: %s", path);
		return false;
	}
	void *buf = malloc((size_t) fsz);
	if (!buf) {
		fclose(fp);
		snprintf(err_buf, err_cap, "Out of memory reading state");
		return false;
	}
	size_t got = fread(buf, 1, (size_t) fsz, fp);
	fclose(fp);
	if (got != (size_t) fsz) {
		free(buf);
		snprintf(err_buf, err_cap, "Failed to read state file: %s", path);
		return false;
	}
	bool ok = false;
	if (ctx->is_demo && ctx->demo) {
		ok = egfx_retro_demo_unserialize(ctx->demo, buf, got);
	} else if (ctx->game_loaded && ctx->core.unserialize) {
		g_tls_ctx = ctx;
		ok = ctx->core.unserialize(buf, got);
		g_tls_ctx = NULL;
	}
	free(buf);
	if (!ok) {
		snprintf(err_buf, err_cap, "Core rejected save state file");
		return false;
	}
	retro_audio_clear(ctx);
	retro_step_one_locked(ctx, true);
	return true;
}

static bool
retro_rewind_step_locked (retro_ctx_t *ctx, int steps, int *remaining_out,
                          char *err_buf, size_t err_cap)
{
	if (!ctx || !ctx->rewind_enabled || ctx->rewind_count <= 0 || ctx->rewind_cap <= 0) {
		snprintf(err_buf, err_cap, "No rewind history available");
		return false;
	}
	if (steps < 1) steps = 1;
	if (steps > ctx->rewind_count) steps = ctx->rewind_count;

	int target_idx = 0;
	for (int i = 0; i < steps; i++) {
		ctx->rewind_head = (ctx->rewind_head - 1 + ctx->rewind_cap) % ctx->rewind_cap;
		ctx->rewind_count--;
		target_idx = ctx->rewind_head;
	}

	const uint8_t *buf = ctx->rewind_slots[target_idx];
	size_t sz = ctx->rewind_sizes[target_idx];
	if (!buf || sz == 0) {
		snprintf(err_buf, err_cap, "Empty rewind snapshot");
		return false;
	}

	bool ok = false;
	if (ctx->is_demo && ctx->demo) {
		ok = egfx_retro_demo_unserialize(ctx->demo, buf, sz);
	} else if (ctx->game_loaded && ctx->core.unserialize) {
		g_tls_ctx = ctx;
		ok = ctx->core.unserialize(buf, sz);
		g_tls_ctx = NULL;
	}
	if (!ok) {
		snprintf(err_buf, err_cap, "Core rejected rewind snapshot");
		return false;
	}
	retro_audio_clear(ctx);
	ctx->suppress_rewind_capture = true;
	retro_step_one_locked(ctx, true);
	ctx->suppress_rewind_capture = false;
	ctx->rewind_tick = 0;
	if (remaining_out)
		*remaining_out = ctx->rewind_count;
	return true;
}

static bool
retro_call (void *user, const char *method,
            const egfx_val_t *args, size_t nargs,
            egfx_val_t *out, char *err_buf, size_t err_cap)
{
	retro_ctx_t *ctx = (retro_ctx_t *) user;
	if (!ctx || !method)
		return false;

	if (strcmp(method, "load") == 0) {
		const char *core = retro_arg_str(args, nargs, 0);
		const char *rom  = retro_arg_str(args, nargs, 1);
		const char *sysd = retro_arg_str(args, nargs, 2);
		const char *savd = retro_arg_str(args, nargs, 3);
		retro_mutex_lock(&ctx->core_mu);
		bool ok = retro_load_locked(ctx, core, rom, sysd, savd, err_buf, err_cap);
		retro_mutex_unlock(&ctx->core_mu);
		if (!ok)
			return false;
		out->kind = EGFX_VAL_BOOL;
		out->as.b = true;
		return true;
	}

	if (strcmp(method, "pause") == 0) {
		atomic_store_explicit(&ctx->paused, 1, memory_order_release);
		retro_audio_clear(ctx);
		out->kind = EGFX_VAL_BOOL;
		out->as.b = true;
		return true;
	}

	if (strcmp(method, "resume") == 0) {
		atomic_store_explicit(&ctx->paused, 0, memory_order_release);
		out->kind = EGFX_VAL_BOOL;
		out->as.b = false;
		return true;
	}

	if (strcmp(method, "toggle-pause") == 0) {
		int cur = atomic_load_explicit(&ctx->paused, memory_order_acquire);
		int next = cur ? 0 : 1;
		atomic_store_explicit(&ctx->paused, next, memory_order_release);
		if (next)
			retro_audio_clear(ctx);
		out->kind = EGFX_VAL_BOOL;
		out->as.b = (next != 0);
		return true;
	}

	if (strcmp(method, "reset") == 0) {
		retro_mutex_lock(&ctx->core_mu);
		retro_rewind_clear_locked(ctx);
		if (ctx->is_demo && ctx->demo) {
			egfx_retro_demo_reset(ctx->demo);
			retro_step_one_locked(ctx, true);
		} else if (ctx->game_loaded && ctx->core.reset) {
			g_tls_ctx = ctx;
			ctx->core.reset();
			g_tls_ctx = NULL;
			retro_step_one_locked(ctx, true);
		}
		retro_audio_clear(ctx);
		retro_mutex_unlock(&ctx->core_mu);
		out->kind = EGFX_VAL_BOOL;
		out->as.b = true;
		return true;
	}

	if (strcmp(method, "save-state") == 0) {
		const char *path = retro_arg_str(args, nargs, 0);
		retro_mutex_lock(&ctx->core_mu);
		bool ok = retro_save_state_locked(ctx, path, err_buf, err_cap);
		retro_mutex_unlock(&ctx->core_mu);
		if (!ok) return false;
		out->kind = EGFX_VAL_BOOL;
		out->as.b = true;
		return true;
	}

	if (strcmp(method, "load-state") == 0) {
		const char *path = retro_arg_str(args, nargs, 0);
		retro_mutex_lock(&ctx->core_mu);
		bool ok = retro_load_state_locked(ctx, path, err_buf, err_cap);
		retro_mutex_unlock(&ctx->core_mu);
		if (!ok) return false;
		out->kind = EGFX_VAL_BOOL;
		out->as.b = true;
		return true;
	}

	if (strcmp(method, "set-speed") == 0) {
		double mult = retro_arg_num(args, nargs, 0, 1.0);
		if (mult < 0.25) mult = 0.25;
		if (mult > 8.0) mult = 8.0;
		atomic_store_explicit(&ctx->speed_milli, (int) (mult * 1000.0 + 0.5),
		                      memory_order_relaxed);
		out->kind = EGFX_VAL_DOUBLE;
		out->as.d = mult;
		return true;
	}

	if (strcmp(method, "set-mute") == 0) {
		retro_mutex_lock(&ctx->audio_mu);
		bool mute = (nargs >= 1)
			? (args[0].kind == EGFX_VAL_BOOL ? args[0].as.b
			   : (args[0].kind == EGFX_VAL_INT ? args[0].as.i != 0
			      : args[0].kind != EGFX_VAL_NIL))
			: !ctx->muted_pref;
		ctx->muted_pref = mute;
		if (ctx->audio)
			egfx_audio_stream_set_mute(ctx->audio, mute);
		retro_mutex_unlock(&ctx->audio_mu);
		out->kind = EGFX_VAL_BOOL;
		out->as.b = mute;
		return true;
	}

	if (strcmp(method, "set-volume") == 0) {
		float vol = (float) retro_arg_num(args, nargs, 0, 0.8);
		if (vol < 0.0f) vol = 0.0f;
		if (vol > 1.0f) vol = 1.0f;
		retro_mutex_lock(&ctx->audio_mu);
		ctx->volume_pref = vol;
		if (ctx->audio)
			egfx_audio_stream_set_volume(ctx->audio, vol);
		retro_mutex_unlock(&ctx->audio_mu);
		out->kind = EGFX_VAL_DOUBLE;
		out->as.d = (double) vol;
		return true;
	}

	if (strcmp(method, "set-keymap") == 0) {
		const char *spec = retro_arg_str(args, nargs, 0);
		retro_keymap_parse(ctx, spec);
		out->kind = EGFX_VAL_BOOL;
		out->as.b = true;
		return true;
	}

	if (strcmp(method, "set-fit") == 0) {
		const char *mode = retro_arg_str(args, nargs, 0);
		int fm = 0;
		if (mode && strcmp(mode, "integer") == 0) fm = 1;
		else if (mode && strcmp(mode, "fill") == 0) fm = 2;
		atomic_store_explicit(&ctx->fit_mode, fm, memory_order_relaxed);
		out->kind = EGFX_VAL_INT;
		out->as.i = fm;
		return true;
	}

	if (strcmp(method, "rewind-step") == 0) {
		int steps = (int) llround(retro_arg_num(args, nargs, 0, 1.0));
		int remaining = 0;
		retro_mutex_lock(&ctx->core_mu);
		bool ok = retro_rewind_step_locked(ctx, steps, &remaining, err_buf, err_cap);
		retro_mutex_unlock(&ctx->core_mu);
		if (!ok) return false;
		out->kind = EGFX_VAL_INT;
		out->as.i = remaining;
		return true;
	}

	if (strcmp(method, "set-rewind") == 0) {
		bool enable = (nargs >= 1)
			? (args[0].kind == EGFX_VAL_BOOL ? args[0].as.b
			   : (args[0].kind == EGFX_VAL_INT ? args[0].as.i != 0
			      : args[0].kind != EGFX_VAL_NIL))
			: !ctx->rewind_enabled;
		retro_mutex_lock(&ctx->core_mu);
		ctx->rewind_enabled = enable;
		if (!enable)
			retro_rewind_clear_locked(ctx);
		retro_mutex_unlock(&ctx->core_mu);
		out->kind = EGFX_VAL_BOOL;
		out->as.b = enable;
		return true;
	}

	if (strcmp(method, "rewind-stats") == 0) {
		char *buf = malloc(256u);
		if (!buf) {
			snprintf(err_buf, err_cap, "Out of memory");
			return false;
		}
		retro_mutex_lock(&ctx->core_mu);
		int n = snprintf(
			buf, 256u, "enabled=%d\nslots=%d\ncap=%d\nbytes=%zu\n",
			ctx->rewind_enabled ? 1 : 0, ctx->rewind_count,
			ctx->rewind_cap, ctx->rewind_total_bytes);
		retro_mutex_unlock(&ctx->core_mu);
		out->kind = EGFX_VAL_STRING;
		out->as.str.ptr = buf;
		out->as.str.len = (n > 0) ? (size_t) n : 0u;
		out->owned = true;
		return true;
	}

	if (strcmp(method, "stats") == 0) {
		char *buf = malloc(1024u);
		if (!buf) {
			snprintf(err_buf, err_cap, "Out of memory");
			return false;
		}
		retro_mutex_lock(&ctx->core_mu);
		double fps = (double) atomic_load_explicit(&ctx->fps_milli, memory_order_relaxed) / 1000.0;
		int paused = atomic_load_explicit(&ctx->paused, memory_order_relaxed) ? 1 : 0;
		double speed = (double) atomic_load_explicit(&ctx->speed_milli, memory_order_relaxed) / 1000.0;
		retro_mutex_lock(&ctx->audio_mu);
		bool muted = ctx->muted_pref;
		retro_mutex_unlock(&ctx->audio_mu);
		int n = snprintf(
			buf, 1024u,
			"fps=%.1f\npaused=%d\nmuted=%d\nspeed=%.2f\nwidth=%d\nheight=%d\ncore=%s\ngame=%s\n",
			fps, paused, muted ? 1 : 0, speed,
			ctx->frame_w, ctx->frame_h, ctx->core_name, ctx->game_name);
		retro_mutex_unlock(&ctx->core_mu);
		out->kind = EGFX_VAL_STRING;
		out->as.str.ptr = buf;
		out->as.str.len = (n > 0) ? (size_t) n : 0u;
		out->owned = true;
		return true;
	}

	snprintf(err_buf, err_cap, "Unknown egfx-retro method: %s", method);
	return false;
}

static void
retro_destroy (void *user)
{
	retro_ctx_t *ctx = (retro_ctx_t *) user;
	if (!ctx)
		return;
	atomic_store_explicit(&ctx->stop_thread, 1, memory_order_release);
	if (ctx->thread_started) {
#ifdef _WIN32
		WaitForSingleObject(ctx->sim_thread, INFINITE);
		CloseHandle(ctx->sim_thread);
#else
		pthread_join(ctx->sim_thread, NULL);
#endif
		ctx->thread_started = false;
	}
	retro_mutex_lock(&ctx->core_mu);
	retro_unload_locked(ctx);
	retro_mutex_unlock(&ctx->core_mu);
	retro_mutex_lock(&ctx->audio_mu);
	egfx_audio_stream_t *audio = ctx->audio;
	ctx->audio = NULL;
	retro_mutex_unlock(&ctx->audio_mu);
	if (audio)
		egfx_audio_stream_destroy(audio);
	free(ctx->rgba_buf);
	retro_mutex_destroy(&ctx->audio_mu);
	retro_mutex_destroy(&ctx->input_mu);
	retro_mutex_destroy(&ctx->core_mu);
	free(ctx);
}

static const egfx_provider_vtable_t g_retro_vtable = {
	.abi_version  = EGFX_ABI_VERSION,
	.name         = "egfx-retro",
	.create       = retro_create,
	.resize       = retro_resize,
	.render       = retro_render,
	.grab_rgba    = NULL, /* egfx L0 blitter handles snapshot grab with fit/filter */
	.on_input     = retro_on_input,
	.destroy      = retro_destroy,
	.needs_redraw = retro_needs_redraw,
	.call         = retro_call,
};

/* -------------------------------------------------------------------------
   Emacs Dynamic Module Entry Point
   ------------------------------------------------------------------------- */

static emacs_value
f_retro_version (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) nargs; (void) args; (void) data;
	return env->make_integer(env, EGFX_RETRO_NATIVE_VERSION);
}

static emacs_value
f_retro_available_p (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) nargs; (void) args; (void) data;
	return env->intern(env, "t");
}

static emacs_value
f_retro_register_egfx (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) data;
	if (nargs < 1 || !env->is_not_nil(env, args[0]))
		return env->intern(env, "nil");
	const egfx_host_api_t *host = (const egfx_host_api_t *) env->get_user_ptr(env, args[0]);
	if (!host || host->abi_version != EGFX_ABI_VERSION || !host->register_provider)
		return env->intern(env, "nil");
	bool ok = host->register_provider(&g_retro_vtable);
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
		{ "egfx-retro--native-version",       0, 0, f_retro_version },
		{ "egfx-retro--native-available-p",   0, 0, f_retro_available_p },
		{ "egfx-retro--native-register-egfx", 1, 1, f_retro_register_egfx },
	};
	for (size_t i = 0; i < sizeof(funcs) / sizeof(funcs[0]); i++) {
		emacs_value fn = env->make_function(
			env, funcs[i].min_args, funcs[i].max_args, funcs[i].fn, "", NULL);
		emacs_value a[2] = { env->intern(env, funcs[i].name), fn };
		env->funcall(env, defalias, 2, a);
	}
	emacs_value prov[1] = { env->intern(env, "egfx-retro-native") };
	env->funcall(env, env->intern(env, "provide"), 1, prov);
	return 0;
}
