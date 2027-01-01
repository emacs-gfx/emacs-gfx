/* egfx_internal.h --- Ultra-thin L0 microkernel internals  -*- c-file-style: "linux" -*-

   Strictly L0 host infrastructure only: zero knowledge of shaders, 2D vector
   primitives, fonts, or OpenGL.  Every renderer (built-in or external)
   communicates exclusively through `egfx_abi.h'.

   Copyright (C) 2026  ETAF contributors

   This file is free software: you can redistribute it and/or modify it
   under the terms of the GNU General Public License as published by the
   Free Software Foundation, either version 3 of the License, or (at your
   option) any later version.  */

#ifndef EGFX_INTERNAL_H
#define EGFX_INTERNAL_H

#include "egfx_abi.h"

#include <stdatomic.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef _WIN32
#  ifndef _WIN32_WINNT
#    define _WIN32_WINNT 0x0601
#  endif
#  ifndef WIN32_LEAN_AND_MEAN
#    define WIN32_LEAN_AND_MEAN
#  endif
#  include <windows.h>
typedef CRITICAL_SECTION egfx_mutex_t;
#else
#  include <pthread.h>
typedef pthread_mutex_t egfx_mutex_t;
#endif

static inline void egfx_mutex_init (egfx_mutex_t *m)
{
#ifdef _WIN32
	InitializeCriticalSection(m);
#else
	pthread_mutex_init(m, NULL);
#endif
}

static inline void egfx_mutex_destroy (egfx_mutex_t *m)
{
#ifdef _WIN32
	DeleteCriticalSection(m);
#else
	pthread_mutex_destroy(m);
#endif
}

static inline void egfx_mutex_lock (egfx_mutex_t *m)
{
#ifdef _WIN32
	EnterCriticalSection(m);
#else
	pthread_mutex_lock(m);
#endif
}

static inline void egfx_mutex_unlock (egfx_mutex_t *m)
{
#ifdef _WIN32
	LeaveCriticalSection(m);
#else
	pthread_mutex_unlock(m);
#endif
}

typedef struct {
	double x, y, w, h;
} egfx_rect_t;

#define EGFX_MAX_HOLES 16
#define EGFX_EVENT_QUEUE_CAP 256
#define EGFX_CUSTOM_EVENT_MAX_KV 12

typedef struct {
	double x, y, w, h;
	double clip_x, clip_y, clip_w, clip_h;
	bool visible;
	bool transparent;
	double opacity;
	double corner_radius;
	int z_index;
	egfx_pointer_mode_t pointer_mode;
	egfx_keyboard_mode_t keyboard_mode;
	egfx_pacing_t pacing;
	double max_fps;
	egfx_fit_mode_t fit_mode;
	egfx_filter_mode_t filter_mode;
	float bg_rgba[4];
	int hole_count;
	egfx_rect_t holes[EGFX_MAX_HOLES];
	double right_hit_inset;
	bool gamepad_enabled;
} egfx_surface_config_t;

typedef struct {
	bool is_custom;
	egfx_input_event_t input;
	char custom_type[64];
	int kv_count;
	char kv_keys[EGFX_CUSTOM_EVENT_MAX_KV][32];
	egfx_val_t kv_vals[EGFX_CUSTOM_EVENT_MAX_KV];
} egfx_queued_event_t;

typedef struct egfx_host egfx_host_t;

/* Optional native pixel-blitter hooks supplied once by L1 bootstrap so L0
   can present `host->upload_pixels' frames on Metal/D3D11/Vulkan without
   L0 ever seeing L1 provider headers or shaders. */
typedef struct {
	void *(*create)(const egfx_gpu_desc_t *gpu);
	void (*resize)(void *blitter, int phys_w, int phys_h);
	void (*upload)(void *blitter, const uint8_t *rgba, int w, int h);
	void (*set_present_mode)(void *blitter, egfx_fit_mode_t fit, egfx_filter_mode_t filter);
	void (*set_subviewport)(void *blitter, int fb_w, int fb_h, int vp_x, int vp_y);
	bool (*render)(void *blitter, int phys_w, int phys_h, const float clear_rgba[4]);
	bool (*grab)(void *blitter, int w, int h, const float clear_rgba[4], uint8_t *dst_rgba);
	void (*destroy)(void *blitter);
} egfx_blitter_ops_t;

struct egfx_surface {
	const egfx_provider_vtable_t *vtable;
	void *provider_user;
	char *init_args;

	egfx_host_t *host;
	egfx_gpu_desc_t gpu_desc;
	bool gpu_ready;
	bool native_container;
	bool external_swapchain;

	/* Lazily created native pixel blitter for `host->upload_pixels' providers */
	void *blit_px;
	atomic_uint_fast64_t blit_uploaded_gen;

	egfx_mutex_t mu;
	atomic_int refcount;
	atomic_int destroyed;
	atomic_int visible;
	atomic_uint_fast64_t frames;

	egfx_surface_config_t cfg;
	int phys_w;
	int phys_h;
	int subvp_fb_w;
	int subvp_fb_h;
	int subvp_x;
	int subvp_y;
	double scale;
	double mouse_x;
	double mouse_y;
	bool mouse_down;

	/* Double-buffered `host->upload_pixels' staging for zero-malloc 60 FPS */
	uint8_t *staged_rgba;
	size_t staged_cap;
	uint8_t *staged_scratch;
	size_t staged_scratch_cap;
	uint8_t *staged_upload;
	size_t staged_upload_cap;
	int staged_w;
	int staged_h;
	atomic_uint_fast64_t staged_gen;

	/* Unified ring buffer of native input + provider semantic events */
	egfx_queued_event_t ev_queue[EGFX_EVENT_QUEUE_CAP];
	int ev_head;
	int ev_tail;
};

