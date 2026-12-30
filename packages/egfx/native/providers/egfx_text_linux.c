/* egfx_text_linux.c --- Runtime dlopen Pango/Cairo & GdkPixbuf provider  -*- c-file-style: "linux" -*-

   Zero build-time -dev dependencies: resolves libpangocairo, libpango, libcairo,
   libgobject, and libgdk_pixbuf at runtime via dlopen so a single portable .so
   works across Linux distributions and degrades cleanly on headless servers.

   Supports:
   - Comma-separated Emacs font stacks ("Primary, Fallback@scale") with full
     Fontconfig CJK & color Emoji fallback
   - Exact baseline metrics (ascent / descent / width / height) matching macOS
   - Crisp grayscale antialiasing + full-color Noto Emoji auto-detection
   - PNG/JPEG/WebP/GIF/TIFF/SVG image decoding with EXIF orientation and
     EGFX_IMAGE_MAX_DIM downsampling (plus Cairo PNG fallback when GdkPixbuf
     is unavailable)

   Copyright (C) 2026  ETAF contributors
   SPDX-License-Identifier: GPL-3.0-or-later */

#define _GNU_SOURCE
#include "egfx_providers_internal.h"

#include <dlfcn.h>
#include <math.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>

enum {
	LX_PANGO_SCALE            = 1024,
	LX_PANGO_WEIGHT_NORMAL    = 400,
	LX_PANGO_WEIGHT_SEMIBOLD  = 600,
	LX_PANGO_WEIGHT_BOLD      = 700,
	LX_PANGO_STYLE_NORMAL     = 0,
	LX_PANGO_STYLE_ITALIC     = 2,
	LX_CAIRO_FORMAT_ARGB32    = 0,
	LX_CAIRO_STATUS_SUCCESS   = 0,
	LX_CAIRO_ANTIALIAS_GRAY   = 2,
	LX_CAIRO_HINT_STYLE_SLIGHT = 2,
	LX_CAIRO_HINT_METRICS_OFF = 1
};

typedef struct {
	int x, y, width, height;
} lx_pango_rect_t;

typedef struct {
	const void *klass;
	unsigned int start_index;
	unsigned int end_index;
} lx_pango_attr_t;

typedef struct {
	bool loaded;
	bool has_text;
	bool has_pixbuf;
	bool has_cairo_png;

	void *lib_pangocairo;
	void *lib_pango;
	void *lib_cairo;
	void *lib_gobject;
	void *lib_glib;
	void *lib_pixbuf;

	/* Shared offscreen measurement context (guarded by g_lx_text_mu). */
	void *measure_fontmap;
	void *measure_ctx;
	void *font_opts;
	char **family_names;
	int family_count;

	/* Pango + Cairo */
	void *(*pango_cairo_font_map_new)(void);
	void *(*pango_font_map_create_context)(void *);
	void  (*pango_cairo_context_set_resolution)(void *, double);
	void  (*pango_cairo_context_set_font_options)(void *, const void *);
	void  (*pango_context_set_round_glyph_positions)(void *, int);
	void *(*pango_layout_new)(void *);
	void *(*pango_layout_get_context)(void *);
	void *(*pango_cairo_create_layout)(void *);
	void  (*pango_cairo_update_layout)(void *, void *);
	void  (*pango_cairo_show_layout)(void *, void *);
	void *(*pango_font_description_new)(void);
	void  (*pango_font_description_set_family)(void *, const char *);
	void  (*pango_font_description_set_absolute_size)(void *, double);
	void  (*pango_font_description_set_weight)(void *, int);
	void  (*pango_font_description_set_style)(void *, int);
	void  (*pango_font_description_free)(void *);
	void  (*pango_layout_set_font_description)(void *, const void *);
	void  (*pango_layout_set_text)(void *, const char *, int);
	void  (*pango_layout_set_attributes)(void *, void *);
	void  (*pango_layout_get_extents)(void *, lx_pango_rect_t *, lx_pango_rect_t *);
	int   (*pango_layout_get_baseline)(void *);
	void  (*pango_font_map_list_families)(void *, void ***, int *);
	const char *(*pango_font_family_get_name)(void *);
	void *(*pango_attr_list_new)(void);
	void  (*pango_attr_list_insert)(void *, lx_pango_attr_t *);
	void  (*pango_attr_list_unref)(void *);
	lx_pango_attr_t *(*pango_attr_size_new_absolute)(int);
	lx_pango_attr_t *(*pango_attr_font_features_new)(const char *);

	void *(*cairo_image_surface_create)(int, int, int);
	void *(*cairo_image_surface_create_from_png)(const char *);
	unsigned char *(*cairo_image_surface_get_data)(void *);
	int   (*cairo_image_surface_get_stride)(void *);
	int   (*cairo_image_surface_get_width)(void *);
	int   (*cairo_image_surface_get_height)(void *);
	int   (*cairo_surface_status)(void *);
	void  (*cairo_surface_flush)(void *);
	void  (*cairo_surface_destroy)(void *);
	void *(*cairo_create)(void *);
	void  (*cairo_destroy)(void *);
	void  (*cairo_set_source_rgba)(void *, double, double, double, double);
	void  (*cairo_set_source_surface)(void *, void *, double, double);
	void  (*cairo_scale)(void *, double, double);
	void  (*cairo_paint)(void *);
	void  (*cairo_move_to)(void *, double, double);
	void  (*cairo_rectangle)(void *, double, double, double, double);
	void  (*cairo_fill)(void *);
	void  (*cairo_set_font_options)(void *, const void *);
	void *(*cairo_font_options_create)(void);
	void  (*cairo_font_options_set_antialias)(void *, int);
	void  (*cairo_font_options_set_hint_style)(void *, int);
	void  (*cairo_font_options_set_hint_metrics)(void *, int);
	void  (*cairo_font_options_destroy)(void *);
	void  (*g_object_unref)(void *);
	void  (*g_error_free)(void *);
	void  (*g_free)(void *);

	/* GdkPixbuf */
	void *(*gdk_pixbuf_get_file_info)(const char *, int *, int *);
	void *(*gdk_pixbuf_new_from_file)(const char *, void **);
	void *(*gdk_pixbuf_new_from_file_at_scale)(const char *, int, int, int, void **);
	void *(*gdk_pixbuf_apply_embedded_orientation)(void *);
	int   (*gdk_pixbuf_get_width)(const void *);
	int   (*gdk_pixbuf_get_height)(const void *);
	int   (*gdk_pixbuf_get_rowstride)(const void *);
	int   (*gdk_pixbuf_get_n_channels)(const void *);
	int   (*gdk_pixbuf_get_has_alpha)(const void *);
	unsigned char *(*gdk_pixbuf_get_pixels)(const void *);
} lx_media_t;

