/* egfx_text_win32.cpp --- Native DirectWrite + Direct2D + WIC provider  -*- c++ -*-

   Compiled with -fno-exceptions -fno-rtti and zero STL headers so the object
   carries zero libstdc++ dependency and links cleanly with MinGW gcc.
   Dynamically loads dwrite.dll and d2d1.dll at runtime so the module loads
   cleanly even on minimal Windows Server images.

   Supports:
   - Comma-separated Emacs font stacks ("Primary, Fallback@scale") with
     automatic CJK family range mapping and system font fallback
   - Exact DirectWrite baseline metrics (ascent / descent / width / height)
   - Crisp grayscale antialiasing + full-color Segoe UI Emoji preservation
   - WIC decoding for PNG/JPEG/GIF/TIFF/BMP/WebP with EGFX_IMAGE_MAX_DIM
     downsampling via IWICBitmapScaler

   Copyright (C) 2026  ETAF contributors
   SPDX-License-Identifier: GPL-3.0-or-later */

#ifndef _WIN32_WINNT
#  define _WIN32_WINNT 0x0601
#endif
#ifndef WIN32_LEAN_AND_MEAN
#  define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#  define NOMINMAX
#endif

#include <windows.h>
#include <objbase.h>
#include <d2d1.h>
#include <dwrite.h>
#include <wincodec.h>

#include <math.h>
#include <stdlib.h>
#include <string.h>

extern "C" {
#include "egfx_providers_internal.h"
}

/* Color font draw flag (Windows 8.1+); defined locally for older MinGW headers. */
#define EGFX_D2D1_DRAW_TEXT_ENABLE_COLOR_FONT ((D2D1_DRAW_TEXT_OPTIONS) 0x00000004u)
#ifndef LOAD_LIBRARY_SEARCH_SYSTEM32
#  define LOAD_LIBRARY_SEARCH_SYSTEM32 0x00000800
#endif
#define W32_FMT_CACHE_CAP 32

/* Explicit GUID definitions avoid external -luuid version variance across MinGW builds. */
static const GUID k_iid_dwrite_factory =
	{ 0xb859ee5a, 0xd838, 0x4b5b, { 0xa2, 0xe8, 0x1a, 0xdc, 0x7d, 0x93, 0xdb, 0x48 } };
static const GUID k_iid_d2d1_factory =
	{ 0x06152247, 0x6f50, 0x465a, { 0x92, 0x45, 0x11, 0x8b, 0xfd, 0x3b, 0x60, 0x07 } };
static const GUID k_clsid_wic_factory =
	{ 0xcacaf262, 0x9370, 0x4615, { 0xa1, 0x3b, 0x9f, 0x55, 0x39, 0xda, 0x4c, 0x0a } };
static const GUID k_iid_wic_factory =
	{ 0xec5ec8a9, 0xc395, 0x4314, { 0x9c, 0x77, 0x54, 0xd7, 0xa9, 0x35, 0xff, 0x70 } };
static const GUID k_wic_fmt_pbgra32 =
	{ 0x6fddc324, 0x4e03, 0x4bfe, { 0xb1, 0x85, 0x3d, 0x77, 0x76, 0x8d, 0xc9, 0x10 } };
static const GUID k_wic_fmt_rgba32 =
	{ 0xf5c7ad2d, 0x6a8d, 0x43dd, { 0xa7, 0xa8, 0xa2, 0x99, 0x35, 0x26, 0x1a, 0xe9 } };

typedef HRESULT (WINAPI *pfn_dwrite_create_factory)(
	DWRITE_FACTORY_TYPE, REFIID, IUnknown **);
typedef HRESULT (WINAPI *pfn_d2d1_create_factory)(
	D2D1_FACTORY_TYPE, REFIID, const D2D1_FACTORY_OPTIONS *, void **);

struct w32_fmt_entry_t {
	char family_key[EGFX_FONT_SPEC_CAP];
	float size_px;
	uint32_t flags;
	WCHAR secondary[128];
	WCHAR symbol[128];
	float primary_scale;
	float secondary_scale;
	float symbol_scale;
	float primary_em_ratio;   /* (ascent + descent) / designUnitsPerEm */
	float primary_asc_ratio;  /* ascent / designUnitsPerEm */
	bool want_tabular;
	bool synth_semibold;
	IDWriteTextFormat *fmt;
	uint64_t lru;
};

struct w32_tls_t {
	IWICImagingFactory *wic;
	IWICBitmap *scratch_bmp;
	ID2D1RenderTarget *scratch_rt;
	ID2D1SolidColorBrush *scratch_brush;
	int scratch_w;
	int scratch_h;
	bool com_owned;
	bool is_main_thread;
};

struct w32_media_t {
	CRITICAL_SECTION text_mu;
	DWORD com_tls;
	bool once_done;
	HMODULE mod_dwrite;
	HMODULE mod_d2d1;
	IDWriteFactory *dwrite;
	IDWriteFontCollection *sys_coll;
	IDWriteRenderingParams *render_params_1x;
	IDWriteRenderingParams *render_params_hi;
	ID2D1Factory *d2d;

	/* Cached IDWriteTextFormat entries (guarded by text_mu). */
	w32_fmt_entry_t fmt_cache[W32_FMT_CACHE_CAP];
	uint64_t fmt_clock;
};

static INIT_ONCE g_w32_once = INIT_ONCE_STATIC_INIT;
static w32_media_t g_w32;
static DWORD g_w32_main_tid = 0;

extern "C" void
egfx_text_platform_init (void)
{
	g_w32_main_tid = GetCurrentThreadId();
}

extern "C" void
egfx_text_thread_cleanup (void)
{
	if (!g_w32.once_done || g_w32.com_tls == TLS_OUT_OF_INDEXES)
		return;
	w32_tls_t *tls = (w32_tls_t *) TlsGetValue(g_w32.com_tls);
	if (!tls)
		return;
	TlsSetValue(g_w32.com_tls, NULL);
	if (tls->scratch_brush) { tls->scratch_brush->Release(); tls->scratch_brush = NULL; }
	if (tls->scratch_rt)    { tls->scratch_rt->Release();    tls->scratch_rt = NULL; }
	if (tls->scratch_bmp)   { tls->scratch_bmp->Release();   tls->scratch_bmp = NULL; }
	if (tls->wic)           { tls->wic->Release();           tls->wic = NULL; }
	if (tls->com_owned && !tls->is_main_thread)
		CoUninitialize();
	free(tls);
}

