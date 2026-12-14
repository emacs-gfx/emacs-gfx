/* test_win32_com_interop.c --- Win32 COM apartment & startup-order regression test  -*- c-file-style: "linux" -*-

   Loads the built production `egfx-core.dll' and `egfx-browser-webview.dll'
   binaries into fresh isolated child processes and verifies:
     1. `egaf-then-wv': Calling `egfx_text_measure' on the main Lisp thread
        leaves main-thread COM uninitialized (`CO_E_NOTINITIALIZED'); spawning
        and tearing down multiple background render worker threads running
        `egfx_text_rasterize_ex' + `egfx_image_load_file' uses MTA and cleans
        up COM cleanly via `egfx_text_thread_cleanup'; calling
        `egfx_image_load_file' on the main thread initializes STA (never MTA);
        subsequently mounting `egfx_wv_create' on the same main thread succeeds
        with zero `RPC_E_CHANGED_MODE' (`0x80010106') and, when the Edge
        WebView2 Runtime is installed, completes live HTML navigation +
        `eval_js("1+1") == "2"'.
     2. `wv-then-egaf': Initializing STA / `egfx_wv_create' first and then
        running main-thread and worker-thread DirectWrite/D2D/WIC operations
        coexists cleanly.
     3. `mta-failfast': If external code locks the calling thread into MTA
        before `egfx_wv_create', `egfx_wv_create' fails fast (returns NULL)
        and records `0x80010106' in `egfx_wv_get_last_error' rather than
        hanging.

   Copyright (C) 2026  Emacs GFX contributors
   SPDX-License-Identifier: GPL-3.0-or-later  */

#ifdef _WIN32

#ifndef _WIN32_WINNT
#  define _WIN32_WINNT 0x0601
#endif
#ifndef WIN32_LEAN_AND_MEAN
#  define WIN32_LEAN_AND_MEAN
#endif

#include <windows.h>
#include <objbase.h>

#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "../egfx_webview_internal.h"

#ifndef CO_E_NOTINITIALIZED
#  define CO_E_NOTINITIALIZED ((HRESULT) 0x800401F0L)
#endif

/* APTTYPE & APTTYPEQUALIFIER values from <objidlbase.h>. */
#define EGFX_APTTYPE_STA          0
#define EGFX_APTTYPE_MTA          1
#define EGFX_APTTYPE_MAINSTA      3
#define EGFX_APTQUAL_NONE         0
#define EGFX_APTQUAL_IMPLICIT_MTA 1

typedef HRESULT (WINAPI *pfn_CoGetApartmentType)(int *apt_type, int *apt_qual);

typedef void (*pfn_egfx_text_platform_init)(void);
typedef void (*pfn_egfx_text_thread_cleanup)(void);
typedef bool (*pfn_egfx_text_measure)(const char *utf8, float size_px,
                                      const char *family, uint32_t flags,
                                      float *out_w, float *out_h,
                                      float *out_asc, float *out_dsc);
typedef bool (*pfn_egfx_text_rasterize_ex)(const char *utf8, float size_px,
                                           float scale, const char *family,
                                           uint32_t flags, const float *fg_rgb,
                                           uint8_t **out_rgba, int *out_w,
                                           int *out_h, bool *out_is_color);
typedef bool (*pfn_egfx_image_load_file)(const char *path, uint8_t **out_rgba,
                                         int *out_w, int *out_h);

typedef bool        (*pfn_egfx_wv_backend_available)(void);
typedef egfx_wv_t  *(*pfn_egfx_wv_create)(const egfx_raw_window_handle_t *raw,
                                          const egfx_wv_config_t *cfg,
                                          const egfx_wv_callbacks_t *cbs,
                                          void *cb_ctx);
typedef void        (*pfn_egfx_wv_resize)(egfx_wv_t *wv, int w, int h, double sc);
typedef void        (*pfn_egfx_wv_destroy)(egfx_wv_t *wv);
typedef bool        (*pfn_egfx_wv_load_html)(egfx_wv_t *wv, const char *html,
                                             const char *base_url);
typedef bool        (*pfn_egfx_wv_eval_js)(egfx_wv_t *wv, int64_t req_id,
                                           const char *script);
typedef const char *(*pfn_egfx_wv_get_last_error)(void);

