/* egfx_d3d11_win32.c --- Native Windows Direct3D 11 backend for L1 providers  -*- c-file-style: "linux" -*-

   Implements Direct3D 11 (HLSL SM 5.0) pipelines for the built-in `pixels'
   and `egfx-2d' providers strictly inside native/providers/ (includes only
   egfx_abi.h and egfx_providers_internal.h; zero core/ or emacs-module.h
   dependencies; zero OpenGL):
   - Process-wide cached ID3D11VertexShader / ID3D11PixelShader (runtime
     d3dcompiler_47.dll compilation), premultiplied-alpha ID3D11BlendState,
     cull-none ID3D11RasterizerState, and linear clamp sampler
   - Dynamic StructuredBuffer<float4> rings for shapes, groups, and instanced
     labels with CPU shadow + incremental updates
   - 2048x2048 shelf-packed RGBA8 text atlas + 128 image texture slots
   - Automatic DXGI Flip-Model swapchain ResizeBuffers + Present
   - Synchronous offscreen RGBA8 readback via D3D11 staging copy (zero flip)

   Copyright (C) 2026  ETAF contributors
   SPDX-License-Identifier: GPL-3.0-or-later */

#define COBJMACROS
#include "egfx_providers_internal.h"

#include <d3d11.h>
#include <dxgi1_2.h>
#include <stdlib.h>
#include <string.h>

#define EGFX_D3D_ATLAS_SIZE    2048
#define EGFX_D3D_IMG_SLOTS     (EGFX_2D_IMG_CACHE_CAP + 32)
#define EGFX_D3D_INIT_LABELS   2048
#define EGFX_D3DCOMPILE_OPT_L3 (1u << 15) /* D3DCOMPILE_OPTIMIZATION_LEVEL3 */
#ifndef LOAD_LIBRARY_SEARCH_SYSTEM32
#  define LOAD_LIBRARY_SEARCH_SYSTEM32 0x00000800
#endif
#ifndef DXGI_STATUS_OCCLUDED
#  define DXGI_STATUS_OCCLUDED ((HRESULT) 0x087A0001L)
#endif

static const GUID EGFX_D3D_IID_ID3D11Texture2D = {
	0x6f15aaf2, 0xd208, 0x4e89, { 0x9a, 0xb4, 0x48, 0x95, 0x35, 0xd3, 0x4f, 0x9c }
};

/* Minimal runtime signature for d3dcompiler_47.dll::D3DCompile. */
typedef HRESULT (WINAPI *pfn_D3DCompile)(
	LPCVOID pSrcData, SIZE_T SrcDataSize, LPCSTR pSourceName,
	const void *pDefines, void *pInclude, LPCSTR pEntrypoint,
	LPCSTR pTarget, UINT Flags1, UINT Flags2,
	ID3DBlob **ppCode, ID3DBlob **ppErrorMsgs);

#include "egfx_shaders_hlsl.h"

/* -------------------------------------------------------------------------
   Shared per-device compiled shader / state cache + context serialization
   ------------------------------------------------------------------------- */

typedef struct {
	ID3D11Device *dev;
	ID3D11DeviceContext *ctx;
	CRITICAL_SECTION ctx_mu;
	ID3D11BlendState *blend_state;
	ID3D11RasterizerState *rast_state;
	ID3D11SamplerState *linear_samp;
	ID3D11SamplerState *nearest_samp;
	ID3D11VertexShader *px_vs, *d2_vs, *img_vs, *lbl_vs;
	ID3D11PixelShader  *px_fs, *d2_fs, *img_fs, *lbl_fs;
	ID3D11Buffer *cb_d2;
	ID3D11Buffer *cb_img;
	ID3D11Buffer *cb_lbl;
	bool ready;
} egfx_d3d_shared_t;

static INIT_ONCE g_d3d_sh_once = INIT_ONCE_STATIC_INIT;
static CRITICAL_SECTION g_d3d_sh_mu;
static egfx_d3d_shared_t g_d3d_sh;
static HMODULE g_d3dcompiler_dll;
static pfn_D3DCompile g_d3d_compile;

static BOOL CALLBACK
d3d_sh_mu_init_cb (PINIT_ONCE once, PVOID p, PVOID *ctx)
{
	(void) once; (void) p; (void) ctx;
	InitializeCriticalSection(&g_d3d_sh_mu);
	return TRUE;
}

static bool
d3d_load_compiler (void)
{
	if (g_d3d_compile)
		return true;
	g_d3dcompiler_dll = LoadLibraryExA("d3dcompiler_47.dll", NULL, LOAD_LIBRARY_SEARCH_SYSTEM32);
	if (!g_d3dcompiler_dll)
		g_d3dcompiler_dll = LoadLibraryExA("d3dcompiler_43.dll", NULL, LOAD_LIBRARY_SEARCH_SYSTEM32);
	if (!g_d3dcompiler_dll)
		g_d3dcompiler_dll = LoadLibraryA("d3dcompiler_47.dll");
	if (!g_d3dcompiler_dll)
		g_d3dcompiler_dll = LoadLibraryA("d3dcompiler_43.dll");
	if (!g_d3dcompiler_dll)
		return false;
	g_d3d_compile = (pfn_D3DCompile) (void *)
		GetProcAddress(g_d3dcompiler_dll, "D3DCompile");
	return g_d3d_compile != NULL;
}

static ID3D11VertexShader *
d3d_compile_vs (ID3D11Device *dev, const char *src, size_t len, const char *entry)
{
	ID3DBlob *code = NULL, *err = NULL;
	HRESULT hr = g_d3d_compile(
		src, len, "egfx.hlsl",
		NULL, NULL, entry, "vs_5_0", EGFX_D3DCOMPILE_OPT_L3, 0, &code, &err);
	if (err) ID3D10Blob_Release(err);
	if (FAILED(hr) || !code)
		return NULL;
	ID3D11VertexShader *vs = NULL;
	ID3D11Device_CreateVertexShader(
		dev, ID3D10Blob_GetBufferPointer(code),
		ID3D10Blob_GetBufferSize(code), NULL, &vs);
	ID3D10Blob_Release(code);
	return vs;
}

static ID3D11PixelShader *
d3d_compile_ps (ID3D11Device *dev, const char *src, size_t len, const char *entry)
{
	ID3DBlob *code = NULL, *err = NULL;
	HRESULT hr = g_d3d_compile(
		src, len, "egfx.hlsl",
		NULL, NULL, entry, "ps_5_0", EGFX_D3DCOMPILE_OPT_L3, 0, &code, &err);
	if (err) ID3D10Blob_Release(err);
	if (FAILED(hr) || !code)
		return NULL;
	ID3D11PixelShader *ps = NULL;
	ID3D11Device_CreatePixelShader(
		dev, ID3D10Blob_GetBufferPointer(code),
		ID3D10Blob_GetBufferSize(code), NULL, &ps);
	ID3D10Blob_Release(code);
	return ps;
}

