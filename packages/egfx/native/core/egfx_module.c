/* egfx_module.c --- Ultra-thin L0 Emacs dynamic module entry  -*- c-file-style: "linux" -*-

   Exposes strictly L0 microkernel primitives:
     - Surface lifecycle, geometry/clip/hole sync, and hot-swappable providers
     - Zero-polling `< 1 ms' event wakeup via `env->open_channel' pipe fd
     - Universal `egfx-call' typed value RPC (`egfx_val_t' <-> Elisp)
     - Versioned C Provider ABI v2 handle (`egfx_abi.h')
     - Offscreen GPU snapshot & zero-disk TIFF / Emacs 32 canvas blit

   Zero knowledge of shaders, 2D vectors, fonts, FFT, or SHM internals.

   Copyright (C) 2026  ETAF contributors

   This file is free software: you can redistribute it and/or modify it
   under the terms of the GNU General Public License as published by the
   Free Software Foundation, either version 3 of the License, or (at your
   option) any later version.  */

#ifndef _WIN32
#  ifndef _POSIX_C_SOURCE
#    define _POSIX_C_SOURCE 200809L
#  endif
#endif

#include <emacs-module.h>

#include "egfx_internal.h"
#include "egfx_host_fsm.h"
#include "egfx_gamepad.h"

#include <math.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef _WIN32
#  include <io.h>
#  include <windows.h>

/* `env->open_channel' returns a CRT file descriptor allocated by emacs.exe's
   own C runtime (msvcrt.dll on official GNU Emacs builds, ucrtbase.dll on
   MSYS2 UCRT64 builds).  Calling `_write'/`_close' from a different CRT DLL
   triggers ucrtbase's invalid-parameter fast-fail (0xc0000409).  Resolve
   `_write' and `_close' from whichever CRT emacs.exe itself imports. */
typedef int (__cdecl *egfx_win_write_fn)(int, const void *, unsigned int);
typedef int (__cdecl *egfx_win_close_fn)(int);
static egfx_win_write_fn g_win_write_fn;
static egfx_win_close_fn g_win_close_fn;
static INIT_ONCE g_win_crt_once = INIT_ONCE_STATIC_INIT;

static bool
egfx_win_host_imports_ucrt (void)
{
	const uint8_t *base = (const uint8_t *) GetModuleHandleW(NULL);
	if (!base)
		return false;
	const IMAGE_DOS_HEADER *dos = (const IMAGE_DOS_HEADER *) base;
	if (dos->e_magic != IMAGE_DOS_SIGNATURE)
		return false;
	const IMAGE_NT_HEADERS *nt = (const IMAGE_NT_HEADERS *) (base + dos->e_lfanew);
	if (nt->Signature != IMAGE_NT_SIGNATURE)
		return false;
	const IMAGE_DATA_DIRECTORY *dir =
		&nt->OptionalHeader.DataDirectory[IMAGE_DIRECTORY_ENTRY_IMPORT];
	if (!dir->VirtualAddress || !dir->Size)
		return false;
	const IMAGE_IMPORT_DESCRIPTOR *imp =
		(const IMAGE_IMPORT_DESCRIPTOR *) (base + dir->VirtualAddress);
	for (; imp->Name; imp++) {
		const char *name = (const char *) (base + imp->Name);
		if (_stricmp(name, "ucrtbase.dll") == 0
		    || _strnicmp(name, "api-ms-win-crt-", 15) == 0)
			return true;
	}
	return false;
}

static BOOL CALLBACK
egfx_win_resolve_crt_cb (PINIT_ONCE once, PVOID p, PVOID *ctx)
{
	(void) once; (void) p; (void) ctx;
	bool use_ucrt = egfx_win_host_imports_ucrt();
	HMODULE crt = GetModuleHandleA(use_ucrt ? "ucrtbase.dll" : "msvcrt.dll");
	if (!crt)
		crt = GetModuleHandleA(use_ucrt ? "msvcrt.dll" : "ucrtbase.dll");
	if (crt) {
		g_win_write_fn = (egfx_win_write_fn) (void *) GetProcAddress(crt, "_write");
		g_win_close_fn = (egfx_win_close_fn) (void *) GetProcAddress(crt, "_close");
	}
	if (!g_win_write_fn)
		g_win_write_fn = _write;
	if (!g_win_close_fn)
		g_win_close_fn = _close;
	return TRUE;
}

static int
egfx_write_fd (int fd, const void *buf, size_t n)
{
	InitOnceExecuteOnce(&g_win_crt_once, egfx_win_resolve_crt_cb, NULL, NULL);
	return g_win_write_fn(fd, buf, (unsigned int) n);
}

static int
egfx_close_fd (int fd)
{
	InitOnceExecuteOnce(&g_win_crt_once, egfx_win_resolve_crt_cb, NULL, NULL);
	return g_win_close_fn(fd);
}
#else
#  include <errno.h>
#  include <fcntl.h>
#  include <time.h>
#  include <unistd.h>
#  define egfx_write_fd(fd, buf, n) write((fd), (buf), (size_t) (n))
#  define egfx_close_fd(fd) close(fd)
#endif

int plugin_is_GPL_compatible;

/* -------------------------------------------------------------------------
   Monotonic clock & zero-polling pipe wakeup channel (`open_channel')
   ------------------------------------------------------------------------- */

static atomic_int g_event_fd = -1;
static atomic_int g_event_notified = 0;
static atomic_int g_tooltip_dismiss_pending = 0;
static egfx_mutex_t g_event_mu;
static egfx_mutex_t g_prov_mu;
static bool g_locks_ready = false;

static void
egfx_init_global_locks (void)
{
	if (g_locks_ready)
		return;
	egfx_mutex_init(&g_event_mu);
	egfx_mutex_init(&g_prov_mu);
	g_locks_ready = true;
}

static void
egfx_notify_event_channel_ex (bool force)
{
	if (!g_locks_ready)
		return;
	if (atomic_load_explicit(&g_event_fd, memory_order_acquire) < 0)
		return;
	bool should_write = force
		? (atomic_store_explicit(&g_event_notified, 1, memory_order_release), true)
		: (atomic_exchange_explicit(&g_event_notified, 1, memory_order_acq_rel) == 0);
	if (should_write) {
		egfx_mutex_lock(&g_event_mu);
		int fd = atomic_load_explicit(&g_event_fd, memory_order_acquire);
		ptrdiff_t r = -1;
		if (fd >= 0) {
			char b = '\n';
			r = (ptrdiff_t) egfx_write_fd(fd, &b, 1);
		}
		egfx_mutex_unlock(&g_event_mu);
		if (r <= 0 && !force)
			atomic_store_explicit(&g_event_notified, 0, memory_order_release);
	}
}

static void
egfx_notify_event_channel (void)
{
	egfx_notify_event_channel_ex(false);
}

void
egfx_request_tooltip_dismiss (void)
{
	if (atomic_exchange_explicit(&g_tooltip_dismiss_pending, 1, memory_order_acq_rel) == 0)
		egfx_notify_event_channel();
}

double
egfx_now_sec (void)
{
#ifdef _WIN32
	static LARGE_INTEGER freq;
	if (freq.QuadPart == 0)
		QueryPerformanceFrequency(&freq);
	LARGE_INTEGER ctr;
	QueryPerformanceCounter(&ctr);
	return freq.QuadPart > 0 ? ((double) ctr.QuadPart / (double) freq.QuadPart) : 0.0;
#else
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (double) ts.tv_sec + (double) ts.tv_nsec * 1e-9;
#endif
}

/* -------------------------------------------------------------------------
   Value & event memory management
   ------------------------------------------------------------------------- */

void
egfx_val_free (egfx_val_t *v)
{
	if (!v || !v->owned)
		return;
	switch (v->kind) {
	case EGFX_VAL_STRING:
	case EGFX_VAL_SYMBOL:
		free((void *) v->as.str.ptr);
		v->as.str.ptr = NULL;
		break;
	case EGFX_VAL_FLOAT_ARRAY:
		free((void *) v->as.f32.ptr);
		v->as.f32.ptr = NULL;
		break;
	case EGFX_VAL_BYTES:
		free((void *) v->as.bytes.ptr);
		v->as.bytes.ptr = NULL;
		break;
	default:
		break;
	}
	v->owned = false;
	v->kind = EGFX_VAL_NIL;
}

static egfx_val_t
egfx_val_clone_owned (const egfx_val_t *src)
{
	egfx_val_t dst;
	memset(&dst, 0, sizeof dst);
	if (!src)
		return dst;
	dst.kind = src->kind;
	switch (src->kind) {
	case EGFX_VAL_BOOL:
		dst.as.b = src->as.b;
		break;
	case EGFX_VAL_INT:
		dst.as.i = src->as.i;
		break;
	case EGFX_VAL_DOUBLE:
		dst.as.d = src->as.d;
		break;
	case EGFX_VAL_STRING:
	case EGFX_VAL_SYMBOL:
		if (src->as.str.ptr) {
			size_t n = src->as.str.len ? src->as.str.len : strlen(src->as.str.ptr);
			char *c = malloc(n + 1);
			if (c) {
				memcpy(c, src->as.str.ptr, n);
				c[n] = '\0';
				dst.as.str.ptr = c;
				dst.as.str.len = n;
				dst.owned = true;
			}
		}
		break;
	case EGFX_VAL_FLOAT_ARRAY:
		if (src->as.f32.ptr && src->as.f32.len > 0) {
			size_t nb = src->as.f32.len * sizeof(float);
			float *c = malloc(nb);
			if (c) {
				memcpy(c, src->as.f32.ptr, nb);
				dst.as.f32.ptr = c;
				dst.as.f32.len = src->as.f32.len;
				dst.owned = true;
			}
		}
		break;
	case EGFX_VAL_BYTES:
		if (src->as.bytes.ptr && src->as.bytes.len > 0) {
			uint8_t *c = malloc(src->as.bytes.len);
			if (c) {
				memcpy(c, src->as.bytes.ptr, src->as.bytes.len);
				dst.as.bytes.ptr = c;
				dst.as.bytes.len = src->as.bytes.len;
				dst.owned = true;
			}
		}
		break;
	default:
		break;
	}
	return dst;
}

void
egfx_queued_event_free (egfx_queued_event_t *ev)
{
	if (!ev || !ev->is_custom)
		return;
	for (int i = 0; i < ev->kv_count; i++)
		egfx_val_free(&ev->kv_vals[i]);
	ev->kv_count = 0;
	ev->is_custom = false;
}

/* -------------------------------------------------------------------------
   Surface refcounting & unified event queue
   ------------------------------------------------------------------------- */

static void
egfx_surface_free_fields (egfx_surface_t *s)
{
	if (!s)
		return;
	for (int i = 0; i < EGFX_EVENT_QUEUE_CAP; i++)
		egfx_queued_event_free(&s->ev_queue[i]);
	free(s->init_args);
	free(s->staged_rgba);
	free(s->staged_scratch);
	free(s->staged_upload);
	egfx_mutex_destroy(&s->mu);
	free(s);
}

void
egfx_surface_retain (egfx_surface_t *s)
{
	if (s)
		atomic_fetch_add_explicit(&s->refcount, 1, memory_order_relaxed);
}

void
egfx_surface_release (egfx_surface_t *s)
{
	if (!s)
		return;
	if (atomic_fetch_sub_explicit(&s->refcount, 1, memory_order_acq_rel) == 1)
		egfx_surface_free_fields(s);
}