static BOOL CALLBACK
w32_dwrite_once_init (PINIT_ONCE once, PVOID param, PVOID *ctx)
{
	(void) once; (void) param; (void) ctx;
	InitializeCriticalSection(&g_w32.text_mu);
	g_w32.com_tls = TlsAlloc();
	g_w32.once_done = true;

	/* DirectWrite and Direct2D use pure DLL factory entry points and do NOT
	   touch COM; keep them completely decoupled from CoInitializeEx so calling
	   `egfx_text_measure' on Emacs's Lisp thread never mutates thread COM mode. */
	g_w32.mod_dwrite = LoadLibraryExA("dwrite.dll", NULL, LOAD_LIBRARY_SEARCH_SYSTEM32);
	if (!g_w32.mod_dwrite)
		g_w32.mod_dwrite = LoadLibraryA("dwrite.dll");
	if (g_w32.mod_dwrite) {
		pfn_dwrite_create_factory fn = (pfn_dwrite_create_factory) (void *)
			GetProcAddress(g_w32.mod_dwrite, "DWriteCreateFactory");
		if (fn) {
			IUnknown *unk = NULL;
			if (SUCCEEDED(fn(DWRITE_FACTORY_TYPE_SHARED, k_iid_dwrite_factory, &unk)) && unk) {
				g_w32.dwrite = (IDWriteFactory *) unk;
				g_w32.dwrite->GetSystemFontCollection(&g_w32.sys_coll, FALSE);
				/* Balanced perceptual sRGB coverage (gamma 1.45) prevents thin washed-out
				   light text on dark themes while keeping dark text on light themes crisp. */
				g_w32.dwrite->CreateCustomRenderingParams(
					1.45f, 0.2f, 0.0f,
					DWRITE_PIXEL_GEOMETRY_FLAT,
					DWRITE_RENDERING_MODE_NATURAL,
					&g_w32.render_params_1x);
				g_w32.dwrite->CreateCustomRenderingParams(
					1.45f, 0.2f, 0.0f,
					DWRITE_PIXEL_GEOMETRY_FLAT,
					DWRITE_RENDERING_MODE_NATURAL_SYMMETRIC,
					&g_w32.render_params_hi);
			}
		}
	}

	g_w32.mod_d2d1 = LoadLibraryExA("d2d1.dll", NULL, LOAD_LIBRARY_SEARCH_SYSTEM32);
	if (!g_w32.mod_d2d1)
		g_w32.mod_d2d1 = LoadLibraryA("d2d1.dll");
	if (g_w32.mod_d2d1) {
		pfn_d2d1_create_factory fn = (pfn_d2d1_create_factory) (void *)
			GetProcAddress(g_w32.mod_d2d1, "D2D1CreateFactory");
		if (fn) {
			D2D1_FACTORY_OPTIONS opts;
			opts.debugLevel = D2D1_DEBUG_LEVEL_NONE;
			fn(D2D1_FACTORY_TYPE_MULTI_THREADED, k_iid_d2d1_factory,
			   &opts, (void **) &g_w32.d2d);
		}
	}
	return TRUE;
}

static w32_tls_t *
w32_ensure_tls_wic (void)
{
	if (g_w32.com_tls == TLS_OUT_OF_INDEXES)
		return NULL;
	w32_tls_t *tls = (w32_tls_t *) TlsGetValue(g_w32.com_tls);
	if (tls)
		return tls->wic ? tls : NULL;

	tls = (w32_tls_t *) calloc(1, sizeof *tls);
	if (!tls)
		return NULL;

	/* Emacs's Lisp thread (recorded in `egfx_text_platform_init' during
	   `emacs_module_init') must use STA so subsequent in-process STA consumers
	   such as Edge WebView2 (`egfx-browser') never hit RPC_E_CHANGED_MODE
	   (0x80010106).  All background render worker threads have no Win32 message
	   pump and must use MTA (never `IsGUIThread', which turns true once GDI/D2D
	   touches win32u and would wrongly claim APTTYPE_MAINSTA on a worker). */
	DWORD tid = GetCurrentThreadId();
	bool is_main = (g_w32_main_tid != 0 && tid == g_w32_main_tid);
	DWORD coinit = is_main ? COINIT_APARTMENTTHREADED : COINIT_MULTITHREADED;
	HRESULT hr = CoInitializeEx(NULL, coinit);
	if (SUCCEEDED(hr)) {
		tls->com_owned = true;
	} else if (hr == RPC_E_CHANGED_MODE) {
		tls->com_owned = false;
	} else {
		free(tls);
		return NULL;
	}
	tls->is_main_thread = is_main;

	HRESULT whr = CoCreateInstance(k_clsid_wic_factory, NULL, CLSCTX_INPROC_SERVER,
	                               k_iid_wic_factory, (void **) &tls->wic);
	if (FAILED(whr) || !tls->wic) {
		tls->wic = NULL;
		if (tls->com_owned && !tls->is_main_thread)
			CoUninitialize();
		free(tls);
		return NULL;
	}

	if (!TlsSetValue(g_w32.com_tls, tls)) {
		tls->wic->Release();
		if (tls->com_owned && !tls->is_main_thread)
			CoUninitialize();
		free(tls);
		return NULL;
	}
	return tls;
}

static int
w32_utf8_to_wide (const char *utf8, WCHAR *out, int out_cap)
{
	if (!utf8 || !utf8[0] || !out || out_cap <= 0)
		return 0;
	int n = MultiByteToWideChar(CP_UTF8, 0, utf8, -1, out, out_cap);
	return n > 0 ? (n - 1) : 0;
}

