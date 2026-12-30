/* egfx_providers_internal.h --- Private header shared ONLY inside native/providers/
   Strictly includes only `egfx_abi.h' (never `core/egfx_internal.h' or `emacs-module.h').
   SPDX-License-Identifier: GPL-3.0-or-later */

#ifndef EGFX_PROVIDERS_INTERNAL_H
#define EGFX_PROVIDERS_INTERNAL_H

#include "egfx_abi.h"

#ifdef _WIN32
#  ifndef WIN32_LEAN_AND_MEAN
#    define WIN32_LEAN_AND_MEAN
#  endif
#  include <windows.h>
typedef CRITICAL_SECTION egfx_pmutex_t;
static inline void egfx_pmutex_init (egfx_pmutex_t *m)    { InitializeCriticalSection(m); }
static inline void egfx_pmutex_destroy (egfx_pmutex_t *m) { DeleteCriticalSection(m); }
static inline void egfx_pmutex_lock (egfx_pmutex_t *m)    { EnterCriticalSection(m); }
static inline void egfx_pmutex_unlock (egfx_pmutex_t *m)  { LeaveCriticalSection(m); }
#else
#  include <pthread.h>
typedef pthread_mutex_t egfx_pmutex_t;
static inline void egfx_pmutex_init (egfx_pmutex_t *m)    { pthread_mutex_init(m, NULL); }
static inline void egfx_pmutex_destroy (egfx_pmutex_t *m) { pthread_mutex_destroy(m); }
static inline void egfx_pmutex_lock (egfx_pmutex_t *m)    { pthread_mutex_lock(m); }
static inline void egfx_pmutex_unlock (egfx_pmutex_t *m)  { pthread_mutex_unlock(m); }
#endif

#define EGFX_TEXT_BOLD      (1u << 0)
#define EGFX_TEXT_ITALIC    (1u << 1)
#define EGFX_TEXT_UNDERLINE (1u << 2)
#define EGFX_TEXT_STRIKE    (1u << 3)
#define EGFX_TEXT_SEMIBOLD  (1u << 4)

#define EGFX_FONT_STACK_MAX   8
#define EGFX_FONT_NAME_CAP    128
#define EGFX_FONT_SPEC_CAP    512
#define EGFX_IMAGE_MAX_DIM    2048
#define EGFX_IMAGE_HARD_LIMIT 4096

/* Parsed entry from a comma-separated font stack ("Primary, Fallback@1.1"). */
typedef struct {
	char name[EGFX_FONT_NAME_CAP];
	float scale;
} egfx_font_entry_t;

extern const egfx_provider_vtable_t egfx_provider_pixels_vtable;
extern const egfx_provider_vtable_t egfx_provider_2d_vtable;
extern const egfx_provider_vtable_t egfx_provider_term_vtable;

/* Bootstrap hooks exposed by L0 core (never includes core/egfx_internal.h). */
typedef bool (*egfx_text_measure_fn)(const char *utf8, float size_px,
                                     const char *family, uint32_t flags,
                                     float *out_w, float *out_h,
                                     float *out_ascent, float *out_descent);
typedef bool (*egfx_font_avail_fn)(const char *family);
typedef void (*egfx_thread_exit_fn)(void);
extern void egfx_core_set_text_measurer (egfx_text_measure_fn fn);
extern void egfx_core_set_font_checker (egfx_font_avail_fn fn);
extern void egfx_core_set_thread_cleanup (egfx_thread_exit_fn fn);

#ifdef _WIN32
void egfx_text_platform_init (void);
void egfx_text_thread_cleanup (void);
#else
static inline void egfx_text_platform_init (void) {}
static inline void egfx_text_thread_cleanup (void) {}
#endif