typedef struct {
	HMODULE                      mod_core;
	HMODULE                      mod_wv;
	pfn_CoGetApartmentType       co_get_apt;
	pfn_egfx_text_platform_init  text_init;
	pfn_egfx_text_thread_cleanup text_cleanup;
	pfn_egfx_text_measure        text_measure;
	pfn_egfx_text_rasterize_ex   text_rasterize;
	pfn_egfx_image_load_file     image_load;
	pfn_egfx_wv_backend_available wv_avail;
	pfn_egfx_wv_create           wv_create;
	pfn_egfx_wv_resize           wv_resize;
	pfn_egfx_wv_destroy          wv_destroy;
	pfn_egfx_wv_load_html        wv_load_html;
	pfn_egfx_wv_eval_js          wv_eval_js;
	pfn_egfx_wv_get_last_error   wv_last_err;
} api_t;

#define ASSERT_TRUE(cond, msg) do { \
	if (!(cond)) { \
		fprintf(stderr, "FAIL [%s:%d]: %s (%s)\n", __FILE__, __LINE__, msg, #cond); \
		return 1; \
	} \
} while (0)

static bool
load_apis (const char *core_path, const char *wv_path, api_t *a)
{
	memset(a, 0, sizeof *a);
	HMODULE ole = LoadLibraryA("ole32.dll");
	if (ole)
		a->co_get_apt = (pfn_CoGetApartmentType) (void *)
			GetProcAddress(ole, "CoGetApartmentType");
	a->mod_core = LoadLibraryA(core_path);
	if (!a->mod_core) {
		fprintf(stderr, "LoadLibraryA(%s) failed: err=%lu\n",
		        core_path, (unsigned long) GetLastError());
		return false;
	}
	a->mod_wv = LoadLibraryA(wv_path);
	if (!a->mod_wv) {
		fprintf(stderr, "LoadLibraryA(%s) failed: err=%lu\n",
		        wv_path, (unsigned long) GetLastError());
		return false;
	}
	a->text_init = (pfn_egfx_text_platform_init) (void *)
		GetProcAddress(a->mod_core, "egfx_text_platform_init");
	a->text_cleanup = (pfn_egfx_text_thread_cleanup) (void *)
		GetProcAddress(a->mod_core, "egfx_text_thread_cleanup");
	a->text_measure = (pfn_egfx_text_measure) (void *)
		GetProcAddress(a->mod_core, "egfx_text_measure");
	a->text_rasterize = (pfn_egfx_text_rasterize_ex) (void *)
		GetProcAddress(a->mod_core, "egfx_text_rasterize_ex");
	a->image_load = (pfn_egfx_image_load_file) (void *)
		GetProcAddress(a->mod_core, "egfx_image_load_file");

	a->wv_avail = (pfn_egfx_wv_backend_available) (void *)
		GetProcAddress(a->mod_wv, "egfx_wv_backend_available");
	a->wv_create = (pfn_egfx_wv_create) (void *)
		GetProcAddress(a->mod_wv, "egfx_wv_create");
	a->wv_resize = (pfn_egfx_wv_resize) (void *)
		GetProcAddress(a->mod_wv, "egfx_wv_resize");
	a->wv_destroy = (pfn_egfx_wv_destroy) (void *)
		GetProcAddress(a->mod_wv, "egfx_wv_destroy");
	a->wv_load_html = (pfn_egfx_wv_load_html) (void *)
		GetProcAddress(a->mod_wv, "egfx_wv_load_html");
	a->wv_eval_js = (pfn_egfx_wv_eval_js) (void *)
		GetProcAddress(a->mod_wv, "egfx_wv_eval_js");
	a->wv_last_err = (pfn_egfx_wv_get_last_error) (void *)
		GetProcAddress(a->mod_wv, "egfx_wv_get_last_error");

	return a->co_get_apt && a->text_init && a->text_cleanup
		&& a->text_measure && a->text_rasterize && a->image_load
		&& a->wv_avail && a->wv_create && a->wv_resize
		&& a->wv_destroy && a->wv_load_html && a->wv_eval_js
		&& a->wv_last_err;
}

