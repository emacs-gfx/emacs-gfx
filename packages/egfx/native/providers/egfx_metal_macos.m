/* egfx_metal_macos.m --- Native macOS Metal rendering backend for L1 providers  -*- objc -*-

   Implements Metal (MSL) pipelines for the built-in `pixels' and `egfx-2d'
   providers strictly inside native/providers/ (includes only egfx_abi.h and
   egfx_providers_internal.h; zero core/ or emacs-module.h dependencies):
   - Process-wide cached MTLLibrary & MTLRenderPipelineStates (BGRA8Unorm
     onscreen CAMetalLayer + RGBA8Unorm offscreen snapshot)
   - Triple-buffered shared MTLBuffer rings (shapes, groups, instanced labels)
     with O(1) patch replay and zero CPU/GPU race
   - 2048x2048 shelf-packed text atlas texture with safe reset replacement
   - Synchronous offscreen RGBA8 snapshot without vertical flip or glReadPixels

   Copyright (C) 2026  ETAF contributors
   SPDX-License-Identifier: GPL-3.0-or-later */

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>

#include "egfx_providers_internal.h"

#include <pthread.h>
#include <stdlib.h>
#include <string.h>

#define EGFX_MTL_INFLIGHT    3
#define EGFX_MTL_ATLAS_SIZE  2048
#define EGFX_MTL_IMG_SLOTS   (EGFX_2D_IMG_CACHE_CAP + 32)
#define EGFX_MTL_PATCH_RING  128

#include "egfx_shaders_msl.h"

/* -------------------------------------------------------------------------
   Shared per-device compiled pipeline & sampler cache
   ------------------------------------------------------------------------- */

typedef struct {
	id<MTLDevice> device;
	id<MTLCommandQueue> queue;
	id<MTLSamplerState> linear_samp;
	id<MTLSamplerState> nearest_samp;
	id<MTLRenderPipelineState> px_bgra;
	id<MTLRenderPipelineState> px_rgba;
	id<MTLRenderPipelineState> d2_bgra;
	id<MTLRenderPipelineState> d2_rgba;
	id<MTLRenderPipelineState> img_bgra;
	id<MTLRenderPipelineState> img_rgba;
	id<MTLRenderPipelineState> lbl_bgra;
	id<MTLRenderPipelineState> lbl_rgba;
	bool ready;
} egfx_mtl_shared_t;

static pthread_mutex_t g_mtl_mu = PTHREAD_MUTEX_INITIALIZER;
static egfx_mtl_shared_t g_mtl;

static id<MTLRenderPipelineState>
mtl_make_pipe (id<MTLDevice> dev, id<MTLLibrary> lib,
               NSString *vs_name, NSString *fs_name, MTLPixelFormat fmt)
{
	id<MTLFunction> vf = [lib newFunctionWithName:vs_name];
	id<MTLFunction> ff = [lib newFunctionWithName:fs_name];
	if (!vf || !ff)
		return nil;
	MTLRenderPipelineDescriptor *desc = [[MTLRenderPipelineDescriptor alloc] init];
	desc.vertexFunction = vf;
	desc.fragmentFunction = ff;
	MTLRenderPipelineColorAttachmentDescriptor *ca = desc.colorAttachments[0];
	ca.pixelFormat = fmt;
	ca.blendingEnabled = YES;
	ca.rgbBlendOperation = MTLBlendOperationAdd;
	ca.alphaBlendOperation = MTLBlendOperationAdd;
	ca.sourceRGBBlendFactor = MTLBlendFactorOne;
	ca.destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
	ca.sourceAlphaBlendFactor = MTLBlendFactorOne;
	ca.destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
	NSError *err = nil;
	id<MTLRenderPipelineState> pso = [dev newRenderPipelineStateWithDescriptor:desc error:&err];
	return pso;
}