static ID3D11Buffer *
d3d_make_cbuffer (ID3D11Device *dev, UINT bytes)
{
	D3D11_BUFFER_DESC bd;
	memset(&bd, 0, sizeof bd);
	bd.ByteWidth = (bytes + 15u) & ~15u;
	bd.Usage = D3D11_USAGE_DYNAMIC;
	bd.BindFlags = D3D11_BIND_CONSTANT_BUFFER;
	bd.CPUAccessFlags = D3D11_CPU_ACCESS_WRITE;
	ID3D11Buffer *b = NULL;
	ID3D11Device_CreateBuffer(dev, &bd, NULL, &b);
	return b;
}

static void
d3d_upload_cbuffer (ID3D11DeviceContext *ctx, ID3D11Buffer *cb,
                    const void *data, size_t bytes)
{
	D3D11_MAPPED_SUBRESOURCE m;
	if (SUCCEEDED(ID3D11DeviceContext_Map(ctx, (ID3D11Resource *) cb,
	                                      0, D3D11_MAP_WRITE_DISCARD, 0, &m))) {
		memcpy(m.pData, data, bytes);
		ID3D11DeviceContext_Unmap(ctx, (ID3D11Resource *) cb, 0);
	}
}

static egfx_d3d_shared_t *
d3d_get_shared (ID3D11Device *dev, ID3D11DeviceContext *ctx)
{
	if (!dev || !ctx)
		return NULL;
	InitOnceExecuteOnce(&g_d3d_sh_once, d3d_sh_mu_init_cb, NULL, NULL);
	EnterCriticalSection(&g_d3d_sh_mu);
	if (g_d3d_sh.ready && g_d3d_sh.dev == dev) {
		LeaveCriticalSection(&g_d3d_sh_mu);
		return &g_d3d_sh;
	}
	if (!d3d_load_compiler()) {
		LeaveCriticalSection(&g_d3d_sh_mu);
		return NULL;
	}

	D3D11_BLEND_DESC bdesc;
	memset(&bdesc, 0, sizeof bdesc);
	bdesc.RenderTarget[0].BlendEnable = TRUE;
	bdesc.RenderTarget[0].SrcBlend = D3D11_BLEND_ONE;
	bdesc.RenderTarget[0].DestBlend = D3D11_BLEND_INV_SRC_ALPHA;
	bdesc.RenderTarget[0].BlendOp = D3D11_BLEND_OP_ADD;
	bdesc.RenderTarget[0].SrcBlendAlpha = D3D11_BLEND_ONE;
	bdesc.RenderTarget[0].DestBlendAlpha = D3D11_BLEND_INV_SRC_ALPHA;
	bdesc.RenderTarget[0].BlendOpAlpha = D3D11_BLEND_OP_ADD;
	bdesc.RenderTarget[0].RenderTargetWriteMask = D3D11_COLOR_WRITE_ENABLE_ALL;
	ID3D11BlendState *bs = NULL;
	ID3D11Device_CreateBlendState(dev, &bdesc, &bs);

	D3D11_RASTERIZER_DESC rdesc;
	memset(&rdesc, 0, sizeof rdesc);
	rdesc.FillMode = D3D11_FILL_SOLID;
	rdesc.CullMode = D3D11_CULL_NONE;
	rdesc.DepthClipEnable = TRUE;
	ID3D11RasterizerState *rs = NULL;
	ID3D11Device_CreateRasterizerState(dev, &rdesc, &rs);

	D3D11_SAMPLER_DESC sdesc;
	memset(&sdesc, 0, sizeof sdesc);
	sdesc.Filter = D3D11_FILTER_MIN_MAG_MIP_LINEAR;
	sdesc.AddressU = D3D11_TEXTURE_ADDRESS_CLAMP;
	sdesc.AddressV = D3D11_TEXTURE_ADDRESS_CLAMP;
	sdesc.AddressW = D3D11_TEXTURE_ADDRESS_CLAMP;
	sdesc.MaxLOD = D3D11_FLOAT32_MAX;
	ID3D11SamplerState *samp = NULL;
	ID3D11Device_CreateSamplerState(dev, &sdesc, &samp);
	sdesc.Filter = D3D11_FILTER_MIN_MAG_MIP_POINT;
	ID3D11SamplerState *nsamp = NULL;
	ID3D11Device_CreateSamplerState(dev, &sdesc, &nsamp);

	ID3D11VertexShader *px_vs  = d3d_compile_vs(dev, k_hlsl_px,  sizeof(k_hlsl_px) - 1,  "px_vs");
	ID3D11PixelShader  *px_fs  = d3d_compile_ps(dev, k_hlsl_px,  sizeof(k_hlsl_px) - 1,  "px_fs");
	ID3D11VertexShader *d2_vs  = d3d_compile_vs(dev, k_hlsl_d2,  sizeof(k_hlsl_d2) - 1,  "d2_vs");
	ID3D11PixelShader  *d2_fs  = d3d_compile_ps(dev, k_hlsl_d2,  sizeof(k_hlsl_d2) - 1,  "d2_fs");
	ID3D11VertexShader *img_vs = d3d_compile_vs(dev, k_hlsl_img, sizeof(k_hlsl_img) - 1, "img_vs");
	ID3D11PixelShader  *img_fs = d3d_compile_ps(dev, k_hlsl_img, sizeof(k_hlsl_img) - 1, "img_fs");
	ID3D11VertexShader *lbl_vs = d3d_compile_vs(dev, k_hlsl_lbl, sizeof(k_hlsl_lbl) - 1, "lbl_vs");
	ID3D11PixelShader  *lbl_fs = d3d_compile_ps(dev, k_hlsl_lbl, sizeof(k_hlsl_lbl) - 1, "lbl_fs");
	ID3D11Buffer *cb_d2  = d3d_make_cbuffer(dev, 16);
	ID3D11Buffer *cb_img = d3d_make_cbuffer(dev, 64);
	ID3D11Buffer *cb_lbl = d3d_make_cbuffer(dev, 16);

	if (!bs || !rs || !samp || !nsamp || !px_vs || !px_fs || !d2_vs || !d2_fs
	    || !img_vs || !img_fs || !lbl_vs || !lbl_fs
	    || !cb_d2 || !cb_img || !cb_lbl) {
		if (bs) ID3D11BlendState_Release(bs);
		if (rs) ID3D11RasterizerState_Release(rs);
		if (samp) ID3D11SamplerState_Release(samp);
		if (nsamp) ID3D11SamplerState_Release(nsamp);
		if (px_vs) ID3D11VertexShader_Release(px_vs);
		if (px_fs) ID3D11PixelShader_Release(px_fs);
		if (d2_vs) ID3D11VertexShader_Release(d2_vs);
		if (d2_fs) ID3D11PixelShader_Release(d2_fs);
		if (img_vs) ID3D11VertexShader_Release(img_vs);
		if (img_fs) ID3D11PixelShader_Release(img_fs);
		if (lbl_vs) ID3D11VertexShader_Release(lbl_vs);
		if (lbl_fs) ID3D11PixelShader_Release(lbl_fs);
		if (cb_d2) ID3D11Buffer_Release(cb_d2);
		if (cb_img) ID3D11Buffer_Release(cb_img);
		if (cb_lbl) ID3D11Buffer_Release(cb_lbl);
		LeaveCriticalSection(&g_d3d_sh_mu);
		return NULL;
	}

	InitializeCriticalSection(&g_d3d_sh.ctx_mu);
	g_d3d_sh.dev = dev;
	g_d3d_sh.ctx = ctx;
	g_d3d_sh.blend_state = bs;
	g_d3d_sh.rast_state = rs;
	g_d3d_sh.linear_samp = samp;
	g_d3d_sh.nearest_samp = nsamp;
	g_d3d_sh.px_vs = px_vs;   g_d3d_sh.px_fs = px_fs;
	g_d3d_sh.d2_vs = d2_vs;   g_d3d_sh.d2_fs = d2_fs;
	g_d3d_sh.img_vs = img_vs; g_d3d_sh.img_fs = img_fs;
	g_d3d_sh.lbl_vs = lbl_vs; g_d3d_sh.lbl_fs = lbl_fs;
	g_d3d_sh.cb_d2 = cb_d2;
	g_d3d_sh.cb_img = cb_img;
	g_d3d_sh.cb_lbl = cb_lbl;
	g_d3d_sh.ready = true;
	LeaveCriticalSection(&g_d3d_sh_mu);
	return &g_d3d_sh;
}

