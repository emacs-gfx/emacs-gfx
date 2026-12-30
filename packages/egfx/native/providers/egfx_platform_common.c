/* egfx_platform_common.c --- Shared platform-neutral font & pixel utilities  -*- c-file-style: "linux" -*-

   Pure C11 helpers shared by all OS text/image backends (macOS CoreText/ImageIO,
   Linux Pango/Cairo/GdkPixbuf, Windows DirectWrite/Direct2D/WIC):
   - Comma-separated font stack parsing ("Primary, Fallback@scale")
   - Color-emoji auto-detection and straight-alpha / white-mask normalization
   - Aspect-preserving oversized image downscale calculation

   Copyright (C) 2026  ETAF contributors
   SPDX-License-Identifier: GPL-3.0-or-later */

#include "egfx_providers_internal.h"

#include <math.h>
#include <stdlib.h>
#include <string.h>

static void
egfx_trim_font_segment (const char *start, const char *end,
                        egfx_font_entry_t *out)
{
	out->name[0] = '\0';
	out->scale = 1.0f;
	while (start < end && (*start == ' ' || *start == '\t' || *start == '"' || *start == '\''))
		start++;
	while (end > start && (end[-1] == ' ' || end[-1] == '\t' || end[-1] == '"' || end[-1] == '\''))
		end--;
	const char *at = NULL;
	for (const char *p = start; p < end; p++) {
		if (*p == '@')
			at = p;
	}
	const char *name_end = at ? at : end;
	while (name_end > start && (name_end[-1] == ' ' || name_end[-1] == '\t'))
		name_end--;
	size_t len = (size_t) (name_end - start);
	if (len >= sizeof(out->name))
		len = sizeof(out->name) - 1;
	if (len > 0)
		memcpy(out->name, start, len);
	out->name[len] = '\0';
	if (at && at + 1 < end) {
		float sc = strtof(at + 1, NULL);
		if (sc >= 0.25f && sc <= 4.0f)
			out->scale = sc;
	}
}

int
egfx_font_stack_parse (const char *spec, egfx_font_entry_t *out, int cap)
{
	if (!spec || !spec[0] || !out || cap <= 0)
		return 0;
	int count = 0;
	const char *p = spec;
	while (p && *p && count < cap) {
		const char *comma = strchr(p, ',');
		const char *end = comma ? comma : (p + strlen(p));
		egfx_font_entry_t entry;
		egfx_trim_font_segment(p, end, &entry);
		if (entry.name[0])
			out[count++] = entry;
		p = comma ? (comma + 1) : NULL;
	}
	return count;
}

bool
egfx_font_is_mono_alias (const char *name)
{
	return name && (strcmp(name, "mono") == 0 ||
	                strcmp(name, "monospace") == 0 ||
	                strcmp(name, "ui-monospace") == 0);
}

bool
egfx_font_is_tabular_alias (const char *name)
{
	return name && (strcmp(name, "tabular") == 0 ||
	                strcmp(name, "sans-tabular") == 0 ||
	                strcmp(name, "system-tabular") == 0);
}

bool
egfx_font_is_serif_alias (const char *name)
{
	return name && (strcmp(name, "serif") == 0 ||
	                strcmp(name, "ui-serif") == 0);
}

bool
egfx_font_is_sans_alias (const char *name)
{
	return name && (strcmp(name, "sans") == 0 ||
	                strcmp(name, "sans-serif") == 0 ||
	                strcmp(name, "ui-sans-serif") == 0 ||
	                strcmp(name, "system") == 0 ||
	                strcmp(name, "system-ui") == 0 ||
	                strcmp(name, "default") == 0 ||
	                strcmp(name, "-apple-system") == 0 ||
	                strcmp(name, "BlinkMacSystemFont") == 0 ||
	                strcmp(name, "SF Pro") == 0 ||
	                strcmp(name, "SF Pro Text") == 0 ||
	                strcmp(name, "SF Pro Display") == 0 ||
	                egfx_font_is_tabular_alias(name));
}

bool
egfx_codepoint_is_cjk (uint32_t cp)
{
	/* Match CJK Radicals/Symbols/Kana/Unified Ideographs, Hangul Syllables,
	   CJK Compatibility Ideographs & Forms, Fullwidth Forms, and CJK Unified
	   Ideographs Extensions B-I without touching Emoji or PUA icons. */
	return (cp >= 0x2E80u && cp <= 0x9FFFu)
		|| (cp >= 0xAC00u && cp <= 0xD7AFu)
		|| (cp >= 0xF900u && cp <= 0xFAFFu)
		|| (cp >= 0xFE30u && cp <= 0xFE6Fu)
		|| (cp >= 0xFF00u && cp <= 0xFFEFu)
		|| (cp >= 0x20000u && cp <= 0x323AFu);
}

