/* egfx_provider_pixels.c --- Built-in L1 "pixels" provider (pure ABI v3, L0 staging)  -*- c-file-style: "linux" -*-
   Copyright (C) 2026  ETAF contributors
   SPDX-License-Identifier: GPL-3.0-or-later */

#include "egfx_providers_internal.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#ifdef _WIN32
#include <windows.h>
#endif

typedef struct {
	egfx_surface_t *surf;
	const egfx_host_api_t *host;
	uint8_t *io_buf;
	size_t io_buf_cap;
} px_state_t;

static void *
px_create (egfx_surface_t *surf, const egfx_host_api_t *host,
           const egfx_gpu_desc_t *gpu, const char *init_args)
{
	(void) init_args;
	if (!gpu || !host || !host->upload_pixels)
		return NULL;
	px_state_t *st = calloc(1, sizeof *st);
	if (!st)
		return NULL;
	st->surf = surf;
	st->host = host;
	return st;
}

static bool
px_needs_redraw (void *user)
{
	(void) user;
	/* L0 egfx_core_needs_redraw tracks host->upload_pixels staged_gen directly. */
	return false;
}

static bool
px_render (void *user, int phys_w, int phys_h, bool visible)
{
	(void) user; (void) phys_w; (void) phys_h; (void) visible;
	/* Non-NULL render keeps this a native-gpu surface; returning false delegates
	   presentation to L0's shared pixel blitter for host->upload_pixels frames. */
	return false;
}

static FILE *
px_fopen_read (const char *path)
{
#ifdef _WIN32
	int wlen = MultiByteToWideChar(CP_UTF8, 0, path, -1, NULL, 0);
	if (wlen > 0) {
		wchar_t *wpath = (wchar_t *) malloc((size_t) wlen * sizeof(wchar_t));
		if (wpath) {
			MultiByteToWideChar(CP_UTF8, 0, path, -1, wpath, wlen);
			FILE *fp = _wfopen(wpath, L"rb");
			free(wpath);
			return fp;
		}
	}
#endif
	return fopen(path, "rb");
}

static bool
px_read_int (const egfx_val_t *v, int *out)
{
	if (!v || !out)
		return false;
	if (v->kind == EGFX_VAL_INT) {
		*out = (int) v->as.i;
		return true;
	}
	if (v->kind == EGFX_VAL_DOUBLE) {
		*out = (int) v->as.d;
		return true;
	}
	return false;
}

static bool
px_stage_bytes (px_state_t *st, const uint8_t *bytes, size_t blen,
                int w, int h, egfx_pixel_format_t fmt, int stride,
                char *err_buf, size_t err_cap)
{
	if (fmt < EGFX_PIXEL_RGBA8 || fmt > EGFX_PIXEL_GRAY8) {
		snprintf(err_buf, err_cap, "Invalid pixel format");
		return false;
	}
	int bpp = (fmt == EGFX_PIXEL_RGB24) ? 3 : (fmt == EGFX_PIXEL_GRAY8) ? 1 : 4;
	int row_stride = stride > 0 ? stride : (w * bpp);
	if (!bytes || w <= 0 || h <= 0 || w > 8192 || h > 8192
	    || row_stride < w * bpp || blen < (size_t) row_stride * (size_t) h) {
		snprintf(err_buf, err_cap, "Invalid pixel buffer dimensions or byte length");
		return false;
	}
	if (!st->host->upload_pixels(st->surf, bytes, w, h, row_stride, fmt)) {
		snprintf(err_buf, err_cap, "Failed to stage pixels");
		return false;
	}
	return true;
}