/* -------------------------------------------------------------------------
   Swapchain RTV, offscreen RGBA8 readback target, and texture helpers
   ------------------------------------------------------------------------- */

static bool
d3d_ensure_sc_rtv (egfx_d3d_shared_t *sh, IDXGISwapChain1 *sc,
                   ID3D11RenderTargetView **rtv, int *rtv_w, int *rtv_h,
                   int phys_w, int phys_h)
{
	if (*rtv && *rtv_w == phys_w && *rtv_h == phys_h)
		return true;
	if (*rtv) {
		ID3D11RenderTargetView_Release(*rtv);
		*rtv = NULL;
	}
	ID3D11DeviceContext_OMSetRenderTargets(sh->ctx, 0, NULL, NULL);
	ID3D11DeviceContext_Flush(sh->ctx);
	HRESULT hr = IDXGISwapChain1_ResizeBuffers(
		sc, 0, (UINT) phys_w, (UINT) phys_h, DXGI_FORMAT_UNKNOWN, 0);
	if (FAILED(hr))
		return false;
	ID3D11Texture2D *bb = NULL;
	hr = IDXGISwapChain1_GetBuffer(sc, 0, &EGFX_D3D_IID_ID3D11Texture2D, (void **) &bb);
	if (FAILED(hr) || !bb)
		return false;
	hr = ID3D11Device_CreateRenderTargetView(sh->dev, (ID3D11Resource *) bb, NULL, rtv);
	ID3D11Texture2D_Release(bb);
	if (FAILED(hr) || !*rtv) {
		*rtv_w = 0;
		*rtv_h = 0;
		return false;
	}
	*rtv_w = phys_w;
	*rtv_h = phys_h;
	return true;
}

typedef struct {
	ID3D11Texture2D *rt_tex;
	ID3D11RenderTargetView *rtv;
	ID3D11Texture2D *staging;
	int w, h;
} d3d_grab_t;

static void
d3d_grab_release (d3d_grab_t *g)
{
	if (g->rtv)     { ID3D11RenderTargetView_Release(g->rtv); g->rtv = NULL; }
	if (g->rt_tex)  { ID3D11Texture2D_Release(g->rt_tex);     g->rt_tex = NULL; }
	if (g->staging) { ID3D11Texture2D_Release(g->staging);    g->staging = NULL; }
	g->w = g->h = 0;
}

static bool
d3d_grab_ensure (ID3D11Device *dev, d3d_grab_t *g, int w, int h)
{
	if (g->rtv && g->w == w && g->h == h)
		return true;
	d3d_grab_release(g);

	D3D11_TEXTURE2D_DESC td;
	memset(&td, 0, sizeof td);
	td.Width = (UINT) w;
	td.Height = (UINT) h;
	td.MipLevels = 1;
	td.ArraySize = 1;
	td.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
	td.SampleDesc.Count = 1;
	td.Usage = D3D11_USAGE_DEFAULT;
	td.BindFlags = D3D11_BIND_RENDER_TARGET;
	if (FAILED(ID3D11Device_CreateTexture2D(dev, &td, NULL, &g->rt_tex)) || !g->rt_tex)
		return false;
	if (FAILED(ID3D11Device_CreateRenderTargetView(
		    dev, (ID3D11Resource *) g->rt_tex, NULL, &g->rtv)) || !g->rtv) {
		d3d_grab_release(g);
		return false;
	}
	td.Usage = D3D11_USAGE_STAGING;
	td.BindFlags = 0;
	td.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
	if (FAILED(ID3D11Device_CreateTexture2D(dev, &td, NULL, &g->staging)) || !g->staging) {
		d3d_grab_release(g);
		return false;
	}
	g->w = w;
	g->h = h;
	return true;
}

static bool
d3d_grab_readback (ID3D11DeviceContext *ctx, d3d_grab_t *g,
                   int w, int h, uint8_t *dst_rgba)
{
	if (!g->rt_tex || !g->staging || !dst_rgba)
		return false;
	ID3D11DeviceContext_CopyResource(
		ctx, (ID3D11Resource *) g->staging, (ID3D11Resource *) g->rt_tex);
	D3D11_MAPPED_SUBRESOURCE m;
	if (FAILED(ID3D11DeviceContext_Map(
		    ctx, (ID3D11Resource *) g->staging, 0, D3D11_MAP_READ, 0, &m)))
		return false;
	const uint8_t *src = (const uint8_t *) m.pData;
	size_t row_bytes = (size_t) w * 4u;
	for (int y = 0; y < h; y++)
		memcpy(dst_rgba + (size_t) y * row_bytes, src + (size_t) y * m.RowPitch, row_bytes);
	ID3D11DeviceContext_Unmap(ctx, (ID3D11Resource *) g->staging, 0);
	return true;
}

static void
d3d_setup_pass (egfx_d3d_shared_t *sh, ID3D11RenderTargetView *rtv,
                int w, int h, const float clear_rgba[4])
{
	float a = clear_rgba[3];
	float clear_premul[4] = {
		clear_rgba[0] * a, clear_rgba[1] * a, clear_rgba[2] * a, a
	};
	float blend_factor[4] = { 0.0f, 0.0f, 0.0f, 0.0f };
	D3D11_VIEWPORT vp = { 0.0f, 0.0f, (FLOAT) w, (FLOAT) h, 0.0f, 1.0f };

	ID3D11DeviceContext_OMSetRenderTargets(sh->ctx, 1, &rtv, NULL);
	ID3D11DeviceContext_OMSetBlendState(sh->ctx, sh->blend_state, blend_factor, 0xFFFFFFFFu);
	ID3D11DeviceContext_RSSetState(sh->ctx, sh->rast_state);
	ID3D11DeviceContext_RSSetViewports(sh->ctx, 1, &vp);
	ID3D11DeviceContext_IASetInputLayout(sh->ctx, NULL);
	ID3D11DeviceContext_IASetPrimitiveTopology(sh->ctx, D3D11_PRIMITIVE_TOPOLOGY_TRIANGLESTRIP);
	ID3D11DeviceContext_ClearRenderTargetView(sh->ctx, rtv, clear_premul);
}