/* Write a valid 4x4 24-bit uncompressed solid-blue/red BMP for WIC decoding. */
static bool
write_test_bmp (char *out_path, size_t cap)
{
	char tmp_dir[MAX_PATH];
	DWORD n = GetTempPathA(MAX_PATH, tmp_dir);
	if (n == 0 || n >= MAX_PATH)
		return false;
	snprintf(out_path, cap, "%segfx_com_test_%lu.bmp",
	         tmp_dir, (unsigned long) GetCurrentProcessId());

	/* 14-byte BITMAPFILEHEADER + 40-byte BITMAPINFOHEADER + 4 rows * 12 bytes */
	uint8_t bmp[54 + 48];
	memset(bmp, 0, sizeof bmp);
	bmp[0] = 'B'; bmp[1] = 'M';
	uint32_t file_sz = (uint32_t) sizeof(bmp);
	memcpy(bmp + 2, &file_sz, 4);
	uint32_t off = 54;
	memcpy(bmp + 10, &off, 4);
	uint32_t hdr_sz = 40;
	memcpy(bmp + 14, &hdr_sz, 4);
	int32_t w = 4, h = 4;
	memcpy(bmp + 18, &w, 4);
	memcpy(bmp + 22, &h, 4);
	uint16_t planes = 1, bpp = 24;
	memcpy(bmp + 26, &planes, 2);
	memcpy(bmp + 28, &bpp, 2);
	for (int i = 0; i < 16; i++) {
		bmp[54 + i * 3 + 0] = 0x20; /* B */
		bmp[54 + i * 3 + 1] = 0x80; /* G */
		bmp[54 + i * 3 + 2] = 0xE0; /* R */
	}

	FILE *fp = fopen(out_path, "wb");
	if (!fp)
		return false;
	size_t wr = fwrite(bmp, 1, sizeof bmp, fp);
	fclose(fp);
	return wr == sizeof(bmp);
}

typedef struct {
	const api_t *api;
	const char  *bmp_path;
	int          rc;
} worker_ctx_t;

static bool
running_under_wine (void)
{
	HMODULE ntdll = GetModuleHandleA("ntdll.dll");
	return ntdll && GetProcAddress(ntdll, "wine_get_version") != NULL;
}

/* True when the calling thread owns zero explicit CoInitializeEx references:
   either COM is completely uninitialized (`CO_E_NOTINITIALIZED'), or another
   thread in the process (such as Edge WebView2's internal IPC thread pool)
   holds MTA so uninitialized threads sit in `APTTYPEQUALIFIER_IMPLICIT_MTA'. */
static bool
thread_has_no_explicit_com (HRESULT hr, int apt, int qual)
{
	if (hr == CO_E_NOTINITIALIZED)
		return true;
	return SUCCEEDED(hr)
		&& apt == EGFX_APTTYPE_MTA
		&& qual == EGFX_APTQUAL_IMPLICIT_MTA;
}

static DWORD WINAPI
render_worker_proc (LPVOID arg)
{
	worker_ctx_t *ctx = (worker_ctx_t *) arg;
	const api_t *a = ctx->api;
	ctx->rc = 1;

	int apt = -1, qual = -1;
	HRESULT hr = a->co_get_apt(&apt, &qual);
	if (!thread_has_no_explicit_com(hr, apt, qual)) {
		fprintf(stderr, "Worker expected no explicit COM at start, got hr=0x%08lX apt=%d qual=%d\n",
		        (unsigned long) hr, apt, qual);
		return 1;
	}

	uint8_t *rgba = NULL;
	int rw = 0, rh = 0;
	bool is_color = false;
	bool rast_ok = a->text_rasterize("EGAF Worker", 15.0f, 1.0f,
	                                 "Segoe UI, DejaVu Sans", 0, NULL,
	                                 &rgba, &rw, &rh, &is_color);
	if (rast_ok) {
		if (!rgba || rw <= 0 || rh <= 0) {
			fprintf(stderr, "Worker egfx_text_rasterize_ex returned empty buffer\n");
			free(rgba);
			return 1;
		}
		bool non_zero = false;
		for (int i = 0; i < rw * rh * 4; i++) {
			if (rgba[i] != 0) { non_zero = true; break; }
		}
		free(rgba);
		if (!non_zero) {
			fprintf(stderr, "Worker rasterized glyph bitmap was all zero\n");
			return 1;
		}
	} else if (!running_under_wine()) {
		/* Real Windows always provides Direct2D software WARP rasterization;
		   headless Docker Wine lacks D2D software WIC targets (0x887A0004). */
		fprintf(stderr, "Worker egfx_text_rasterize_ex failed on native Windows\n");
		return 1;
	}

	uint8_t *img = NULL;
	int iw = 0, ih = 0;
	if (!a->image_load(ctx->bmp_path, &img, &iw, &ih) || !img || iw != 4 || ih != 4) {
		fprintf(stderr, "Worker egfx_image_load_file failed\n");
		free(img);
		return 1;
	}
	free(img);

	hr = a->co_get_apt(&apt, &qual);
	if (FAILED(hr) || apt != EGFX_APTTYPE_MTA || qual != EGFX_APTQUAL_NONE) {
		fprintf(stderr, "Worker expected explicit MTA (apt=1 qual=0), got hr=0x%08lX apt=%d qual=%d\n",
		        (unsigned long) hr, apt, qual);
		return 1;
	}

	a->text_cleanup();
	hr = a->co_get_apt(&apt, &qual);
	if (!thread_has_no_explicit_com(hr, apt, qual)) {
		fprintf(stderr, "Worker expected CoUninitialize back to unowned/implicit MTA, got hr=0x%08lX apt=%d qual=%d\n",
		        (unsigned long) hr, apt, qual);
		return 1;
	}

	ctx->rc = 0;
	return 0;
}

