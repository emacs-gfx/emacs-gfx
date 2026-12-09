/* egfx_dispatch.c --- Zero-GL L0 surface dispatch, staged blitting & TIFF encode  -*- c-file-style: "linux" -*-

   Dispatches rendering, resize, and offscreen snapshots to the surface's
   `egfx_provider_vtable_t', presents external `host->upload_pixels' frames
   through the platform's native Metal / D3D11 / Vulkan pixel blitter, and
   encodes zero-disk uncompressed RGB24 TIFF snapshots for Emacs.

   Copyright (C) 2026  ETAF contributors

   This file is free software: you can redistribute it and/or modify it
   under the terms of the GNU General Public License as published by the
   Free Software Foundation, either version 3 of the License, or (at your
   option) any later version.  */

#include "egfx_internal.h"

#include <stdlib.h>
#include <string.h>

static egfx_blitter_ops_t g_blitter;
static const egfx_provider_vtable_t *g_d2_vtable;
static egfx_d2_subviewport_fn g_d2_subvp_fn;

void
egfx_core_set_pixel_blitter (const egfx_blitter_ops_t *ops)
{
	if (ops)
		g_blitter = *ops;
	else
		memset(&g_blitter, 0, sizeof g_blitter);
}

void
egfx_core_set_d2_subviewport (const egfx_provider_vtable_t *vtable,
                              egfx_d2_subviewport_fn fn)
{
	g_d2_vtable = vtable;
	g_d2_subvp_fn = fn;
}

void
egfx_core_set_surface_subviewport (egfx_surface_t *s,
                                   int fb_w, int fb_h,
                                   int vp_x, int vp_y)
{
	if (!s)
		return;
	egfx_mutex_lock(&s->mu);
	s->subvp_fb_w = fb_w;
	s->subvp_fb_h = fb_h;
	s->subvp_x = vp_x;
	s->subvp_y = vp_y;
	egfx_mutex_unlock(&s->mu);
	if (s->blit_px && g_blitter.set_subviewport)
		g_blitter.set_subviewport(s->blit_px, fb_w, fb_h, vp_x, vp_y);
	if (g_d2_subvp_fn && s->vtable == g_d2_vtable && s->provider_user)
		g_d2_subvp_fn(s->provider_user, fb_w, fb_h, vp_x, vp_y);
}

void
egfx_core_destroy_blitter (egfx_surface_t *s)
{
	if (!s || !s->blit_px)
		return;
	if (g_blitter.destroy)
		g_blitter.destroy(s->blit_px);
	s->blit_px = NULL;
	atomic_store_explicit(&s->blit_uploaded_gen, 0, memory_order_release);
}

bool
egfx_core_needs_redraw (egfx_surface_t *s)
{
	if (!s || atomic_load_explicit(&s->destroyed, memory_order_acquire))
		return false;
	if (s->vtable && s->vtable->needs_redraw && s->provider_user) {
		if (s->vtable->needs_redraw(s->provider_user))
			return true;
		uint64_t sg = atomic_load_explicit(&s->staged_gen, memory_order_acquire);
		return sg != 0
			&& sg != atomic_load_explicit(&s->blit_uploaded_gen, memory_order_acquire);
	}
	return true;
}

void
egfx_core_resize_surface (egfx_surface_t *s, int phys_w, int phys_h, double scale)
{
	if (!s || phys_w <= 0 || phys_h <= 0)
		return;
	if (s->vtable && s->vtable->resize && s->provider_user)
		s->vtable->resize(s->provider_user, phys_w, phys_h, scale);
	if (s->blit_px && g_blitter.resize)
		g_blitter.resize(s->blit_px, phys_w, phys_h);
}