static bool
d3d_ensure_sbuf (ID3D11Device *dev, ID3D11Buffer **buf, ID3D11ShaderResourceView **srv,
                 size_t *cap_f4, size_t need_f4)
{
	if (need_f4 == 0)
		need_f4 = 1;
	if (*buf && *srv && *cap_f4 >= need_f4)
		return true;
	size_t cap = *cap_f4 ? *cap_f4 * 2u : 256u;
	while (cap < need_f4) cap *= 2u;

	if (*srv) { ID3D11ShaderResourceView_Release(*srv); *srv = NULL; }
	if (*buf) { ID3D11Buffer_Release(*buf); *buf = NULL; }
	*cap_f4 = 0;

	D3D11_BUFFER_DESC bd;
	memset(&bd, 0, sizeof bd);
	bd.ByteWidth = (UINT) (cap * 16u);
	bd.Usage = D3D11_USAGE_DYNAMIC;
	bd.BindFlags = D3D11_BIND_SHADER_RESOURCE;
	bd.CPUAccessFlags = D3D11_CPU_ACCESS_WRITE;
	bd.MiscFlags = D3D11_RESOURCE_MISC_BUFFER_STRUCTURED;
	bd.StructureByteStride = 16u;
	if (FAILED(ID3D11Device_CreateBuffer(dev, &bd, NULL, buf)) || !*buf)
		return false;

	D3D11_SHADER_RESOURCE_VIEW_DESC sd;
	memset(&sd, 0, sizeof sd);
	sd.Format = DXGI_FORMAT_UNKNOWN;
	sd.ViewDimension = D3D11_SRV_DIMENSION_BUFFER;
	sd.Buffer.FirstElement = 0;
	sd.Buffer.NumElements = (UINT) cap;
	if (FAILED(ID3D11Device_CreateShaderResourceView(
		    dev, (ID3D11Resource *) *buf, &sd, srv)) || !*srv) {
		ID3D11Buffer_Release(*buf);
		*buf = NULL;
		return false;
	}
	*cap_f4 = cap;
	return true;
}

static void
d3d_upload_sbuf (ID3D11DeviceContext *ctx, ID3D11Buffer *buf,
                 const void *data, size_t bytes)
{
	D3D11_MAPPED_SUBRESOURCE m;
	if (SUCCEEDED(ID3D11DeviceContext_Map(ctx, (ID3D11Resource *) buf,
	                                      0, D3D11_MAP_WRITE_DISCARD, 0, &m))) {
		memcpy(m.pData, data, bytes);
		ID3D11DeviceContext_Unmap(ctx, (ID3D11Resource *) buf, 0);
	}
}

/* -------------------------------------------------------------------------
   Direct3D 11 Backend for `pixels' Provider and Staged Blitter
   ------------------------------------------------------------------------- */

struct egfx_gpu_px {
	egfx_d3d_shared_t *sh;
	IDXGISwapChain1 *sc;
	ID3D11RenderTargetView *sc_rtv;
	int sc_w, sc_h;
	ID3D11Texture2D *tex;
	ID3D11ShaderResourceView *srv;
	int tex_w, tex_h;
	egfx_fit_mode_t fit_mode;
	egfx_filter_mode_t filter_mode;
	d3d_grab_t grab;
};

egfx_gpu_px_t *
egfx_gpu_px_create (const egfx_gpu_desc_t *gpu)
{
	if (!gpu || gpu->api != EGFX_GPU_D3D11
	    || !gpu->d3d11_device || !gpu->d3d11_context || !gpu->dxgi_swapchain)
		return NULL;
	egfx_d3d_shared_t *sh = d3d_get_shared(
		(ID3D11Device *) gpu->d3d11_device,
		(ID3D11DeviceContext *) gpu->d3d11_context);
	if (!sh)
		return NULL;
	egfx_gpu_px_t *g = calloc(1, sizeof *g);
	if (!g)
		return NULL;
	g->sh = sh;
	g->sc = (IDXGISwapChain1 *) gpu->dxgi_swapchain;
	return g;
}

void
egfx_gpu_px_resize (egfx_gpu_px_t *g, int phys_w, int phys_h)
{
	(void) phys_w; (void) phys_h;
	if (!g)
		return;
	EnterCriticalSection(&g->sh->ctx_mu);
	if (g->sc_rtv) {
		ID3D11RenderTargetView_Release(g->sc_rtv);
		g->sc_rtv = NULL;
		g->sc_w = g->sc_h = 0;
	}
	LeaveCriticalSection(&g->sh->ctx_mu);
}

void
egfx_gpu_px_upload (egfx_gpu_px_t *g, const uint8_t *rgba, int w, int h)
{
	if (!g || !rgba || w <= 0 || h <= 0)
		return;
	EnterCriticalSection(&g->sh->ctx_mu);
	if (!g->tex || g->tex_w != w || g->tex_h != h) {
		if (g->srv) { ID3D11ShaderResourceView_Release(g->srv); g->srv = NULL; }
		if (g->tex) { ID3D11Texture2D_Release(g->tex); g->tex = NULL; }
		D3D11_TEXTURE2D_DESC td;
		memset(&td, 0, sizeof td);
		td.Width = (UINT) w;
		td.Height = (UINT) h;
		td.MipLevels = 1;
		td.ArraySize = 1;
		td.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
		td.SampleDesc.Count = 1;
		td.Usage = D3D11_USAGE_DEFAULT;
		td.BindFlags = D3D11_BIND_SHADER_RESOURCE;
		D3D11_SUBRESOURCE_DATA init = { rgba, (UINT) w * 4u, 0 };
		if (SUCCEEDED(ID3D11Device_CreateTexture2D(g->sh->dev, &td, &init, &g->tex)) && g->tex) {
			if (SUCCEEDED(ID3D11Device_CreateShaderResourceView(
				    g->sh->dev, (ID3D11Resource *) g->tex, NULL, &g->srv)) && g->srv) {
				g->tex_w = w;
				g->tex_h = h;
			} else {
				ID3D11Texture2D_Release(g->tex);
				g->tex = NULL;
				g->tex_w = g->tex_h = 0;
			}
		}
	} else {
		ID3D11DeviceContext_UpdateSubresource(
			g->sh->ctx, (ID3D11Resource *) g->tex, 0, NULL, rgba, (UINT) w * 4u, 0);
	}
	LeaveCriticalSection(&g->sh->ctx_mu);
}