typedef struct {
	const api_t *api;
	egfx_wv_t   *wv;
	bool         js_sent;
	bool         js_ok;
	bool         load_failed;
	char         js_val[64];
	char         err_msg[256];
} wv_test_state_t;

static void
on_test_nav (void *ctx, const char *url, bool loading,
             double progress, bool can_back, bool can_fwd)
{
	(void) url; (void) progress; (void) can_back; (void) can_fwd;
	wv_test_state_t *st = (wv_test_state_t *) ctx;
	if (!loading && !st->js_sent && st->wv) {
		st->js_sent = true;
		st->api->wv_eval_js(st->wv, 42, "1+1");
	}
}

static void
on_test_js (void *ctx, int64_t req_id, bool ok, const char *result)
{
	wv_test_state_t *st = (wv_test_state_t *) ctx;
	if (req_id == 42) {
		st->js_ok = ok;
		snprintf(st->js_val, sizeof st->js_val, "%s", result ? result : "");
	}
}

static void
on_test_err (void *ctx, const char *url, int code,
             const char *message, bool is_tls, bool is_crash)
{
	(void) url; (void) code; (void) is_tls; (void) is_crash;
	wv_test_state_t *st = (wv_test_state_t *) ctx;
	st->load_failed = true;
	snprintf(st->err_msg, sizeof st->err_msg, "%s", message ? message : "load_error");
}

static bool
create_test_hwnds (HWND *out_top, HWND *out_child)
{
	static bool reg = false;
	HINSTANCE hinst = GetModuleHandleW(NULL);
	if (!reg) {
		WNDCLASSEXW wc;
		memset(&wc, 0, sizeof wc);
		wc.cbSize = sizeof wc;
		wc.lpfnWndProc = DefWindowProcW;
		wc.hInstance = hinst;
		wc.lpszClassName = L"EgfxComTestWin";
		RegisterClassExW(&wc);
		reg = true;
	}
	HWND top = CreateWindowExW(0, L"EgfxComTestWin", L"test", WS_OVERLAPPEDWINDOW,
	                           0, 0, 320, 240, NULL, NULL, hinst, NULL);
	if (!top)
		return false;
	HWND child = CreateWindowExW(0, L"EgfxComTestWin", L"",
	                             WS_CHILD | WS_VISIBLE | WS_CLIPCHILDREN,
	                             0, 0, 320, 240, top, NULL, hinst, NULL);
	if (!child) {
		DestroyWindow(top);
		return false;
	}
	*out_top = top;
	*out_child = child;
	return true;
}