void
egfx_surface_push_event (egfx_surface_t *s, const egfx_input_event_t *ev)
{
	if (!s || !ev || atomic_load_explicit(&s->destroyed, memory_order_acquire))
		return;
	if (s->vtable && s->vtable->on_input && s->provider_user)
		s->vtable->on_input(s->provider_user, ev);
	egfx_mutex_lock(&s->mu);
	if (s->ev_head != s->ev_tail) {
		int last = (s->ev_tail - 1 + EGFX_EVENT_QUEUE_CAP) % EGFX_EVENT_QUEUE_CAP;
		egfx_queued_event_t *prev = &s->ev_queue[last];
		if (!prev->is_custom && prev->input.type == ev->type) {
			if (ev->type == EGFX_EV_POINTER_MOVE
			    && prev->input.code == ev->code
			    && prev->input.modifiers == ev->modifiers) {
				double acc_dx = prev->input.dx + ev->dx;
				double acc_dy = prev->input.dy + ev->dy;
				prev->input = *ev;
				prev->input.dx = acc_dx;
				prev->input.dy = acc_dy;
				egfx_mutex_unlock(&s->mu);
				egfx_notify_event_channel();
				return;
			}
			if (ev->type == EGFX_EV_WHEEL
			    && prev->input.modifiers == ev->modifiers
			    && prev->input.code == ev->code
			    && prev->input.clicks == ev->clicks
			    && prev->input.phase == ev->phase
			    && fabs(ev->x - prev->input.x) <= 16.0
			    && fabs(ev->y - prev->input.y) <= 16.0) {
				prev->input.dx += ev->dx;
				prev->input.dy += ev->dy;
				prev->input.x = ev->x;
				prev->input.y = ev->y;
				egfx_mutex_unlock(&s->mu);
				egfx_notify_event_channel();
				return;
			}
		}
	}
	int next = (s->ev_tail + 1) % EGFX_EVENT_QUEUE_CAP;
	if (next == s->ev_head) {
		egfx_queued_event_free(&s->ev_queue[s->ev_head]);
		s->ev_head = (s->ev_head + 1) % EGFX_EVENT_QUEUE_CAP;
	}
	egfx_queued_event_t *slot = &s->ev_queue[s->ev_tail];
	memset(slot, 0, sizeof *slot);
	slot->is_custom = false;
	slot->input = *ev;
	s->ev_tail = next;
	egfx_mutex_unlock(&s->mu);
	bool discrete = (ev->type != EGFX_EV_POINTER_MOVE
	                 && ev->type != EGFX_EV_WHEEL
	                 && ev->type != EGFX_EV_PINCH
	                 && ev->type != EGFX_EV_GAMEPAD_AXIS);
	egfx_notify_event_channel_ex(discrete);
}

void
egfx_surface_emit_custom (egfx_surface_t *s, const char *event_type,
                          const egfx_kv_t *fields, size_t nfields)
{
	if (!s || !event_type || !event_type[0]
	    || atomic_load_explicit(&s->destroyed, memory_order_acquire))
		return;
	egfx_mutex_lock(&s->mu);
	int next = (s->ev_tail + 1) % EGFX_EVENT_QUEUE_CAP;
	if (next == s->ev_head) {
		egfx_queued_event_free(&s->ev_queue[s->ev_head]);
		s->ev_head = (s->ev_head + 1) % EGFX_EVENT_QUEUE_CAP;
	}
	egfx_queued_event_t *slot = &s->ev_queue[s->ev_tail];
	memset(slot, 0, sizeof *slot);
	slot->is_custom = true;
	snprintf(slot->custom_type, sizeof slot->custom_type, "%s", event_type);
	int n = (int) nfields;
	if (n > EGFX_CUSTOM_EVENT_MAX_KV)
		n = EGFX_CUSTOM_EVENT_MAX_KV;
	for (int i = 0; i < n; i++) {
		if (!fields[i].key || !fields[i].key[0])
			continue;
		snprintf(slot->kv_keys[slot->kv_count],
		         sizeof slot->kv_keys[0], "%s", fields[i].key);
		slot->kv_vals[slot->kv_count] = egfx_val_clone_owned(&fields[i].value);
		slot->kv_count++;
	}
	s->ev_tail = next;
	egfx_mutex_unlock(&s->mu);
	egfx_notify_event_channel_ex(true);
}

int
egfx_surface_pop_events_ex (egfx_surface_t *s, egfx_queued_event_t *out,
                            int max_n, bool *out_more)
{
	if (out_more)
		*out_more = false;
	if (!s || !out || max_n <= 0)
		return 0;
	int n = 0;
	egfx_mutex_lock(&s->mu);
	while (n < max_n && s->ev_head != s->ev_tail) {
		out[n++] = s->ev_queue[s->ev_head];
		memset(&s->ev_queue[s->ev_head], 0, sizeof s->ev_queue[s->ev_head]);
		s->ev_head = (s->ev_head + 1) % EGFX_EVENT_QUEUE_CAP;
	}
	if (out_more)
		*out_more = (s->ev_head != s->ev_tail);
	egfx_mutex_unlock(&s->mu);
	return n;
}

/* -------------------------------------------------------------------------
   Global C Provider registry & host ABI v2 table
   ------------------------------------------------------------------------- */

#define EGFX_MAX_PROVIDERS 32

static const egfx_provider_vtable_t *g_providers[EGFX_MAX_PROVIDERS];
static int g_provider_count = 0;

bool
egfx_register_provider_vtable (const egfx_provider_vtable_t *vtable)
{
	if (!vtable || vtable->abi_version != EGFX_ABI_VERSION
	    || !vtable->name || !vtable->name[0])
		return false;
	if (g_locks_ready) egfx_mutex_lock(&g_prov_mu);
	for (int i = 0; i < g_provider_count; i++) {
		if (strcmp(g_providers[i]->name, vtable->name) == 0) {
			g_providers[i] = vtable;
			if (g_locks_ready) egfx_mutex_unlock(&g_prov_mu);
			return true;
		}
	}
	if (g_provider_count >= EGFX_MAX_PROVIDERS) {
		if (g_locks_ready) egfx_mutex_unlock(&g_prov_mu);
		return false;
	}
	g_providers[g_provider_count++] = vtable;
	if (g_locks_ready) egfx_mutex_unlock(&g_prov_mu);
	return true;
}

const egfx_provider_vtable_t *
egfx_find_provider (const char *name)
{
	if (!name || !name[0])
		return NULL;
	const egfx_provider_vtable_t *found = NULL;
	if (g_locks_ready) egfx_mutex_lock(&g_prov_mu);
	for (int i = 0; i < g_provider_count; i++) {
		if (strcmp(g_providers[i]->name, name) == 0) {
			found = g_providers[i];
			break;
		}
	}
	if (g_locks_ready) egfx_mutex_unlock(&g_prov_mu);
	return found;
}

static bool
egfx_store_staged_rgba (egfx_surface_t *s, const uint8_t *bytes,
                        int width, int height, int stride,
                        egfx_pixel_format_t format)
{
	if (!s || !bytes || width <= 0 || height <= 0 || width > 8192 || height > 8192)
		return false;
	if (format < EGFX_PIXEL_RGBA8 || format > EGFX_PIXEL_GRAY8)
		return false;
	int bpp = (format == EGFX_PIXEL_RGB24) ? 3 : (format == EGFX_PIXEL_GRAY8) ? 1 : 4;
	int row_stride = stride > 0 ? stride : (width * bpp);
	if (row_stride < width * bpp)
		return false;
	size_t need = (size_t) width * (size_t) height * 4u;

	/* Borrow reusable scratch buffer under lock so format conversion runs
	   outside the mutex with zero per-frame malloc/free on 60 FPS video. */
	egfx_mutex_lock(&s->mu);
	uint8_t *copy = s->staged_scratch;
	size_t cap = s->staged_scratch_cap;
	s->staged_scratch = NULL;
	s->staged_scratch_cap = 0;
	egfx_mutex_unlock(&s->mu);

	if (cap < need) {
		uint8_t *nb = realloc(copy, need);
		if (!nb) {
			egfx_mutex_lock(&s->mu);
			if (!s->staged_scratch) {
				s->staged_scratch = copy;
				s->staged_scratch_cap = cap;
			} else {
				free(copy);
			}
			egfx_mutex_unlock(&s->mu);
			return false;
		}
		copy = nb;
		cap = need;
	}

	if (format == EGFX_PIXEL_RGBA8 && row_stride == width * 4) {
		memcpy(copy, bytes, need);
	} else {
		for (int y = 0; y < height; y++) {
			const uint8_t *src = bytes + (size_t) y * (size_t) row_stride;
			uint8_t *dst = copy + (size_t) y * (size_t) width * 4u;
			if (format == EGFX_PIXEL_RGBA8) {
				memcpy(dst, src, (size_t) width * 4u);
			} else if (format == EGFX_PIXEL_BGRA8) {
				for (int x = 0; x < width; x++) {
					dst[x * 4 + 0] = src[x * 4 + 2];
					dst[x * 4 + 1] = src[x * 4 + 1];
					dst[x * 4 + 2] = src[x * 4 + 0];
					dst[x * 4 + 3] = src[x * 4 + 3];
				}
			} else if (format == EGFX_PIXEL_RGB24) {
				for (int x = 0; x < width; x++) {
					dst[x * 4 + 0] = src[x * 3 + 0];
					dst[x * 4 + 1] = src[x * 3 + 1];
					dst[x * 4 + 2] = src[x * 3 + 2];
					dst[x * 4 + 3] = 255;
				}
			} else {
				for (int x = 0; x < width; x++) {
					uint8_t g = src[x];
					dst[x * 4 + 0] = g;
					dst[x * 4 + 1] = g;
					dst[x * 4 + 2] = g;
					dst[x * 4 + 3] = 255;
				}
			}
		}
	}

	egfx_mutex_lock(&s->mu);
	uint8_t *old = s->staged_rgba;
	size_t old_cap = s->staged_cap;
	s->staged_rgba = copy;
	s->staged_cap = cap;
	s->staged_w = width;
	s->staged_h = height;
	atomic_fetch_add_explicit(&s->staged_gen, 1, memory_order_release);
	if (!s->staged_scratch) {
		s->staged_scratch = old;
		s->staged_scratch_cap = old_cap;
		old = NULL;
	}
	egfx_mutex_unlock(&s->mu);
	free(old);
	return true;
}

static void
abi_request_redraw (egfx_surface_t *surf)
{
	if (!surf || atomic_load_explicit(&surf->destroyed, memory_order_acquire))
		return;
	egfx_mutex_lock(&surf->mu);
	egfx_host_t *h = surf->host;
	egfx_mutex_unlock(&surf->mu);
	if (h && !atomic_load_explicit(&surf->destroyed, memory_order_acquire))
		egfx_host_request_redraw(h);
}

static void
abi_report_presented (egfx_surface_t *surf)
{
	if (surf)
		atomic_fetch_add_explicit(&surf->frames, 1, memory_order_relaxed);
}

static bool
abi_get_raw_handle (egfx_surface_t *surf, egfx_raw_window_handle_t *out)
{
	if (!surf || atomic_load_explicit(&surf->destroyed, memory_order_acquire))
		return false;
	egfx_mutex_lock(&surf->mu);
	if (!surf->native_container)
		surf->external_swapchain = true;
	egfx_host_t *h = surf->host;
	egfx_mutex_unlock(&surf->mu);
	return h && egfx_host_get_raw_handle(h, out);
}