static egfx_mtl_shared_t *
mtl_get_shared (id<MTLDevice> dev)
{
	if (!dev)
		return NULL;
	pthread_mutex_lock(&g_mtl_mu);
	if (g_mtl.ready && g_mtl.device == dev) {
		pthread_mutex_unlock(&g_mtl_mu);
		return &g_mtl;
	}
	@autoreleasepool {
		NSError *err = nil;
		id<MTLLibrary> lib = [dev newLibraryWithSource:k_egfx_msl_src options:nil error:&err];
		if (!lib) {
			pthread_mutex_unlock(&g_mtl_mu);
			return NULL;
		}
		id<MTLCommandQueue> q = [dev newCommandQueue];
		MTLSamplerDescriptor *sd = [[MTLSamplerDescriptor alloc] init];
		sd.minFilter = MTLSamplerMinMagFilterLinear;
		sd.magFilter = MTLSamplerMinMagFilterLinear;
		sd.sAddressMode = MTLSamplerAddressModeClampToEdge;
		sd.tAddressMode = MTLSamplerAddressModeClampToEdge;
		id<MTLSamplerState> samp = [dev newSamplerStateWithDescriptor:sd];
		sd.minFilter = MTLSamplerMinMagFilterNearest;
		sd.magFilter = MTLSamplerMinMagFilterNearest;
		id<MTLSamplerState> nsamp = [dev newSamplerStateWithDescriptor:sd];

		id<MTLRenderPipelineState> px_b  = mtl_make_pipe(dev, lib, @"px_vs",  @"px_fs",  MTLPixelFormatBGRA8Unorm);
		id<MTLRenderPipelineState> px_r  = mtl_make_pipe(dev, lib, @"px_vs",  @"px_fs",  MTLPixelFormatRGBA8Unorm);
		id<MTLRenderPipelineState> d2_b  = mtl_make_pipe(dev, lib, @"d2_vs",  @"d2_fs",  MTLPixelFormatBGRA8Unorm);
		id<MTLRenderPipelineState> d2_r  = mtl_make_pipe(dev, lib, @"d2_vs",  @"d2_fs",  MTLPixelFormatRGBA8Unorm);
		id<MTLRenderPipelineState> img_b = mtl_make_pipe(dev, lib, @"img_vs", @"img_fs", MTLPixelFormatBGRA8Unorm);
		id<MTLRenderPipelineState> img_r = mtl_make_pipe(dev, lib, @"img_vs", @"img_fs", MTLPixelFormatRGBA8Unorm);
		id<MTLRenderPipelineState> lbl_b = mtl_make_pipe(dev, lib, @"lbl_vs", @"lbl_fs", MTLPixelFormatBGRA8Unorm);
		id<MTLRenderPipelineState> lbl_r = mtl_make_pipe(dev, lib, @"lbl_vs", @"lbl_fs", MTLPixelFormatRGBA8Unorm);

		if (!q || !samp || !nsamp || !px_b || !px_r || !d2_b || !d2_r || !img_b || !img_r || !lbl_b || !lbl_r) {
			pthread_mutex_unlock(&g_mtl_mu);
			return NULL;
		}
		g_mtl.device = dev;
		g_mtl.queue = q;
		g_mtl.linear_samp = samp;
		g_mtl.nearest_samp = nsamp;
		g_mtl.px_bgra = px_b;
		g_mtl.px_rgba = px_r;
		g_mtl.d2_bgra = d2_b;
		g_mtl.d2_rgba = d2_r;
		g_mtl.img_bgra = img_b;
		g_mtl.img_rgba = img_r;
		g_mtl.lbl_bgra = lbl_b;
		g_mtl.lbl_rgba = lbl_r;
		g_mtl.ready = true;
	}
	pthread_mutex_unlock(&g_mtl_mu);
	return &g_mtl;
}

static id<MTLTexture>
mtl_ensure_offscreen_rt (id<MTLDevice> dev, id<MTLTexture> __strong *slot,
                         int *cur_w, int *cur_h, int w, int h)
{
	if (*slot && *cur_w == w && *cur_h == h)
		return *slot;
	MTLTextureDescriptor *td = [MTLTextureDescriptor
		texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
		                             width:(NSUInteger) w
		                            height:(NSUInteger) h
		                         mipmapped:NO];
	td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
	td.storageMode = dev.hasUnifiedMemory ? MTLStorageModeShared : MTLStorageModeManaged;
	id<MTLTexture> t = [dev newTextureWithDescriptor:td];
	*slot = t;
	*cur_w = t ? w : 0;
	*cur_h = t ? h : 0;
	return t;
}

/* -------------------------------------------------------------------------
   Metal Backend for `pixels' Provider
   ------------------------------------------------------------------------- */

#define EGFX_MTL_PX_RING 4

struct egfx_gpu_px {
	egfx_mtl_shared_t *sh;
	__unsafe_unretained CAMetalLayer *layer;
	dispatch_semaphore_t inflight_sem;
	id<MTLTexture> texs[EGFX_MTL_PX_RING];
	int tex_w[EGFX_MTL_PX_RING];
	int tex_h[EGFX_MTL_PX_RING];
	int cur_tex;
	bool has_tex;
	egfx_fit_mode_t fit_mode;
	egfx_filter_mode_t filter_mode;
	id<MTLTexture> grab_tex;
	int grab_w;
	int grab_h;
};

egfx_gpu_px_t *
egfx_gpu_px_create (const egfx_gpu_desc_t *gpu)
{
	if (!gpu || gpu->api != EGFX_GPU_METAL || !gpu->metal_device || !gpu->metal_layer)
		return NULL;
	id<MTLDevice> dev = (__bridge id<MTLDevice>) gpu->metal_device;
	egfx_mtl_shared_t *sh = mtl_get_shared(dev);
	if (!sh)
		return NULL;
	egfx_gpu_px_t *m = calloc(1, sizeof *m);
	if (!m)
		return NULL;
	m->sh = sh;
	m->layer = (__bridge CAMetalLayer *) gpu->metal_layer;
	m->inflight_sem = dispatch_semaphore_create(EGFX_MTL_INFLIGHT);
	return m;
}

void
egfx_gpu_px_resize (egfx_gpu_px_t *m, int phys_w, int phys_h)
{
	(void) m; (void) phys_w; (void) phys_h;
}

void
egfx_gpu_px_set_present_mode (egfx_gpu_px_t *m, egfx_fit_mode_t fit,
                              egfx_filter_mode_t filter)
{
	if (!m)
		return;
	m->fit_mode = fit;
	m->filter_mode = filter;
}

void
egfx_gpu_px_set_subviewport (egfx_gpu_px_t *m, int fb_w, int fb_h,
                             int vp_x, int vp_y)
{
	(void) m; (void) fb_w; (void) fb_h; (void) vp_x; (void) vp_y;
}