static int
verify_live_webview_if_available (const api_t *a, const char *tag)
{
	if (!a->wv_avail()) {
		printf("  [%s] WebView2 runtime not installed on host; verified STA COM contract via ole32.\n", tag);
		return 0;
	}

	HWND top = NULL, child = NULL;
	ASSERT_TRUE(create_test_hwnds(&top, &child), "create_test_hwnds");

	char prof_dir[MAX_PATH];
	DWORD n = GetTempPathA(MAX_PATH, prof_dir);
	ASSERT_TRUE(n > 0 && n < MAX_PATH - 64, "GetTempPathA");
	char sub_dir[MAX_PATH];
	snprintf(sub_dir, sizeof sub_dir, "%segfx_wv2_smoke_%lu_%s",
	         prof_dir, (unsigned long) GetCurrentProcessId(), tag);

	egfx_raw_window_handle_t raw;
	memset(&raw, 0, sizeof raw);
	raw.platform = EGFX_PLATFORM_WIN32;
	raw.handle.win32.hwnd = child;
	raw.handle.win32.hinstance = GetModuleHandleW(NULL);

	egfx_wv_config_t cfg;
	memset(&cfg, 0, sizeof cfg);
	cfg.profile_dir = sub_dir;
	cfg.ephemeral = true;

	wv_test_state_t st;
	memset(&st, 0, sizeof st);
	st.api = a;

	egfx_wv_callbacks_t cbs;
	memset(&cbs, 0, sizeof cbs);
	cbs.on_nav_changed = on_test_nav;
	cbs.on_js_result = on_test_js;
	cbs.on_load_error = on_test_err;

	egfx_wv_t *wv = a->wv_create(&raw, &cfg, &cbs, &st);
	if (!wv) {
		fprintf(stderr, "FAIL [%s]: egfx_wv_create returned NULL (last_error=%s)\n",
		        tag, a->wv_last_err());
		DestroyWindow(top);
		return 1;
	}
	st.wv = wv;
	a->wv_resize(wv, 320, 240, 1.0);
	a->wv_load_html(wv, "<!doctype html><title>ok</title><body>EGAF</body>", NULL);

	DWORD deadline = GetTickCount() + 15000u;
	while (GetTickCount() < deadline && !st.js_ok && !st.load_failed) {
		MSG msg;
		while (PeekMessageW(&msg, NULL, 0, 0, PM_REMOVE)) {
			TranslateMessage(&msg);
			DispatchMessageW(&msg);
		}
		if (!st.js_ok && !st.load_failed)
			MsgWaitForMultipleObjects(0, NULL, FALSE, 25, QS_ALLINPUT);
	}

	a->wv_destroy(wv);
	DestroyWindow(top);

	if (st.load_failed) {
		fprintf(stderr, "FAIL [%s]: WebView2 reported load_error: %s\n", tag, st.err_msg);
		return 1;
	}
	ASSERT_TRUE(st.js_ok, "WebView2 eval_js callback completed");
	ASSERT_TRUE(strcmp(st.js_val, "2") == 0, "WebView2 eval_js('1+1') == '2'");
	printf("  [%s] Live Edge WebView2 mounted & executed JS ('1+1' -> '%s').\n",
	       tag, st.js_val);
	return 0;
}

static int
run_case_egaf_then_wv (const api_t *a, const char *bmp_path)
{
	/* Record main Lisp thread ID as emacs_module_init does. */
	a->text_init();

	int apt = -1, qual = -1;
	ASSERT_TRUE(a->co_get_apt(&apt, &qual) == CO_E_NOTINITIALIZED,
	            "Main thread starts with COM uninitialized");

	/* 1. Main-thread DirectWrite measurement MUST NOT initialize COM. */
	float w = 0, h = 0, asc = 0, dsc = 0;
	ASSERT_TRUE(a->text_measure("Hello EGAF 你好", 14.0f, "Segoe UI, DejaVu Sans", 0,
	                            &w, &h, &asc, &dsc),
	            "egfx_text_measure succeeds");
	ASSERT_TRUE(w > 10.0f && h > 5.0f, "egfx_text_measure dimensions > 0");
	ASSERT_TRUE(a->co_get_apt(&apt, &qual) == CO_E_NOTINITIALIZED,
	            "egfx_text_measure did NOT touch main-thread COM mode");

	/* 2. Spawn and destroy TWO sequential background render threads so the
	      process MTA refcount drops to 0 between them (catching stale
	      cross-apartment WIC objects). */
	for (int round = 0; round < 2; round++) {
		worker_ctx_t wctx = { a, bmp_path, 1 };
		HANDLE th = CreateThread(NULL, 0, render_worker_proc, &wctx, 0, NULL);
		ASSERT_TRUE(th != NULL, "CreateThread render_worker");
		WaitForSingleObject(th, 15000);
		CloseHandle(th);
		ASSERT_TRUE(wctx.rc == 0, "Background render worker MTA rasterize + cleanup");
	}
	ASSERT_TRUE(a->co_get_apt(&apt, &qual) == CO_E_NOTINITIALIZED,
	            "Main thread still uninitialized after worker threads exit");

	/* 3. Main-thread WIC decode (simulating egaf-ncm `image-dominant-color')
	      MUST choose STA, never MTA. */
	uint8_t *img = NULL;
	int iw = 0, ih = 0;
	ASSERT_TRUE(a->image_load(bmp_path, &img, &iw, &ih) && img && iw == 4 && ih == 4,
	            "Main-thread egfx_image_load_file succeeds");
	ASSERT_TRUE(img[0] == 0xE0 && img[1] == 0x80 && img[2] == 0x20 && img[3] == 0xFF,
	            "Decoded RGBA8 pixel matches BMP BGR payload");
	free(img);

	HRESULT hr_apt = a->co_get_apt(&apt, &qual);
	ASSERT_TRUE(SUCCEEDED(hr_apt) && (apt == EGFX_APTTYPE_STA || apt == EGFX_APTTYPE_MAINSTA),
	            "Main thread initialized as COM STA (not MTA)");

	/* 4. Subsequent STA CoInitializeEx on the same main thread MUST succeed
	      (zero RPC_E_CHANGED_MODE 0x80010106). */
	HRESULT hr_sta = CoInitializeEx(NULL, COINIT_APARTMENTTHREADED);
	ASSERT_TRUE(SUCCEEDED(hr_sta), "Subsequent CoInitializeEx(STA) succeeded without 0x80010106");
	CoUninitialize();

	/* 5. Mount live WebView2 on the exact same main thread if runtime is present. */
	return verify_live_webview_if_available(a, "egaf-then-wv");
}