static bool
abi_upload_pixels (egfx_surface_t *surf, const uint8_t *bytes,
                   int width, int height, int stride, egfx_pixel_format_t format)
{
	if (!surf || atomic_load_explicit(&surf->destroyed, memory_order_acquire))
		return false;
	bool ok = egfx_store_staged_rgba(surf, bytes, width, height, stride, format);
	if (ok && !atomic_load_explicit(&surf->destroyed, memory_order_acquire)) {
		egfx_mutex_lock(&surf->mu);
		egfx_host_t *h = surf->host;
		egfx_mutex_unlock(&surf->mu);
		if (h)
			egfx_host_request_redraw(h);
	}
	return ok;
}

static bool
abi_run_on_gpu (egfx_surface_t *surf, bool (*fn)(void *ctx), void *ctx)
{
	if (!surf || !fn
	    || atomic_load_explicit(&surf->destroyed, memory_order_acquire))
		return false;
	egfx_mutex_lock(&surf->mu);
	egfx_host_t *h = surf->host;
	egfx_mutex_unlock(&surf->mu);
	return h && egfx_host_run_on_gpu(h, fn, ctx);
}

static void
abi_get_surface_state (egfx_surface_t *surf, egfx_surface_state_t *out)
{
	if (!out)
		return;
	memset(out, 0, sizeof *out);
	out->scale = 1.0;
	if (!surf)
		return;
	egfx_mutex_lock(&surf->mu);
	memcpy(out->bg_rgba, surf->cfg.bg_rgba, sizeof out->bg_rgba);
	out->mouse_x = surf->mouse_x;
	out->mouse_y = surf->mouse_y;
	out->mouse_down = surf->mouse_down;
	out->scale = surf->scale > 0.0 ? surf->scale : 1.0;
	out->phys_w = surf->phys_w;
	out->phys_h = surf->phys_h;
	out->transparent = surf->cfg.transparent;
	out->fit_mode = surf->cfg.fit_mode;
	out->filter_mode = surf->cfg.filter_mode;
	egfx_mutex_unlock(&surf->mu);
}

static const egfx_host_api_t g_host_api = {
	.abi_version       = EGFX_ABI_VERSION,
	.struct_size       = (uint32_t) sizeof(egfx_host_api_t),
	.register_provider = egfx_register_provider_vtable,
	.request_redraw    = abi_request_redraw,
	.report_presented  = abi_report_presented,
	.get_raw_handle    = abi_get_raw_handle,
	.upload_pixels     = abi_upload_pixels,
	.push_input_event  = egfx_surface_push_event,
	.emit_event        = egfx_surface_emit_custom,
	.run_on_gpu        = abi_run_on_gpu,
	.now_sec           = egfx_now_sec,
	.get_surface_state = abi_get_surface_state,
};

const egfx_host_api_t *
egfx_get_host_api (void)
{
	return &g_host_api;
}

/* -------------------------------------------------------------------------
   Cached Emacs symbols (global refs initialized once in emacs_module_init)
   & universal egfx_val_t <-> emacs_value bridge
   ------------------------------------------------------------------------- */

typedef struct {
	bool ready;
	emacs_value Qnil;
	emacs_value Qt;
	emacs_value Qinteger;
	emacs_value Qfloat;
	emacs_value Qsymbol;
	emacs_value Qstring;
	emacs_value Qvector;
	emacs_value Qcons;
	emacs_value Qcar;
	emacs_value Qcdr;
	emacs_value Qnth;
	emacs_value Qlength;
	emacs_value Qaref;
	emacs_value Qmultibyte_string_p;
	emacs_value Qsymbol_name;
	emacs_value Qmake_vector;
	/* Hot event & cursor keywords cached once to avoid per-event intern(). */
	emacs_value Ktype;
	emacs_value Kx;
	emacs_value Ky;
	emacs_value Kdx;
	emacs_value Kdy;
	emacs_value Kcode;
	emacs_value Kmodifiers;
	emacs_value Kphase;
	emacs_value Kclicks;
	emacs_value Kkey;
	emacs_value Qev_move;
	emacs_value Qev_down;
	emacs_value Qev_up;
	emacs_value Qev_wheel;
	emacs_value Qev_pinch;
	emacs_value Qev_key_down;
	emacs_value Qev_key_up;
	emacs_value Qev_leave;
	emacs_value Qev_focus_in;
	emacs_value Qev_focus_out;
	emacs_value Qev_gp_connected;
	emacs_value Qev_gp_disconnected;
	emacs_value Qev_gp_btn_down;
	emacs_value Qev_gp_btn_up;
	emacs_value Qev_gp_axis;
	emacs_value Qev_text_input;
	emacs_value Qev_ime_preedit;
	emacs_value Qev_unknown;
	emacs_value Qcur_hand;
	emacs_value Qcur_pointer;
	emacs_value Qcur_text;
	emacs_value Qcur_ibeam;
	emacs_value Qcur_ew;
	emacs_value Qcur_hdrag;
	emacs_value Qcur_ns;
	emacs_value Qcur_vdrag;
	emacs_value Qcur_move;
	emacs_value Qcur_grab;
} egfx_syms_t;

static egfx_syms_t g_syms;

static void
egfx_init_syms (emacs_env *env)
{
	if (g_syms.ready)
		return;
#define INIT_SYM(field, name) \
	g_syms.field = env->make_global_ref(env, env->intern(env, name))
	INIT_SYM(Qnil, "nil");
	INIT_SYM(Qt, "t");
	INIT_SYM(Qinteger, "integer");
	INIT_SYM(Qfloat, "float");
	INIT_SYM(Qsymbol, "symbol");
	INIT_SYM(Qstring, "string");
	INIT_SYM(Qvector, "vector");
	INIT_SYM(Qcons, "cons");
	INIT_SYM(Qcar, "car");
	INIT_SYM(Qcdr, "cdr");
	INIT_SYM(Qnth, "nth");
	INIT_SYM(Qlength, "length");
	INIT_SYM(Qaref, "aref");
	INIT_SYM(Qmultibyte_string_p, "multibyte-string-p");
	INIT_SYM(Qsymbol_name, "symbol-name");
	INIT_SYM(Qmake_vector, "make-vector");
	INIT_SYM(Ktype, ":type");
	INIT_SYM(Kx, ":x");
	INIT_SYM(Ky, ":y");
	INIT_SYM(Kdx, ":dx");
	INIT_SYM(Kdy, ":dy");
	INIT_SYM(Kcode, ":code");
	INIT_SYM(Kmodifiers, ":modifiers");
	INIT_SYM(Kphase, ":phase");
	INIT_SYM(Kclicks, ":clicks");
	INIT_SYM(Kkey, ":key");
	INIT_SYM(Qev_move, "pointer-move");
	INIT_SYM(Qev_down, "pointer-down");
	INIT_SYM(Qev_up, "pointer-up");
	INIT_SYM(Qev_wheel, "wheel");
	INIT_SYM(Qev_pinch, "pinch");
	INIT_SYM(Qev_key_down, "key-down");
	INIT_SYM(Qev_key_up, "key-up");
	INIT_SYM(Qev_leave, "pointer-leave");
	INIT_SYM(Qev_focus_in, "focus-in");
	INIT_SYM(Qev_focus_out, "focus-out");
	INIT_SYM(Qev_gp_connected, "gamepad-connected");
	INIT_SYM(Qev_gp_disconnected, "gamepad-disconnected");
	INIT_SYM(Qev_gp_btn_down, "gamepad-button-down");
	INIT_SYM(Qev_gp_btn_up, "gamepad-button-up");
	INIT_SYM(Qev_gp_axis, "gamepad-axis");
	INIT_SYM(Qev_text_input, "text-input");
	INIT_SYM(Qev_ime_preedit, "ime-preedit");
	INIT_SYM(Qev_unknown, "unknown");
	INIT_SYM(Qcur_hand, "hand");
	INIT_SYM(Qcur_pointer, "pointer");
	INIT_SYM(Qcur_text, "text");
	INIT_SYM(Qcur_ibeam, "ibeam");
	INIT_SYM(Qcur_ew, "ew-resize");
	INIT_SYM(Qcur_hdrag, "hdrag");
	INIT_SYM(Qcur_ns, "ns-resize");
	INIT_SYM(Qcur_vdrag, "vdrag");
	INIT_SYM(Qcur_move, "move");
	INIT_SYM(Qcur_grab, "grab");
#undef INIT_SYM
	g_syms.ready = true;
}

static emacs_value
e_sym (emacs_env *env, const char *name)
{
	return env->intern(env, name);
}

static emacs_value
e_str (emacs_env *env, const char *s)
{
	return s ? env->make_string(env, s, (ptrdiff_t) strlen(s)) : g_syms.Qnil;
}

static emacs_value
e_cons (emacs_env *env, emacs_value a, emacs_value b)
{
	emacs_value args[2] = { a, b };
	return env->funcall(env, g_syms.Qcons, 2, args);
}

static double
e_num (emacs_env *env, emacs_value v)
{
	emacs_value ty = env->type_of(env, v);
	if (env->eq(env, ty, g_syms.Qfloat))
		return env->extract_float(env, v);
	if (env->eq(env, ty, g_syms.Qinteger))
		return (double) env->extract_integer(env, v);
	return 0.0;
}

static char *
e_copy_str (emacs_env *env, emacs_value v, size_t *out_len)
{
	if (!env->is_not_nil(env, v))
		return NULL;
	ptrdiff_t size = 0;
	if (!env->copy_string_contents(env, v, NULL, &size) || size <= 0) {
		if (env->non_local_exit_check(env) != emacs_funcall_exit_return)
			env->non_local_exit_clear(env);
		return NULL;
	}
	char *buf = malloc((size_t) size);
	if (!buf)
		return NULL;
	if (!env->copy_string_contents(env, v, buf, &size)) {
		if (env->non_local_exit_check(env) != emacs_funcall_exit_return)
			env->non_local_exit_clear(env);
		free(buf);
		return NULL;
	}
	if (out_len)
		*out_len = (size_t) (size - 1);
	return buf;
}

/* Copy raw binary bytes from a unibyte Emacs string safely (handles bytes >= 0x80).
   Always allocates `n + 1' bytes and NUL-terminates the buffer. */
static uint8_t *
e_copy_unibyte (emacs_env *env, emacs_value v, size_t *out_len)
{
	emacs_value len_args[1] = { v };
	ptrdiff_t n = (ptrdiff_t) env->extract_integer(
		env, env->funcall(env, g_syms.Qlength, 1, len_args));
	if (n <= 0) {
		uint8_t *empty = calloc(1, 1);
		if (out_len) *out_len = 0;
		return empty;
	}
	/* Fast path: Emacs copies unibyte raw bytes directly in one memcpy when
	   returned size matches `n + 1'. */
	ptrdiff_t utf8_sz = 0;
	if (env->copy_string_contents(env, v, NULL, &utf8_sz) && utf8_sz == n + 1) {
		uint8_t *buf = malloc((size_t) utf8_sz);
		if (buf && env->copy_string_contents(env, v, (char *) buf, &utf8_sz)) {
			buf[n] = '\0';
			if (out_len) *out_len = (size_t) n;
			return buf;
		}
		free(buf);
	}
	/* Clear any coding-system non-local exit raised by copy_string_contents
	   when raw bytes 0x80..0xFF exist in a unibyte string on older builds. */
	if (env->non_local_exit_check(env) != emacs_funcall_exit_return)
		env->non_local_exit_clear(env);

	/* Fallback: byte-by-byte read via `aref'. */
	uint8_t *buf = malloc((size_t) n + 1u);
	if (!buf)
		return NULL;
	emacs_value Faref = g_syms.Qaref;
	for (ptrdiff_t i = 0; i < n; i++) {
		emacs_value a[2] = { v, env->make_integer(env, i) };
		buf[i] = (uint8_t) (env->extract_integer(env, env->funcall(env, Faref, 2, a)) & 0xFF);
	}
	buf[n] = '\0';
	if (out_len) *out_len = (size_t) n;
	return buf;
}