void
egfx_gpu_px_set_present_mode (egfx_gpu_px_t *g, egfx_fit_mode_t fit,
                              egfx_filter_mode_t filter)
{
	if (!g)
		return;
	g->fit_mode = fit;
	g->filter_mode = filter;
}

void
egfx_gpu_px_set_subviewport (egfx_gpu_px_t *g, int fb_w, int fb_h,
                             int vp_x, int vp_y)
{
	(void) g; (void) fb_w; (void) fb_h; (void) vp_x; (void) vp_y;
}

static void
d3d_px_draw (egfx_gpu_px_t *g, ID3D11RenderTargetView *rtv,
             int w, int h, const float clear_rgba[4])
{
	egfx_d3d_shared_t *sh = g->sh;
	d3d_setup_pass(sh, rtv, w, h, clear_rgba);
	if (g->srv) {
		int vx = 0, vy = 0, vpw = w, vph = h;
		egfx_px_compute_viewport(g->fit_mode, g->tex_w, g->tex_h,
		                         w, h, &vx, &vy, &vpw, &vph);
		D3D11_VIEWPORT vp = { (FLOAT) vx, (FLOAT) vy, (FLOAT) vpw, (FLOAT) vph, 0.0f, 1.0f };
		ID3D11DeviceContext_RSSetViewports(sh->ctx, 1, &vp);
		ID3D11SamplerState *samp = (g->filter_mode == EGFX_FILTER_NEAREST)
			? sh->nearest_samp : sh->linear_samp;
		ID3D11DeviceContext_VSSetShader(sh->ctx, sh->px_vs, NULL, 0);
		ID3D11DeviceContext_PSSetShader(sh->ctx, sh->px_fs, NULL, 0);
		ID3D11DeviceContext_PSSetShaderResources(sh->ctx, 0, 1, &g->srv);
		ID3D11DeviceContext_PSSetSamplers(sh->ctx, 0, 1, &samp);
		ID3D11DeviceContext_Draw(sh->ctx, 4, 0);
		ID3D11ShaderResourceView *null_srv = NULL;
		ID3D11DeviceContext_PSSetShaderResources(sh->ctx, 0, 1, &null_srv);
	}
	ID3D11DeviceContext_OMSetRenderTargets(sh->ctx, 0, NULL, NULL);
}

bool
egfx_gpu_px_render (egfx_gpu_px_t *g, int phys_w, int phys_h, const float clear_rgba[4])
{
	if (!g || !g->sc || phys_w <= 0 || phys_h <= 0)
		return false;
	EnterCriticalSection(&g->sh->ctx_mu);
	if (!d3d_ensure_sc_rtv(g->sh, g->sc, &g->sc_rtv, &g->sc_w, &g->sc_h, phys_w, phys_h)) {
		LeaveCriticalSection(&g->sh->ctx_mu);
		return false;
	}
	d3d_px_draw(g, g->sc_rtv, phys_w, phys_h, clear_rgba);
	HRESULT phr = IDXGISwapChain1_Present(g->sc, 0, 0);
	bool ok = SUCCEEDED(phr) && phr != DXGI_STATUS_OCCLUDED;
	if (FAILED(phr) && g->sc_rtv) {
		ID3D11RenderTargetView_Release(g->sc_rtv);
		g->sc_rtv = NULL;
		g->sc_w = g->sc_h = 0;
	}
	LeaveCriticalSection(&g->sh->ctx_mu);
	return ok;
}

bool
egfx_gpu_px_grab (egfx_gpu_px_t *g, int w, int h,
                  const float clear_rgba[4], uint8_t *dst_rgba)
{
	if (!g || !dst_rgba || w <= 0 || h <= 0)
		return false;
	EnterCriticalSection(&g->sh->ctx_mu);
	bool ok = d3d_grab_ensure(g->sh->dev, &g->grab, w, h);
	if (ok) {
		d3d_px_draw(g, g->grab.rtv, w, h, clear_rgba);
		ok = d3d_grab_readback(g->sh->ctx, &g->grab, w, h, dst_rgba);
	}
	LeaveCriticalSection(&g->sh->ctx_mu);
	return ok;
}

void
egfx_gpu_px_destroy (egfx_gpu_px_t *g)
{
	if (!g)
		return;
	EnterCriticalSection(&g->sh->ctx_mu);
	d3d_grab_release(&g->grab);
	if (g->srv)    ID3D11ShaderResourceView_Release(g->srv);
	if (g->tex)    ID3D11Texture2D_Release(g->tex);
	if (g->sc_rtv) ID3D11RenderTargetView_Release(g->sc_rtv);
	LeaveCriticalSection(&g->sh->ctx_mu);
	free(g);
}

/* -------------------------------------------------------------------------
   Direct3D 11 Backend for `egfx-2d' Provider
   ------------------------------------------------------------------------- */

typedef struct {
	float res[2];
	float scale;
	int32_t base_idx;
} d3d_d2_uniforms_t;

typedef struct {
	float rect[4];
	float clip[4];
	float res[2];
	float scale;
	float radius;
	float opacity;
	float angle;
	float pad[2];
} d3d_img_uniforms_t;

typedef struct {
	float res[2];
	float scale;
	int32_t base_idx;
} d3d_lbl_uniforms_t;

struct egfx_gpu_2d {
	egfx_d3d_shared_t *sh;
	IDXGISwapChain1 *sc;
	ID3D11RenderTargetView *sc_rtv;
	int sc_w, sc_h;

	ID3D11Texture2D *atlas_tex;
	ID3D11ShaderResourceView *atlas_srv;
	ID3D11Texture2D *img_texs[EGFX_D3D_IMG_SLOTS];
	ID3D11ShaderResourceView *img_srvs[EGFX_D3D_IMG_SLOTS];

	float *shapes_cpu;
	int shapes_count, shapes_cap;
	uint64_t shapes_gen, shapes_uploaded_gen;
	ID3D11Buffer *shape_buf;
	ID3D11ShaderResourceView *shape_srv;
	size_t shape_cap_f4;

	float *groups_cpu;
	int groups_count, groups_cap;
	uint64_t groups_gen, groups_uploaded_gen;
	ID3D11Buffer *group_buf;
	ID3D11ShaderResourceView *group_srv;
	size_t group_cap_f4;

	ID3D11Buffer *label_buf;
	ID3D11ShaderResourceView *label_srv;
	size_t label_cap_f4;
	int frame_label_count;
	int label_grow_hint;
	bool label_discard_pending;

	d3d_grab_t grab;
	bool in_frame;
	bool frame_offscreen;
	int bound_pipe;
};