static int
run_case_wv_then_egaf (const api_t *a, const char *bmp_path)
{
	a->text_init();

	HRESULT hr_sta = CoInitializeEx(NULL, COINIT_APARTMENTTHREADED);
	ASSERT_TRUE(SUCCEEDED(hr_sta), "Initial CoInitializeEx(STA) succeeded");

	if (verify_live_webview_if_available(a, "wv-then-egaf") != 0)
		return 1;

	float w = 0, h = 0, asc = 0, dsc = 0;
	ASSERT_TRUE(a->text_measure("After WebView2", 14.0f, "Segoe UI, DejaVu Sans", 0,
	                            &w, &h, &asc, &dsc) && w > 10.0f,
	            "egfx_text_measure after WebView2");
	ASSERT_TRUE(a->text_measure("Fallback", 13.0f, NULL, 0,
	                            &w, &h, &asc, &dsc) && w > 5.0f,
	            "egfx_text_measure system font fallback when Segoe UI absent");

	uint8_t *img = NULL;
	int iw = 0, ih = 0;
	ASSERT_TRUE(a->image_load(bmp_path, &img, &iw, &ih) && img && iw == 4 && ih == 4,
	            "Main-thread egfx_image_load_file after WebView2");
	free(img);

	worker_ctx_t wctx = { a, bmp_path, 1 };
	HANDLE th = CreateThread(NULL, 0, render_worker_proc, &wctx, 0, NULL);
	ASSERT_TRUE(th != NULL, "CreateThread render_worker after WebView2");
	WaitForSingleObject(th, 15000);
	CloseHandle(th);
	ASSERT_TRUE(wctx.rc == 0, "Background render worker after WebView2");

	int apt = -1, qual = -1;
	ASSERT_TRUE(SUCCEEDED(a->co_get_apt(&apt, &qual))
	            && (apt == EGFX_APTTYPE_STA || apt == EGFX_APTTYPE_MAINSTA),
	            "Main thread remains STA");
	return 0;
}

static int
run_case_mta_failfast (const api_t *a)
{
	/* Simulate hostile third-party code locking the thread into MTA first. */
	HRESULT hr = CoInitializeEx(NULL, COINIT_MULTITHREADED);
	ASSERT_TRUE(SUCCEEDED(hr), "Pre-lock thread into MTA");

	if (!a->wv_avail()) {
		/* Without WebView2 runtime DLLs on Wine, verify directly that STA init
		   now fails with RPC_E_CHANGED_MODE as expected. */
		HRESULT hr_sta = CoInitializeEx(NULL, COINIT_APARTMENTTHREADED);
		ASSERT_TRUE(hr_sta == RPC_E_CHANGED_MODE, "MTA thread rejects STA with 0x80010106");
		CoUninitialize();
		return 0;
	}

	HWND top = NULL, child = NULL;
	ASSERT_TRUE(create_test_hwnds(&top, &child), "create_test_hwnds");

	egfx_raw_window_handle_t raw;
	memset(&raw, 0, sizeof raw);
	raw.platform = EGFX_PLATFORM_WIN32;
	raw.handle.win32.hwnd = child;
	raw.handle.win32.hinstance = GetModuleHandleW(NULL);

	egfx_wv_config_t cfg;
	memset(&cfg, 0, sizeof cfg);
	cfg.ephemeral = true;

	egfx_wv_t *wv = a->wv_create(&raw, &cfg, NULL, NULL);
	const char *err = a->wv_last_err();
	DestroyWindow(top);
	CoUninitialize();

	ASSERT_TRUE(wv == NULL, "egfx_wv_create fails fast on MTA thread");
	ASSERT_TRUE(err && strstr(err, "80010106") != NULL,
	            "egfx_wv_get_last_error reports HRESULT 0x80010106");
	printf("  [mta-failfast] Cleanly rejected MTA thread: %s\n", err);
	return 0;
}