static pthread_once_t  g_lx_init_once = PTHREAD_ONCE_INIT;
static pthread_mutex_t g_lx_text_mu   = PTHREAD_MUTEX_INITIALIZER;
static pthread_mutex_t g_lx_img_mu    = PTHREAD_MUTEX_INITIALIZER;
static lx_media_t g_lxm;

static bool
lx_is_little_endian (void)
{
	const uint32_t x = 1u;
	return *((const uint8_t *) &x) == 1u;
}

static void *
lx_dlopen_any (const char *const *names)
{
	for (int i = 0; names[i]; i++) {
		void *h = dlopen(names[i], RTLD_LAZY | RTLD_LOCAL);
		if (h)
			return h;
	}
	return NULL;
}

static void
lx_media_init_once (void)
{
	g_lxm.loaded = true;

	static const char *const pc_n[]  = { "libpangocairo-1.0.so.0", "libpangocairo-1.0.so", NULL };
	static const char *const pa_n[]  = { "libpango-1.0.so.0", "libpango-1.0.so", NULL };
	static const char *const ca_n[]  = { "libcairo.so.2", "libcairo.so", NULL };
	static const char *const go_n[]  = { "libgobject-2.0.so.0", "libgobject-2.0.so", NULL };
	static const char *const gl_n[]  = { "libglib-2.0.so.0", "libglib-2.0.so", NULL };
	static const char *const pb_n[]  = { "libgdk_pixbuf-2.0.so.0", "libgdk_pixbuf-2.0.so", NULL };

	g_lxm.lib_pangocairo = lx_dlopen_any(pc_n);
	g_lxm.lib_pango      = lx_dlopen_any(pa_n);
	g_lxm.lib_cairo      = lx_dlopen_any(ca_n);
	g_lxm.lib_gobject    = lx_dlopen_any(go_n);
	g_lxm.lib_glib       = lx_dlopen_any(gl_n);
	g_lxm.lib_pixbuf     = lx_dlopen_any(pb_n);

#define LSYM(lib, f, n) do { if (lib) *(void **) (&g_lxm.f) = dlsym((lib), (n)); } while (0)
	LSYM(g_lxm.lib_pangocairo, pango_cairo_font_map_new, "pango_cairo_font_map_new");
	LSYM(g_lxm.lib_pangocairo, pango_cairo_context_set_resolution, "pango_cairo_context_set_resolution");
	LSYM(g_lxm.lib_pangocairo, pango_cairo_context_set_font_options, "pango_cairo_context_set_font_options");
	LSYM(g_lxm.lib_pangocairo, pango_cairo_create_layout, "pango_cairo_create_layout");
	LSYM(g_lxm.lib_pangocairo, pango_cairo_update_layout, "pango_cairo_update_layout");
	LSYM(g_lxm.lib_pangocairo, pango_cairo_show_layout, "pango_cairo_show_layout");

	LSYM(g_lxm.lib_pango, pango_font_map_create_context, "pango_font_map_create_context");
	LSYM(g_lxm.lib_pango, pango_context_set_round_glyph_positions, "pango_context_set_round_glyph_positions");
	LSYM(g_lxm.lib_pango, pango_layout_new, "pango_layout_new");
	LSYM(g_lxm.lib_pango, pango_layout_get_context, "pango_layout_get_context");
	LSYM(g_lxm.lib_pango, pango_font_description_new, "pango_font_description_new");
	LSYM(g_lxm.lib_pango, pango_font_description_set_family, "pango_font_description_set_family");
	LSYM(g_lxm.lib_pango, pango_font_description_set_absolute_size, "pango_font_description_set_absolute_size");
	LSYM(g_lxm.lib_pango, pango_font_description_set_weight, "pango_font_description_set_weight");
	LSYM(g_lxm.lib_pango, pango_font_description_set_style, "pango_font_description_set_style");
	LSYM(g_lxm.lib_pango, pango_font_description_free, "pango_font_description_free");
	LSYM(g_lxm.lib_pango, pango_layout_set_font_description, "pango_layout_set_font_description");
	LSYM(g_lxm.lib_pango, pango_layout_set_text, "pango_layout_set_text");
	LSYM(g_lxm.lib_pango, pango_layout_set_attributes, "pango_layout_set_attributes");
	LSYM(g_lxm.lib_pango, pango_layout_get_extents, "pango_layout_get_extents");
	LSYM(g_lxm.lib_pango, pango_layout_get_baseline, "pango_layout_get_baseline");
	LSYM(g_lxm.lib_pango, pango_font_map_list_families, "pango_font_map_list_families");
	LSYM(g_lxm.lib_pango, pango_font_family_get_name, "pango_font_family_get_name");
	LSYM(g_lxm.lib_pango, pango_attr_list_new, "pango_attr_list_new");
	LSYM(g_lxm.lib_pango, pango_attr_list_insert, "pango_attr_list_insert");
	LSYM(g_lxm.lib_pango, pango_attr_list_unref, "pango_attr_list_unref");
	LSYM(g_lxm.lib_pango, pango_attr_size_new_absolute, "pango_attr_size_new_absolute");
	LSYM(g_lxm.lib_pango, pango_attr_font_features_new, "pango_attr_font_features_new");

	LSYM(g_lxm.lib_cairo, cairo_image_surface_create, "cairo_image_surface_create");
	LSYM(g_lxm.lib_cairo, cairo_image_surface_create_from_png, "cairo_image_surface_create_from_png");
	LSYM(g_lxm.lib_cairo, cairo_image_surface_get_data, "cairo_image_surface_get_data");
	LSYM(g_lxm.lib_cairo, cairo_image_surface_get_stride, "cairo_image_surface_get_stride");
	LSYM(g_lxm.lib_cairo, cairo_image_surface_get_width, "cairo_image_surface_get_width");
	LSYM(g_lxm.lib_cairo, cairo_image_surface_get_height, "cairo_image_surface_get_height");
	LSYM(g_lxm.lib_cairo, cairo_surface_status, "cairo_surface_status");
	LSYM(g_lxm.lib_cairo, cairo_surface_flush, "cairo_surface_flush");
	LSYM(g_lxm.lib_cairo, cairo_surface_destroy, "cairo_surface_destroy");
	LSYM(g_lxm.lib_cairo, cairo_create, "cairo_create");
	LSYM(g_lxm.lib_cairo, cairo_destroy, "cairo_destroy");
	LSYM(g_lxm.lib_cairo, cairo_set_source_rgba, "cairo_set_source_rgba");
	LSYM(g_lxm.lib_cairo, cairo_set_source_surface, "cairo_set_source_surface");
	LSYM(g_lxm.lib_cairo, cairo_scale, "cairo_scale");
	LSYM(g_lxm.lib_cairo, cairo_paint, "cairo_paint");
	LSYM(g_lxm.lib_cairo, cairo_move_to, "cairo_move_to");
	LSYM(g_lxm.lib_cairo, cairo_rectangle, "cairo_rectangle");
	LSYM(g_lxm.lib_cairo, cairo_fill, "cairo_fill");
	LSYM(g_lxm.lib_cairo, cairo_set_font_options, "cairo_set_font_options");
	LSYM(g_lxm.lib_cairo, cairo_font_options_create, "cairo_font_options_create");
	LSYM(g_lxm.lib_cairo, cairo_font_options_set_antialias, "cairo_font_options_set_antialias");
	LSYM(g_lxm.lib_cairo, cairo_font_options_set_hint_style, "cairo_font_options_set_hint_style");
	LSYM(g_lxm.lib_cairo, cairo_font_options_set_hint_metrics, "cairo_font_options_set_hint_metrics");
	LSYM(g_lxm.lib_cairo, cairo_font_options_destroy, "cairo_font_options_destroy");

	LSYM(g_lxm.lib_gobject, g_object_unref, "g_object_unref");
	LSYM(g_lxm.lib_glib, g_error_free, "g_error_free");
	LSYM(g_lxm.lib_glib, g_free, "g_free");

	LSYM(g_lxm.lib_pixbuf, gdk_pixbuf_get_file_info, "gdk_pixbuf_get_file_info");
	LSYM(g_lxm.lib_pixbuf, gdk_pixbuf_new_from_file, "gdk_pixbuf_new_from_file");
	LSYM(g_lxm.lib_pixbuf, gdk_pixbuf_new_from_file_at_scale, "gdk_pixbuf_new_from_file_at_scale");
	LSYM(g_lxm.lib_pixbuf, gdk_pixbuf_apply_embedded_orientation, "gdk_pixbuf_apply_embedded_orientation");
	LSYM(g_lxm.lib_pixbuf, gdk_pixbuf_get_width, "gdk_pixbuf_get_width");
	LSYM(g_lxm.lib_pixbuf, gdk_pixbuf_get_height, "gdk_pixbuf_get_height");
	LSYM(g_lxm.lib_pixbuf, gdk_pixbuf_get_rowstride, "gdk_pixbuf_get_rowstride");
	LSYM(g_lxm.lib_pixbuf, gdk_pixbuf_get_n_channels, "gdk_pixbuf_get_n_channels");
	LSYM(g_lxm.lib_pixbuf, gdk_pixbuf_get_has_alpha, "gdk_pixbuf_get_has_alpha");
	LSYM(g_lxm.lib_pixbuf, gdk_pixbuf_get_pixels, "gdk_pixbuf_get_pixels");
#undef LSYM

	if (g_lxm.pango_cairo_font_map_new && g_lxm.pango_font_map_create_context &&
	    g_lxm.pango_layout_new && g_lxm.pango_cairo_create_layout &&
	    g_lxm.pango_cairo_show_layout && g_lxm.pango_font_description_new &&
	    g_lxm.pango_font_description_set_family &&
	    g_lxm.pango_font_description_set_absolute_size &&
	    g_lxm.pango_font_description_set_weight &&
	    g_lxm.pango_font_description_set_style &&
	    g_lxm.pango_font_description_free &&
	    g_lxm.pango_layout_set_font_description &&
	    g_lxm.pango_layout_set_text && g_lxm.pango_layout_get_extents &&
	    g_lxm.cairo_image_surface_create && g_lxm.cairo_image_surface_get_data &&
	    g_lxm.cairo_image_surface_get_stride && g_lxm.cairo_surface_flush &&
	    g_lxm.cairo_surface_destroy && g_lxm.cairo_create && g_lxm.cairo_destroy &&
	    g_lxm.cairo_set_source_rgba && g_lxm.cairo_move_to &&
	    g_lxm.cairo_rectangle && g_lxm.cairo_fill && g_lxm.g_object_unref) {
		g_lxm.measure_fontmap = g_lxm.pango_cairo_font_map_new();
		if (g_lxm.measure_fontmap)
			g_lxm.measure_ctx = g_lxm.pango_font_map_create_context(g_lxm.measure_fontmap);
		if (g_lxm.measure_ctx) {
			if (g_lxm.pango_cairo_context_set_resolution)
				g_lxm.pango_cairo_context_set_resolution(g_lxm.measure_ctx, 96.0);
			if (g_lxm.pango_context_set_round_glyph_positions)
				g_lxm.pango_context_set_round_glyph_positions(g_lxm.measure_ctx, 0);
			if (g_lxm.cairo_font_options_create) {
				g_lxm.font_opts = g_lxm.cairo_font_options_create();
				if (g_lxm.font_opts) {
					if (g_lxm.cairo_font_options_set_antialias)
						g_lxm.cairo_font_options_set_antialias(
							g_lxm.font_opts, LX_CAIRO_ANTIALIAS_GRAY);
					if (g_lxm.cairo_font_options_set_hint_style)
						g_lxm.cairo_font_options_set_hint_style(
							g_lxm.font_opts, LX_CAIRO_HINT_STYLE_SLIGHT);
					if (g_lxm.cairo_font_options_set_hint_metrics)
						g_lxm.cairo_font_options_set_hint_metrics(
							g_lxm.font_opts, LX_CAIRO_HINT_METRICS_OFF);
					if (g_lxm.pango_cairo_context_set_font_options)
						g_lxm.pango_cairo_context_set_font_options(
							g_lxm.measure_ctx, g_lxm.font_opts);
				}
			}
			if (g_lxm.pango_font_map_list_families
			    && g_lxm.pango_font_family_get_name
			    && g_lxm.g_free) {
				void **fams = NULL;
				int nfams = 0;
				g_lxm.pango_font_map_list_families(g_lxm.measure_fontmap, &fams, &nfams);
				if (fams && nfams > 0) {
					g_lxm.family_names = calloc((size_t) nfams, sizeof(char *));
					if (g_lxm.family_names) {
						int kept = 0;
						for (int i = 0; i < nfams; i++) {
							const char *nm = fams[i]
								? g_lxm.pango_font_family_get_name(fams[i]) : NULL;
							if (nm && nm[0]) {
								char *dup = strdup(nm);
								if (dup)
									g_lxm.family_names[kept++] = dup;
							}
						}
						g_lxm.family_count = kept;
					}
				}
				if (fams)
					g_lxm.g_free(fams);
			}
			g_lxm.has_text = true;
		}
	}

	g_lxm.has_pixbuf = (g_lxm.gdk_pixbuf_new_from_file &&
	                    g_lxm.gdk_pixbuf_get_width &&
	                    g_lxm.gdk_pixbuf_get_height &&
	                    g_lxm.gdk_pixbuf_get_rowstride &&
	                    g_lxm.gdk_pixbuf_get_n_channels &&
	                    g_lxm.gdk_pixbuf_get_pixels &&
	                    g_lxm.g_object_unref);

	g_lxm.has_cairo_png = (g_lxm.cairo_image_surface_create_from_png &&
	                       g_lxm.cairo_surface_status &&
	                       g_lxm.cairo_image_surface_get_width &&
	                       g_lxm.cairo_image_surface_get_height &&
	                       g_lxm.cairo_image_surface_get_stride &&
	                       g_lxm.cairo_image_surface_get_data &&
	                       g_lxm.cairo_surface_destroy);
}