static WCHAR *
w32_utf8_to_wide_alloc (const char *utf8, UINT32 *out_len)
{
	if (!utf8 || !utf8[0])
		return NULL;
	int needed = MultiByteToWideChar(CP_UTF8, 0, utf8, -1, NULL, 0);
	if (needed <= 1)
		return NULL;
	WCHAR *buf = (WCHAR *) malloc((size_t) needed * sizeof(WCHAR));
	if (!buf)
		return NULL;
	int written = MultiByteToWideChar(CP_UTF8, 0, utf8, -1, buf, needed);
	if (written <= 1) {
		free(buf);
		return NULL;
	}
	if (out_len)
		*out_len = (UINT32) (written - 1);
	return buf;
}

static bool
w32_family_exists (IDWriteFontCollection *coll, const WCHAR *wname)
{
	if (!coll || !wname || !wname[0])
		return false;
	UINT32 idx = 0;
	BOOL exists = FALSE;
	return SUCCEEDED(coll->FindFamilyName(wname, &idx, &exists)) && exists;
}

static bool
w32_family_has_char (IDWriteFontCollection *coll, const WCHAR *wname, UINT32 ch)
{
	if (!coll || !wname || !wname[0])
		return false;
	UINT32 idx = 0;
	BOOL exists = FALSE;
	if (FAILED(coll->FindFamilyName(wname, &idx, &exists)) || !exists)
		return false;
	IDWriteFontFamily *fam = NULL;
	if (FAILED(coll->GetFontFamily(idx, &fam)) || !fam)
		return false;
	IDWriteFont *font = NULL;
	BOOL has = FALSE;
	if (SUCCEEDED(fam->GetFirstMatchingFont(
		              DWRITE_FONT_WEIGHT_NORMAL,
		              DWRITE_FONT_STRETCH_NORMAL,
		              DWRITE_FONT_STYLE_NORMAL, &font)) && font) {
		if (FAILED(font->HasCharacter(ch, &has)))
			has = FALSE;
		font->Release();
	}
	fam->Release();
	return has != FALSE;
}

static bool
w32_family_query_metrics (IDWriteFontCollection *coll, const WCHAR *wname,
                          DWRITE_FONT_WEIGHT req_weight, DWRITE_FONT_STYLE req_style,
                          float *out_asc_ratio, float *out_em_ratio,
                          bool *out_needs_synth_semibold)
{
	if (!coll || !wname || !wname[0])
		return false;
	UINT32 idx = 0;
	BOOL exists = FALSE;
	if (FAILED(coll->FindFamilyName(wname, &idx, &exists)) || !exists)
		return false;
	IDWriteFontFamily *fam = NULL;
	if (FAILED(coll->GetFontFamily(idx, &fam)) || !fam)
		return false;
	IDWriteFont *font = NULL;
	bool ok = false;
	if (SUCCEEDED(fam->GetFirstMatchingFont(
		              req_weight, DWRITE_FONT_STRETCH_NORMAL, req_style, &font)) && font) {
		DWRITE_FONT_METRICS fm;
		memset(&fm, 0, sizeof fm);
		font->GetMetrics(&fm);
		if (fm.designUnitsPerEm > 0) {
			float inv = 1.0f / (float) fm.designUnitsPerEm;
			if (out_asc_ratio) *out_asc_ratio = (float) fm.ascent * inv;
			if (out_em_ratio) *out_em_ratio = (float) (fm.ascent + fm.descent) * inv;
			ok = true;
		}
		if (out_needs_synth_semibold && req_weight == DWRITE_FONT_WEIGHT_SEMI_BOLD)
			*out_needs_synth_semibold = ((int) font->GetWeight() < 550);
		font->Release();
	}
	fam->Release();
	return ok;
}

extern "C" bool
egfx_text_font_available (const char *family)
{
	if (!family || !family[0])
		return false;
	if (strcmp(family, "-apple-system") == 0
	    || strcmp(family, "BlinkMacSystemFont") == 0
	    || strcmp(family, "SF Pro") == 0
	    || strcmp(family, "SF Pro Text") == 0
	    || strcmp(family, "SF Pro Display") == 0
	    || strcmp(family, "PingFang SC") == 0)
		return false;
	if (egfx_font_is_mono_alias(family)
	    || egfx_font_is_serif_alias(family)
	    || egfx_font_is_sans_alias(family))
		return true;
	InitOnceExecuteOnce(&g_w32_once, w32_dwrite_once_init, NULL, NULL);
	if (!g_w32.sys_coll)
		return false;
	WCHAR wname[128] = { 0 };
	w32_utf8_to_wide(family, wname, 128);
	return wname[0] && w32_family_exists(g_w32.sys_coll, wname);
}

static void
w32_resolve_font_entry (const char *name, WCHAR *out, int cap)
{
	if (egfx_font_is_mono_alias(name)) {
		wcsncpy(out, L"Consolas", (size_t) cap - 1);
		out[cap - 1] = L'\0';
	} else if (egfx_font_is_serif_alias(name)) {
		wcsncpy(out, L"Georgia", (size_t) cap - 1);
		out[cap - 1] = L'\0';
	} else if (egfx_font_is_sans_alias(name)) {
		wcsncpy(out, L"Segoe UI", (size_t) cap - 1);
		out[cap - 1] = L'\0';
	} else {
		w32_utf8_to_wide(name, out, cap);
	}
}

static uint32_t
w32_decode_utf16 (const WCHAR *wstr, UINT32 wlen, UINT32 i, UINT32 *out_units)
{
	WCHAR hi = wstr[i];
	if (hi >= 0xD800u && hi <= 0xDBFFu && (i + 1u) < wlen) {
		WCHAR lo = wstr[i + 1u];
		if (lo >= 0xDC00u && lo <= 0xDFFFu) {
			*out_units = 2u;
			return 0x10000u + (((uint32_t) (hi - 0xD800u) << 10)
			                   | (uint32_t) (lo - 0xDC00u));
		}
	}
	*out_units = 1u;
	return (uint32_t) hi;
}

static bool
w32_is_symbol_bmp (WCHAR ch)
{
	return (ch >= 0x2000u && ch <= 0x27BFu)
		|| (ch >= 0x2900u && ch <= 0x2BFFu);
}