static bool
e_to_egfx_val (emacs_env *env, emacs_value v, egfx_val_t *out)
{
	memset(out, 0, sizeof *out);
	if (!env->is_not_nil(env, v)) {
		out->kind = EGFX_VAL_NIL;
		return true;
	}
	if (env->eq(env, v, g_syms.Qt)) {
		out->kind = EGFX_VAL_BOOL;
		out->as.b = true;
		return true;
	}
	emacs_value ty = env->type_of(env, v);
	if (env->eq(env, ty, g_syms.Qvector)) {
		ptrdiff_t n = env->vec_size(env, v);
		if (n < 0) n = 0;
		float *arr = n > 0 ? malloc((size_t) n * sizeof(float)) : NULL;
		if (n > 0 && !arr)
			return false;
		emacs_value qfloat = g_syms.Qfloat;
		emacs_value qint = g_syms.Qinteger;
		for (ptrdiff_t i = 0; i < n; i++) {
			emacs_value elem = env->vec_get(env, v, i);
			emacs_value ety = env->type_of(env, elem);
			if (env->eq(env, ety, qfloat))
				arr[i] = (float) env->extract_float(env, elem);
			else if (env->eq(env, ety, qint))
				arr[i] = (float) env->extract_integer(env, elem);
			else
				arr[i] = 0.0f;
		}
		out->kind = EGFX_VAL_FLOAT_ARRAY;
		out->as.f32.ptr = arr;
		out->as.f32.len = (size_t) n;
		out->owned = (arr != NULL);
		return true;
	}
	if (env->eq(env, ty, g_syms.Qstring)) {
		emacs_value a[1] = { v };
		bool is_multi = env->is_not_nil(
			env, env->funcall(env, g_syms.Qmultibyte_string_p, 1, a));
		if (!is_multi) {
			size_t n = 0;
			uint8_t *raw = e_copy_unibyte(env, v, &n);
			if (!raw)
				return false;
			bool pure_ascii = (n <= 4096u);
			if (pure_ascii) {
				for (size_t i = 0; i < n; i++) {
					if (raw[i] == 0 || raw[i] >= 0x80u) {
						pure_ascii = false;
						break;
					}
				}
			}
			if (pure_ascii) {
				out->kind = EGFX_VAL_STRING;
				out->as.str.ptr = (const char *) raw;
				out->as.str.len = n;
				out->owned = (raw != NULL);
			} else {
				out->kind = EGFX_VAL_BYTES;
				out->as.bytes.ptr = raw;
				out->as.bytes.len = n;
				out->owned = (raw != NULL);
			}
			return true;
		}
		size_t n = 0;
		char *s = e_copy_str(env, v, &n);
		out->kind = EGFX_VAL_STRING;
		out->as.str.ptr = s;
		out->as.str.len = n;
		out->owned = (s != NULL);
		return true;
	}
	if (env->eq(env, ty, g_syms.Qinteger)) {
		out->kind = EGFX_VAL_INT;
		out->as.i = (int64_t) env->extract_integer(env, v);
		return true;
	}
	if (env->eq(env, ty, g_syms.Qfloat)) {
		out->kind = EGFX_VAL_DOUBLE;
		out->as.d = env->extract_float(env, v);
		return true;
	}
	if (env->eq(env, ty, g_syms.Qsymbol)) {
		emacs_value a[1] = { v };
		emacs_value sname = env->funcall(env, g_syms.Qsymbol_name, 1, a);
		size_t n = 0;
		char *s = e_copy_str(env, sname, &n);
		out->kind = EGFX_VAL_SYMBOL;
		out->as.str.ptr = s;
		out->as.str.len = n;
		out->owned = (s != NULL);
		return true;
	}
	out->kind = EGFX_VAL_NIL;
	return true;
}

static emacs_value
e_make_utf8_string (emacs_env *env, const char *ptr, size_t len)
{
	if (!ptr)
		return g_syms.Qnil;
	emacs_value s = env->make_string(env, ptr, (ptrdiff_t) len);
	if (env->non_local_exit_check(env) == emacs_funcall_exit_return)
		return s;
	/* Invalid UTF-8 (e.g., unpaired surrogate from JS/DOM): clear the pending
	   coding-system-error and replace invalid bytes with U+FFFD so event
	   polling never aborts or drops queued events. */
	env->non_local_exit_clear(env);
	char *clean = malloc(len * 3 + 1);
	if (!clean)
		return env->make_string(env, "", 0);
	size_t out = 0;
	for (size_t i = 0; i < len; ) {
		unsigned char c = (unsigned char) ptr[i];
		if (c < 0x80) {
			clean[out++] = (char) c;
			i += 1;
		} else if ((c & 0xE0) == 0xC0 && i + 1 < len
		           && (((unsigned char) ptr[i + 1]) & 0xC0) == 0x80
		           && c >= 0xC2) {
			clean[out++] = ptr[i];
			clean[out++] = ptr[i + 1];
			i += 2;
		} else if ((c & 0xF0) == 0xE0 && i + 2 < len
		           && (((unsigned char) ptr[i + 1]) & 0xC0) == 0x80
		           && (((unsigned char) ptr[i + 2]) & 0xC0) == 0x80) {
			unsigned int cp = ((unsigned int) (c & 0x0F) << 12)
				| ((unsigned int) (((unsigned char) ptr[i + 1]) & 0x3F) << 6)
				| (unsigned int) (((unsigned char) ptr[i + 2]) & 0x3F);
			if (cp >= 0x800 && !(cp >= 0xD800 && cp <= 0xDFFF)) {
				clean[out++] = ptr[i];
				clean[out++] = ptr[i + 1];
				clean[out++] = ptr[i + 2];
				i += 3;
				continue;
			}
			clean[out++] = (char) 0xEF; clean[out++] = (char) 0xBF; clean[out++] = (char) 0xBD;
			i += 1;
		} else if ((c & 0xF8) == 0xF0 && i + 3 < len
		           && (((unsigned char) ptr[i + 1]) & 0xC0) == 0x80
		           && (((unsigned char) ptr[i + 2]) & 0xC0) == 0x80
		           && (((unsigned char) ptr[i + 3]) & 0xC0) == 0x80) {
			unsigned int cp = ((unsigned int) (c & 0x07) << 18)
				| ((unsigned int) (((unsigned char) ptr[i + 1]) & 0x3F) << 12)
				| ((unsigned int) (((unsigned char) ptr[i + 2]) & 0x3F) << 6)
				| (unsigned int) (((unsigned char) ptr[i + 3]) & 0x3F);
			if (cp >= 0x10000 && cp <= 0x10FFFF) {
				clean[out++] = ptr[i];
				clean[out++] = ptr[i + 1];
				clean[out++] = ptr[i + 2];
				clean[out++] = ptr[i + 3];
				i += 4;
				continue;
			}
			clean[out++] = (char) 0xEF; clean[out++] = (char) 0xBF; clean[out++] = (char) 0xBD;
			i += 1;
		} else {
			clean[out++] = (char) 0xEF; clean[out++] = (char) 0xBF; clean[out++] = (char) 0xBD;
			i += 1;
		}
	}
	s = env->make_string(env, clean, (ptrdiff_t) out);
	free(clean);
	if (env->non_local_exit_check(env) != emacs_funcall_exit_return) {
		env->non_local_exit_clear(env);
		return env->make_string(env, "", 0);
	}
	return s;
}

static emacs_value
egfx_val_to_e (emacs_env *env, const egfx_val_t *v)
{
	if (!v)
		return g_syms.Qnil;
	switch (v->kind) {
	case EGFX_VAL_NIL:
		return g_syms.Qnil;
	case EGFX_VAL_BOOL:
		return v->as.b ? g_syms.Qt : g_syms.Qnil;
	case EGFX_VAL_INT:
		return env->make_integer(env, (intmax_t) v->as.i);
	case EGFX_VAL_DOUBLE:
		return env->make_float(env, v->as.d);
	case EGFX_VAL_STRING:
		if (!v->as.str.ptr)
			return g_syms.Qnil;
		return e_make_utf8_string(
			env, v->as.str.ptr,
			v->as.str.len ? v->as.str.len : strlen(v->as.str.ptr));
	case EGFX_VAL_SYMBOL:
		return (v->as.str.ptr && v->as.str.ptr[0])
			? e_sym(env, v->as.str.ptr) : g_syms.Qnil;
	case EGFX_VAL_BYTES:
		if (!v->as.bytes.ptr || v->as.bytes.len == 0)
			return env->make_unibyte_string(env, "", 0);
		return env->make_unibyte_string(
			env, (const char *) v->as.bytes.ptr, (ptrdiff_t) v->as.bytes.len);
	case EGFX_VAL_FLOAT_ARRAY: {
		size_t n = v->as.f32.len;
		emacs_value a[2] = { env->make_integer(env, (intmax_t) n), g_syms.Qnil };
		emacs_value vec = env->funcall(env, g_syms.Qmake_vector, 2, a);
		for (size_t i = 0; i < n; i++)
			env->vec_set(env, vec, (ptrdiff_t) i, env->make_float(env, (double) v->as.f32.ptr[i]));
		return vec;
	}
	default:
		return g_syms.Qnil;
	}
}

static egfx_surface_t *
e_get_surf (emacs_env *env, emacs_value v)
{
	if (!env->is_not_nil(env, v))
		return NULL;
	egfx_surface_t *s = (egfx_surface_t *) env->get_user_ptr(env, v);
	if (!s || atomic_load_explicit(&s->destroyed, memory_order_acquire))
		return NULL;
	return s;
}

static void
egfx_surface_teardown (egfx_surface_t *s)
{
	if (!s)
		return;
	if (atomic_exchange_explicit(&s->destroyed, 1, memory_order_acq_rel) != 0)
		return;
	atomic_store_explicit(&s->visible, 0, memory_order_release);
	egfx_gamepad_unregister_surface(s);
	egfx_mutex_lock(&s->mu);
	egfx_host_t *h = s->host;
	s->host = NULL;
	egfx_mutex_unlock(&s->mu);
	if (h)
		egfx_host_destroy(h);
}

static void
egfx_surface_finalizer (void *ptr)
{
	egfx_surface_t *s = (egfx_surface_t *) ptr;
	if (!s)
		return;
	egfx_surface_teardown(s);
	egfx_surface_release(s);
}

static void
egfx_noop_finalizer (void *ptr)
{
	(void) ptr;
}

/* -------------------------------------------------------------------------
   Exported L0 Emacs module functions
   ------------------------------------------------------------------------- */

static emacs_value
f_version (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) nargs; (void) args; (void) data;
	return env->make_integer(env, (intmax_t) EGFX_ABI_VERSION);
}

static emacs_value
f_gpu_available_p (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) nargs; (void) args; (void) data;
	return e_sym(env, egfx_host_platform_available() ? "t" : "nil");
}