typedef struct {
	void *(*create)(const egfx_gpu_desc_t *gpu);
	void (*resize)(void *blitter, int phys_w, int phys_h);
	void (*upload)(void *blitter, const uint8_t *rgba, int w, int h);
	void (*set_present_mode)(void *blitter, egfx_fit_mode_t fit, egfx_filter_mode_t filter);
	void (*set_subviewport)(void *blitter, int fb_w, int fb_h, int vp_x, int vp_y);
	bool (*render)(void *blitter, int phys_w, int phys_h, const float clear_rgba[4]);
	bool (*grab)(void *blitter, int w, int h, const float clear_rgba[4], uint8_t *dst_rgba);
	void (*destroy)(void *blitter);
} egfx_prov_blitter_ops_t;
extern void egfx_core_set_pixel_blitter (const egfx_prov_blitter_ops_t *ops);
extern void egfx_core_set_d2_subviewport (const egfx_provider_vtable_t *vtable,
                                          void (*fn)(void *user, int fb_w, int fb_h,
                                                     int vp_x, int vp_y));
void egfx_d2_set_subviewport (void *user, int fb_w, int fb_h, int vp_x, int vp_y);

/* Shared platform-neutral helpers (egfx_platform_common.c). */
int egfx_font_stack_parse (const char *spec, egfx_font_entry_t *out, int cap);
bool egfx_font_is_mono_alias (const char *name);
bool egfx_font_is_sans_alias (const char *name);
bool egfx_font_is_serif_alias (const char *name);
bool egfx_font_is_tabular_alias (const char *name);
bool egfx_codepoint_is_cjk (uint32_t cp);
void egfx_text_finalize_pixels (uint8_t *buf, int w, int h,
                                bool is_bgra, bool premul,
                                const float *fg_rgb,
                                bool *out_is_color);
void egfx_rgba_premultiply (uint8_t *buf, size_t pixels,
                            bool is_bgra, bool already_premul);
void egfx_image_fit_bounds (int src_w, int src_h, int max_dim,
                            int *out_w, int *out_h);
void egfx_px_compute_viewport (egfx_fit_mode_t fit, int src_w, int src_h,
                               int dst_w, int dst_h,
                               int *out_x, int *out_y, int *out_w, int *out_h);

/* Platform native text measurer & font availability probe. */
bool egfx_text_measure (const char *utf8, float size_px, const char *family,
                        uint32_t flags, float *out_w, float *out_h,
                        float *out_ascent, float *out_descent);
bool egfx_text_font_available (const char *family);

/* Platform native text rasterizer (CoreText / Pango+Cairo / DirectWrite+D2D).
   `size_px' is the logical point/pixel size (so optical-size variable fonts
   like SF Pro select the Text master and match `egfx_text_measure'), and
   `scale' is the display backing scale (e.g. 2.0 on Retina).
   When `fg_rgb' is NULL, renders monochrome glyphs in white and auto-detects
   full-color glyphs (setting `*out_is_color = true' if present, else emitting
   premultiplied white coverage alpha for GPU tinting).  When `fg_rgb' is
   non-NULL, renders monochrome glyphs in `fg_rgb' alongside native color
   glyphs and emits premultiplied RGBA8 with `*out_is_color = true'.
   Caller frees `*out_rgba'. */
typedef struct {
	float baseline_from_top_px; /* physical px from bitmap top to text baseline */
	float left_origin_px;       /* physical px from bitmap left to pen origin x=0 */
	float advance_px;           /* physical px typographic advance width */
	float top_origin_px;        /* physical px from bitmap top to typographic ascent top */
	float em_height_px;         /* physical px typographic ascent + descent (no lineGap) */
} egfx_text_glyph_metrics_t;

bool egfx_text_rasterize_glyph (const char *utf8, float size_px, float scale,
                                const char *family, uint32_t flags,
                                const float *fg_rgb,
                                uint8_t **out_rgba, int *out_w, int *out_h,
                                bool *out_is_color,
                                egfx_text_glyph_metrics_t *out_metrics);

bool egfx_text_rasterize_ex (const char *utf8, float size_px, float scale,
                             const char *family, uint32_t flags,
                             const float *fg_rgb,
                             uint8_t **out_rgba, int *out_w, int *out_h,
                             bool *out_is_color);

/* Platform native image file decoder (ImageIO / GdkPixbuf / WIC).
   Decodes PNG/JPEG/GIF/WebP/TIFF into premultiplied top-down RGBA8 bytes,
   downsampling oversized images to at most EGFX_IMAGE_MAX_DIM per edge.
   Caller frees `*out_rgba'. */
bool egfx_image_load_file (const char *path,
                           uint8_t **out_rgba, int *out_w, int *out_h);