static w32_fmt_entry_t *
w32_get_cached_format_locked (const char *family, float sz, uint32_t flags)
{
	const char *fkey = (family && family[0]) ? family : "";
	size_t flen = strlen(fkey);
	bool cacheable = (flen < sizeof(g_w32.fmt_cache[0].family_key));
	uint32_t style_flags = flags & (EGFX_TEXT_BOLD | EGFX_TEXT_SEMIBOLD | EGFX_TEXT_ITALIC);
	uint64_t tick = ++g_w32.fmt_clock;

	int victim = 0;
	uint64_t oldest = ~0ULL;
	for (int i = 0; i < W32_FMT_CACHE_CAP; i++) {
		w32_fmt_entry_t *e = &g_w32.fmt_cache[i];
		if (cacheable && e->fmt && e->flags == style_flags && fabsf(e->size_px - sz) < 0.01f
		    && strcmp(e->family_key, fkey) == 0) {
			e->lru = tick;
			return e;
		}
		if (!e->fmt) {
			victim = i;
			oldest = 0;
		} else if (e->lru < oldest) {
			oldest = e->lru;
			victim = i;
		}
	}

	egfx_font_entry_t stack[EGFX_FONT_STACK_MAX];
	int nstack = egfx_font_stack_parse(family, stack, EGFX_FONT_STACK_MAX);
	IDWriteFontCollection *sys_coll = g_w32.sys_coll;

	bool want_tabular = false;
	for (int i = 0; i < nstack; i++) {
		if (egfx_font_is_tabular_alias(stack[i].name)) {
			want_tabular = true;
			break;
		}
	}

	WCHAR primary[128] = L"Segoe UI";
	float primary_scale = 1.0f;
	int primary_idx = -1;
	for (int i = 0; i < nstack; i++) {
		/* Skip uninstalled explicit Apple UI names so explicit cross-platform
		   candidates like "Segoe UI Variable" or "Inter" win before generic
		   system fallback. */
		bool apple_only = (strcmp(stack[i].name, "-apple-system") == 0
		                   || strcmp(stack[i].name, "BlinkMacSystemFont") == 0
		                   || strcmp(stack[i].name, "SF Pro") == 0
		                   || strcmp(stack[i].name, "SF Pro Text") == 0
		                   || strcmp(stack[i].name, "SF Pro Display") == 0);
		if (apple_only && (i + 1) < nstack) {
			WCHAR raw_apple[128] = { 0 };
			w32_utf8_to_wide(stack[i].name, raw_apple, 128);
			if (!sys_coll || !w32_family_exists(sys_coll, raw_apple))
				continue;
		}
		WCHAR cand[128] = { 0 };
		w32_resolve_font_entry(stack[i].name, cand, 128);
		if (cand[0] && (!sys_coll || w32_family_exists(sys_coll, cand))) {
			wcsncpy(primary, cand, 127);
			primary[127] = L'\0';
			primary_scale = stack[i].scale;
			primary_idx = i;
			break;
		}
	}
	if (primary_idx < 0 && sys_coll && !w32_family_exists(sys_coll, primary)) {
		static const WCHAR *const k_fallbacks[] = {
			L"Arial", L"Tahoma", L"DejaVu Sans", L"Consolas"
		};
		bool found = false;
		for (size_t i = 0; i < sizeof(k_fallbacks) / sizeof(k_fallbacks[0]); i++) {
			if (w32_family_exists(sys_coll, k_fallbacks[i])) {
				wcsncpy(primary, k_fallbacks[i], 127);
				primary[127] = L'\0';
				found = true;
				break;
			}
		}
		if (!found && sys_coll->GetFontFamilyCount() > 0) {
			IDWriteFontFamily *fam = NULL;
			if (SUCCEEDED(sys_coll->GetFontFamily(0, &fam)) && fam) {
				IDWriteLocalizedStrings *names = NULL;
				if (SUCCEEDED(fam->GetFamilyNames(&names)) && names) {
					if (names->GetCount() > 0)
						names->GetString(0, primary, 127);
					names->Release();
				}
				fam->Release();
			}
		}
	}

	/* Select CJK secondary family ONLY when `primary' does not itself cover
	   Unified Han Ideographs (`永' U+6C38), scanning specifically for the first
	   installed family in `stack' that actually contains Han glyphs (so a 2nd
	   Latin fallback like "Segoe UI" or "JetBrains Mono" never hijacks the CJK
	   slot, and CJK-capable primary fonts like "Sarasa Mono SC" keep their own
	   glyphs). */
	bool primary_has_cjk = sys_coll && w32_family_has_char(sys_coll, primary, 0x6C38u);
	WCHAR secondary[128] = { 0 };
	float secondary_scale = 1.0f;
	int secondary_idx = -1;
	if (!primary_has_cjk) {
		for (int i = (primary_idx >= 0 ? primary_idx + 1 : 1); i < nstack; i++) {
			WCHAR cand[128] = { 0 };
			w32_resolve_font_entry(stack[i].name, cand, 128);
			if (cand[0] && (!sys_coll || w32_family_has_char(sys_coll, cand, 0x6C38u))) {
				wcsncpy(secondary, cand, 127);
				secondary[127] = L'\0';
				secondary_scale = stack[i].scale;
				secondary_idx = i;
				break;
			}
		}
	}

	WCHAR symbol[128] = { 0 };
	float symbol_scale = 1.0f;
	for (int i = (primary_idx >= 0 ? primary_idx + 1 : 1); i < nstack; i++) {
		if (i == secondary_idx)
			continue;
		WCHAR cand[128] = { 0 };
		w32_resolve_font_entry(stack[i].name, cand, 128);
		if (cand[0] && (!sys_coll || w32_family_has_char(sys_coll, cand, 0x2191u /* '↑' */))) {
			wcsncpy(symbol, cand, 127);
			symbol[127] = L'\0';
			symbol_scale = stack[i].scale;
			break;
		}
	}

	DWRITE_FONT_WEIGHT weight = DWRITE_FONT_WEIGHT_NORMAL;
	if (style_flags & EGFX_TEXT_BOLD)
		weight = DWRITE_FONT_WEIGHT_BOLD;
	else if (style_flags & EGFX_TEXT_SEMIBOLD)
		weight = DWRITE_FONT_WEIGHT_SEMI_BOLD;
	DWRITE_FONT_STYLE style = (style_flags & EGFX_TEXT_ITALIC)
		? DWRITE_FONT_STYLE_ITALIC : DWRITE_FONT_STYLE_NORMAL;

	IDWriteTextFormat *fmt = NULL;
	HRESULT hr = g_w32.dwrite->CreateTextFormat(
		primary, NULL, weight, style, DWRITE_FONT_STRETCH_NORMAL,
		sz * primary_scale, L"", &fmt);
	if (FAILED(hr) || !fmt)
		return NULL;
	fmt->SetWordWrapping(DWRITE_WORD_WRAPPING_NO_WRAP);

	float asc_ratio = 0.88f, em_ratio = 1.12f;
	bool prim_synth_sb = false, sec_synth_sb = false;
	if (sys_coll) {
		w32_family_query_metrics(sys_coll, primary, weight, style,
		                         &asc_ratio, &em_ratio, &prim_synth_sb);
		if (secondary[0])
			w32_family_query_metrics(sys_coll, secondary, weight, style,
			                         NULL, NULL, &sec_synth_sb);
	}

	w32_fmt_entry_t *dst = &g_w32.fmt_cache[victim];
	if (dst->fmt)
		dst->fmt->Release();
	memset(dst, 0, sizeof *dst);
	if (cacheable) {
		memcpy(dst->family_key, fkey, flen);
		dst->family_key[flen] = '\0';
	}
	dst->size_px = sz;
	dst->flags = style_flags;
	wcsncpy(dst->secondary, secondary, 127);
	dst->secondary[127] = L'\0';
	wcsncpy(dst->symbol, symbol, 127);
	dst->symbol[127] = L'\0';
	dst->primary_scale = primary_scale;
	dst->secondary_scale = secondary_scale;
	dst->symbol_scale = symbol_scale;
	dst->primary_asc_ratio = asc_ratio;
	dst->primary_em_ratio = em_ratio;
	dst->want_tabular = want_tabular;
	dst->synth_semibold = (style_flags & EGFX_TEXT_SEMIBOLD)
		&& (prim_synth_sb || sec_synth_sb);
	dst->fmt = fmt;
	dst->lru = tick;
	return dst;
}