static bool
px_call (void *user, const char *method,
         const egfx_val_t *args, size_t nargs,
         egfx_val_t *out_result, char *err_buf, size_t err_cap)
{
	px_state_t *st = (px_state_t *) user;
	if (!st || !method)
		return false;
	if (strcmp(method, "present") == 0) {
		if (nargs < 4) {
			snprintf(err_buf, err_cap, "pixels present requires (bytes width height format [stride])");
			return false;
		}
		const uint8_t *bytes = NULL;
		size_t blen = 0;
		if (args[0].kind == EGFX_VAL_BYTES) {
			bytes = args[0].as.bytes.ptr; blen = args[0].as.bytes.len;
		} else if (args[0].kind == EGFX_VAL_STRING) {
			bytes = (const uint8_t *) args[0].as.str.ptr; blen = args[0].as.str.len;
		}
		int w = 0, h = 0, fmt_i = (int) EGFX_PIXEL_RGBA8, stride = 0;
		if (!px_read_int(&args[1], &w) || !px_read_int(&args[2], &h)) {
			snprintf(err_buf, err_cap, "pixels present width/height must be numeric");
			return false;
		}
		if (args[3].kind == EGFX_VAL_INT) fmt_i = (int) args[3].as.i;
		else if (args[3].kind != EGFX_VAL_NIL) {
			snprintf(err_buf, err_cap, "pixels present format must be integer");
			return false;
		}
		egfx_pixel_format_t fmt = (egfx_pixel_format_t) fmt_i;
		if (nargs >= 5) px_read_int(&args[4], &stride);
		if (!px_stage_bytes(st, bytes, blen, w, h, fmt, stride, err_buf, err_cap))
			return false;
		out_result->kind = EGFX_VAL_BOOL;
		out_result->as.b = true;
		return true;
	}
	if (strcmp(method, "present-file") == 0) {
		if (nargs < 4 || args[0].kind != EGFX_VAL_STRING || !args[0].as.str.ptr) {
			snprintf(err_buf, err_cap, "pixels present-file requires (path width height format [stride])");
			return false;
		}
		const char *path = args[0].as.str.ptr;
		int w = 0, h = 0, fmt_i = (int) EGFX_PIXEL_RGBA8, stride = 0;
		if (!px_read_int(&args[1], &w) || !px_read_int(&args[2], &h)) {
			snprintf(err_buf, err_cap, "pixels present-file width/height must be numeric");
			return false;
		}
		if (args[3].kind == EGFX_VAL_INT) fmt_i = (int) args[3].as.i;
		egfx_pixel_format_t fmt = (egfx_pixel_format_t) fmt_i;
		if (fmt < EGFX_PIXEL_RGBA8 || fmt > EGFX_PIXEL_GRAY8) {
			snprintf(err_buf, err_cap, "Invalid pixel format");
			return false;
		}
		if (nargs >= 5) px_read_int(&args[4], &stride);
		int bpp = (fmt == EGFX_PIXEL_RGB24) ? 3 : (fmt == EGFX_PIXEL_GRAY8) ? 1 : 4;
		int row_stride = stride > 0 ? stride : (w * bpp);
		if (w <= 0 || h <= 0 || w > 8192 || h > 8192 || row_stride < w * bpp) {
			snprintf(err_buf, err_cap, "Invalid pixel buffer dimensions");
			return false;
		}
		size_t need = (size_t) row_stride * (size_t) h;
		if (st->io_buf_cap < need) {
			uint8_t *nb = realloc(st->io_buf, need);
			if (!nb) {
				snprintf(err_buf, err_cap, "Out of memory");
				return false;
			}
			st->io_buf = nb;
			st->io_buf_cap = need;
		}
		FILE *fp = px_fopen_read(path);
		if (!fp) {
			out_result->kind = EGFX_VAL_BOOL;
			out_result->as.b = false;
			return true;
		}
		size_t got = fread(st->io_buf, 1, need, fp);
		fclose(fp);
		if (got < need) {
			out_result->kind = EGFX_VAL_BOOL;
			out_result->as.b = false;
			return true;
		}
		if (!px_stage_bytes(st, st->io_buf, got, w, h, fmt, stride, err_buf, err_cap))
			return false;
		out_result->kind = EGFX_VAL_BOOL;
		out_result->as.b = true;
		return true;
	}
	snprintf(err_buf, err_cap, "Unknown pixels method: %s", method);
	return false;
}

static void
px_destroy (void *user)
{
	px_state_t *st = (px_state_t *) user;
	if (!st)
		return;
	free(st->io_buf);
	free(st);
}

const egfx_provider_vtable_t egfx_provider_pixels_vtable = {
	.abi_version  = EGFX_ABI_VERSION,
	.name         = "pixels",
	.create       = px_create,
	.resize       = NULL,
	.render       = px_render,
	.needs_redraw = px_needs_redraw,
	.call         = px_call,
	.grab_rgba    = NULL,
	.destroy      = px_destroy,
};