static bool
lx_family_is_emoji (const char *name)
{
	if (!name || !name[0])
		return false;
	for (const char *p = name; *p; p++) {
		if ((p[0] == 'e' || p[0] == 'E')
		    && (p[1] == 'm' || p[1] == 'M')
		    && (p[2] == 'o' || p[2] == 'O')
		    && (p[3] == 'j' || p[3] == 'J')
		    && (p[4] == 'i' || p[4] == 'I'))
			return true;
	}
	return false;
}

static bool
lx_utf8_wants_emoji (const char *utf8)
{
	if (!utf8)
		return false;
	const unsigned char *p = (const unsigned char *) utf8;
	while (*p) {
		uint32_t cp = 0;
		if (*p < 0x80u) {
			cp = *p++;
		} else if ((*p & 0xE0u) == 0xC0u && p[1]) {
			cp = ((uint32_t) (p[0] & 0x1Fu) << 6) | (uint32_t) (p[1] & 0x3Fu);
			p += 2;
		} else if ((*p & 0xF0u) == 0xE0u && p[1] && p[2]) {
			cp = ((uint32_t) (p[0] & 0x0Fu) << 12)
			   | ((uint32_t) (p[1] & 0x3Fu) << 6)
			   | (uint32_t) (p[2] & 0x3Fu);
			p += 3;
		} else if ((*p & 0xF8u) == 0xF0u && p[1] && p[2] && p[3]) {
			cp = ((uint32_t) (p[0] & 0x07u) << 18)
			   | ((uint32_t) (p[1] & 0x3Fu) << 12)
			   | ((uint32_t) (p[2] & 0x3Fu) << 6)
			   | (uint32_t) (p[3] & 0x3Fu);
			p += 4;
		} else {
			p++;
			continue;
		}
		if (cp >= 0x1F000u || cp == 0xFE0Fu || cp == 0x20E3u || cp == 0x200Du)
			return true;
	}
	return false;
}