static IDWriteTextLayout *
w32_create_layout_locked (const char *utf8, float size_px,
                          const char *family, uint32_t flags,
                          const w32_fmt_entry_t **out_fe)
{
	if (out_fe) *out_fe = NULL;
	if (!g_w32.dwrite || !utf8 || !utf8[0])
		return NULL;

	float sz = size_px > 4.0f ? size_px : 4.0f;
	w32_fmt_entry_t *fe = w32_get_cached_format_locked(family, sz, flags);
	if (!fe || !fe->fmt)
		return NULL;
	if (out_fe) *out_fe = fe;

	UINT32 wlen = 0;
	WCHAR *wstr = w32_utf8_to_wide_alloc(utf8, &wlen);
	if (!wstr)
		return NULL;

	IDWriteTextLayout *layout = NULL;
	HRESULT hr = g_w32.dwrite->CreateTextLayout(wstr, wlen, fe->fmt, 100000.0f, 10000.0f, &layout);

	if (SUCCEEDED(hr) && layout) {
		if (fe->want_tabular && wlen > 0) {
			IDWriteTypography *typo = NULL;
			if (SUCCEEDED(g_w32.dwrite->CreateTypography(&typo)) && typo) {
				DWRITE_FONT_FEATURE feat = { DWRITE_FONT_FEATURE_TAG_TABULAR_FIGURES, 1u };
				if (SUCCEEDED(typo->AddFontFeature(feat))) {
					DWRITE_TEXT_RANGE all_r = { 0u, wlen };
					layout->SetTypography(typo, all_r);
				}
				typo->Release();
			}
		}
		if (fe->secondary[0] || fe->symbol[0]) {
			UINT32 i = 0;
			while (i < wlen) {
				UINT32 step = 1u;
				uint32_t cp = w32_decode_utf16(wstr, wlen, i, &step);
				if (fe->secondary[0] && egfx_codepoint_is_cjk(cp)) {
					UINT32 start = i;
					i += step;
					while (i < wlen) {
						UINT32 s2 = 1u;
						uint32_t cp2 = w32_decode_utf16(wstr, wlen, i, &s2);
						if (!egfx_codepoint_is_cjk(cp2))
							break;
						i += s2;
					}
					DWRITE_TEXT_RANGE range = { start, i - start };
					layout->SetFontFamilyName(fe->secondary, range);
					if (fabsf(fe->secondary_scale - fe->primary_scale) > 0.01f)
						layout->SetFontSize(sz * fe->secondary_scale, range);
				} else if (fe->symbol[0] && step == 1u && w32_is_symbol_bmp(wstr[i])
				           && (i + 1 >= wlen || wstr[i + 1] != 0xFE0Fu)) {
					UINT32 start = i;
					while (i < wlen && w32_is_symbol_bmp(wstr[i])
					       && (i + 1 >= wlen || wstr[i + 1] != 0xFE0Fu))
						i++;
					DWRITE_TEXT_RANGE range = { start, i - start };
					layout->SetFontFamilyName(fe->symbol, range);
					if (fabsf(fe->symbol_scale - fe->primary_scale) > 0.01f)
						layout->SetFontSize(sz * fe->symbol_scale, range);
				} else {
					i += step;
				}
			}
		}
	}

	free(wstr);
	return SUCCEEDED(hr) ? layout : NULL;
}