static emacs_value
f_container_available_p (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) nargs; (void) args; (void) data;
	return e_sym(env, egfx_host_native_container_available() ? "t" : "nil");
}

static emacs_value
f_platform_info (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) nargs; (void) args; (void) data;
	egfx_platform_caps_t c;
	memset(&c, 0, sizeof c);
	egfx_host_get_caps(&c);
	emacs_value acc = e_sym(env, "nil");
	acc = e_cons(env, e_sym(env, c.supports_subsurface ? "t" : "nil"), acc);
	acc = e_cons(env, e_sym(env, ":subsurface"), acc);
#ifdef EGFX_EMACS_HAS_CANVAS
	acc = e_cons(env, e_sym(env, "t"), acc);
#else
	acc = e_cons(env, e_sym(env, "nil"), acc);
#endif
	acc = e_cons(env, e_sym(env, ":canvas-blit"), acc);
	acc = e_cons(env, e_sym(env, (atomic_load(&g_event_fd) >= 0) ? "t" : "nil"), acc);
	acc = e_cons(env, e_sym(env, ":pipe-events"), acc);
	acc = e_cons(env, e_sym(env, c.supports_gamepad ? "t" : "nil"), acc);
	acc = e_cons(env, e_sym(env, ":gamepad"), acc);
	acc = e_cons(env, e_sym(env, c.supports_pointer_lock ? "t" : "nil"), acc);
	acc = e_cons(env, e_sym(env, ":pointer-lock"), acc);
	acc = e_cons(env, e_sym(env, c.supports_capture_keys ? "t" : "nil"), acc);
	acc = e_cons(env, e_sym(env, ":capture-keys"), acc);
	acc = e_cons(env, e_sym(env, c.supports_gestures ? "t" : "nil"), acc);
	acc = e_cons(env, e_sym(env, ":gestures"), acc);
	acc = e_cons(env, e_sym(env, c.supports_region_mask ? "t" : "nil"), acc);
	acc = e_cons(env, e_sym(env, ":region-mask"), acc);
	acc = e_cons(env, e_sym(env, c.supports_transparent ? "t" : "nil"), acc);
	acc = e_cons(env, e_sym(env, ":transparent"), acc);
	acc = e_cons(env, e_sym(env, c.gpu_api_name), acc);
	acc = e_cons(env, e_sym(env, ":gpu-api"), acc);
	acc = e_cons(env, e_sym(env, c.display_name), acc);
	acc = e_cons(env, e_sym(env, ":display"), acc);
	acc = e_cons(env, e_sym(env, c.platform_name), acc);
	acc = e_cons(env, e_sym(env, ":platform"), acc);
	return acc;
}

static emacs_value
f_gamepads (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) nargs; (void) args; (void) data;
	egfx_gamepad_pad_t pads[EGFX_MAX_GAMEPADS];
	egfx_gamepad_snapshot(pads);
	emacs_value acc = g_syms.Qnil;
	for (int p = EGFX_MAX_GAMEPADS - 1; p >= 0; p--) {
		if (!pads[p].connected)
			continue;
		emacs_value axes = g_syms.Qnil;
		for (int a = EGFX_GP_AXIS_COUNT - 1; a >= 0; a--)
			axes = e_cons(env, env->make_float(env, (double) pads[p].axes[a]), axes);
		emacs_value pl = g_syms.Qnil;
		pl = e_cons(env, axes, pl);
		pl = e_cons(env, e_sym(env, ":axes"), pl);
		pl = e_cons(env, env->make_integer(env, (intmax_t) pads[p].buttons), pl);
		pl = e_cons(env, e_sym(env, ":buttons"), pl);
		pl = e_cons(env, e_str(env, pads[p].name[0] ? pads[p].name : "Gamepad"), pl);
		pl = e_cons(env, e_sym(env, ":name"), pl);
		pl = e_cons(env, env->make_integer(env, p), pl);
		pl = e_cons(env, e_sym(env, ":id"), pl);
		acc = e_cons(env, pl, acc);
	}
	return acc;
}

static emacs_value
f_abi_handle (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) nargs; (void) args; (void) data;
	return env->make_user_ptr(env, egfx_noop_finalizer, (void *) &g_host_api);
}

static emacs_value
f_providers (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) nargs; (void) args; (void) data;
	emacs_value acc = e_sym(env, "nil");
	for (int i = g_provider_count - 1; i >= 0; i--)
		acc = e_cons(env, e_sym(env, g_providers[i]->name), acc);
	return acc;
}

/* Bind an Emacs pipe-process via `env->open_channel' for <1ms event wakeup. */
static emacs_value
f_set_event_channel (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) data;
	if (nargs < 1 || !env->is_not_nil(env, args[0])) {
		egfx_mutex_lock(&g_event_mu);
		int old = atomic_exchange_explicit(&g_event_fd, -1, memory_order_acq_rel);
		if (old >= 0)
			egfx_close_fd(old);
		egfx_mutex_unlock(&g_event_mu);
		atomic_store_explicit(&g_event_notified, 0, memory_order_release);
		return g_syms.Qt;
	}
	int fd = env->open_channel(env, args[0]);
	if (fd < 0)
		return g_syms.Qnil;
#ifndef _WIN32
	int flags = fcntl(fd, F_GETFL, 0);
	if (flags >= 0)
		fcntl(fd, F_SETFL, flags | O_NONBLOCK);
#endif
	egfx_mutex_lock(&g_event_mu);
	int old = atomic_exchange_explicit(&g_event_fd, fd, memory_order_acq_rel);
	if (old >= 0)
		egfx_close_fd(old);
	egfx_mutex_unlock(&g_event_mu);
	atomic_store_explicit(&g_event_notified, 0, memory_order_release);
	return g_syms.Qt;
}

/* (egfx--native-surface-create PROVIDER TRANSPARENT OPACITY CORNER Z-INDEX
                                POINTER-MODE KEYBOARD-MODE PACING FPS
                                BG-R BG-G BG-B BG-A INIT-ARGS
                                [FIT-MODE FILTER-MODE]) */
static emacs_value
f_surface_create (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) data;
	if (nargs < 1)
		return e_sym(env, "nil");

	char *prov = e_copy_str(env, args[0], NULL);
	if (!prov)
		return e_sym(env, "nil");
	const egfx_provider_vtable_t *vt = egfx_find_provider(prov);
	free(prov);
	if (!vt)
		return g_syms.Qnil;

	bool native_container = (vt->render == NULL);
	if (native_container) {
		if (!egfx_host_native_container_available())
			return e_sym(env, "nil");
	} else if (!egfx_host_platform_available()) {
		return e_sym(env, "nil");
	}

	egfx_surface_t *s = calloc(1, sizeof *s);
	if (!s)
		return e_sym(env, "nil");
	egfx_mutex_init(&s->mu);
	atomic_init(&s->refcount, 1);
	atomic_init(&s->destroyed, 0);
	atomic_init(&s->visible, 0);
	atomic_init(&s->frames, 0);
	atomic_init(&s->staged_gen, 0);
	atomic_init(&s->blit_uploaded_gen, 0);
	s->scale = 1.0;
	s->vtable = vt;
	s->native_container = native_container;

	s->cfg.transparent   = (nargs >= 2) ? env->is_not_nil(env, args[1]) : false;
	s->cfg.opacity       = (nargs >= 3) ? e_num(env, args[2]) : 1.0;
	s->cfg.corner_radius = (nargs >= 4) ? e_num(env, args[3]) : 0.0;
	s->cfg.z_index       = (nargs >= 5) ? (int) env->extract_integer(env, args[4]) : 0;
	s->cfg.pointer_mode  = (nargs >= 6) ? (egfx_pointer_mode_t) env->extract_integer(env, args[5]) : EGFX_POINTER_PASS_THROUGH;
	s->cfg.keyboard_mode = (nargs >= 7) ? (egfx_keyboard_mode_t) env->extract_integer(env, args[6]) : EGFX_KEYBOARD_EMACS;
	s->cfg.pacing        = (nargs >= 8) ? (egfx_pacing_t) env->extract_integer(env, args[7]) : EGFX_PACING_ON_DEMAND;
	s->cfg.max_fps       = (nargs >= 9) ? e_num(env, args[8]) : 60.0;
	s->cfg.bg_rgba[0]    = (nargs >= 10) ? (float) e_num(env, args[9]) : 0.0f;
	s->cfg.bg_rgba[1]    = (nargs >= 11) ? (float) e_num(env, args[10]) : 0.0f;
	s->cfg.bg_rgba[2]    = (nargs >= 12) ? (float) e_num(env, args[11]) : 0.0f;
	s->cfg.bg_rgba[3]    = (nargs >= 13) ? (float) e_num(env, args[12]) : 1.0f;
	if (nargs >= 14 && env->is_not_nil(env, args[13]))
		s->init_args = e_copy_str(env, args[13], NULL);
	if (nargs >= 15 && env->is_not_nil(env, args[14]))
		s->cfg.fit_mode = (egfx_fit_mode_t) env->extract_integer(env, args[14]);
	if (nargs >= 16 && env->is_not_nil(env, args[15]))
		s->cfg.filter_mode = (egfx_filter_mode_t) env->extract_integer(env, args[15]);

	if (env->non_local_exit_check(env) != emacs_funcall_exit_return) {
		egfx_surface_release(s);
		return g_syms.Qnil;
	}

	s->host = egfx_host_create(s);
	if (!s->host) {
		egfx_surface_release(s);
		return g_syms.Qnil;
	}
	egfx_gamepad_register_surface(s);
	return env->make_user_ptr(env, egfx_surface_finalizer, s);
}

/* Create a headless GPU surface for offscreen rendering & `grab_rgba'
   verification without requiring a visible Emacs OS window. */
static emacs_value
f_offscreen_create (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) data;
	if (nargs < 1)
		return g_syms.Qnil;
	char *prov = e_copy_str(env, args[0], NULL);
	if (!prov)
		return g_syms.Qnil;
	const egfx_provider_vtable_t *vt = egfx_find_provider(prov);
	free(prov);
	if (!vt || vt->render == NULL || !vt->grab_rgba)
		return g_syms.Qnil;

	egfx_surface_t *s = calloc(1, sizeof *s);
	if (!s)
		return g_syms.Qnil;
	egfx_mutex_init(&s->mu);
	atomic_init(&s->refcount, 1);
	atomic_init(&s->destroyed, 0);
	atomic_init(&s->visible, 0);
	atomic_init(&s->frames, 0);
	atomic_init(&s->staged_gen, 0);
	atomic_init(&s->blit_uploaded_gen, 0);
	s->scale = 2.0;
	s->vtable = vt;
	s->native_container = false;
	s->cfg.opacity = 1.0;
	s->cfg.bg_rgba[3] = 1.0f;
	if (nargs >= 2 && env->is_not_nil(env, args[1]))
		s->init_args = e_copy_str(env, args[1], NULL);

	s->host = egfx_host_create(s);
	if (!s->host) {
		egfx_surface_release(s);
		return g_syms.Qnil;
	}
	return env->make_user_ptr(env, egfx_surface_finalizer, s);
}

/* Hot-swap the active C Provider on a live surface on its GPU context. */
typedef struct {
	egfx_surface_t *surf;
	const egfx_provider_vtable_t *new_vt;
	char *new_args;
} swap_provider_ctx_t;