static bool
lx_family_installed (const char *name)
{
	if (!name || !name[0])
		return false;
	if (egfx_font_is_mono_alias(name)
	    || egfx_font_is_serif_alias(name)
	    || egfx_font_is_sans_alias(name)) {
		/* Treat explicit Apple UI font names as uninstalled when probing real
		   stack candidates so explicit Linux/cross-platform families win first. */
		if (strcmp(name, "-apple-system") == 0
		    || strcmp(name, "BlinkMacSystemFont") == 0
		    || strcmp(name, "SF Pro") == 0
		    || strcmp(name, "SF Pro Text") == 0
		    || strcmp(name, "SF Pro Display") == 0)
			return false;
		return true;
	}
	if (!g_lxm.family_names || g_lxm.family_count <= 0)
		return true;
	for (int i = 0; i < g_lxm.family_count; i++) {
		if (strcasecmp(g_lxm.family_names[i], name) == 0)
			return true;
	}
	return false;
}

static uint32_t
lx_decode_utf8 (const unsigned char *s, size_t len, size_t i, size_t *out_next)
{
	unsigned char c = s[i];
	if (c < 0x80u) {
		*out_next = i + 1u;
		return (uint32_t) c;
	}
	if ((c & 0xE0u) == 0xC0u && (i + 1u) < len) {
		*out_next = i + 2u;
		return ((uint32_t) (c & 0x1Fu) << 6) | (uint32_t) (s[i + 1u] & 0x3Fu);
	}
	if ((c & 0xF0u) == 0xE0u && (i + 2u) < len) {
		*out_next = i + 3u;
		return ((uint32_t) (c & 0x0Fu) << 12)
		     | ((uint32_t) (s[i + 1u] & 0x3Fu) << 6)
		     | (uint32_t) (s[i + 2u] & 0x3Fu);
	}
	if ((c & 0xF8u) == 0xF0u && (i + 3u) < len) {
		*out_next = i + 4u;
		return ((uint32_t) (c & 0x07u) << 18)
		     | ((uint32_t) (s[i + 1u] & 0x3Fu) << 12)
		     | ((uint32_t) (s[i + 2u] & 0x3Fu) << 6)
		     | (uint32_t) (s[i + 3u] & 0x3Fu);
	}
	*out_next = i + 1u;
	return 0u;
}