static bool
w32_ensure_scratch (w32_tls_t *tls, int need_w, int need_h)
{
	if (!tls || !tls->wic || !g_w32.d2d)
		return false;
	if (tls->scratch_bmp && tls->scratch_rt && tls->scratch_brush
	    && tls->scratch_w >= need_w && tls->scratch_h >= need_h)
		return true;

	int nw = tls->scratch_w > 256 ? tls->scratch_w : 256;
	int nh = tls->scratch_h > 64 ? tls->scratch_h : 64;
	while (nw < need_w) nw *= 2;
	while (nh < need_h) nh *= 2;
	if (nw > 2044) nw = 2044;
	if (nh > 512) nh = 512;
	if (nw < need_w) nw = need_w;
	if (nh < need_h) nh = need_h;

	if (tls->scratch_brush) { tls->scratch_brush->Release(); tls->scratch_brush = NULL; }
	if (tls->scratch_rt)    { tls->scratch_rt->Release();    tls->scratch_rt = NULL; }
	if (tls->scratch_bmp)   { tls->scratch_bmp->Release();   tls->scratch_bmp = NULL; }
	tls->scratch_w = tls->scratch_h = 0;

	if (FAILED(tls->wic->CreateBitmap((UINT) nw, (UINT) nh, k_wic_fmt_pbgra32,
	                                  WICBitmapCacheOnLoad, &tls->scratch_bmp))
	    || !tls->scratch_bmp)
		return false;

	D2D1_RENDER_TARGET_PROPERTIES rt_props;
	memset(&rt_props, 0, sizeof rt_props);
	rt_props.type = D2D1_RENDER_TARGET_TYPE_SOFTWARE;
	rt_props.pixelFormat.format = DXGI_FORMAT_B8G8R8A8_UNORM;
	rt_props.pixelFormat.alphaMode = D2D1_ALPHA_MODE_PREMULTIPLIED;
	rt_props.dpiX = 96.0f;
	rt_props.dpiY = 96.0f;

	if (FAILED(g_w32.d2d->CreateWicBitmapRenderTarget(
		    tls->scratch_bmp, &rt_props, &tls->scratch_rt)) || !tls->scratch_rt) {
		tls->scratch_bmp->Release();
		tls->scratch_bmp = NULL;
		return false;
	}

	D2D1_COLOR_F white = { 1.0f, 1.0f, 1.0f, 1.0f };
	if (FAILED(tls->scratch_rt->CreateSolidColorBrush(&white, NULL, &tls->scratch_brush))
	    || !tls->scratch_brush) {
		tls->scratch_rt->Release();
		tls->scratch_rt = NULL;
		tls->scratch_bmp->Release();
		tls->scratch_bmp = NULL;
		return false;
	}

	tls->scratch_w = nw;
	tls->scratch_h = nh;
	return true;
}

extern "C" bool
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

	InitOnceExecuteOnce(&g_w32_once, w32_dwrite_once_init, NULL, NULL);
	if (!g_w32.dwrite)
		return false;

	EnterCriticalSection(&g_w32.text_mu);
	IDWriteTextLayout *layout = w32_create_layout_locked(utf8, size_px, family, flags, NULL);
	if (!layout) {
		LeaveCriticalSection(&g_w32.text_mu);
		return false;
	}

	DWRITE_TEXT_METRICS tm;
	memset(&tm, 0, sizeof tm);
	HRESULT hr = layout->GetMetrics(&tm);
	DWRITE_LINE_METRICS lm;
	memset(&lm, 0, sizeof lm);
	UINT32 lc = 0;
	layout->GetLineMetrics(&lm, 1, &lc);
	layout->Release();
	LeaveCriticalSection(&g_w32.text_mu);

	if (FAILED(hr))
		return false;

	float w = tm.widthIncludingTrailingWhitespace > 0.0f
		? tm.widthIncludingTrailingWhitespace : tm.width;
	float h = tm.height > 0.0f ? tm.height : size_px;
	float asc = (lc > 0 && lm.baseline > 0.0f) ? lm.baseline : (h * 0.80f);
	float dsc = h > asc ? (h - asc) : 0.0f;

	if (out_w) *out_w = w;
	if (out_h) *out_h = h;
	if (out_ascent) *out_ascent = asc;
	if (out_descent) *out_descent = dsc;
	return true;
}