void
egfx_gpu_px_upload (egfx_gpu_px_t *m, const uint8_t *rgba, int w, int h)
{
	if (!m || !rgba || w <= 0 || h <= 0)
		return;
	@autoreleasepool {
		/* Wait briefly for at least 1 in-flight slot so the 4-texture ring
		   never overwrites a texture still being sampled by the GPU. */
		dispatch_semaphore_wait(m->inflight_sem, DISPATCH_TIME_FOREVER);
		dispatch_semaphore_signal(m->inflight_sem);
		int s = (m->cur_tex + 1) % EGFX_MTL_PX_RING;
		if (!m->texs[s] || m->tex_w[s] != w || m->tex_h[s] != h) {
			MTLTextureDescriptor *td = [MTLTextureDescriptor
				texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
				                             width:(NSUInteger) w
				                            height:(NSUInteger) h
				                         mipmapped:NO];
			td.usage = MTLTextureUsageShaderRead;
			td.storageMode = m->sh->device.hasUnifiedMemory
				? MTLStorageModeShared : MTLStorageModeManaged;
			m->texs[s] = [m->sh->device newTextureWithDescriptor:td];
			m->tex_w[s] = m->texs[s] ? w : 0;
			m->tex_h[s] = m->texs[s] ? h : 0;
		}
		if (m->texs[s]) {
			[m->texs[s] replaceRegion:MTLRegionMake2D(0, 0, (NSUInteger) w, (NSUInteger) h)
			              mipmapLevel:0
			                withBytes:rgba
			              bytesPerRow:(NSUInteger) w * 4u];
			m->cur_tex = s;
			m->has_tex = true;
		}
	}
}