static int
spawn_self_case (const char *exe, const char *core_dll, const char *wv_dll,
                 const char *case_flag)
{
	char cmd[4096];
	snprintf(cmd, sizeof cmd, "\"%s\" \"%s\" \"%s\" %s",
	         exe, core_dll, wv_dll, case_flag);

	STARTUPINFOA si;
	PROCESS_INFORMATION pi;
	memset(&si, 0, sizeof si);
	memset(&pi, 0, sizeof pi);
	si.cb = sizeof si;

	if (!CreateProcessA(NULL, cmd, NULL, NULL, FALSE, 0, NULL, NULL, &si, &pi)) {
		fprintf(stderr, "CreateProcessA failed for %s: err=%lu\n",
		        case_flag, (unsigned long) GetLastError());
		return 1;
	}
	DWORD wait_rc = WaitForSingleObject(pi.hProcess, 30000);
	if (wait_rc != WAIT_OBJECT_0) {
		TerminateProcess(pi.hProcess, 99);
		CloseHandle(pi.hThread);
		CloseHandle(pi.hProcess);
		fprintf(stderr, "Child process timed out for %s\n", case_flag);
		return 1;
	}
	DWORD exit_code = 1;
	GetExitCodeProcess(pi.hProcess, &exit_code);
	CloseHandle(pi.hThread);
	CloseHandle(pi.hProcess);
	return (int) exit_code;
}

int
main (int argc, char **argv)
{
	if (argc < 3) {
		fprintf(stderr, "Usage: %s <egfx-core.dll> <egfx-browser-webview.dll> [--case-*]\n",
		        argv[0]);
		return 2;
	}
	const char *core_dll = argv[1];
	const char *wv_dll = argv[2];

	if (argc >= 4) {
		api_t api;
		if (!load_apis(core_dll, wv_dll, &api)) {
			fprintf(stderr, "Failed to resolve required DLL symbols\n");
			return 1;
		}
		char bmp_path[MAX_PATH] = { 0 };
		if (!write_test_bmp(bmp_path, sizeof bmp_path)) {
			fprintf(stderr, "Failed to write temporary test BMP\n");
			return 1;
		}
		int rc = 1;
		if (strcmp(argv[3], "--case-egaf-then-wv") == 0)
			rc = run_case_egaf_then_wv(&api, bmp_path);
		else if (strcmp(argv[3], "--case-wv-then-egaf") == 0)
			rc = run_case_wv_then_egaf(&api, bmp_path);
		else if (strcmp(argv[3], "--case-mta-failfast") == 0)
			rc = run_case_mta_failfast(&api);
		else
			fprintf(stderr, "Unknown case flag: %s\n", argv[3]);
		DeleteFileA(bmp_path);
		return rc;
	}

	static const char *cases[] = {
		"--case-egaf-then-wv",
		"--case-wv-then-egaf",
		"--case-mta-failfast",
	};
	for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
		printf("Running Win32 COM interop %s ...\n", cases[i]);
		fflush(stdout);
		int rc = spawn_self_case(argv[0], core_dll, wv_dll, cases[i]);
		if (rc != 0) {
			fprintf(stderr, "FAILED %s (exit=%d)\n", cases[i], rc);
			return rc;
		}
	}
	printf("PASS: all 3 Win32 COM startup-order & WebView2 interop cases succeeded.\n");
	return 0;
}

#else
#include <stdio.h>
int main (void)
{
	puts("SKIP: test_win32_com_interop is Windows-only.");
	return 0;
}
#endif