static void *
lx_make_font_desc (const char *family, float size_px, uint32_t flags,
                   bool allow_emoji, float *out_primary_scale,
                   float *out_cjk_scale, bool *out_want_tabular)
{
	float sz = size_px > 4.0f ? size_px : 4.0f;
	egfx_font_entry_t stack[EGFX_FONT_STACK_MAX];
	int nstack = egfx_font_stack_parse(family, stack, EGFX_FONT_STACK_MAX);
	float primary_scale = 1.0f;
	int primary_idx = -1;
	bool want_tabular = false;

	for (int i = 0; i < nstack; i++) {
		if (egfx_font_is_tabular_alias(stack[i].name))
			want_tabular = true;
		if (primary_idx < 0 && lx_family_installed(stack[i].name)) {
			primary_scale = stack[i].scale;
			primary_idx = i;
		}
	}
	float cjk_scale = primary_scale;
	for (int i = (primary_idx >= 0 ? primary_idx + 1 : 0); i < nstack; i++) {
		if (fabsf(stack[i].scale - 1.0f) > 0.005f && lx_family_installed(stack[i].name)) {
			cjk_scale = stack[i].scale;
			break;
		}
	}
	if (out_primary_scale) *out_primary_scale = primary_scale;
	if (out_cjk_scale) *out_cjk_scale = cjk_scale;
	if (out_want_tabular) *out_want_tabular = want_tabular;

	/* Pango 1.50+ runs Unicode Emoji itemization before font matching: if an
	   explicit color-emoji family (e.g. "Noto Color Emoji") appears in the
	   PangoFontDescription family list, ASCII '#', '*', and '0'-'9' (which
	   carry Emoji=Yes as keycap bases) get hijacked into the color-emoji font.
	   Omit explicit emoji families for non-emoji text; fontconfig still
	   resolves real emoji presentation sequences automatically. */
	char fam_buf[512];
	fam_buf[0] = '\0';
	size_t used = 0;
	for (int i = 0; i < nstack; i++) {
		const char *mapped = stack[i].name;
		if (!allow_emoji && lx_family_is_emoji(mapped))
			continue;
		if (strcmp(mapped, "-apple-system") == 0
		    || strcmp(mapped, "BlinkMacSystemFont") == 0
		    || strcmp(mapped, "SF Pro") == 0
		    || strcmp(mapped, "SF Pro Text") == 0
		    || strcmp(mapped, "SF Pro Display") == 0) {
			if ((i + 1) < nstack)
				continue;
			mapped = "sans-serif";
		} else if (egfx_font_is_mono_alias(mapped))
			mapped = "monospace";
		else if (egfx_font_is_serif_alias(mapped))
			mapped = "serif";
		else if (egfx_font_is_sans_alias(mapped))
			mapped = "sans-serif";
		size_t mlen = strlen(mapped);
		if (used + mlen + 3 >= sizeof(fam_buf))
			break;
		if (used > 0) {
			fam_buf[used++] = ',';
			fam_buf[used++] = ' ';
		}
		memcpy(fam_buf + used, mapped, mlen);
		used += mlen;
		fam_buf[used] = '\0';
	}
	if (!fam_buf[0]) {
		for (int i = 0; i < nstack; i++) {
			const char *mapped = stack[i].name;
			size_t mlen = strlen(mapped);
			if (used + mlen + 3 >= sizeof(fam_buf))
				break;
			if (used > 0) {
				fam_buf[used++] = ',';
				fam_buf[used++] = ' ';
			}
			memcpy(fam_buf + used, mapped, mlen);
			used += mlen;
			fam_buf[used] = '\0';
		}
	}
	if (!fam_buf[0])
		strcpy(fam_buf, "sans-serif");

	void *desc = g_lxm.pango_font_description_new();
	if (!desc)
		return NULL;
	g_lxm.pango_font_description_set_family(desc, fam_buf);
	g_lxm.pango_font_description_set_absolute_size(
		desc, (double) (sz * primary_scale) * (double) LX_PANGO_SCALE);
	int weight = LX_PANGO_WEIGHT_NORMAL;
	if (flags & EGFX_TEXT_BOLD)
		weight = LX_PANGO_WEIGHT_BOLD;
	else if (flags & EGFX_TEXT_SEMIBOLD)
		weight = LX_PANGO_WEIGHT_SEMIBOLD;
	g_lxm.pango_font_description_set_weight(desc, weight);
	g_lxm.pango_font_description_set_style(
		desc, (flags & EGFX_TEXT_ITALIC) ? LX_PANGO_STYLE_ITALIC : LX_PANGO_STYLE_NORMAL);
	return desc;
}

static void
lx_apply_layout_attrs (void *layout, const char *utf8, float size_px,
                       float primary_scale, float cjk_scale, bool want_tabular)
{
	if (!layout || !utf8 || !utf8[0]
	    || !g_lxm.pango_layout_set_attributes
	    || !g_lxm.pango_attr_list_new
	    || !g_lxm.pango_attr_list_insert
	    || !g_lxm.pango_attr_list_unref)
		return;
	bool need_cjk = (g_lxm.pango_attr_size_new_absolute != NULL)
		&& (fabsf(cjk_scale - primary_scale) > 0.01f);
	bool need_tnum = want_tabular && (g_lxm.pango_attr_font_features_new != NULL);
	if (!need_cjk && !need_tnum)
		return;

	size_t len = strlen(utf8);
	void *alist = NULL;
	if (need_tnum) {
		alist = g_lxm.pango_attr_list_new();
		if (alist) {
			lx_pango_attr_t *fa = g_lxm.pango_attr_font_features_new("tnum=1");
			if (fa) {
				fa->start_index = 0u;
				fa->end_index = (unsigned int) len;
				g_lxm.pango_attr_list_insert(alist, fa);
			}
		}
	}
	if (need_cjk) {
		const unsigned char *u = (const unsigned char *) utf8;
		float sz = size_px > 4.0f ? size_px : 4.0f;
		int abs_sz = (int) llround((double) (sz * cjk_scale) * (double) LX_PANGO_SCALE);
		size_t i = 0;
		while (i < len) {
			size_t next = i + 1u;
			uint32_t cp = lx_decode_utf8(u, len, i, &next);
			if (egfx_codepoint_is_cjk(cp)) {
				size_t start = i;
				i = next;
				while (i < len) {
					size_t n2 = i + 1u;
					uint32_t cp2 = lx_decode_utf8(u, len, i, &n2);
					if (!egfx_codepoint_is_cjk(cp2))
						break;
					i = n2;
				}
				if (!alist)
					alist = g_lxm.pango_attr_list_new();
				if (alist) {
					lx_pango_attr_t *sa = g_lxm.pango_attr_size_new_absolute(abs_sz);
					if (sa) {
						sa->start_index = (unsigned int) start;
						sa->end_index = (unsigned int) i;
						g_lxm.pango_attr_list_insert(alist, sa);
					}
				}
			} else {
				i = next;
			}
		}
	}
	if (alist) {
		g_lxm.pango_layout_set_attributes(layout, alist);
		g_lxm.pango_attr_list_unref(alist);
	}
}