static bool
mtl_px_encode (egfx_gpu_px_t *m, id<MTLTexture> target, bool is_rgba_rt,
               int phys_w, int phys_h, const float clear_rgba[4],
               id<CAMetalDrawable> drawable, uint8_t *grab_dst)
{
	dispatch_semaphore_wait(m->inflight_sem, DISPATCH_TIME_FOREVER);
	id<MTLCommandBuffer> cmd = [m->sh->queue commandBuffer];
	if (!cmd) {
		dispatch_semaphore_signal(m->inflight_sem);
		return false;
	}
	double ca = clear_rgba[3];
	MTLRenderPassDescriptor *rpd = [MTLRenderPassDescriptor renderPassDescriptor];
	rpd.colorAttachments[0].texture = target;
	rpd.colorAttachments[0].loadAction = MTLLoadActionClear;
	rpd.colorAttachments[0].storeAction = MTLStoreActionStore;
	rpd.colorAttachments[0].clearColor = MTLClearColorMake(
		clear_rgba[0] * ca, clear_rgba[1] * ca, clear_rgba[2] * ca, ca);

	id<MTLRenderCommandEncoder> enc = [cmd renderCommandEncoderWithDescriptor:rpd];
	if (!enc) {
		dispatch_semaphore_signal(m->inflight_sem);
		return false;
	}
	int vw = (int) target.width;
	int vh = (int) target.height;
	if (vw <= 0) vw = phys_w;
	if (vh <= 0) vh = phys_h;
	id<MTLTexture> src_tex = m->has_tex ? m->texs[m->cur_tex] : nil;
	int vx = 0, vy = 0, vpw = vw, vph = vh;
	if (src_tex)
		egfx_px_compute_viewport(m->fit_mode,
		                         (int) src_tex.width, (int) src_tex.height,
		                         vw, vh, &vx, &vy, &vpw, &vph);
	MTLViewport vp = { (double) vx, (double) vy, (double) vpw, (double) vph, 0.0, 1.0 };
	[enc setViewport:vp];
	if (src_tex) {
		id<MTLSamplerState> samp = (m->filter_mode == EGFX_FILTER_NEAREST)
			? m->sh->nearest_samp : m->sh->linear_samp;
		[enc setRenderPipelineState:is_rgba_rt ? m->sh->px_rgba : m->sh->px_bgra];
		[enc setFragmentTexture:src_tex atIndex:0];
		[enc setFragmentSamplerState:samp atIndex:0];
		[enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
	}
	[enc endEncoding];

	dispatch_semaphore_t sem = m->inflight_sem;
	[cmd addCompletedHandler:^(id<MTLCommandBuffer> _Nonnull cb) {
		(void) cb;
		dispatch_semaphore_signal(sem);
	}];

	if (grab_dst) {
		if (!m->sh->device.hasUnifiedMemory) {
			id<MTLBlitCommandEncoder> blit = [cmd blitCommandEncoder];
			[blit synchronizeResource:target];
			[blit endEncoding];
		}
		[cmd commit];
		[cmd waitUntilCompleted];
		int gw = phys_w < (int) target.width ? phys_w : (int) target.width;
		int gh = phys_h < (int) target.height ? phys_h : (int) target.height;
		[target getBytes:grab_dst
		     bytesPerRow:(NSUInteger) phys_w * 4u
		      fromRegion:MTLRegionMake2D(0, 0, (NSUInteger) gw, (NSUInteger) gh)
		     mipmapLevel:0];
		return true;
	}
	if (drawable) {
		if (m->layer && m->layer.presentsWithTransaction) {
			[cmd commit];
			[cmd waitUntilScheduled];
			[drawable present];
			return true;
		}
		[cmd presentDrawable:drawable];
	}
	[cmd commit];
	return true;
}

bool
egfx_gpu_px_render (egfx_gpu_px_t *m, int phys_w, int phys_h, const float clear_rgba[4])
{
	if (!m || !m->layer || phys_w <= 0 || phys_h <= 0)
		return false;
	@autoreleasepool {
		id<CAMetalDrawable> drawable = [m->layer nextDrawable];
		if (!drawable || !drawable.texture)
			return false;
		return mtl_px_encode(m, drawable.texture, false, phys_w, phys_h,
		                     clear_rgba, drawable, NULL);
	}
}

bool
egfx_gpu_px_grab (egfx_gpu_px_t *m, int w, int h,
                  const float clear_rgba[4], uint8_t *dst_rgba)
{
	if (!m || !dst_rgba || w <= 0 || h <= 0)
		return false;
	@autoreleasepool {
		id<MTLTexture> rt = mtl_ensure_offscreen_rt(
			m->sh->device, &m->grab_tex, &m->grab_w, &m->grab_h, w, h);
		if (!rt)
			return false;
		return mtl_px_encode(m, rt, true, w, h, clear_rgba, nil, dst_rgba);
	}
}

void
egfx_gpu_px_destroy (egfx_gpu_px_t *m)
{
	if (!m)
		return;
	if (m->inflight_sem) {
		for (int i = 0; i < EGFX_MTL_INFLIGHT; i++)
			dispatch_semaphore_wait(m->inflight_sem, DISPATCH_TIME_FOREVER);
		for (int i = 0; i < EGFX_MTL_INFLIGHT; i++)
			dispatch_semaphore_signal(m->inflight_sem);
	}
	@autoreleasepool {
		for (int i = 0; i < EGFX_MTL_PX_RING; i++)
			m->texs[i] = nil;
		m->grab_tex = nil;
		m->inflight_sem = nil;
	}
	free(m);
}

/* -------------------------------------------------------------------------
   Metal Backend for `egfx-2d' Provider
   ------------------------------------------------------------------------- */

typedef struct {
	float res[2];
	float scale;
	int32_t base_idx;
} mtl_d2_uniforms_t;

typedef struct {
	float rect[4];
	float clip[4];
	float res[2];
	float scale;
	float radius;
	float opacity;
	float angle;
	float pad[2];
} mtl_img_uniforms_t;

typedef struct {
	float res[2];
	float scale;
	float pad;
} mtl_lbl_uniforms_t;

typedef struct {
	uint64_t gen;
	int gl_idx;
} mtl_patch_entry_t;

struct egfx_gpu_2d {
	egfx_mtl_shared_t *sh;
	__unsafe_unretained CAMetalLayer *layer;
	dispatch_semaphore_t inflight_sem;
	int frame_slot;

	id<MTLTexture> atlas_tex;
	id<MTLTexture> img_texs[EGFX_MTL_IMG_SLOTS];

	/* CPU mirror + triple-buffered shared GPU rings */
	float *shapes_cpu;
	int shapes_count;
	int shapes_cap;
	uint64_t shapes_gen;
	uint64_t shapes_full_gen;
	mtl_patch_entry_t patch_log[EGFX_MTL_PATCH_RING];
	int patch_log_head;

	id<MTLBuffer> shape_bufs[EGFX_MTL_INFLIGHT];
	size_t shape_buf_caps[EGFX_MTL_INFLIGHT];
	uint64_t shape_buf_gen[EGFX_MTL_INFLIGHT];
	uint64_t shape_buf_full_gen[EGFX_MTL_INFLIGHT];

	float *groups_cpu;
	int groups_count;
	int groups_cap;
	uint64_t groups_gen;
	id<MTLBuffer> group_bufs[EGFX_MTL_INFLIGHT];
	size_t group_buf_caps[EGFX_MTL_INFLIGHT];
	uint64_t group_buf_gen[EGFX_MTL_INFLIGHT];

	id<MTLBuffer> label_bufs[EGFX_MTL_INFLIGHT];
	size_t label_buf_caps[EGFX_MTL_INFLIGHT];
	size_t frame_label_off;

	/* Offscreen grab target */
	id<MTLTexture> grab_tex;
	int grab_w;
	int grab_h;

	/* Active frame encoding state */
	bool in_frame;
	bool frame_offscreen;
	int active_slot;
	int last_pipe_kind; /* 0=none, 1=d2, 2=img, 3=lbl */
	id<CAMetalDrawable> cur_drawable;
	id<MTLTexture> cur_target;
	id<MTLCommandBuffer> cur_cmd;
	id<MTLRenderCommandEncoder> cur_enc;
};

static id<MTLTexture>
mtl_create_atlas_tex (id<MTLDevice> dev)
{
	MTLTextureDescriptor *td = [MTLTextureDescriptor
		texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
		                             width:EGFX_MTL_ATLAS_SIZE
		                            height:EGFX_MTL_ATLAS_SIZE
		                         mipmapped:NO];
	td.usage = MTLTextureUsageShaderRead;
	td.storageMode = dev.hasUnifiedMemory ? MTLStorageModeShared : MTLStorageModeManaged;
	return [dev newTextureWithDescriptor:td];
}

egfx_gpu_2d_t *
egfx_gpu_2d_create (const egfx_gpu_desc_t *gpu)
{
	if (!gpu || gpu->api != EGFX_GPU_METAL || !gpu->metal_device || !gpu->metal_layer)
		return NULL;
	id<MTLDevice> dev = (__bridge id<MTLDevice>) gpu->metal_device;
	egfx_mtl_shared_t *sh = mtl_get_shared(dev);
	if (!sh)
		return NULL;
	egfx_gpu_2d_t *m = calloc(1, sizeof *m);
	if (!m)
		return NULL;
	m->sh = sh;
	m->layer = (__bridge CAMetalLayer *) gpu->metal_layer;
	m->inflight_sem = dispatch_semaphore_create(EGFX_MTL_INFLIGHT);
	@autoreleasepool {
		/* Seed identity group slot 0 so immediate mode is valid immediately. */
		float id_grp[8] = { 0.0f, 0.0f, 1.0f, 1.0f, 0.0f, 0.0f, 0.0f, 0.0f };
		egfx_gpu_2d_upload_groups(m, id_grp, 1);
	}
	return m;
}

void
egfx_gpu_2d_resize (egfx_gpu_2d_t *m, int phys_w, int phys_h)
{
	(void) m; (void) phys_w; (void) phys_h;
}

void
egfx_gpu_2d_set_subviewport (egfx_gpu_2d_t *m, int fb_w, int fb_h,
                             int vp_x, int vp_y)
{
	(void) m; (void) fb_w; (void) fb_h; (void) vp_x; (void) vp_y;
}

void
egfx_gpu_2d_upload_shapes (egfx_gpu_2d_t *m, const float *packed, int count)
{
	if (!m)
		return;
	if (count <= 0 || !packed) {
		m->shapes_count = 0;
		m->shapes_gen++;
		m->shapes_full_gen = m->shapes_gen;
		return;
	}
	if (count > m->shapes_cap) {
		int ncap = m->shapes_cap ? m->shapes_cap * 2 : 64;
		while (ncap < count) ncap *= 2;
		float *nb = realloc(m->shapes_cpu, (size_t) ncap * 36u * sizeof(float));
		if (!nb)
			return;
		m->shapes_cpu = nb;
		m->shapes_cap = ncap;
	}
	memcpy(m->shapes_cpu, packed, (size_t) count * 36u * sizeof(float));
	m->shapes_count = count;
	m->shapes_gen++;
	m->shapes_full_gen = m->shapes_gen;
}

void
egfx_gpu_2d_patch_shape_row (egfx_gpu_2d_t *m, int gl_idx, const float row36[36])
{
	if (!m || !m->shapes_cpu || gl_idx < 0 || gl_idx >= m->shapes_count || !row36)
		return;
	memcpy(m->shapes_cpu + (size_t) gl_idx * 36u, row36, 36u * sizeof(float));
	m->shapes_gen++;
	m->patch_log[m->patch_log_head].gen = m->shapes_gen;
	m->patch_log[m->patch_log_head].gl_idx = gl_idx;
	m->patch_log_head = (m->patch_log_head + 1) & (EGFX_MTL_PATCH_RING - 1);
}

void
egfx_gpu_2d_upload_groups (egfx_gpu_2d_t *m, const float *buf8, int count)
{
	if (!m || count <= 0 || !buf8)
		return;
	if (count > m->groups_cap) {
		int ncap = m->groups_cap ? m->groups_cap * 2 : 32;
		while (ncap < count) ncap *= 2;
		float *nb = realloc(m->groups_cpu, (size_t) ncap * 8u * sizeof(float));
		if (!nb)
			return;
		m->groups_cpu = nb;
		m->groups_cap = ncap;
	}
	memcpy(m->groups_cpu, buf8, (size_t) count * 8u * sizeof(float));
	m->groups_count = count;
	m->groups_gen++;
}

void
egfx_gpu_2d_atlas_reset (egfx_gpu_2d_t *m)
{
	if (!m)
		return;
	@autoreleasepool {
		/* Replace with a fresh texture on next upload so any in-flight command
		   buffer referencing the previous atlas remains valid under ARC. */
		m->atlas_tex = nil;
	}
}

void
egfx_gpu_2d_atlas_upload (egfx_gpu_2d_t *m, int x, int y, int w, int h,
                          const uint8_t *rgba)
{
	if (!m || !rgba || w <= 0 || h <= 0)
		return;
	@autoreleasepool {
		if (!m->atlas_tex)
			m->atlas_tex = mtl_create_atlas_tex(m->sh->device);
		if (m->atlas_tex) {
			[m->atlas_tex replaceRegion:MTLRegionMake2D((NSUInteger) x, (NSUInteger) y,
			                                           (NSUInteger) w, (NSUInteger) h)
			                mipmapLevel:0
			                  withBytes:rgba
			                bytesPerRow:(NSUInteger) w * 4u];
		}
	}
}

uint32_t
egfx_gpu_2d_img_create (egfx_gpu_2d_t *m, int w, int h, const uint8_t *rgba)
{
	if (!m || !rgba || w <= 0 || h <= 0)
		return 0;
	int slot = -1;
	for (int i = 0; i < EGFX_MTL_IMG_SLOTS; i++) {
		if (m->img_texs[i] == nil) {
			slot = i;
			break;
		}
	}
	if (slot < 0)
		return 0;
	@autoreleasepool {
		MTLTextureDescriptor *td = [MTLTextureDescriptor
			texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
			                             width:(NSUInteger) w
			                            height:(NSUInteger) h
			                         mipmapped:NO];
		td.usage = MTLTextureUsageShaderRead;
		td.storageMode = m->sh->device.hasUnifiedMemory
			? MTLStorageModeShared : MTLStorageModeManaged;
		id<MTLTexture> t = [m->sh->device newTextureWithDescriptor:td];
		if (!t)
			return 0;
		[t replaceRegion:MTLRegionMake2D(0, 0, (NSUInteger) w, (NSUInteger) h)
		     mipmapLevel:0
		       withBytes:rgba
		     bytesPerRow:(NSUInteger) w * 4u];
		m->img_texs[slot] = t;
	}
	return (uint32_t) (slot + 1);
}

void
egfx_gpu_2d_img_destroy (egfx_gpu_2d_t *m, uint32_t handle)
{
	if (!m || handle == 0 || handle > EGFX_MTL_IMG_SLOTS)
		return;
	@autoreleasepool {
		m->img_texs[handle - 1] = nil;
	}
}

void
egfx_gpu_2d_reserve_labels (egfx_gpu_2d_t *m, int count)
{
	(void) m; (void) count;
}

static void
mtl_2d_sync_slot_buffers (egfx_gpu_2d_t *m, int s)
{
	/* Sync shape buffer (full upload or O(patches) incremental replay). */
	const MTLResourceOptions buf_opts =
		MTLResourceStorageModeShared | MTLResourceCPUCacheModeWriteCombined;
	size_t need_sh = (size_t) (m->shapes_count > 0 ? m->shapes_count : 1) * 36u * sizeof(float);
	bool need_full = false;
	if (!m->shape_bufs[s] || m->shape_buf_caps[s] < need_sh) {
		size_t cap = m->shape_buf_caps[s] ? m->shape_buf_caps[s] * 2u : 16384u;
		while (cap < need_sh) cap *= 2u;
		m->shape_bufs[s] = [m->sh->device newBufferWithLength:cap options:buf_opts];
		m->shape_buf_caps[s] = m->shape_bufs[s] ? cap : 0;
		need_full = true;
	}
	if (m->shape_bufs[s] && m->shapes_cpu && m->shapes_count > 0) {
		uint64_t sgen = m->shape_buf_gen[s];
		if (need_full || m->shape_buf_full_gen[s] != m->shapes_full_gen
		    || (m->shapes_gen > sgen && (m->shapes_gen - sgen) >= EGFX_MTL_PATCH_RING)) {
			memcpy(m->shape_bufs[s].contents, m->shapes_cpu,
			       (size_t) m->shapes_count * 36u * sizeof(float));
		} else if (sgen < m->shapes_gen) {
			float *dst = (float *) m->shape_bufs[s].contents;
			for (int i = 0; i < EGFX_MTL_PATCH_RING; i++) {
				if (m->patch_log[i].gen > sgen && m->patch_log[i].gen <= m->shapes_gen) {
					int gi = m->patch_log[i].gl_idx;
					if (gi >= 0 && gi < m->shapes_count) {
						memcpy(dst + (size_t) gi * 36u,
						       m->shapes_cpu + (size_t) gi * 36u,
						       36u * sizeof(float));
					}
				}
			}
		}
		m->shape_buf_gen[s] = m->shapes_gen;
		m->shape_buf_full_gen[s] = m->shapes_full_gen;
	}

	/* Sync group transform buffer (O(groups), typically <= 2 KB). */
	size_t need_gr = (size_t) (m->groups_count > 0 ? m->groups_count : 1) * 8u * sizeof(float);
	if (!m->group_bufs[s] || m->group_buf_caps[s] < need_gr) {
		size_t cap = m->group_buf_caps[s] ? m->group_buf_caps[s] * 2u : 1024u;
		while (cap < need_gr) cap *= 2u;
		m->group_bufs[s] = [m->sh->device newBufferWithLength:cap options:buf_opts];
		m->group_buf_caps[s] = m->group_bufs[s] ? cap : 0;
		m->group_buf_gen[s] = 0;
	}
	if (m->group_bufs[s] && m->groups_cpu && m->groups_count > 0
	    && m->group_buf_gen[s] != m->groups_gen) {
		memcpy(m->group_bufs[s].contents, m->groups_cpu,
		       (size_t) m->groups_count * 8u * sizeof(float));
		m->group_buf_gen[s] = m->groups_gen;
	}
}

bool
egfx_gpu_2d_begin_frame (egfx_gpu_2d_t *m, int phys_w, int phys_h,
                         const float clear_rgba[4], bool offscreen)
{
	if (!m || phys_w <= 0 || phys_h <= 0 || m->in_frame)
		return false;

	dispatch_semaphore_wait(m->inflight_sem, DISPATCH_TIME_FOREVER);
	int s = m->frame_slot;

	@autoreleasepool {
		id<CAMetalDrawable> drawable = nil;
		id<MTLTexture> target = nil;
		if (offscreen) {
			target = mtl_ensure_offscreen_rt(
				m->sh->device, &m->grab_tex, &m->grab_w, &m->grab_h, phys_w, phys_h);
		} else {
			if (!m->layer) {
				dispatch_semaphore_signal(m->inflight_sem);
				return false;
			}
			drawable = [m->layer nextDrawable];
			target = drawable ? drawable.texture : nil;
		}
		if (!target) {
			dispatch_semaphore_signal(m->inflight_sem);
			return false;
		}

		id<MTLCommandBuffer> cmd = [m->sh->queue commandBuffer];
		if (!cmd) {
			dispatch_semaphore_signal(m->inflight_sem);
			return false;
		}
		double ca = clear_rgba[3];
		MTLRenderPassDescriptor *rpd = [MTLRenderPassDescriptor renderPassDescriptor];
		rpd.colorAttachments[0].texture = target;
		rpd.colorAttachments[0].loadAction = MTLLoadActionClear;
		rpd.colorAttachments[0].storeAction = MTLStoreActionStore;
		rpd.colorAttachments[0].clearColor = MTLClearColorMake(
			clear_rgba[0] * ca, clear_rgba[1] * ca, clear_rgba[2] * ca, ca);

		id<MTLRenderCommandEncoder> enc = [cmd renderCommandEncoderWithDescriptor:rpd];
		if (!enc) {
			dispatch_semaphore_signal(m->inflight_sem);
			return false;
		}

		/* Only advance frame_slot and sync shared buffers once encoding succeeds,
		   so a nil drawable never rotates into an in-flight buffer slot. */
		m->frame_slot = (s + 1) % EGFX_MTL_INFLIGHT;
		mtl_2d_sync_slot_buffers(m, s);
		m->frame_label_off = 0;

		int vw = (int) target.width;
		int vh = (int) target.height;
		if (vw <= 0) vw = phys_w;
		if (vh <= 0) vh = phys_h;
		MTLViewport vp = { 0.0, 0.0, (double) vw, (double) vh, 0.0, 1.0 };
		[enc setViewport:vp];

		m->in_frame = true;
		m->frame_offscreen = offscreen;
		m->active_slot = s;
		m->last_pipe_kind = 0;
		m->cur_drawable = drawable;
		m->cur_target = target;
		m->cur_cmd = cmd;
		m->cur_enc = enc;
		return true;
	}
}

void
egfx_gpu_2d_draw_shapes (egfx_gpu_2d_t *m, int phys_w, int phys_h,
                         float scale, int base_idx, int count)
{
	if (!m || !m->in_frame || !m->cur_enc || count <= 0)
		return;
	int s = m->active_slot;
	if (!m->shape_bufs[s] || !m->group_bufs[s])
		return;
	mtl_d2_uniforms_t u = { { (float) phys_w, (float) phys_h }, scale, base_idx };
	id<MTLRenderCommandEncoder> enc = m->cur_enc;
	if (m->last_pipe_kind != 1) {
		[enc setRenderPipelineState:m->frame_offscreen ? m->sh->d2_rgba : m->sh->d2_bgra];
		m->last_pipe_kind = 1;
	}
	[enc setVertexBytes:&u length:sizeof u atIndex:0];
	[enc setVertexBuffer:m->shape_bufs[s] offset:0 atIndex:1];
	[enc setVertexBuffer:m->group_bufs[s] offset:0 atIndex:2];
	[enc setFragmentBytes:&u length:sizeof u atIndex:0];
	[enc drawPrimitives:MTLPrimitiveTypeTriangleStrip
	        vertexStart:0
	        vertexCount:4
	      instanceCount:(NSUInteger) count];
}

void
egfx_gpu_2d_draw_image (egfx_gpu_2d_t *m, uint32_t img_handle,
                        int phys_w, int phys_h, float scale,
                        const float rect[4], float radius,
                        float opacity, float angle, const float clip[4])
{
	if (!m || !m->in_frame || !m->cur_enc || img_handle == 0 || img_handle > EGFX_MTL_IMG_SLOTS)
		return;
	id<MTLTexture> tex = m->img_texs[img_handle - 1];
	if (!tex)
		return;
	mtl_img_uniforms_t u;
	memset(&u, 0, sizeof u);
	memcpy(u.rect, rect, 4u * sizeof(float));
	memcpy(u.clip, clip, 4u * sizeof(float));
	u.res[0] = (float) phys_w;
	u.res[1] = (float) phys_h;
	u.scale = scale;
	u.radius = radius;
	u.opacity = opacity;
	u.angle = angle;
	id<MTLRenderCommandEncoder> enc = m->cur_enc;
	if (m->last_pipe_kind != 2) {
		[enc setRenderPipelineState:m->frame_offscreen ? m->sh->img_rgba : m->sh->img_bgra];
		[enc setFragmentSamplerState:m->sh->linear_samp atIndex:0];
		m->last_pipe_kind = 2;
	}
	[enc setVertexBytes:&u length:sizeof u atIndex:0];
	[enc setFragmentBytes:&u length:sizeof u atIndex:0];
	[enc setFragmentTexture:tex atIndex:0];
	[enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
}

void
egfx_gpu_2d_draw_labels (egfx_gpu_2d_t *m, int phys_w, int phys_h,
                         float scale, const float *inst16, int count)
{
	if (!m || !m->in_frame || !m->cur_enc || !m->atlas_tex || !inst16 || count <= 0)
		return;
	int s = m->active_slot;
	size_t bytes = (size_t) count * 16u * sizeof(float);
	if (!m->label_bufs[s] || m->frame_label_off + bytes > m->label_buf_caps[s]) {
		size_t cap = m->label_buf_caps[s] ? m->label_buf_caps[s] * 2u : 32768u;
		while (cap < bytes) cap *= 2u;
		const MTLResourceOptions buf_opts =
			MTLResourceStorageModeShared | MTLResourceCPUCacheModeWriteCombined;
		m->label_bufs[s] = [m->sh->device newBufferWithLength:cap options:buf_opts];
		m->label_buf_caps[s] = m->label_bufs[s] ? cap : 0;
		m->frame_label_off = 0;
	}
	if (!m->label_bufs[s])
		return;
	size_t off = m->frame_label_off;
	memcpy((uint8_t *) m->label_bufs[s].contents + off, inst16, bytes);
	m->frame_label_off += bytes;

	mtl_lbl_uniforms_t u = { { (float) phys_w, (float) phys_h }, scale, 0.0f };
	id<MTLRenderCommandEncoder> enc = m->cur_enc;
	if (m->last_pipe_kind != 3) {
		[enc setRenderPipelineState:m->frame_offscreen ? m->sh->lbl_rgba : m->sh->lbl_bgra];
		[enc setFragmentTexture:m->atlas_tex atIndex:0];
		[enc setFragmentSamplerState:m->sh->linear_samp atIndex:0];
		m->last_pipe_kind = 3;
	}
	[enc setVertexBytes:&u length:sizeof u atIndex:0];
	[enc setVertexBuffer:m->label_bufs[s] offset:off atIndex:1];
	[enc drawPrimitives:MTLPrimitiveTypeTriangleStrip
	        vertexStart:0
	        vertexCount:4
	      instanceCount:(NSUInteger) count];
}

bool
egfx_gpu_2d_end_frame (egfx_gpu_2d_t *m, uint8_t *grab_dst_rgba,
                       int grab_w, int grab_h)
{
	if (!m || !m->in_frame)
		return false;
	@autoreleasepool {
		id<MTLRenderCommandEncoder> enc = m->cur_enc;
		id<MTLCommandBuffer> cmd = m->cur_cmd;
		id<CAMetalDrawable> drawable = m->cur_drawable;
		id<MTLTexture> target = m->cur_target;
		bool offscreen = m->frame_offscreen;
		dispatch_semaphore_t sem = m->inflight_sem;

		m->in_frame = false;
		m->last_pipe_kind = 0;
		m->cur_enc = nil;
		m->cur_cmd = nil;
		m->cur_drawable = nil;
		m->cur_target = nil;

		[enc endEncoding];
		[cmd addCompletedHandler:^(id<MTLCommandBuffer> _Nonnull cb) {
			(void) cb;
			dispatch_semaphore_signal(sem);
		}];

		if (offscreen && grab_dst_rgba && target && grab_w > 0 && grab_h > 0) {
			if (!m->sh->device.hasUnifiedMemory) {
				id<MTLBlitCommandEncoder> blit = [cmd blitCommandEncoder];
				[blit synchronizeResource:target];
				[blit endEncoding];
			}
			[cmd commit];
			[cmd waitUntilCompleted];
			int gw = grab_w < (int) target.width ? grab_w : (int) target.width;
			int gh = grab_h < (int) target.height ? grab_h : (int) target.height;
			[target getBytes:grab_dst_rgba
			     bytesPerRow:(NSUInteger) grab_w * 4u
			      fromRegion:MTLRegionMake2D(0, 0, (NSUInteger) gw, (NSUInteger) gh)
			     mipmapLevel:0];
			return true;
		}
		if (drawable) {
			if (m->layer && m->layer.presentsWithTransaction) {
				[cmd commit];
				[cmd waitUntilScheduled];
				[drawable present];
				return true;
			}
			[cmd presentDrawable:drawable];
		}
		[cmd commit];
		return true;
	}
}

void
egfx_gpu_2d_destroy (egfx_gpu_2d_t *m)
{
	if (!m)
		return;
	if (m->in_frame) {
		[m->cur_enc endEncoding];
		m->in_frame = false;
		m->cur_enc = nil;
		m->cur_cmd = nil;
		m->cur_drawable = nil;
		m->cur_target = nil;
		if (m->inflight_sem)
			dispatch_semaphore_signal(m->inflight_sem);
	}
	/* Drain all in-flight command buffers and restore semaphore to its initial
	   count before releasing so libdispatch never aborts on destroy. */
	if (m->inflight_sem) {
		for (int i = 0; i < EGFX_MTL_INFLIGHT; i++)
			dispatch_semaphore_wait(m->inflight_sem, DISPATCH_TIME_FOREVER);
		for (int i = 0; i < EGFX_MTL_INFLIGHT; i++)
			dispatch_semaphore_signal(m->inflight_sem);
	}
	@autoreleasepool {
		m->atlas_tex = nil;
		m->grab_tex = nil;
		for (int i = 0; i < EGFX_MTL_IMG_SLOTS; i++)
			m->img_texs[i] = nil;
		for (int i = 0; i < EGFX_MTL_INFLIGHT; i++) {
			m->shape_bufs[i] = nil;
			m->group_bufs[i] = nil;
			m->label_bufs[i] = nil;
		}
		m->cur_enc = nil;
		m->cur_cmd = nil;
		m->cur_drawable = nil;
		m->cur_target = nil;
		m->inflight_sem = nil;
	}
	free(m->shapes_cpu);
	free(m->groups_cpu);
	free(m);
}