extern "C" bool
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
	float sc = scale > 0.25f ? scale : 1.0f;
	float log_sz = size_px > 4.0f ? size_px : 4.0f;
	float phys_sz = log_sz * sc;

	InitOnceExecuteOnce(&g_w32_once, w32_dwrite_once_init, NULL, NULL);
	if (!g_w32.dwrite || !g_w32.d2d)
		return false;
	w32_tls_t *tls = w32_ensure_tls_wic();
	if (!tls || !tls->wic)
		return false;

	EnterCriticalSection(&g_w32.text_mu);
	const w32_fmt_entry_t *fe = NULL;
	/* Shape at logical `log_sz' so DirectWrite glyph advances match
	   `egfx_text_measure(size_px)' 1:1 across every HiDPI scale factor, then
	   rasterize outlines at full physical DPI via Direct2D Scale(sc, sc). */
	IDWriteTextLayout *layout = w32_create_layout_locked(utf8, log_sz, family, flags, &fe);
	if (!layout) {
		LeaveCriticalSection(&g_w32.text_mu);
		return false;
	}

	DWRITE_TEXT_METRICS tm;
	memset(&tm, 0, sizeof tm);
	HRESULT hr = layout->GetMetrics(&tm);
	DWRITE_LINE_METRICS lm;
	memset(&lm, 0, sizeof lm);
	UINT32 lc = 0;
	layout->GetLineMetrics(&lm, 1, &lc);
	if (FAILED(hr)) {
		layout->Release();
		LeaveCriticalSection(&g_w32.text_mu);
		return false;
	}

	DWRITE_OVERHANG_METRICS ohm;
	memset(&ohm, 0, sizeof ohm);
	layout->GetOverhangMetrics(&ohm);

	float log_typo_w = tm.widthIncludingTrailingWhitespace > tm.width
		? tm.widthIncludingTrailingWhitespace : tm.width;
	float log_typo_h = tm.height > 0.0f ? tm.height : log_sz;
	float log_left_extra = tm.left < 0.0f ? -tm.left : 0.0f;
	if (ohm.left > log_left_extra) log_left_extra = ohm.left;
	float log_top_extra = ohm.top > 0.0f ? ohm.top : 0.0f;
	float log_bot_extra = ohm.bottom > 0.0f ? ohm.bottom : 0.0f;
	float log_base = (lc > 0 && lm.baseline > 0.0f) ? lm.baseline : (log_typo_h * 0.80f);
	float log_dsc = log_typo_h > log_base ? (log_typo_h - log_base) : 0.0f;
	float sb_dx = (fe && fe->synth_semibold) ? (log_sz * 0.025f) : 0.0f;

	/* Pure typographic em-box (excluding DirectWrite `lineGap' top padding)
	   for `:valign middle' parity with macOS CoreText & Linux Pango. */
	float eff_sz = log_sz * (fe ? fe->primary_scale : 1.0f);
	float pure_asc = fe ? (eff_sz * fe->primary_asc_ratio) : (log_base);
	float pure_em = fe ? (eff_sz * fe->primary_em_ratio) : (log_typo_h);
	if (pure_asc > log_base || pure_asc <= 0.0f) pure_asc = log_base;
	if (pure_em > log_typo_h || pure_em < eff_sz * 0.85f) pure_em = pure_asc + log_dsc;

	float typo_w = log_typo_w * sc;
	float typo_h = log_typo_h * sc;
	const float pad = 2.0f;
	float ox = floorf(pad + log_left_extra * sc + 0.5f);
	float oy = floorf(pad + log_top_extra * sc + 0.5f);
	int w = (int) ceilf(ox + (log_typo_w + sb_dx) * sc + pad);
	int h = (int) ceilf(oy + typo_h + log_bot_extra * sc + pad);
	if (w < 1) w = 1;
	if (h < 1) h = 1;
	if (w > 2044) w = 2044;
	if (h > 512) h = 512;

	if (!w32_ensure_scratch(tls, w, h)) {
		layout->Release();
		LeaveCriticalSection(&g_w32.text_mu);
		return false;
	}

	ID2D1RenderTarget *rt = tls->scratch_rt;
	ID2D1SolidColorBrush *brush = tls->scratch_brush;
	D2D1_COLOR_F fg_col = {
		fg_rgb ? fg_rgb[0] : 1.0f,
		fg_rgb ? fg_rgb[1] : 1.0f,
		fg_rgb ? fg_rgb[2] : 1.0f,
		1.0f
	};
	brush->SetColor(&fg_col);

	D2D1_RECT_F clip_r = { 0.0f, 0.0f, (float) w, (float) h };
	D2D1_MATRIX_3X2_F xform = { sc, 0.0f, 0.0f, sc, ox, oy };
	D2D1_MATRIX_3X2_F ident = { 1.0f, 0.0f, 0.0f, 1.0f, 0.0f, 0.0f };
	rt->BeginDraw();
	rt->SetTransform(&ident);
	rt->PushAxisAlignedClip(&clip_r, D2D1_ANTIALIAS_MODE_ALIASED);
	D2D1_COLOR_F transparent = { 0.0f, 0.0f, 0.0f, 0.0f };
	rt->Clear(&transparent);
	rt->SetTextAntialiasMode(D2D1_TEXT_ANTIALIAS_MODE_GRAYSCALE);
	IDWriteRenderingParams *rp = (phys_sz < 20.0f)
		? g_w32.render_params_1x : g_w32.render_params_hi;
	if (rp)
		rt->SetTextRenderingParams(rp);
	rt->SetTransform(&xform);
	D2D1_POINT_2F origin0 = { 0.0f, 0.0f };
	rt->DrawTextLayout(origin0, layout, brush, EGFX_D2D1_DRAW_TEXT_ENABLE_COLOR_FONT);
	if (sb_dx > 0.0f) {
		D2D1_POINT_2F origin1 = { sb_dx, 0.0f };
		rt->DrawTextLayout(origin1, layout, brush, D2D1_DRAW_TEXT_OPTIONS_NONE);
	}
	rt->SetTransform(&ident);

	float asc = log_base * sc;
	float dsc = log_dsc * sc;
	float thick = phys_sz >= 24.0f ? 2.0f : 1.0f;
	if (flags & EGFX_TEXT_UNDERLINE) {
		float uy = floorf(oy + asc + fmaxf(1.5f, dsc * 0.45f) + 0.5f);
		if (uy + thick > (float) h) uy = fmaxf(0.0f, (float) h - thick);
		D2D1_RECT_F ur = { ox, uy, ox + typo_w, uy + thick };
		rt->FillRectangle(&ur, brush);
	}
	if (flags & EGFX_TEXT_STRIKE) {
		float sy = floorf(oy + asc - pure_asc * sc * 0.36f + 0.5f);
		D2D1_RECT_F sr = { ox, sy, ox + typo_w, sy + thick };
		rt->FillRectangle(&sr, brush);
	}
	rt->PopAxisAlignedClip();
	hr = rt->EndDraw(NULL, NULL);
	layout->Release();

	uint8_t *buf = NULL;
	if (SUCCEEDED(hr)) {
		WICRect rect = { 0, 0, w, h };
		IWICBitmapLock *lock = NULL;
		if (SUCCEEDED(tls->scratch_bmp->Lock(&rect, WICBitmapLockRead, &lock)) && lock) {
			UINT cb = 0, stride = 0;
			BYTE *ptr = NULL;
			if (SUCCEEDED(lock->GetStride(&stride)) &&
			    SUCCEEDED(lock->GetDataPointer(&cb, &ptr)) && ptr) {
				buf = (uint8_t *) malloc((size_t) w * (size_t) h * 4u);
				if (buf) {
					for (int row = 0; row < h; row++)
						memcpy(buf + (size_t) row * (size_t) w * 4u,
						       ptr + (size_t) row * (size_t) stride,
						       (size_t) w * 4u);
				}
			}
			lock->Release();
		}
	}
	LeaveCriticalSection(&g_w32.text_mu);

	if (!buf)
		return false;

	egfx_text_finalize_pixels(buf, w, h, true, true, fg_rgb, out_is_color);
	*out_rgba = buf;
	*out_w = w;
	*out_h = h;
	if (out_metrics) {
		float btop = oy + asc;
		out_metrics->baseline_from_top_px = btop;
		out_metrics->left_origin_px = ox;
		out_metrics->advance_px = typo_w;
		out_metrics->top_origin_px = btop - pure_asc * sc;
		out_metrics->em_height_px = pure_em * sc;
	}
	return true;
}