bool
egfx_text_font_available (const char *family)
{
	if (!family || !family[0])
		return false;
	pthread_once(&g_lx_init_once, lx_media_init_once);
	if (!g_lxm.has_text)
		return false;
	return lx_family_installed(family);
}

bool
egfx_text_measure (const char *utf8, float size_px, const char *family,
                   uint32_t flags, float *out_w, float *out_h,
                   float *out_ascent, float *out_descent)
{
	if (!utf8 || !utf8[0]) {
		if (out_w) *out_w = 0.0f;
		if (out_h) *out_h = size_px > 4.0f ? size_px * 1.25f : 5.0f;
		if (out_ascent) *out_ascent = size_px * 0.95f;
		if (out_descent) *out_descent = size_px * 0.30f;
		return true;
	}

	pthread_once(&g_lx_init_once, lx_media_init_once);
	if (!g_lxm.has_text)
		return false;

	pthread_mutex_lock(&g_lx_text_mu);

	void *layout = g_lxm.pango_layout_new(g_lxm.measure_ctx);
	float p_sc = 1.0f, cjk_sc = 1.0f;
	bool want_tnum = false;
	void *desc = lx_make_font_desc(family, size_px, flags, lx_utf8_wants_emoji(utf8),
	                               &p_sc, &cjk_sc, &want_tnum);
	if (!layout || !desc) {
		if (desc) g_lxm.pango_font_description_free(desc);
		if (layout) g_lxm.g_object_unref(layout);
		pthread_mutex_unlock(&g_lx_text_mu);
		return false;
	}

	g_lxm.pango_layout_set_font_description(layout, desc);
	g_lxm.pango_layout_set_text(layout, utf8, -1);
	lx_apply_layout_attrs(layout, utf8, size_px, p_sc, cjk_sc, want_tnum);

	lx_pango_rect_t ink = { 0, 0, 0, 0 };
	lx_pango_rect_t log = { 0, 0, 0, 0 };
	g_lxm.pango_layout_get_extents(layout, &ink, &log);
	double w = (double) log.width / (double) LX_PANGO_SCALE;
	double h = (double) log.height / (double) LX_PANGO_SCALE;
	double asc = g_lxm.pango_layout_get_baseline
		? ((double) g_lxm.pango_layout_get_baseline(layout) / (double) LX_PANGO_SCALE)
		: (h * 0.80);
	double dsc = h > asc ? (h - asc) : 0.0;

	g_lxm.pango_font_description_free(desc);
	g_lxm.g_object_unref(layout);
	pthread_mutex_unlock(&g_lx_text_mu);

	if (out_w) *out_w = (float) (w > 0.0 ? w : 0.0);
	if (out_h) *out_h = (float) (h > 0.0 ? h : size_px);
	if (out_ascent) *out_ascent = (float) asc;
	if (out_descent) *out_descent = (float) dsc;
	return true;
}