/* Monotonic wall clock in seconds */
double egfx_now_sec (void);

/* Surface refcounting & event queue + pipe wakeup */
void egfx_surface_retain (egfx_surface_t *s);
void egfx_surface_release (egfx_surface_t *s);
void egfx_surface_push_event (egfx_surface_t *s, const egfx_input_event_t *ev);
void egfx_surface_emit_custom (egfx_surface_t *s, const char *event_type,
                               const egfx_kv_t *fields, size_t nfields);
void egfx_request_tooltip_dismiss (void);
int egfx_surface_pop_events_ex (egfx_surface_t *s, egfx_queued_event_t *out,
                                int max_n, bool *out_more);
void egfx_queued_event_free (egfx_queued_event_t *ev);
void egfx_val_free (egfx_val_t *v);

/* Global provider registry & host API */
const egfx_host_api_t *egfx_get_host_api (void);
const egfx_provider_vtable_t *egfx_find_provider (const char *name);
bool egfx_register_provider_vtable (const egfx_provider_vtable_t *vtable);

/* L1 bootstrap hooks (implemented in native/providers/egfx_providers_init.c) */
typedef bool (*egfx_text_measure_fn)(const char *utf8, float size_px,
                                     const char *family, uint32_t flags,
                                     float *out_w, float *out_h,
                                     float *out_ascent, float *out_descent);
typedef bool (*egfx_font_avail_fn)(const char *family);
typedef void (*egfx_d2_subviewport_fn)(void *provider_user,
                                       int fb_w, int fb_h,
                                       int vp_x, int vp_y);
typedef void (*egfx_thread_exit_fn)(void);
void egfx_core_set_text_measurer (egfx_text_measure_fn fn);
void egfx_core_set_font_checker (egfx_font_avail_fn fn);
void egfx_core_set_thread_cleanup (egfx_thread_exit_fn fn);
void egfx_core_notify_thread_exit (void);
void egfx_core_set_pixel_blitter (const egfx_blitter_ops_t *ops);
void egfx_core_set_d2_subviewport (const egfx_provider_vtable_t *vtable,
                                   egfx_d2_subviewport_fn fn);
void egfx_core_set_surface_subviewport (egfx_surface_t *s,
                                        int fb_w, int fb_h,
                                        int vp_x, int vp_y);
extern void egfx_register_builtin_providers (const egfx_host_api_t *host);

/* L0 surface render / resize / snapshot dispatch & TIFF encoder (egfx_dispatch.c) */
typedef enum {
	EGFX_RENDER_IDLE      = 0, /* Nothing to draw (e.g., no staged pixels yet) */
	EGFX_RENDER_PRESENTED = 1, /* Frame encoded and presented */
	EGFX_RENDER_BUSY      = 2  /* Transient GPU/drawable unavailability; bounded retry ok */
} egfx_render_status_t;

bool egfx_core_needs_redraw (egfx_surface_t *s);
void egfx_core_resize_surface (egfx_surface_t *s, int phys_w, int phys_h, double scale);
egfx_render_status_t egfx_core_render_surface (egfx_surface_t *s, int phys_w, int phys_h);
void egfx_core_drain_hidden (egfx_surface_t *s);
bool egfx_core_grab_rgba (egfx_surface_t *s, int w, int h, uint8_t *dst_rgba);
void egfx_core_destroy_blitter (egfx_surface_t *s);
uint8_t *egfx_encode_tiff_rgb24 (const uint8_t *rgba, int w, int h, size_t *out_len);

/* Platform native host interface (implemented per OS in core/egfx_host_*.{m,c}) */
typedef struct {
	egfx_platform_t platform;
	const char *platform_name;
	const char *display_name;
	const char *gpu_api_name;
	bool supports_transparent;
	bool supports_region_mask;
	bool supports_gestures;
	bool supports_capture_keys;
	bool supports_pointer_lock;
	bool supports_gamepad;
	bool supports_subsurface;
} egfx_platform_caps_t;

/* Platform-agnostic Emacs target frame descriptor passed from Elisp. */
typedef struct {
	uint64_t window_id;
	const char *title_hint;
	double outer_left;
	double outer_top;
	double content_w;
	double content_h;
	bool is_child;
	bool embedded_in_parent;
	double rel_x;
	double rel_y;
	uint64_t top_window_id;
	const char *top_title_hint;
	double top_content_w;
	double top_content_h;
} egfx_host_target_t;

void egfx_host_get_caps (egfx_platform_caps_t *out);
bool egfx_host_platform_available (void);
bool egfx_host_native_container_available (void);
egfx_host_t *egfx_host_create (egfx_surface_t *surf);
bool egfx_host_configure (egfx_host_t *host,
                          const egfx_host_target_t *target,
                          const egfx_surface_config_t *cfg);
void egfx_host_notify_frame_focus (egfx_host_t *host, bool focused);
void egfx_host_request_redraw (egfx_host_t *host);
void egfx_host_present_sync (egfx_host_t *host);
void egfx_host_sync_batch_begin (void);
void egfx_host_sync_batch_end (void);
void egfx_host_set_cursor (egfx_host_t *host, int cursor_kind);
bool egfx_host_set_focus (egfx_host_t *host, bool focused);
void egfx_host_set_ime_spot (egfx_host_t *host, bool active,
                             double x, double y, double w, double h);
bool egfx_host_run_on_gpu (egfx_host_t *host, bool (*fn)(void *ctx), void *ctx);
bool egfx_host_grab_rgba (egfx_host_t *host, int w, int h, uint8_t *dst_rgba);
bool egfx_host_get_raw_handle (egfx_host_t *host, egfx_raw_window_handle_t *out);
void egfx_host_destroy (egfx_host_t *host);

#endif /* EGFX_INTERNAL_H */
