/* egfx_providers_init.c --- Registers built-in L1 providers via public ABI v3.
   SPDX-License-Identifier: GPL-3.0-or-later */

#include "egfx_providers_internal.h"

static void *
blitter_create (const egfx_gpu_desc_t *gpu)
{
	return egfx_gpu_px_create(gpu);
}

static void
blitter_resize (void *b, int phys_w, int phys_h)
{
	egfx_gpu_px_resize((egfx_gpu_px_t *) b, phys_w, phys_h);
}

static void
blitter_upload (void *b, const uint8_t *rgba, int w, int h)
{
	egfx_gpu_px_upload((egfx_gpu_px_t *) b, rgba, w, h);
}

static void
blitter_set_present_mode (void *b, egfx_fit_mode_t fit, egfx_filter_mode_t filter)
{
	egfx_gpu_px_set_present_mode((egfx_gpu_px_t *) b, fit, filter);
}

static void
blitter_set_subviewport (void *b, int fb_w, int fb_h, int vp_x, int vp_y)
{
	egfx_gpu_px_set_subviewport((egfx_gpu_px_t *) b, fb_w, fb_h, vp_x, vp_y);
}

static bool
blitter_render (void *b, int phys_w, int phys_h, const float clear_rgba[4])
{
	return egfx_gpu_px_render((egfx_gpu_px_t *) b, phys_w, phys_h, clear_rgba);
}

static bool
blitter_grab (void *b, int w, int h, const float clear_rgba[4], uint8_t *dst_rgba)
{
	return egfx_gpu_px_grab((egfx_gpu_px_t *) b, w, h, clear_rgba, dst_rgba);
}

static void
blitter_destroy (void *b)
{
	egfx_gpu_px_destroy((egfx_gpu_px_t *) b);
}

void
egfx_register_builtin_providers (const egfx_host_api_t *host)
{
	static const egfx_prov_blitter_ops_t ops = {
		.create           = blitter_create,
		.resize           = blitter_resize,
		.upload           = blitter_upload,
		.set_present_mode = blitter_set_present_mode,
		.set_subviewport  = blitter_set_subviewport,
		.render           = blitter_render,
		.grab             = blitter_grab,
		.destroy          = blitter_destroy,
	};
	egfx_text_platform_init();
	egfx_core_set_thread_cleanup(egfx_text_thread_cleanup);
	egfx_core_set_text_measurer(egfx_text_measure);
	egfx_core_set_font_checker(egfx_text_font_available);
	egfx_core_set_pixel_blitter(&ops);
	egfx_core_set_d2_subviewport(&egfx_provider_2d_vtable, egfx_d2_set_subviewport);
	if (!host || !host->register_provider)
		return;
	host->register_provider(&egfx_provider_pixels_vtable);
	host->register_provider(&egfx_provider_2d_vtable);
	host->register_provider(&egfx_provider_term_vtable);
}