bool
egfx_text_rasterize_glyph (const char *utf8, float size_px, float scale,
                           const char *family, uint32_t flags, const float *fg_rgb,
                           uint8_t **out_rgba, int *out_w, int *out_h,
                           bool *out_is_color,
                           egfx_text_glyph_metrics_t *out_metrics)
{
	if (!utf8 || !utf8[0] || !out_rgba || !out_w || !out_h)
		return false;
	if (out_is_color) *out_is_color = false;
	if (out_metrics) memset(out_metrics, 0, sizeof *out_metrics);
	double sc = (scale > 0.25f) ? (double) scale : 1.0;
	float log_sz = size_px > 4.0f ? size_px : 4.0f;
	float phys_sz = (float) ((double) log_sz * sc);

	pthread_once(&g_lx_init_once, lx_media_init_once);
	if (!g_lxm.has_text)
		return false;

	pthread_mutex_lock(&g_lx_text_mu);

	float p_sc = 1.0f, cjk_sc = 1.0f;
	bool want_tnum = false;
	bool want_emoji = lx_utf8_wants_emoji(utf8);
	/* Shape at logical `log_sz' so Pango advances match `egfx_text_measure' 1:1
	   at every HiDPI scale factor, then rasterize at physical DPI via cairo_scale. */
	void *desc = lx_make_font_desc(family, log_sz, flags, want_emoji,
	                               &p_sc, &cjk_sc, &want_tnum);
	void *layout = desc ? g_lxm.pango_layout_new(g_lxm.measure_ctx) : NULL;
	if (!desc || !layout) {
		if (desc) g_lxm.pango_font_description_free(desc);
		if (layout) g_lxm.g_object_unref(layout);
		pthread_mutex_unlock(&g_lx_text_mu);
		return false;
	}

	g_lxm.pango_layout_set_font_description(layout, desc);
	g_lxm.pango_layout_set_text(layout, utf8, -1);
	lx_apply_layout_attrs(layout, utf8, log_sz, p_sc, cjk_sc, want_tnum);

	lx_pango_rect_t ink = { 0, 0, 0, 0 };
	lx_pango_rect_t log = { 0, 0, 0, 0 };
	g_lxm.pango_layout_get_extents(layout, &ink, &log);
	double log_typo_w = (double) log.width / (double) LX_PANGO_SCALE;
	double log_typo_h = (double) log.height / (double) LX_PANGO_SCALE;
	double log_ink_left = (double) ink.x / (double) LX_PANGO_SCALE;
	double log_ink_right = (double) (ink.x + ink.width) / (double) LX_PANGO_SCALE;
	double log_left_extra = log_ink_left < 0.0 ? -log_ink_left : 0.0;
	double log_asc = g_lxm.pango_layout_get_baseline
		? ((double) g_lxm.pango_layout_get_baseline(layout) / (double) LX_PANGO_SCALE)
		: (log_typo_h * 0.80);
	double log_dsc = log_typo_h > log_asc ? (log_typo_h - log_asc) : 0.0;

	const double pad = 2.0;
	double ox = floor(pad + log_left_extra * sc + 0.5);
	double oy = pad;
	double max_log_w = log_typo_w > log_ink_right ? log_typo_w : log_ink_right;
	int w = (int) ceil(ox + max_log_w * sc + pad);
	int h = (int) ceil(oy + log_typo_h * sc + pad);
	if (w < 1) w = 1;
	if (h < 1) h = 1;
	if (w > 2044) w = 2044;
	if (h > 512) h = 512;

	void *surf = g_lxm.cairo_image_surface_create(LX_CAIRO_FORMAT_ARGB32, w, h);
	void *cr = surf ? g_lxm.cairo_create(surf) : NULL;
	if (!surf || !cr) {
		if (cr) g_lxm.cairo_destroy(cr);
		if (surf) g_lxm.cairo_surface_destroy(surf);
		g_lxm.g_object_unref(layout);
		g_lxm.pango_font_description_free(desc);
		pthread_mutex_unlock(&g_lx_text_mu);
		return false;
	}
	if (g_lxm.font_opts && g_lxm.cairo_set_font_options)
		g_lxm.cairo_set_font_options(cr, g_lxm.font_opts);

	double cr_r = fg_rgb ? (double) fg_rgb[0] : 1.0;
	double cr_g = fg_rgb ? (double) fg_rgb[1] : 1.0;
	double cr_b = fg_rgb ? (double) fg_rgb[2] : 1.0;
	g_lxm.cairo_set_source_rgba(cr, cr_r, cr_g, cr_b, 1.0);
	if (g_lxm.cairo_scale && fabs(sc - 1.0) > 1e-4) {
		g_lxm.cairo_scale(cr, sc, sc);
		g_lxm.cairo_move_to(cr, ox / sc, oy / sc);
	} else {
		g_lxm.cairo_move_to(cr, ox, oy);
	}
	g_lxm.pango_cairo_show_layout(cr, layout);

	double asc = log_asc * sc;
	double dsc = log_dsc * sc;
	double typo_w = log_typo_w * sc;
	double log_thick = phys_sz >= 24.0f ? (2.0 / sc) : (1.0 / sc);
	if (flags & EGFX_TEXT_UNDERLINE) {
		double uy = (oy + asc + fmax(1.5, dsc * 0.45)) / (g_lxm.cairo_scale ? sc : 1.0);
		double ux = ox / (g_lxm.cairo_scale ? sc : 1.0);
		double uw = g_lxm.cairo_scale ? log_typo_w : typo_w;
		g_lxm.cairo_rectangle(cr, ux, uy, uw, g_lxm.cairo_scale ? log_thick : (log_thick * sc));
		g_lxm.cairo_fill(cr);
	}
	if (flags & EGFX_TEXT_STRIKE) {
		double sy = (oy + asc - asc * 0.34) / (g_lxm.cairo_scale ? sc : 1.0);
		double sx = ox / (g_lxm.cairo_scale ? sc : 1.0);
		double sw = g_lxm.cairo_scale ? log_typo_w : typo_w;
		g_lxm.cairo_rectangle(cr, sx, sy, sw, g_lxm.cairo_scale ? log_thick : (log_thick * sc));
		g_lxm.cairo_fill(cr);
	}

	g_lxm.cairo_surface_flush(surf);
	unsigned char *src = g_lxm.cairo_image_surface_get_data(surf);
	int stride = g_lxm.cairo_image_surface_get_stride(surf);
	uint8_t *buf = src ? malloc((size_t) w * (size_t) h * 4u) : NULL;
	if (buf) {
		for (int row = 0; row < h; row++)
			memcpy(buf + (size_t) row * (size_t) w * 4u,
			       src + (size_t) row * (size_t) stride,
			       (size_t) w * 4u);
	}

	g_lxm.g_object_unref(layout);
	g_lxm.cairo_destroy(cr);
	g_lxm.cairo_surface_destroy(surf);
	g_lxm.pango_font_description_free(desc);
	pthread_mutex_unlock(&g_lx_text_mu);

	if (!buf)
		return false;

	egfx_text_finalize_pixels(buf, w, h, lx_is_little_endian(), true,
	                          fg_rgb, out_is_color);
	*out_rgba = buf;
	*out_w = w;
	*out_h = h;
	if (out_metrics) {
		out_metrics->baseline_from_top_px = (float) (oy + asc);
		out_metrics->left_origin_px = (float) ox;
		out_metrics->advance_px = (float) typo_w;
		out_metrics->top_origin_px = (float) oy;
		out_metrics->em_height_px = (float) (log_typo_h * sc);
	}
	return true;
}

bool
egfx_text_rasterize_ex (const char *utf8, float size_px, float scale,
                        const char *family, uint32_t flags, const float *fg_rgb,
                        uint8_t **out_rgba, int *out_w, int *out_h,
                        bool *out_is_color)
{
	return egfx_text_rasterize_glyph(utf8, size_px, scale, family, flags, fg_rgb,
	                                 out_rgba, out_w, out_h, out_is_color, NULL);
}