static bool
d3d_ensure_atlas (egfx_gpu_2d_t *g)
{
	if (g->atlas_tex && g->atlas_srv)
		return true;
	D3D11_TEXTURE2D_DESC td;
	memset(&td, 0, sizeof td);
	td.Width = EGFX_D3D_ATLAS_SIZE;
	td.Height = EGFX_D3D_ATLAS_SIZE;
	td.MipLevels = 1;
	td.ArraySize = 1;
	td.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
	td.SampleDesc.Count = 1;
	td.Usage = D3D11_USAGE_DEFAULT;
	td.BindFlags = D3D11_BIND_SHADER_RESOURCE;
	if (FAILED(ID3D11Device_CreateTexture2D(g->sh->dev, &td, NULL, &g->atlas_tex)) || !g->atlas_tex)
		return false;
	if (FAILED(ID3D11Device_CreateShaderResourceView(
		    g->sh->dev, (ID3D11Resource *) g->atlas_tex, NULL, &g->atlas_srv)) || !g->atlas_srv) {
		ID3D11Texture2D_Release(g->atlas_tex);
		g->atlas_tex = NULL;
		return false;
	}
	return true;
}

egfx_gpu_2d_t *
egfx_gpu_2d_create (const egfx_gpu_desc_t *gpu)
{
	if (!gpu || gpu->api != EGFX_GPU_D3D11
	    || !gpu->d3d11_device || !gpu->d3d11_context || !gpu->dxgi_swapchain)
		return NULL;
	egfx_d3d_shared_t *sh = d3d_get_shared(
		(ID3D11Device *) gpu->d3d11_device,
		(ID3D11DeviceContext *) gpu->d3d11_context);
	if (!sh)
		return NULL;
	egfx_gpu_2d_t *g = calloc(1, sizeof *g);
	if (!g)
		return NULL;
	g->sh = sh;
	g->sc = (IDXGISwapChain1 *) gpu->dxgi_swapchain;
	float id_grp[8] = { 0.0f, 0.0f, 1.0f, 1.0f, 0.0f, 0.0f, 0.0f, 0.0f };
	egfx_gpu_2d_upload_groups(g, id_grp, 1);
	return g;
}

void
egfx_gpu_2d_resize (egfx_gpu_2d_t *g, int phys_w, int phys_h)
{
	(void) phys_w; (void) phys_h;
	if (!g)
		return;
	EnterCriticalSection(&g->sh->ctx_mu);
	if (g->sc_rtv) {
		ID3D11RenderTargetView_Release(g->sc_rtv);
		g->sc_rtv = NULL;
		g->sc_w = g->sc_h = 0;
	}
	LeaveCriticalSection(&g->sh->ctx_mu);
}

void
egfx_gpu_2d_set_subviewport (egfx_gpu_2d_t *g, int fb_w, int fb_h,
                             int vp_x, int vp_y)
{
	(void) g; (void) fb_w; (void) fb_h; (void) vp_x; (void) vp_y;
}

void
egfx_gpu_2d_upload_shapes (egfx_gpu_2d_t *g, const float *packed, int count)
{
	if (!g)
		return;
	if (count <= 0 || !packed) {
		g->shapes_count = 0;
		g->shapes_gen++;
		return;
	}
	if (count > g->shapes_cap) {
		int ncap = g->shapes_cap ? g->shapes_cap * 2 : 64;
		while (ncap < count) ncap *= 2;
		float *nb = realloc(g->shapes_cpu, (size_t) ncap * 36u * sizeof(float));
		if (!nb)
			return;
		g->shapes_cpu = nb;
		g->shapes_cap = ncap;
	}
	memcpy(g->shapes_cpu, packed, (size_t) count * 36u * sizeof(float));
	g->shapes_count = count;
	g->shapes_gen++;
}

void
egfx_gpu_2d_patch_shape_row (egfx_gpu_2d_t *g, int idx, const float row36[36])
{
	if (!g || !g->shapes_cpu || idx < 0 || idx >= g->shapes_count || !row36)
		return;
	memcpy(g->shapes_cpu + (size_t) idx * 36u, row36, 36u * sizeof(float));
	g->shapes_gen++;
}

void
egfx_gpu_2d_upload_groups (egfx_gpu_2d_t *g, const float *buf8, int count)
{
	if (!g || count <= 0 || !buf8)
		return;
	if (count > g->groups_cap) {
		int ncap = g->groups_cap ? g->groups_cap * 2 : 32;
		while (ncap < count) ncap *= 2;
		float *nb = realloc(g->groups_cpu, (size_t) ncap * 8u * sizeof(float));
		if (!nb)
			return;
		g->groups_cpu = nb;
		g->groups_cap = ncap;
	}
	memcpy(g->groups_cpu, buf8, (size_t) count * 8u * sizeof(float));
	g->groups_count = count;
	g->groups_gen++;
}

void
egfx_gpu_2d_atlas_reset (egfx_gpu_2d_t *g)
{
	if (!g)
		return;
	EnterCriticalSection(&g->sh->ctx_mu);
	if (g->atlas_srv) { ID3D11ShaderResourceView_Release(g->atlas_srv); g->atlas_srv = NULL; }
	if (g->atlas_tex) { ID3D11Texture2D_Release(g->atlas_tex); g->atlas_tex = NULL; }
	LeaveCriticalSection(&g->sh->ctx_mu);
}

void
egfx_gpu_2d_atlas_upload (egfx_gpu_2d_t *g, int x, int y, int w, int h,
                          const uint8_t *rgba)
{
	if (!g || !rgba || w <= 0 || h <= 0)
		return;
	EnterCriticalSection(&g->sh->ctx_mu);
	if (d3d_ensure_atlas(g)) {
		D3D11_BOX box = {
			(UINT) x, (UINT) y, 0,
			(UINT) (x + w), (UINT) (y + h), 1
		};
		ID3D11DeviceContext_UpdateSubresource(
			g->sh->ctx, (ID3D11Resource *) g->atlas_tex,
			0, &box, rgba, (UINT) w * 4u, 0);
	}
	LeaveCriticalSection(&g->sh->ctx_mu);
}

void
egfx_gpu_2d_reserve_labels (egfx_gpu_2d_t *g, int count)
{
	if (!g || count <= 0)
		return;
	if (count > g->label_grow_hint)
		g->label_grow_hint = count;
}

uint32_t
egfx_gpu_2d_img_create (egfx_gpu_2d_t *g, int w, int h, const uint8_t *rgba)
{
	if (!g || !rgba || w <= 0 || h <= 0)
		return 0;
	int slot = -1;
	for (int i = 0; i < EGFX_D3D_IMG_SLOTS; i++) {
		if (!g->img_texs[i]) {
			slot = i;
			break;
		}
	}
	if (slot < 0)
		return 0;
	D3D11_TEXTURE2D_DESC td;
	memset(&td, 0, sizeof td);
	td.Width = (UINT) w;
	td.Height = (UINT) h;
	td.MipLevels = 1;
	td.ArraySize = 1;
	td.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
	td.SampleDesc.Count = 1;
	td.Usage = D3D11_USAGE_IMMUTABLE;
	td.BindFlags = D3D11_BIND_SHADER_RESOURCE;
	D3D11_SUBRESOURCE_DATA init = { rgba, (UINT) w * 4u, 0 };
	ID3D11Texture2D *tex = NULL;
	ID3D11ShaderResourceView *srv = NULL;
	if (FAILED(ID3D11Device_CreateTexture2D(g->sh->dev, &td, &init, &tex)) || !tex)
		return 0;
	if (FAILED(ID3D11Device_CreateShaderResourceView(
		    g->sh->dev, (ID3D11Resource *) tex, NULL, &srv)) || !srv) {
		ID3D11Texture2D_Release(tex);
		return 0;
	}
	g->img_texs[slot] = tex;
	g->img_srvs[slot] = srv;
	return (uint32_t) (slot + 1);
}