static bool
swap_provider_on_gpu (void *raw)
{
	swap_provider_ctx_t *ctx = (swap_provider_ctx_t *) raw;
	egfx_surface_t *s = ctx->surf;
	if (s->vtable && s->vtable->destroy && s->provider_user) {
		s->vtable->destroy(s->provider_user);
		s->provider_user = NULL;
	}
	egfx_core_destroy_blitter(s);
	egfx_mutex_lock(&s->mu);
	free(s->staged_rgba);
	s->staged_rgba = NULL;
	s->staged_cap = 0;
	s->staged_w = 0;
	s->staged_h = 0;
	atomic_store_explicit(&s->staged_gen, 0, memory_order_release);
	egfx_mutex_unlock(&s->mu);
	free(s->init_args);
	s->init_args = ctx->new_args;
	ctx->new_args = NULL;
	s->vtable = ctx->new_vt;
	if (s->vtable && s->vtable->create) {
		s->provider_user = s->vtable->create(
			s, egfx_get_host_api(), &s->gpu_desc, s->init_args);
		if (!s->provider_user)
			return false;
	}
	if (s->vtable && s->vtable->resize && s->phys_w > 0 && s->phys_h > 0)
		s->vtable->resize(s->provider_user, s->phys_w, s->phys_h, s->scale);
	return true;
}

static emacs_value
f_surface_set_provider (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) data;
	if (nargs < 2)
		return e_sym(env, "nil");
	egfx_surface_t *s = e_get_surf(env, args[0]);
	if (!s || !s->host)
		return e_sym(env, "nil");
	char *name = e_copy_str(env, args[1], NULL);
	const egfx_provider_vtable_t *vt = egfx_find_provider(name);
	free(name);
	if (!vt || (vt->render == NULL) != s->native_container)
		return g_syms.Qnil;
	swap_provider_ctx_t ctx;
	ctx.surf = s;
	ctx.new_vt = vt;
	ctx.new_args = (nargs >= 3 && env->is_not_nil(env, args[2]))
		? e_copy_str(env, args[2], NULL) : NULL;
	bool ok = egfx_host_run_on_gpu(s->host, swap_provider_on_gpu, &ctx);
	free(ctx.new_args);
	if (ok)
		egfx_host_request_redraw(s->host);
	return e_sym(env, ok ? "t" : "nil");
}

static emacs_value
f_sync_batch_begin (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) nargs; (void) args; (void) data;
	egfx_host_sync_batch_begin();
	return e_sym(env, "t");
}

static emacs_value
f_sync_batch_end (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) nargs; (void) args; (void) data;
	egfx_host_sync_batch_end();
	return e_sym(env, "t");
}

static uint64_t
e_extract_wid (emacs_env *env, emacs_value val)
{
	if (!env->is_not_nil(env, val))
		return 0;
	emacs_value wty = env->type_of(env, val);
	if (env->eq(env, wty, g_syms.Qinteger))
		return (uint64_t) env->extract_integer(env, val);
	if (env->eq(env, wty, g_syms.Qstring)) {
		char *ws = e_copy_str(env, val, NULL);
		if (ws) {
			uint64_t parsed = (uint64_t) strtoull(ws, NULL, 0);
			free(ws);
			return parsed;
		}
	}
	return 0;
}

/* (egfx--native-surface-configure
     HANDLE WID TITLE OUTER-X OUTER-Y CONTENT-W CONTENT-H IS-CHILD
     X Y W H CLIP-X CLIP-Y CLIP-W CLIP-H VISIBLE
     TRANSPARENT OPACITY CORNER Z-INDEX POINTER-MODE KEYBOARD-MODE
     PACING FPS BG-R BG-G BG-B BG-A HOLES [FIT-MODE FILTER-MODE
     RIGHT-HIT-INSET GAMEPAD-ENABLED TARGET-VEC]) */
static emacs_value
f_surface_configure (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) data;
	if (nargs < 17)
		return e_sym(env, "nil");
	egfx_surface_t *s = e_get_surf(env, args[0]);
	if (!s || !s->host)
		return e_sym(env, "nil");

	uint64_t wid = e_extract_wid(env, args[1]);
	char *title = e_copy_str(env, args[2], NULL);
	char *top_title = NULL;
	double outer_x   = e_num(env, args[3]);
	double outer_y   = e_num(env, args[4]);
	double content_w = e_num(env, args[5]);
	double content_h = e_num(env, args[6]);
	bool is_child    = env->is_not_nil(env, args[7]);

	egfx_host_target_t target;
	memset(&target, 0, sizeof target);
	target.window_id          = wid;
	target.title_hint         = title;
	target.outer_left         = outer_x;
	target.outer_top          = outer_y;
	target.content_w          = content_w;
	target.content_h          = content_h;
	target.is_child           = is_child;
	target.embedded_in_parent = is_child && (wid == 0 || wid > 0xFFFFFFFFULL);
	target.rel_x              = target.embedded_in_parent ? outer_x : 0.0;
	target.rel_y              = target.embedded_in_parent ? outer_y : 0.0;
	target.top_window_id      = wid;
	target.top_title_hint     = title;
	target.top_content_w      = content_w;
	target.top_content_h      = content_h;

	if (nargs >= 35 && env->is_not_nil(env, args[34])) {
		emacs_value tv = args[34];
		if (env->eq(env, env->type_of(env, tv), g_syms.Qvector)
		    && env->vec_size(env, tv) >= 7) {
			target.embedded_in_parent = env->is_not_nil(env, env->vec_get(env, tv, 0));
			target.rel_x              = e_num(env, env->vec_get(env, tv, 1));
			target.rel_y              = e_num(env, env->vec_get(env, tv, 2));
			target.top_window_id      = e_extract_wid(env, env->vec_get(env, tv, 3));
			top_title                 = e_copy_str(env, env->vec_get(env, tv, 4), NULL);
			target.top_title_hint     = top_title ? top_title : title;
			target.top_content_w      = e_num(env, env->vec_get(env, tv, 5));
			target.top_content_h      = e_num(env, env->vec_get(env, tv, 6));
		}
	}

	egfx_mutex_lock(&s->mu);
	egfx_surface_config_t prev_cfg = s->cfg;
	egfx_mutex_unlock(&s->mu);
	egfx_surface_config_t cfg = prev_cfg;

	/* Parse all Lisp arguments outside s->mu so the render thread never stalls
	   waiting on Elisp funcalls. */
	cfg.x       = e_num(env, args[8]);
	cfg.y       = e_num(env, args[9]);
	cfg.w       = e_num(env, args[10]);
	cfg.h       = e_num(env, args[11]);
	cfg.clip_x  = e_num(env, args[12]);
	cfg.clip_y  = e_num(env, args[13]);
	cfg.clip_w  = e_num(env, args[14]);
	cfg.clip_h  = e_num(env, args[15]);
	cfg.visible = env->is_not_nil(env, args[16]);
	if (nargs >= 18) cfg.transparent   = env->is_not_nil(env, args[17]);
	if (nargs >= 19) cfg.opacity       = e_num(env, args[18]);
	if (nargs >= 20) cfg.corner_radius = e_num(env, args[19]);
	if (nargs >= 21) cfg.z_index       = (int) env->extract_integer(env, args[20]);
	if (nargs >= 22) cfg.pointer_mode  = (egfx_pointer_mode_t) env->extract_integer(env, args[21]);
	if (nargs >= 23) cfg.keyboard_mode = (egfx_keyboard_mode_t) env->extract_integer(env, args[22]);
	if (nargs >= 24) cfg.pacing        = (egfx_pacing_t) env->extract_integer(env, args[23]);
	if (nargs >= 25) cfg.max_fps       = e_num(env, args[24]);
	if (nargs >= 29) {
		cfg.bg_rgba[0] = (float) e_num(env, args[25]);
		cfg.bg_rgba[1] = (float) e_num(env, args[26]);
		cfg.bg_rgba[2] = (float) e_num(env, args[27]);
		cfg.bg_rgba[3] = (float) e_num(env, args[28]);
	}
	if (nargs >= 30) {
		cfg.hole_count = 0;
		emacs_value holes = args[29];
		if (env->is_not_nil(env, holes)) {
			emacs_value Fcar = g_syms.Qcar;
			emacs_value Fcdr = g_syms.Qcdr;
			emacs_value Fnth = g_syms.Qnth;
			for (emacs_value it = holes;
			     env->is_not_nil(env, it) && cfg.hole_count < EGFX_MAX_HOLES;
			     it = env->funcall(env, Fcdr, 1, &it)) {
				emacs_value item = env->funcall(env, Fcar, 1, &it);
				emacs_value a0[2] = { env->make_integer(env, 0), item };
				emacs_value a1[2] = { env->make_integer(env, 1), item };
				emacs_value a2[2] = { env->make_integer(env, 2), item };
				emacs_value a3[2] = { env->make_integer(env, 3), item };
				egfx_rect_t *r = &cfg.holes[cfg.hole_count++];
				r->x = e_num(env, env->funcall(env, Fnth, 2, a0));
				r->y = e_num(env, env->funcall(env, Fnth, 2, a1));
				r->w = e_num(env, env->funcall(env, Fnth, 2, a2));
				r->h = e_num(env, env->funcall(env, Fnth, 2, a3));
			}
		}
	}
	if (nargs >= 31 && env->is_not_nil(env, args[30]))
		cfg.fit_mode = (egfx_fit_mode_t) env->extract_integer(env, args[30]);
	if (nargs >= 32 && env->is_not_nil(env, args[31]))
		cfg.filter_mode = (egfx_filter_mode_t) env->extract_integer(env, args[31]);
	cfg.right_hit_inset = (nargs >= 33 && env->is_not_nil(env, args[32]))
		? fmax(0.0, e_num(env, args[32])) : 0.0;
	if (nargs >= 34)
		cfg.gamepad_enabled = env->is_not_nil(env, args[33]);
	if (env->non_local_exit_check(env) != emacs_funcall_exit_return) {
		free(top_title);
		free(title);
		return g_syms.Qnil;
	}
	egfx_mutex_lock(&s->mu);
	prev_cfg = s->cfg;
	egfx_surface_config_t merged = egfx_host_fsm_merge_config(&prev_cfg, &cfg);
	bool present_changed = (prev_cfg.fit_mode != merged.fit_mode
	                        || prev_cfg.filter_mode != merged.filter_mode);
	s->cfg = merged;
	egfx_host_t *h = s->host;
	egfx_mutex_unlock(&s->mu);

	bool was_vis = atomic_load_explicit(&s->visible, memory_order_acquire) != 0;
	bool ok = h && egfx_host_configure(h, &target, &merged);
	if (!ok) {
		/* Atomic rollback: never leave corrupted geometry on `s->cfg' when OS
		   window attachment or host configuration fails. */
		egfx_mutex_lock(&s->mu);
		s->cfg = prev_cfg;
		egfx_mutex_unlock(&s->mu);
	}
	bool now_vis = ok && merged.visible;
	atomic_store_explicit(&s->visible, now_vis ? 1 : 0, memory_order_release);
	egfx_gamepad_update_surface(s, now_vis && !was_vis);
	if (ok && present_changed)
		egfx_host_request_redraw(h);
	free(top_title);
	free(title);
	return ok ? g_syms.Qt : g_syms.Qnil;
}

static emacs_value
f_surface_invalidate (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) nargs; (void) data;
	egfx_surface_t *s = e_get_surf(env, args[0]);
	if (!s || !s->host)
		return e_sym(env, "nil");
	egfx_host_request_redraw(s->host);
	return e_sym(env, "t");
}