extern "C" bool
egfx_text_rasterize_ex (const char *utf8, float size_px, float scale,
                        const char *family, uint32_t flags, const float *fg_rgb,
                        uint8_t **out_rgba, int *out_w, int *out_h,
                        bool *out_is_color)
{
	return egfx_text_rasterize_glyph(utf8, size_px, scale, family, flags, fg_rgb,
	                                 out_rgba, out_w, out_h, out_is_color, NULL);
}

extern "C" bool
egfx_image_load_file (const char *path,
                      uint8_t **out_rgba, int *out_w, int *out_h)
{
	if (!path || !path[0] || !out_rgba || !out_w || !out_h)
		return false;

	WCHAR *wpath = w32_utf8_to_wide_alloc(path, NULL);
	if (!wpath)
		return false;

	InitOnceExecuteOnce(&g_w32_once, w32_dwrite_once_init, NULL, NULL);
	w32_tls_t *tls = w32_ensure_tls_wic();
	if (!tls || !tls->wic) {
		free(wpath);
		return false;
	}

	IWICImagingFactory *wic = tls->wic;
	IWICBitmapDecoder *decoder = NULL;
	HRESULT hr = wic->CreateDecoderFromFilename(
		wpath, NULL, GENERIC_READ, WICDecodeMetadataCacheOnDemand, &decoder);
	free(wpath);
	if (FAILED(hr) || !decoder)
		return false;

	IWICBitmapFrameDecode *frame = NULL;
	hr = decoder->GetFrame(0, &frame);
	decoder->Release();
	if (FAILED(hr) || !frame)
		return false;

	IWICBitmapSource *base_src = frame;
	IWICBitmapFlipRotator *rotator = NULL;
	IWICMetadataQueryReader *mqr = NULL;
	if (SUCCEEDED(frame->GetMetadataQueryReader(&mqr)) && mqr) {
		PROPVARIANT pv;
		PropVariantInit(&pv);
		if (SUCCEEDED(mqr->GetMetadataByName(L"/app1/ifd/{ushort=274}", &pv))) {
			UINT orient = (pv.vt == VT_UI2) ? pv.uiVal : 1u;
			WICBitmapTransformOptions topt = WICBitmapTransformRotate0;
			bool has_xform = true;
			switch (orient) {
			case 2: topt = WICBitmapTransformFlipHorizontal; break;
			case 3: topt = WICBitmapTransformRotate180; break;
			case 4: topt = WICBitmapTransformFlipVertical; break;
			case 5: topt = (WICBitmapTransformOptions) (WICBitmapTransformRotate90 | WICBitmapTransformFlipHorizontal); break;
			case 6: topt = WICBitmapTransformRotate90; break;
			case 7: topt = (WICBitmapTransformOptions) (WICBitmapTransformRotate270 | WICBitmapTransformFlipHorizontal); break;
			case 8: topt = WICBitmapTransformRotate270; break;
			default: has_xform = false; break;
			}
			if (has_xform && SUCCEEDED(wic->CreateBitmapFlipRotator(&rotator)) && rotator) {
				if (SUCCEEDED(rotator->Initialize(frame, topt))) {
					base_src = rotator;
				} else {
					rotator->Release();
					rotator = NULL;
				}
			}
		}
		PropVariantClear(&pv);
		mqr->Release();
	}

	UINT src_w = 0, src_h = 0;
	hr = base_src->GetSize(&src_w, &src_h);
	if (FAILED(hr) || src_w == 0 || src_h == 0) {
		if (rotator) rotator->Release();
		frame->Release();
		return false;
	}

	int w = (int) src_w, h = (int) src_h;
	IWICBitmapSource *source = base_src;
	IWICBitmapScaler *scaler = NULL;
	if (w > EGFX_IMAGE_MAX_DIM || h > EGFX_IMAGE_MAX_DIM) {
		egfx_image_fit_bounds(w, h, EGFX_IMAGE_MAX_DIM, &w, &h);
		if (SUCCEEDED(wic->CreateBitmapScaler(&scaler)) && scaler) {
			if (SUCCEEDED(scaler->Initialize(base_src, (UINT) w, (UINT) h,
			                                 WICBitmapInterpolationModeFant))) {
				source = scaler;
			} else {
				scaler->Release();
				scaler = NULL;
			}
		}
	}

	if (w <= 0 || h <= 0 || w > EGFX_IMAGE_HARD_LIMIT || h > EGFX_IMAGE_HARD_LIMIT) {
		if (scaler) scaler->Release();
		if (rotator) rotator->Release();
		frame->Release();
		return false;
	}

	IWICFormatConverter *conv = NULL;
	hr = wic->CreateFormatConverter(&conv);
	uint8_t *buf = NULL;
	if (SUCCEEDED(hr) && conv) {
		hr = conv->Initialize(source, k_wic_fmt_rgba32, WICBitmapDitherTypeNone,
		                      NULL, 0.0, WICBitmapPaletteTypeCustom);
		if (SUCCEEDED(hr)) {
			UINT stride = (UINT) w * 4u;
			UINT total = stride * (UINT) h;
			buf = (uint8_t *) malloc(total);
			if (buf) {
				if (FAILED(conv->CopyPixels(NULL, stride, total, buf))) {
					free(buf);
					buf = NULL;
				}
			}
		}
		conv->Release();
	}

	if (scaler) scaler->Release();
	if (rotator) rotator->Release();
	frame->Release();

	if (!buf)
		return false;

	egfx_rgba_premultiply(buf, (size_t) w * (size_t) h, false, false);
	*out_rgba = buf;
	*out_w = w;
	*out_h = h;
	return true;
}