/* -------------------------------------------------------------------------
   Unified Modern GPU Backend Contract (Zero OpenGL)
   Implemented once per OS:
     - macOS:   egfx_metal_macos.m  (Metal / MSL)
     - Windows: egfx_d3d11_win32.c  (Direct3D 11 / HLSL)
     - Linux:   egfx_vulkan_linux.c (Vulkan 1.0+ / SPIR-V)
     - Other:   egfx_gpu_stub.c
   ------------------------------------------------------------------------- */

/* Shared image texture cache / GPU slot budget for egfx-2d and all backends. */
#define EGFX_2D_IMG_CACHE_CAP 256

typedef struct egfx_gpu_px egfx_gpu_px_t;
typedef struct egfx_gpu_2d egfx_gpu_2d_t;

egfx_gpu_px_t *egfx_gpu_px_create (const egfx_gpu_desc_t *gpu);
void egfx_gpu_px_resize (egfx_gpu_px_t *g, int phys_w, int phys_h);
void egfx_gpu_px_upload (egfx_gpu_px_t *g, const uint8_t *rgba, int w, int h);
void egfx_gpu_px_set_present_mode (egfx_gpu_px_t *g, egfx_fit_mode_t fit,
                                   egfx_filter_mode_t filter);
void egfx_gpu_px_set_subviewport (egfx_gpu_px_t *g, int fb_w, int fb_h,
                                  int vp_x, int vp_y);
bool egfx_gpu_px_render (egfx_gpu_px_t *g, int phys_w, int phys_h,
                         const float clear_rgba[4]);
bool egfx_gpu_px_grab (egfx_gpu_px_t *g, int w, int h,
                       const float clear_rgba[4], uint8_t *dst_rgba);
void egfx_gpu_px_destroy (egfx_gpu_px_t *g);

egfx_gpu_2d_t *egfx_gpu_2d_create (const egfx_gpu_desc_t *gpu);
void egfx_gpu_2d_resize (egfx_gpu_2d_t *g, int phys_w, int phys_h);
void egfx_gpu_2d_set_subviewport (egfx_gpu_2d_t *g, int fb_w, int fb_h,
                                  int vp_x, int vp_y);
void egfx_gpu_2d_upload_shapes (egfx_gpu_2d_t *g, const float *packed, int count);
void egfx_gpu_2d_patch_shape_row (egfx_gpu_2d_t *g, int idx, const float row36[36]);
void egfx_gpu_2d_upload_groups (egfx_gpu_2d_t *g, const float *buf8, int count);
void egfx_gpu_2d_atlas_reset (egfx_gpu_2d_t *g);
void egfx_gpu_2d_atlas_upload (egfx_gpu_2d_t *g, int x, int y, int w, int h,
                               const uint8_t *rgba);
uint32_t egfx_gpu_2d_img_create (egfx_gpu_2d_t *g, int w, int h, const uint8_t *rgba);
void egfx_gpu_2d_img_destroy (egfx_gpu_2d_t *g, uint32_t handle);
void egfx_gpu_2d_reserve_labels (egfx_gpu_2d_t *g, int count);
bool egfx_gpu_2d_begin_frame (egfx_gpu_2d_t *g, int phys_w, int phys_h,
                              const float clear_rgba[4], bool offscreen);
void egfx_gpu_2d_draw_shapes (egfx_gpu_2d_t *g, int phys_w, int phys_h,
                              float scale, int base_idx, int count);
void egfx_gpu_2d_draw_image (egfx_gpu_2d_t *g, uint32_t img_handle,
                             int phys_w, int phys_h, float scale,
                             const float rect[4], float radius,
                             float opacity, float angle, const float clip[4]);
void egfx_gpu_2d_draw_labels (egfx_gpu_2d_t *g, int phys_w, int phys_h,
                              float scale, const float *inst16, int count);
bool egfx_gpu_2d_end_frame (egfx_gpu_2d_t *g, uint8_t *grab_dst_rgba,
                            int grab_w, int grab_h);
void egfx_gpu_2d_destroy (egfx_gpu_2d_t *g);

#endif /* EGFX_PROVIDERS_INTERNAL_H */