void
egfx_gpu_2d_img_destroy (egfx_gpu_2d_t *g, uint32_t handle)
{
	if (!g || handle == 0 || handle > EGFX_D3D_IMG_SLOTS)
		return;
	int slot = (int) handle - 1;
	if (g->img_srvs[slot]) { ID3D11ShaderResourceView_Release(g->img_srvs[slot]); g->img_srvs[slot] = NULL; }
	if (g->img_texs[slot]) { ID3D11Texture2D_Release(g->img_texs[slot]); g->img_texs[slot] = NULL; }
}

bool
egfx_gpu_2d_begin_frame (egfx_gpu_2d_t *g, int phys_w, int phys_h,
                         const float clear_rgba[4], bool offscreen)
{
	if (!g || phys_w <= 0 || phys_h <= 0 || g->in_frame)
		return false;

	EnterCriticalSection(&g->sh->ctx_mu);
	ID3D11RenderTargetView *rtv = NULL;
	if (offscreen) {
		if (!d3d_grab_ensure(g->sh->dev, &g->grab, phys_w, phys_h)) {
			LeaveCriticalSection(&g->sh->ctx_mu);
			return false;
		}
		rtv = g->grab.rtv;
	} else {
		if (!g->sc || !d3d_ensure_sc_rtv(g->sh, g->sc, &g->sc_rtv, &g->sc_w, &g->sc_h,
		                                 phys_w, phys_h)) {
			LeaveCriticalSection(&g->sh->ctx_mu);
			return false;
		}
		rtv = g->sc_rtv;
	}

	/* Sync shape and group structured buffers if dirty. */
	if (g->shapes_count > 0 && g->shapes_cpu) {
		size_t need = (size_t) g->shapes_count * 9u;
		if (d3d_ensure_sbuf(g->sh->dev, &g->shape_buf, &g->shape_srv, &g->shape_cap_f4, need)
		    && g->shapes_uploaded_gen != g->shapes_gen) {
			d3d_upload_sbuf(g->sh->ctx, g->shape_buf, g->shapes_cpu,
			                (size_t) g->shapes_count * 36u * sizeof(float));
			g->shapes_uploaded_gen = g->shapes_gen;
		}
	}
	if (g->groups_count > 0 && g->groups_cpu) {
		size_t need = (size_t) g->groups_count * 2u;
		if (d3d_ensure_sbuf(g->sh->dev, &g->group_buf, &g->group_srv, &g->group_cap_f4, need)
		    && g->groups_uploaded_gen != g->groups_gen) {
			d3d_upload_sbuf(g->sh->ctx, g->group_buf, g->groups_cpu,
			                (size_t) g->groups_count * 8u * sizeof(float));
			g->groups_uploaded_gen = g->groups_gen;
		}
	}

	if (g->label_grow_hint > 0 || g->label_cap_f4 == 0) {
		int want_inst = g->label_grow_hint > EGFX_D3D_INIT_LABELS
			? g->label_grow_hint : EGFX_D3D_INIT_LABELS;
		d3d_ensure_sbuf(g->sh->dev, &g->label_buf, &g->label_srv,
		                &g->label_cap_f4, (size_t) want_inst * 4u);
	}

	d3d_setup_pass(g->sh, rtv, phys_w, phys_h, clear_rgba);
	g->in_frame = true;
	g->frame_offscreen = offscreen;
	g->frame_label_count = 0;
	g->label_discard_pending = true;
	g->bound_pipe = 0;
	return true;
}

void
egfx_gpu_2d_draw_shapes (egfx_gpu_2d_t *g, int phys_w, int phys_h,
                         float scale, int base_idx, int count)
{
	if (!g || !g->in_frame || count <= 0 || !g->shape_srv || !g->group_srv)
		return;
	egfx_d3d_shared_t *sh = g->sh;
	d3d_d2_uniforms_t u = { { (float) phys_w, (float) phys_h }, scale, base_idx };
	d3d_upload_cbuffer(sh->ctx, sh->cb_d2, &u, sizeof u);

	if (g->bound_pipe != 1) {
		ID3D11ShaderResourceView *vs_srvs[2] = { g->shape_srv, g->group_srv };
		ID3D11DeviceContext_VSSetShader(sh->ctx, sh->d2_vs, NULL, 0);
		ID3D11DeviceContext_PSSetShader(sh->ctx, sh->d2_fs, NULL, 0);
		ID3D11DeviceContext_VSSetConstantBuffers(sh->ctx, 0, 1, &sh->cb_d2);
		ID3D11DeviceContext_PSSetConstantBuffers(sh->ctx, 0, 1, &sh->cb_d2);
		ID3D11DeviceContext_VSSetShaderResources(sh->ctx, 0, 2, vs_srvs);
		g->bound_pipe = 1;
	}
	ID3D11DeviceContext_DrawInstanced(sh->ctx, 4, (UINT) count, 0, 0);
}

void
egfx_gpu_2d_draw_image (egfx_gpu_2d_t *g, uint32_t img_handle,
                        int phys_w, int phys_h, float scale,
                        const float rect[4], float radius,
                        float opacity, float angle, const float clip[4])
{
	if (!g || !g->in_frame || img_handle == 0 || img_handle > EGFX_D3D_IMG_SLOTS)
		return;
	ID3D11ShaderResourceView *srv = g->img_srvs[img_handle - 1];
	if (!srv)
		return;
	egfx_d3d_shared_t *sh = g->sh;
	d3d_img_uniforms_t u;
	memset(&u, 0, sizeof u);
	memcpy(u.rect, rect, 4u * sizeof(float));
	memcpy(u.clip, clip, 4u * sizeof(float));
	u.res[0] = (float) phys_w;
	u.res[1] = (float) phys_h;
	u.scale = scale;
	u.radius = radius;
	u.opacity = opacity;
	u.angle = angle;
	d3d_upload_cbuffer(sh->ctx, sh->cb_img, &u, sizeof u);

	if (g->bound_pipe != 2) {
		ID3D11DeviceContext_VSSetShader(sh->ctx, sh->img_vs, NULL, 0);
		ID3D11DeviceContext_PSSetShader(sh->ctx, sh->img_fs, NULL, 0);
		ID3D11DeviceContext_VSSetConstantBuffers(sh->ctx, 0, 1, &sh->cb_img);
		ID3D11DeviceContext_PSSetConstantBuffers(sh->ctx, 0, 1, &sh->cb_img);
		ID3D11DeviceContext_PSSetSamplers(sh->ctx, 0, 1, &sh->linear_samp);
		g->bound_pipe = 2;
	}
	ID3D11DeviceContext_PSSetShaderResources(sh->ctx, 0, 1, &srv);
	ID3D11DeviceContext_Draw(sh->ctx, 4, 0);
}