static bool
egfx_sync_staged_to_blitter (egfx_surface_t *s, float clear_rgba[4])
{
	if (!g_blitter.create || !g_blitter.upload || !g_blitter.render)
		return false;

	bool has_staged = false;
	bool need_upload = false;
	int pw = 0, ph = 0;
	int surf_w = 0, surf_h = 0;
	int subvp_fb_w = 0, subvp_fb_h = 0, subvp_x = 0, subvp_y = 0;
	egfx_fit_mode_t fit_mode = EGFX_FIT_FILL;
	egfx_filter_mode_t filter_mode = EGFX_FILTER_LINEAR;
	uint64_t gen = 0;

	egfx_mutex_lock(&s->mu);
	clear_rgba[0] = s->cfg.bg_rgba[0];
	clear_rgba[1] = s->cfg.bg_rgba[1];
	clear_rgba[2] = s->cfg.bg_rgba[2];
	clear_rgba[3] = s->cfg.transparent ? 0.0f : s->cfg.bg_rgba[3];
	fit_mode = s->cfg.fit_mode;
	filter_mode = s->cfg.filter_mode;
	surf_w = s->phys_w;
	surf_h = s->phys_h;
	subvp_fb_w = s->subvp_fb_w;
	subvp_fb_h = s->subvp_fb_h;
	subvp_x = s->subvp_x;
	subvp_y = s->subvp_y;
	has_staged = (s->staged_rgba && s->staged_w > 0 && s->staged_h > 0);
	egfx_mutex_unlock(&s->mu);

	if (!has_staged && !s->blit_px)
		return false;
	if (!s->blit_px) {
		s->blit_px = g_blitter.create(&s->gpu_desc);
		if (!s->blit_px)
			return false;
		if (surf_w > 0 && surf_h > 0 && g_blitter.resize)
			g_blitter.resize(s->blit_px, surf_w, surf_h);
	}
	if (g_blitter.set_present_mode)
		g_blitter.set_present_mode(s->blit_px, fit_mode, filter_mode);
	if (g_blitter.set_subviewport)
		g_blitter.set_subviewport(s->blit_px, subvp_fb_w, subvp_fb_h, subvp_x, subvp_y);

	egfx_mutex_lock(&s->mu);
	uint64_t sg = atomic_load_explicit(&s->staged_gen, memory_order_acquire);
	uint64_t bg = atomic_load_explicit(&s->blit_uploaded_gen, memory_order_acquire);
	if (s->staged_rgba && s->staged_w > 0 && s->staged_h > 0 && sg != bg) {
		/* Pointer swap avoids full-frame malloc/memcpy on 60 FPS video. */
		uint8_t *tmp = s->staged_upload;
		size_t tmp_cap = s->staged_upload_cap;
		s->staged_upload = s->staged_rgba;
		s->staged_upload_cap = s->staged_cap;
		s->staged_rgba = tmp;
		s->staged_cap = tmp_cap;
		pw = s->staged_w;
		ph = s->staged_h;
		gen = sg;
		need_upload = true;
	}
	egfx_mutex_unlock(&s->mu);

	if (need_upload && s->staged_upload) {
		g_blitter.upload(s->blit_px, s->staged_upload, pw, ph);
		atomic_store_explicit(&s->blit_uploaded_gen, gen, memory_order_release);
	}
	return true;
}

egfx_render_status_t
egfx_core_render_surface (egfx_surface_t *s, int phys_w, int phys_h)
{
	if (!s || phys_w <= 0 || phys_h <= 0
	    || atomic_load_explicit(&s->destroyed, memory_order_acquire))
		return EGFX_RENDER_IDLE;
	if (s->vtable && s->vtable->render && s->provider_user) {
		if (g_d2_subvp_fn && s->vtable == g_d2_vtable) {
			int sw = 0, sh = 0, sx = 0, sy = 0;
			egfx_mutex_lock(&s->mu);
			sw = s->subvp_fb_w;
			sh = s->subvp_fb_h;
			sx = s->subvp_x;
			sy = s->subvp_y;
			egfx_mutex_unlock(&s->mu);
			g_d2_subvp_fn(s->provider_user, sw, sh, sx, sy);
		}
		if (s->vtable->render(s->provider_user, phys_w, phys_h, true))
			return EGFX_RENDER_PRESENTED;
	}
	float clear_rgba[4] = { 0.0f, 0.0f, 0.0f, 1.0f };
	if (egfx_sync_staged_to_blitter(s, clear_rgba))
		return g_blitter.render(s->blit_px, phys_w, phys_h, clear_rgba)
			? EGFX_RENDER_PRESENTED : EGFX_RENDER_BUSY;
	/* Direct-GPU providers (those implementing offscreen grab_rgba) return
	   false from render() on transient drawable/swapchain unavailability;
	   pixel-upload providers with no frame staged yet are genuinely idle. */
	if (s->vtable && s->vtable->grab_rgba)
		return EGFX_RENDER_BUSY;
	return EGFX_RENDER_IDLE;
}