static emacs_value
f_surface_present_sync (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) nargs; (void) data;
	egfx_surface_t *s = e_get_surf(env, args[0]);
	if (!s || !s->host)
		return e_sym(env, "nil");
	egfx_host_present_sync(s->host);
	return e_sym(env, "t");
}

/* Universal Elisp -> C Provider RPC:
   (egfx--native-surface-call HANDLE METHOD [ARG0 ARG1 ...])
   Returns `(t . VALUE)' on success, or `(nil . ERROR-STRING)' on failure. */
#define EGFX_MAX_CALL_ARGS 16

static emacs_value
f_surface_call (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) data;
	if (nargs < 2)
		return e_cons(env, e_sym(env, "nil"), e_str(env, "Missing surface or method"));
	egfx_surface_t *s = e_get_surf(env, args[0]);
	if (!s || !s->vtable || !s->vtable->call || !s->provider_user)
		return e_cons(env, e_sym(env, "nil"), e_str(env, "Provider does not support egfx-call"));

	char *method = NULL;
	emacs_value mty = env->type_of(env, args[1]);
	if (env->eq(env, mty, g_syms.Qsymbol)) {
		emacs_value a[1] = { args[1] };
		method = e_copy_str(env, env->funcall(env, g_syms.Qsymbol_name, 1, a), NULL);
	} else {
		method = e_copy_str(env, args[1], NULL);
	}
	if (!method)
		return e_cons(env, g_syms.Qnil, e_str(env, "Method must be a symbol or string"));

	size_t n_call = (size_t) (nargs - 2);
	if (n_call > EGFX_MAX_CALL_ARGS)
		n_call = EGFX_MAX_CALL_ARGS;
	egfx_val_t cargs[EGFX_MAX_CALL_ARGS];
	memset(cargs, 0, sizeof cargs);
	for (size_t i = 0; i < n_call; i++)
		e_to_egfx_val(env, args[2 + (ptrdiff_t) i], &cargs[i]);

	egfx_val_t out;
	memset(&out, 0, sizeof out);
	char err_buf[1024];
	err_buf[0] = '\0';

	bool ok = s->vtable->call(s->provider_user, method, cargs, n_call,
	                          &out, err_buf, sizeof err_buf);
	free(method);
	for (size_t i = 0; i < n_call; i++)
		egfx_val_free(&cargs[i]);

	emacs_value res;
	if (ok) {
		res = e_cons(env, g_syms.Qt, egfx_val_to_e(env, &out));
	} else {
		res = e_cons(env, g_syms.Qnil,
		             e_str(env, err_buf[0] ? err_buf : "Provider call failed"));
	}
	egfx_val_free(&out);
	return res;
}

static emacs_value
f_consume_tooltip_dismiss (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) env; (void) nargs; (void) args; (void) data;
	if (atomic_exchange_explicit(&g_tooltip_dismiss_pending, 0, memory_order_acq_rel) != 0) {
		atomic_store_explicit(&g_event_notified, 0, memory_order_release);
		return g_syms.Qt;
	}
	return g_syms.Qnil;
}

static emacs_value
f_surface_poll_events (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) nargs; (void) data;
	atomic_store_explicit(&g_event_notified, 0, memory_order_release);
	egfx_surface_t *s = e_get_surf(env, args[0]);
	if (!s)
		return g_syms.Qnil;
	egfx_queued_event_t buf[64];
	bool more = false;
	int n = egfx_surface_pop_events_ex(s, buf, 64, &more);
	if (more)
		egfx_notify_event_channel();
	emacs_value acc = g_syms.Qnil;
	for (int i = n - 1; i >= 0; i--) {
		egfx_queued_event_t *qe = &buf[i];
		emacs_value plist = g_syms.Qnil;
		if (qe->is_custom) {
			for (int k = qe->kv_count - 1; k >= 0; k--) {
				char kw[40];
				snprintf(kw, sizeof kw, ":%s", qe->kv_keys[k]);
				plist = e_cons(env, egfx_val_to_e(env, &qe->kv_vals[k]), plist);
				plist = e_cons(env, e_sym(env, kw), plist);
			}
			plist = e_cons(env, e_sym(env, qe->custom_type), plist);
			plist = e_cons(env, g_syms.Ktype, plist);
			egfx_queued_event_free(qe);
		} else {
			const egfx_input_event_t *ev = &qe->input;
			emacs_value tsym = g_syms.Qev_unknown;
			switch (ev->type) {
			case EGFX_EV_POINTER_MOVE:  tsym = g_syms.Qev_move; break;
			case EGFX_EV_POINTER_DOWN:  tsym = g_syms.Qev_down; break;
			case EGFX_EV_POINTER_UP:    tsym = g_syms.Qev_up; break;
			case EGFX_EV_WHEEL:         tsym = g_syms.Qev_wheel; break;
			case EGFX_EV_PINCH:         tsym = g_syms.Qev_pinch; break;
			case EGFX_EV_KEY_DOWN:      tsym = g_syms.Qev_key_down; break;
			case EGFX_EV_KEY_UP:        tsym = g_syms.Qev_key_up; break;
			case EGFX_EV_POINTER_LEAVE: tsym = g_syms.Qev_leave; break;
			case EGFX_EV_FOCUS_IN:             tsym = g_syms.Qev_focus_in; break;
			case EGFX_EV_FOCUS_OUT:            tsym = g_syms.Qev_focus_out; break;
			case EGFX_EV_GAMEPAD_CONNECTED:    tsym = g_syms.Qev_gp_connected; break;
			case EGFX_EV_GAMEPAD_DISCONNECTED: tsym = g_syms.Qev_gp_disconnected; break;
			case EGFX_EV_GAMEPAD_BUTTON_DOWN:  tsym = g_syms.Qev_gp_btn_down; break;
			case EGFX_EV_GAMEPAD_BUTTON_UP:    tsym = g_syms.Qev_gp_btn_up; break;
			case EGFX_EV_GAMEPAD_AXIS:         tsym = g_syms.Qev_gp_axis; break;
			case EGFX_EV_TEXT_INPUT:           tsym = g_syms.Qev_text_input; break;
			case EGFX_EV_IME_PREEDIT:          tsym = g_syms.Qev_ime_preedit; break;
			default: break;
			}
			if (ev->key_utf8[0]) {
				plist = e_cons(env, e_make_utf8_string(env, ev->key_utf8, strlen(ev->key_utf8)), plist);
				plist = e_cons(env, g_syms.Kkey, plist);
			}
			plist = e_cons(env, env->make_integer(env, ev->clicks), plist);
			plist = e_cons(env, g_syms.Kclicks, plist);
			plist = e_cons(env, env->make_integer(env, ev->phase), plist);
			plist = e_cons(env, g_syms.Kphase, plist);
			plist = e_cons(env, env->make_integer(env, ev->modifiers), plist);
			plist = e_cons(env, g_syms.Kmodifiers, plist);
			plist = e_cons(env, env->make_integer(env, ev->code), plist);
			plist = e_cons(env, g_syms.Kcode, plist);
			plist = e_cons(env, env->make_float(env, ev->dy), plist);
			plist = e_cons(env, g_syms.Kdy, plist);
			plist = e_cons(env, env->make_float(env, ev->dx), plist);
			plist = e_cons(env, g_syms.Kdx, plist);
			plist = e_cons(env, env->make_float(env, ev->y), plist);
			plist = e_cons(env, g_syms.Ky, plist);
			plist = e_cons(env, env->make_float(env, ev->x), plist);
			plist = e_cons(env, g_syms.Kx, plist);
			plist = e_cons(env, tsym, plist);
			plist = e_cons(env, g_syms.Ktype, plist);
		}
		acc = e_cons(env, plist, acc);
		if (env->non_local_exit_check(env) != emacs_funcall_exit_return) {
			for (int j = i - 1; j >= 0; j--) {
				if (buf[j].is_custom)
					egfx_queued_event_free(&buf[j]);
			}
			return g_syms.Qnil;
		}
	}
	return acc;
}

static emacs_value
f_surface_grab_rgba (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) data;
	if (nargs < 3)
		return e_sym(env, "nil");
	egfx_surface_t *s = e_get_surf(env, args[0]);
	int w = (int) env->extract_integer(env, args[1]);
	int h = (int) env->extract_integer(env, args[2]);
	if (!s || !s->host || w <= 0 || h <= 0 || w > 4096 || h > 4096)
		return e_sym(env, "nil");
	size_t n = (size_t) w * (size_t) h * 4u;
	uint8_t *buf = malloc(n);
	if (!buf)
		return e_sym(env, "nil");
	bool ok = egfx_host_grab_rgba(s->host, w, h, buf);
	emacs_value res = ok
		? env->make_unibyte_string(env, (const char *) buf, (ptrdiff_t) n)
		: e_sym(env, "nil");
	free(buf);
	return res;
}

static emacs_value
f_surface_snapshot_tiff (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) data;
	if (nargs < 3)
		return e_sym(env, "nil");
	egfx_surface_t *s = e_get_surf(env, args[0]);
	int w = (int) env->extract_integer(env, args[1]);
	int h = (int) env->extract_integer(env, args[2]);
	if (!s || !s->host || w <= 0 || h <= 0 || w > 4096 || h > 4096)
		return e_sym(env, "nil");
	size_t rgba_n = (size_t) w * (size_t) h * 4u;
	uint8_t *rgba = malloc(rgba_n);
	if (!rgba)
		return e_sym(env, "nil");
	if (!egfx_host_grab_rgba(s->host, w, h, rgba)) {
		free(rgba);
		return e_sym(env, "nil");
	}
	size_t tiff_n = 0;
	uint8_t *tiff = egfx_encode_tiff_rgb24(rgba, w, h, &tiff_n);
	free(rgba);
	if (!tiff)
		return e_sym(env, "nil");
	emacs_value res = env->make_unibyte_string(env, (const char *) tiff, (ptrdiff_t) tiff_n);
	free(tiff);
	return res;
}

static emacs_value
f_surface_frame_count (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) nargs; (void) data;
	egfx_surface_t *s = e_get_surf(env, args[0]);
	if (!s)
		return env->make_integer(env, 0);
	return env->make_integer(
		env, (intmax_t) atomic_load_explicit(&s->frames, memory_order_relaxed));
}

static emacs_value
f_surface_destroy (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) nargs; (void) data;
	if (!env->is_not_nil(env, args[0]))
		return e_sym(env, "t");
	egfx_surface_t *s = (egfx_surface_t *) env->get_user_ptr(env, args[0]);
	if (s)
		egfx_surface_teardown(s);
	return e_sym(env, "t");
}

static emacs_value
f_canvas_blit (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) data;
#ifdef EGFX_EMACS_HAS_CANVAS
	if (nargs < 4)
		return e_sym(env, "nil");
	uint32_t *dst = env->canvas_data(env, args[0]);
	if (!dst)
		return e_sym(env, "nil");
	size_t len = 0;
	uint8_t *src = e_copy_unibyte(env, args[1], &len);
	int w = (int) env->extract_integer(env, args[2]);
	int h = (int) env->extract_integer(env, args[3]);
	if (!src || w <= 0 || h <= 0 || w > 16384 || h > 16384
	    || len < (size_t) w * (size_t) h * 4u) {
		free(src);
		return e_sym(env, "nil");
	}
	size_t n = (size_t) w * (size_t) h;
	for (size_t i = 0; i < n; i++) {
		uint32_t r = src[i * 4 + 0];
		uint32_t g = src[i * 4 + 1];
		uint32_t b = src[i * 4 + 2];
		uint32_t a = src[i * 4 + 3];
		dst[i] = (a << 24) | (r << 16) | (g << 8) | b;
	}
	free(src);
	return e_sym(env, "t");