void
egfx_gpu_2d_draw_labels (egfx_gpu_2d_t *g, int phys_w, int phys_h,
                         float scale, const float *inst16, int count)
{
	if (!g || !g->in_frame || !g->atlas_srv || !inst16 || count <= 0)
		return;
	egfx_d3d_shared_t *sh = g->sh;
	int cap_inst = (int) (g->label_cap_f4 / 4u);
	if (g->frame_label_count + count > g->label_grow_hint)
		g->label_grow_hint = g->frame_label_count + count;

	if (g->bound_pipe == 3) {
		ID3D11ShaderResourceView *null_srv = NULL;
		ID3D11DeviceContext_VSSetShaderResources(sh->ctx, 0, 1, &null_srv);
	}

	if (count > cap_inst) {
		if (!d3d_ensure_sbuf(sh->dev, &g->label_buf, &g->label_srv,
		                     &g->label_cap_f4, (size_t) count * 4u))
			return;
		cap_inst = (int) (g->label_cap_f4 / 4u);
		g->frame_label_count = 0;
		g->label_discard_pending = true;
	}

	int base = 0;
	D3D11_MAPPED_SUBRESOURCE m;
	bool mapped = false;
	if (!g->label_discard_pending && g->frame_label_count + count <= cap_inst) {
		if (SUCCEEDED(ID3D11DeviceContext_Map(
			    sh->ctx, (ID3D11Resource *) g->label_buf,
			    0, D3D11_MAP_WRITE_NO_OVERWRITE, 0, &m))) {
			base = g->frame_label_count;
			memcpy((float *) m.pData + (size_t) base * 16u,
			       inst16, (size_t) count * 16u * sizeof(float));
			ID3D11DeviceContext_Unmap(sh->ctx, (ID3D11Resource *) g->label_buf, 0);
			g->frame_label_count = base + count;
			mapped = true;
		}
	}
	if (!mapped) {
		if (FAILED(ID3D11DeviceContext_Map(
			    sh->ctx, (ID3D11Resource *) g->label_buf,
			    0, D3D11_MAP_WRITE_DISCARD, 0, &m)))
			return;
		base = 0;
		memcpy(m.pData, inst16, (size_t) count * 16u * sizeof(float));
		ID3D11DeviceContext_Unmap(sh->ctx, (ID3D11Resource *) g->label_buf, 0);
		g->frame_label_count = count;
		g->label_discard_pending = false;
	}

	d3d_lbl_uniforms_t u = { { (float) phys_w, (float) phys_h }, scale, base };
	d3d_upload_cbuffer(sh->ctx, sh->cb_lbl, &u, sizeof u);

	if (g->bound_pipe != 3) {
		ID3D11DeviceContext_VSSetShader(sh->ctx, sh->lbl_vs, NULL, 0);
		ID3D11DeviceContext_PSSetShader(sh->ctx, sh->lbl_fs, NULL, 0);
		ID3D11DeviceContext_VSSetConstantBuffers(sh->ctx, 0, 1, &sh->cb_lbl);
		ID3D11DeviceContext_PSSetShaderResources(sh->ctx, 1, 1, &g->atlas_srv);
		ID3D11DeviceContext_PSSetSamplers(sh->ctx, 0, 1, &sh->linear_samp);
		g->bound_pipe = 3;
	}
	ID3D11DeviceContext_VSSetShaderResources(sh->ctx, 0, 1, &g->label_srv);
	ID3D11DeviceContext_DrawInstanced(sh->ctx, 4, (UINT) count, 0, 0);
}

bool
egfx_gpu_2d_end_frame (egfx_gpu_2d_t *g, uint8_t *grab_dst_rgba,
                       int grab_w, int grab_h)
{
	if (!g || !g->in_frame)
		return false;
	bool offscreen = g->frame_offscreen;
	g->in_frame = false;
	g->bound_pipe = 0;
	ID3D11ShaderResourceView *nulls[3] = { NULL, NULL, NULL };
	ID3D11DeviceContext_VSSetShaderResources(g->sh->ctx, 0, 2, nulls);
	ID3D11DeviceContext_PSSetShaderResources(g->sh->ctx, 0, 3, nulls);
	ID3D11DeviceContext_OMSetRenderTargets(g->sh->ctx, 0, NULL, NULL);

	bool ok = false;
	if (offscreen) {
		if (grab_dst_rgba && grab_w > 0 && grab_h > 0
		    && grab_w <= g->grab.w && grab_h <= g->grab.h)
			ok = d3d_grab_readback(g->sh->ctx, &g->grab, grab_w, grab_h, grab_dst_rgba);
	} else if (g->sc) {
		HRESULT phr = IDXGISwapChain1_Present(g->sc, 0, 0);
		ok = SUCCEEDED(phr) && phr != DXGI_STATUS_OCCLUDED;
		if (FAILED(phr) && g->sc_rtv) {
			ID3D11RenderTargetView_Release(g->sc_rtv);
			g->sc_rtv = NULL;
			g->sc_w = g->sc_h = 0;
		}
	}
	LeaveCriticalSection(&g->sh->ctx_mu);
	return ok;
}

void
egfx_gpu_2d_destroy (egfx_gpu_2d_t *g)
{
	if (!g)
		return;
	EnterCriticalSection(&g->sh->ctx_mu);
	d3d_grab_release(&g->grab);
	if (g->sc_rtv)    ID3D11RenderTargetView_Release(g->sc_rtv);
	if (g->atlas_srv) ID3D11ShaderResourceView_Release(g->atlas_srv);
	if (g->atlas_tex) ID3D11Texture2D_Release(g->atlas_tex);
	for (int i = 0; i < EGFX_D3D_IMG_SLOTS; i++) {
		if (g->img_srvs[i]) ID3D11ShaderResourceView_Release(g->img_srvs[i]);
		if (g->img_texs[i]) ID3D11Texture2D_Release(g->img_texs[i]);
	}
	if (g->shape_srv) ID3D11ShaderResourceView_Release(g->shape_srv);
	if (g->shape_buf) ID3D11Buffer_Release(g->shape_buf);
	if (g->group_srv) ID3D11ShaderResourceView_Release(g->group_srv);
	if (g->group_buf) ID3D11Buffer_Release(g->group_buf);
	if (g->label_srv) ID3D11ShaderResourceView_Release(g->label_srv);
	if (g->label_buf) ID3D11Buffer_Release(g->label_buf);
	LeaveCriticalSection(&g->sh->ctx_mu);
	free(g->shapes_cpu);
	free(g->groups_cpu);
	free(g);
}