void
egfx_rgba_premultiply (uint8_t *buf, size_t pixels,
                       bool is_bgra, bool already_premul)
{
	if (!buf || pixels == 0)
		return;
	if (!is_bgra && already_premul)
		return;
	for (size_t i = 0; i < pixels; i++) {
		uint8_t c0 = buf[i * 4u + 0u];
		uint8_t c1 = buf[i * 4u + 1u];
		uint8_t c2 = buf[i * 4u + 2u];
		uint8_t a  = buf[i * 4u + 3u];
		uint8_t r = is_bgra ? c2 : c0;
		uint8_t g = c1;
		uint8_t b = is_bgra ? c0 : c2;
		if (!already_premul) {
			if (a == 0u) {
				r = g = b = 0u;
			} else if (a < 255u) {
				r = (uint8_t) (((uint32_t) r * (uint32_t) a + 127u) / 255u);
				g = (uint8_t) (((uint32_t) g * (uint32_t) a + 127u) / 255u);
				b = (uint8_t) (((uint32_t) b * (uint32_t) a + 127u) / 255u);
			}
		}
		buf[i * 4u + 0u] = r;
		buf[i * 4u + 1u] = g;
		buf[i * 4u + 2u] = b;
		buf[i * 4u + 3u] = a;
	}
}

void
egfx_text_finalize_pixels (uint8_t *buf, int w, int h,
                           bool is_bgra, bool premul,
                           const float *fg_rgb,
                           bool *out_is_color)
{
	if (!buf || w <= 0 || h <= 0) {
		if (out_is_color) *out_is_color = false;
		return;
	}
	size_t n = (size_t) w * (size_t) h;
	if (fg_rgb) {
		/* Monochrome glyphs were rasterized directly in `fg_rgb' alongside color
		   emoji: preserve exact premultiplied RGBA8 without GPU shader tinting. */
		egfx_rgba_premultiply(buf, n, is_bgra, premul);
		if (out_is_color) *out_is_color = true;
		return;
	}
	/* Auto-detect full-color emoji glyphs: monochrome glyphs drawn in white
	   satisfy R == G == B, whereas color emoji bitmaps write saturated RGB. */
	bool is_color = false;
	for (size_t i = 0; i < n; i++) {
		uint8_t a = buf[i * 4u + 3u];
		if (a > 8u) {
			int r = buf[i * 4u + (is_bgra ? 2u : 0u)];
			int g = buf[i * 4u + 1u];
			int b = buf[i * 4u + (is_bgra ? 0u : 2u)];
			if (abs(r - g) > 3 || abs(g - b) > 3) {
				is_color = true;
				break;
			}
		}
	}
	if (is_color) {
		egfx_rgba_premultiply(buf, n, is_bgra, premul);
	} else {
		/* Premultiplied white coverage mask so bilinear filtering never bleeds
		   dark fringes and the GPU shader tints any color without re-raster. */
		for (size_t i = 0; i < n; i++) {
			uint8_t a = buf[i * 4u + 3u];
			buf[i * 4u + 0u] = a;
			buf[i * 4u + 1u] = a;
			buf[i * 4u + 2u] = a;
			buf[i * 4u + 3u] = a;
		}
	}
	if (out_is_color)
		*out_is_color = is_color;
}

void
egfx_image_fit_bounds (int src_w, int src_h, int max_dim,
                       int *out_w, int *out_h)
{
	if (src_w <= 0 || src_h <= 0) {
		if (out_w) *out_w = 0;
		if (out_h) *out_h = 0;
		return;
	}
	int dw = src_w;
	int dh = src_h;
	if (max_dim > 0 && (src_w > max_dim || src_h > max_dim)) {
		if (src_w >= src_h) {
			dw = max_dim;
			dh = (int) llround((double) src_h * ((double) max_dim / (double) src_w));
		} else {
			dh = max_dim;
			dw = (int) llround((double) src_w * ((double) max_dim / (double) src_h));
		}
		if (dw < 1) dw = 1;
		if (dh < 1) dh = 1;
	}
	if (out_w) *out_w = dw;
	if (out_h) *out_h = dh;
}

void
egfx_px_compute_viewport (egfx_fit_mode_t fit, int src_w, int src_h,
                          int dst_w, int dst_h,
                          int *out_x, int *out_y, int *out_w, int *out_h)
{
	int vx = 0, vy = 0, vw = dst_w, vh = dst_h;
	if (dst_w > 0 && dst_h > 0 && src_w > 0 && src_h > 0 && fit != EGFX_FIT_FILL) {
		if (fit == EGFX_FIT_INTEGER) {
			int sx = dst_w / src_w;
			int sy = dst_h / src_h;
			int s = sx < sy ? sx : sy;
			if (s >= 1) {
				vw = src_w * s;
				vh = src_h * s;
				vx = (dst_w - vw) / 2;
				vy = (dst_h - vh) / 2;
				if (out_x) *out_x = vx;
				if (out_y) *out_y = vy;
				if (out_w) *out_w = vw;
				if (out_h) *out_h = vh;
				return;
			}
		}
		double scale_x = (double) dst_w / (double) src_w;
		double scale_y = (double) dst_h / (double) src_h;
		double sc = scale_x < scale_y ? scale_x : scale_y;
		vw = (int) llround((double) src_w * sc);
		vh = (int) llround((double) src_h * sc);
		if (vw < 1) vw = 1;
		if (vh < 1) vh = 1;
		if (vw > dst_w) vw = dst_w;
		if (vh > dst_h) vh = dst_h;
		vx = (dst_w - vw) / 2;
		vy = (dst_h - vh) / 2;
	}
	if (out_x) *out_x = vx;
	if (out_y) *out_y = vy;
	if (out_w) *out_w = vw;
	if (out_h) *out_h = vh;
}