#else
	(void) nargs; (void) args;
	return e_sym(env, "nil");
#endif
}

static egfx_text_measure_fn g_text_measurer = NULL;
static egfx_font_avail_fn   g_font_checker  = NULL;
static egfx_thread_exit_fn  g_thread_cleanup = NULL;

void
egfx_core_set_text_measurer (egfx_text_measure_fn fn)
{
	g_text_measurer = fn;
}

void
egfx_core_set_font_checker (egfx_font_avail_fn fn)
{
	g_font_checker = fn;
}

void
egfx_core_set_thread_cleanup (egfx_thread_exit_fn fn)
{
	g_thread_cleanup = fn;
}

void
egfx_core_notify_thread_exit (void)
{
	if (g_thread_cleanup)
		g_thread_cleanup();
}

static emacs_value
f_measure_text (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) data;
	if (!g_text_measurer || nargs < 2)
		return e_sym(env, "nil");
	size_t tlen = 0;
	char *text = e_copy_str(env, args[0], &tlen);
	if (!text)
		return e_sym(env, "nil");
	double sz = e_num(env, args[1]);
	if (sz <= 0.0) sz = 13.0;
	char *fam = NULL;
	if (nargs >= 3 && env->is_not_nil(env, args[2])) {
		size_t flen = 0;
		fam = e_copy_str(env, args[2], &flen);
	}
	uint32_t flags = (nargs >= 4 && env->is_not_nil(env, args[3]))
		? (uint32_t) env->extract_integer(env, args[3]) : 0u;
	float w = 0.0f, h = 0.0f, asc = 0.0f, desc = 0.0f;
	bool ok = g_text_measurer(text, (float) sz, (fam && fam[0]) ? fam : NULL,
	                          flags, &w, &h, &asc, &desc);
	free(text);
	free(fam);
	if (!ok)
		return e_sym(env, "nil");
	emacs_value Fvec = e_sym(env, "vector");
	emacs_value out[4] = {
		env->make_float(env, (double) w),
		env->make_float(env, (double) h),
		env->make_float(env, (double) asc),
		env->make_float(env, (double) desc),
	};
	return env->funcall(env, Fvec, 4, out);
}

static emacs_value
f_font_available_p (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) data;
	if (!g_font_checker || nargs < 1 || !env->is_not_nil(env, args[0]))
		return g_syms.Qnil;
	size_t flen = 0;
	char *fam = e_copy_str(env, args[0], &flen);
	if (!fam)
		return g_syms.Qnil;
	bool ok = fam[0] ? g_font_checker(fam) : false;
	free(fam);
	return ok ? g_syms.Qt : g_syms.Qnil;
}

static emacs_value
f_surface_set_cursor (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) data;
	if (nargs < 2)
		return e_sym(env, "nil");
	egfx_surface_t *s = e_get_surf(env, args[0]);
	if (!s || !s->host || atomic_load_explicit(&s->destroyed, memory_order_acquire))
		return e_sym(env, "nil");
	int kind = 0;
	if (env->is_not_nil(env, args[1])) {
		emacs_value ty = env->type_of(env, args[1]);
		if (env->eq(env, ty, g_syms.Qinteger)) {
			kind = (int) env->extract_integer(env, args[1]);
		} else if (env->eq(env, ty, g_syms.Qsymbol)) {
			if (env->eq(env, args[1], g_syms.Qcur_hand)
			    || env->eq(env, args[1], g_syms.Qcur_pointer))
				kind = 1;
			else if (env->eq(env, args[1], g_syms.Qcur_text)
			         || env->eq(env, args[1], g_syms.Qcur_ibeam))
				kind = 2;
			else if (env->eq(env, args[1], g_syms.Qcur_ew)
			         || env->eq(env, args[1], g_syms.Qcur_hdrag))
				kind = 3;
			else if (env->eq(env, args[1], g_syms.Qcur_ns)
			         || env->eq(env, args[1], g_syms.Qcur_vdrag))
				kind = 4;
			else if (env->eq(env, args[1], g_syms.Qcur_move)
			         || env->eq(env, args[1], g_syms.Qcur_grab))
				kind = 5;
		}
	}
	egfx_host_set_cursor(s->host, kind);
	return g_syms.Qt;
}

static emacs_value
f_surface_set_focus (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) data;
	if (nargs < 1)
		return g_syms.Qnil;
	egfx_surface_t *s = e_get_surf(env, args[0]);
	if (!s || !s->host || atomic_load_explicit(&s->destroyed, memory_order_acquire))
		return g_syms.Qnil;
	bool focused = (nargs < 2) ? true : env->is_not_nil(env, args[1]);
	return egfx_host_set_focus(s->host, focused) ? g_syms.Qt : g_syms.Qnil;
}

static emacs_value
f_surface_set_ime_spot (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) data;
	if (nargs < 2)
		return g_syms.Qnil;
	egfx_surface_t *s = e_get_surf(env, args[0]);
	if (!s || !s->host || atomic_load_explicit(&s->destroyed, memory_order_acquire))
		return g_syms.Qnil;
	bool active = env->is_not_nil(env, args[1]);
	double x = (active && nargs >= 3) ? e_num(env, args[2]) : 0.0;
	double y = (active && nargs >= 4) ? e_num(env, args[3]) : 0.0;
	double w = (active && nargs >= 5) ? e_num(env, args[4]) : 2.0;
	double h = (active && nargs >= 6) ? e_num(env, args[5]) : 18.0;
	egfx_host_set_ime_spot(s->host, active, x, y, w, h);
	return g_syms.Qt;
}

static emacs_value
f_notify_frame_focus (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) data;
	if (nargs < 1)
		return g_syms.Qnil;
	egfx_surface_t *s = e_get_surf(env, args[0]);
	if (!s || !s->host || atomic_load_explicit(&s->destroyed, memory_order_acquire))
		return g_syms.Qnil;
	bool focused = (nargs < 2) ? true : env->is_not_nil(env, args[1]);
	egfx_host_notify_frame_focus(s->host, focused);
	return g_syms.Qt;
}

static emacs_value
f_host_fsm_selftest (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) nargs; (void) args; (void) data;
	const char *err = egfx_host_fsm_selftest();
	if (!err)
		return g_syms.Qt;
	return e_cons(env, g_syms.Qnil, e_str(env, err));
}

static emacs_value
f_encode_tiff (emacs_env *env, ptrdiff_t nargs, emacs_value *args, void *data)
{
	(void) data;
	if (nargs < 3)
		return e_sym(env, "nil");
	size_t len = 0;
	uint8_t *rgba = e_copy_unibyte(env, args[0], &len);
	int w = (int) env->extract_integer(env, args[1]);
	int h = (int) env->extract_integer(env, args[2]);
	if (!rgba || w <= 0 || h <= 0 || w > 16384 || h > 16384
	    || len < (size_t) w * (size_t) h * 4u) {
		free(rgba);
		return e_sym(env, "nil");
	}
	size_t out_n = 0;
	uint8_t *tiff = egfx_encode_tiff_rgb24(rgba, w, h, &out_n);
	free(rgba);
	if (!tiff)
		return e_sym(env, "nil");
	emacs_value res = env->make_unibyte_string(env, (const char *) tiff, (ptrdiff_t) out_n);
	free(tiff);
	return res;
}

int
emacs_module_init (struct emacs_runtime *runtime)
{
	emacs_env *env = runtime->get_environment(runtime);
	egfx_init_global_locks();
	egfx_gamepad_init();
	egfx_init_syms(env);

	/* Register L1 built-in providers purely through the public ABI v2 table. */
	egfx_register_builtin_providers(&g_host_api);

	emacs_value defalias = e_sym(env, "defalias");
	struct {
		const char *name;
		ptrdiff_t min_args;
		ptrdiff_t max_args;
		emacs_value (*fn)(emacs_env *, ptrdiff_t, emacs_value *, void *);
	} funcs[] = {
		{ "egfx--native-version",               0, 0,  f_version },
		{ "egfx--native-gpu-available-p",       0, 0,  f_gpu_available_p },
		{ "egfx--native-container-available-p", 0, 0,  f_container_available_p },
		{ "egfx--native-platform-info",         0, 0,  f_platform_info },
		{ "egfx--native-gamepads",              0, 0,  f_gamepads },
		{ "egfx--native-abi-handle",            0, 0,  f_abi_handle },
		{ "egfx--native-providers",             0, 0,  f_providers },
		{ "egfx--native-set-event-channel",       1, 1,  f_set_event_channel },
		{ "egfx--native-consume-tooltip-dismiss", 0, 0,  f_consume_tooltip_dismiss },
		{ "egfx--native-surface-create",          1, 16, f_surface_create },
		{ "egfx--native-offscreen-create",        1, 2,  f_offscreen_create },
		{ "egfx--native-sync-batch-begin",       0, 0,  f_sync_batch_begin },
		{ "egfx--native-sync-batch-end",         0, 0,  f_sync_batch_end },
		{ "egfx--native-surface-configure",     17, 35, f_surface_configure },
		{ "egfx--native-surface-set-provider",  2, 3,  f_surface_set_provider },
		{ "egfx--native-surface-call",          2, 18, f_surface_call },
		{ "egfx--native-surface-invalidate",    1, 1,  f_surface_invalidate },
		{ "egfx--native-surface-present-sync",  1, 1,  f_surface_present_sync },
		{ "egfx--native-surface-poll-events",   1, 1,  f_surface_poll_events },
		{ "egfx--native-surface-grab-rgba",     3, 3,  f_surface_grab_rgba },
		{ "egfx--native-surface-snapshot-tiff", 3, 3,  f_surface_snapshot_tiff },
		{ "egfx--native-surface-frame-count",   1, 1,  f_surface_frame_count },
		{ "egfx--native-surface-set-cursor",    2, 2,  f_surface_set_cursor },
		{ "egfx--native-surface-set-focus",     1, 2,  f_surface_set_focus },
		{ "egfx--native-surface-set-ime-spot",  2, 6,  f_surface_set_ime_spot },
		{ "egfx--native-notify-frame-focus",    1, 2,  f_notify_frame_focus },
		{ "egfx--native-host-fsm-selftest",     0, 0,  f_host_fsm_selftest },
		{ "egfx--native-surface-destroy",       1, 1,  f_surface_destroy },
		{ "egfx--native-measure-text",          2, 4,  f_measure_text },
		{ "egfx--native-font-available-p",      1, 1,  f_font_available_p },
		{ "egfx--native-canvas-blit",           4, 4,  f_canvas_blit },
		{ "egfx--native-encode-tiff",           3, 3,  f_encode_tiff },
	};
	for (size_t i = 0; i < sizeof(funcs) / sizeof(funcs[0]); i++) {
		emacs_value fn = env->make_function(
			env, funcs[i].min_args, funcs[i].max_args, funcs[i].fn, "", NULL);
		emacs_value args[2] = { e_sym(env, funcs[i].name), fn };
		env->funcall(env, defalias, 2, args);
	}
	emacs_value prov_args[1] = { e_sym(env, "egfx-core") };
	env->funcall(env, e_sym(env, "provide"), 1, prov_args);
	return 0;
}