static bool
lx_decode_pixbuf_locked (const char *path, uint8_t **out_rgba, int *out_w, int *out_h)
{
	if (!g_lxm.has_pixbuf)
		return false;

	int src_w = 0, src_h = 0;
	void *pb = NULL;
	void *err = NULL;
	if (g_lxm.gdk_pixbuf_get_file_info &&
	    g_lxm.gdk_pixbuf_new_from_file_at_scale &&
	    g_lxm.gdk_pixbuf_get_file_info(path, &src_w, &src_h) != NULL &&
	    (src_w > EGFX_IMAGE_MAX_DIM || src_h > EGFX_IMAGE_MAX_DIM)) {
		int fit_w = 0, fit_h = 0;
		egfx_image_fit_bounds(src_w, src_h, EGFX_IMAGE_MAX_DIM, &fit_w, &fit_h);
		pb = g_lxm.gdk_pixbuf_new_from_file_at_scale(path, fit_w, fit_h, 1, &err);
	} else {
		pb = g_lxm.gdk_pixbuf_new_from_file(path, &err);
	}
	if (err && g_lxm.g_error_free)
		g_lxm.g_error_free(err);
	if (!pb)
		return false;

	if (g_lxm.gdk_pixbuf_apply_embedded_orientation) {
		void *oriented = g_lxm.gdk_pixbuf_apply_embedded_orientation(pb);
		if (oriented) {
			g_lxm.g_object_unref(pb);
			pb = oriented;
		}
	}

	int w = g_lxm.gdk_pixbuf_get_width(pb);
	int h = g_lxm.gdk_pixbuf_get_height(pb);
	int stride = g_lxm.gdk_pixbuf_get_rowstride(pb);
	int nch = g_lxm.gdk_pixbuf_get_n_channels(pb);
	unsigned char *pixels = g_lxm.gdk_pixbuf_get_pixels(pb);

	if (w <= 0 || h <= 0 || w > EGFX_IMAGE_HARD_LIMIT || h > EGFX_IMAGE_HARD_LIMIT ||
	    !pixels || (nch != 3 && nch != 4)) {
		g_lxm.g_object_unref(pb);
		return false;
	}

	uint8_t *buf = malloc((size_t) w * (size_t) h * 4u);
	if (!buf) {
		g_lxm.g_object_unref(pb);
		return false;
	}
	for (int y = 0; y < h; y++) {
		const uint8_t *row = pixels + (size_t) y * (size_t) stride;
		uint8_t *dst = buf + (size_t) y * (size_t) w * 4u;
		if (nch == 4) {
			memcpy(dst, row, (size_t) w * 4u);
		} else {
			for (int x = 0; x < w; x++) {
				dst[x * 4 + 0] = row[x * 3 + 0];
				dst[x * 4 + 1] = row[x * 3 + 1];
				dst[x * 4 + 2] = row[x * 3 + 2];
				dst[x * 4 + 3] = 255u;
			}
		}
	}
	g_lxm.g_object_unref(pb);
	if (nch == 4)
		egfx_rgba_premultiply(buf, (size_t) w * (size_t) h, false, false);

	*out_rgba = buf;
	*out_w = w;
	*out_h = h;
	return true;
}

static bool
lx_decode_cairo_png_locked (const char *path, uint8_t **out_rgba, int *out_w, int *out_h)
{
	if (!g_lxm.has_cairo_png)
		return false;
	void *surf = g_lxm.cairo_image_surface_create_from_png(path);
	if (!surf)
		return false;
	if (g_lxm.cairo_surface_status(surf) != LX_CAIRO_STATUS_SUCCESS) {
		g_lxm.cairo_surface_destroy(surf);
		return false;
	}
	int src_w = g_lxm.cairo_image_surface_get_width(surf);
	int src_h = g_lxm.cairo_image_surface_get_height(surf);
	if (src_w <= 0 || src_h <= 0) {
		g_lxm.cairo_surface_destroy(surf);
		return false;
	}

	int w = src_w, h = src_h;
	void *target = surf;
	if ((src_w > EGFX_IMAGE_MAX_DIM || src_h > EGFX_IMAGE_MAX_DIM) &&
	    g_lxm.cairo_image_surface_create && g_lxm.cairo_create &&
	    g_lxm.cairo_scale && g_lxm.cairo_set_source_surface && g_lxm.cairo_paint) {
		egfx_image_fit_bounds(src_w, src_h, EGFX_IMAGE_MAX_DIM, &w, &h);
		void *scaled = g_lxm.cairo_image_surface_create(LX_CAIRO_FORMAT_ARGB32, w, h);
		void *cr = scaled ? g_lxm.cairo_create(scaled) : NULL;
		if (scaled && cr) {
			g_lxm.cairo_scale(cr, (double) w / (double) src_w, (double) h / (double) src_h);
			g_lxm.cairo_set_source_surface(cr, surf, 0.0, 0.0);
			g_lxm.cairo_paint(cr);
			g_lxm.cairo_destroy(cr);
			if (g_lxm.cairo_surface_flush)
				g_lxm.cairo_surface_flush(scaled);
			g_lxm.cairo_surface_destroy(surf);
			target = scaled;
		} else {
			if (cr) g_lxm.cairo_destroy(cr);
			if (scaled) g_lxm.cairo_surface_destroy(scaled);
		}
	}

	if (w > EGFX_IMAGE_HARD_LIMIT || h > EGFX_IMAGE_HARD_LIMIT) {
		g_lxm.cairo_surface_destroy(target);
		return false;
	}

	unsigned char *src = g_lxm.cairo_image_surface_get_data(target);
	int stride = g_lxm.cairo_image_surface_get_stride(target);
	uint8_t *buf = src ? malloc((size_t) w * (size_t) h * 4u) : NULL;
	if (buf) {
		for (int y = 0; y < h; y++)
			memcpy(buf + (size_t) y * (size_t) w * 4u,
			       src + (size_t) y * (size_t) stride,
			       (size_t) w * 4u);
	}
	g_lxm.cairo_surface_destroy(target);
	if (!buf)
		return false;

	egfx_rgba_premultiply(buf, (size_t) w * (size_t) h, lx_is_little_endian(), true);
	*out_rgba = buf;
	*out_w = w;
	*out_h = h;
	return true;
}

bool
egfx_image_load_file (const char *path,
                      uint8_t **out_rgba, int *out_w, int *out_h)
{
	if (!path || !path[0] || !out_rgba || !out_w || !out_h)
		return false;

	pthread_once(&g_lx_init_once, lx_media_init_once);
	pthread_mutex_lock(&g_lx_img_mu);
	bool ok = lx_decode_pixbuf_locked(path, out_rgba, out_w, out_h);
	if (!ok)
		ok = lx_decode_cairo_png_locked(path, out_rgba, out_w, out_h);
	pthread_mutex_unlock(&g_lx_img_mu);
	return ok;
}