void
egfx_core_drain_hidden (egfx_surface_t *s)
{
	if (!s || atomic_load_explicit(&s->destroyed, memory_order_acquire))
		return;
	if (s->vtable && s->vtable->render && s->provider_user)
		s->vtable->render(s->provider_user, 0, 0, false);
}

bool
egfx_core_grab_rgba (egfx_surface_t *s, int w, int h, uint8_t *dst_rgba)
{
	if (!s || !dst_rgba || w <= 0 || h <= 0)
		return false;
	if (s->vtable && s->vtable->grab_rgba && s->provider_user) {
		if (s->vtable->grab_rgba(s->provider_user, w, h, dst_rgba))
			return true;
	}
	if (!g_blitter.grab)
		return false;
	float clear_rgba[4] = { 0.0f, 0.0f, 0.0f, 1.0f };
	if (!egfx_sync_staged_to_blitter(s, clear_rgba))
		return false;
	return g_blitter.grab(s->blit_px, w, h, clear_rgba, dst_rgba);
}

/* Zero-disk uncompressed RGB24 TIFF encoder (exact format Emacs displays natively). */
static void
put_u16_le (uint8_t *p, uint16_t v)
{
	p[0] = (uint8_t) (v & 0xFF);
	p[1] = (uint8_t) ((v >> 8) & 0xFF);
}

static void
put_u32_le (uint8_t *p, uint32_t v)
{
	p[0] = (uint8_t) (v & 0xFF);
	p[1] = (uint8_t) ((v >> 8) & 0xFF);
	p[2] = (uint8_t) ((v >> 16) & 0xFF);
	p[3] = (uint8_t) ((v >> 24) & 0xFF);
}

static void
put_ifd (uint8_t *p, uint16_t tag, uint16_t type, uint32_t count, uint32_t val)
{
	put_u16_le(p + 0, tag);
	put_u16_le(p + 2, type);
	put_u32_le(p + 4, count);
	put_u32_le(p + 8, val);
}

uint8_t *
egfx_encode_tiff_rgb24 (const uint8_t *rgba, int w, int h, size_t *out_len)
{
	if (!rgba || w <= 0 || h <= 0 || w > 16384 || h > 16384 || !out_len)
		return NULL;
	const size_t npx = (size_t) w * (size_t) h;
	if (npx > (size_t) (0xFFFFFFFFu - 256u) / 3u)
		return NULL;
	const uint32_t pixel_bytes = (uint32_t) (npx * 3u);
	const uint32_t ifd_entries = 11u;
	const uint32_t bps_off = 8u + 2u + ifd_entries * 12u + 4u;
	const uint32_t data_off = bps_off + 6u;
	const size_t total = (size_t) data_off + (size_t) pixel_bytes;

	uint8_t *buf = malloc(total);
	if (!buf)
		return NULL;
	buf[0] = 'I'; buf[1] = 'I';
	put_u16_le(buf + 2, 42);
	put_u32_le(buf + 4, 8);
	put_u16_le(buf + 8, (uint16_t) ifd_entries);

	uint8_t *e = buf + 10;
	put_ifd(e, 256, 4, 1, (uint32_t) w);            e += 12;
	put_ifd(e, 257, 4, 1, (uint32_t) h);            e += 12;
	put_ifd(e, 258, 3, 3, bps_off);                 e += 12;
	put_ifd(e, 259, 3, 1, 1);                       e += 12;
	put_ifd(e, 262, 3, 1, 2);                       e += 12;
	put_ifd(e, 273, 4, 1, data_off);                e += 12;
	put_ifd(e, 277, 3, 1, 3);                       e += 12;
	put_ifd(e, 278, 4, 1, (uint32_t) h);            e += 12;
	put_ifd(e, 279, 4, 1, pixel_bytes);             e += 12;
	put_ifd(e, 284, 3, 1, 1);                       e += 12;
	put_ifd(e, 296, 3, 1, 1);                       e += 12;
	put_u32_le(e, 0);

	put_u16_le(buf + bps_off + 0, 8);
	put_u16_le(buf + bps_off + 2, 8);
	put_u16_le(buf + bps_off + 4, 8);

	uint8_t *dst = buf + data_off;
	for (size_t i = 0; i < npx; i++) {
		dst[i * 3 + 0] = rgba[i * 4 + 0];
		dst[i * 3 + 1] = rgba[i * 4 + 1];
		dst[i * 3 + 2] = rgba[i * 4 + 2];
	}
	*out_len = total;
	return buf;
}
