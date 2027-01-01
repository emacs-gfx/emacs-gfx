/* egfx_host_win32.c --- Native Windows Direct3D 11 + DirectComposition host  -*- c-file-style: "linux" -*-

   Embeds a child HWND backed by a Direct3D 11 Flip-Model swapchain attached to
   DirectComposition (zero WGL / OpenGL dependencies) on a dedicated render
   thread directly inside any Emacs frame window:
   - Hardware D3D11 device shared across surfaces (automatic WARP fallback)
   - DirectComposition premultiplied-alpha compositing (transparent + opaque)
   - SetWindowRgn + CombineRgn for partial scrolling, rounded corners, and
     occlusion hole-punching
   - Three-mode input routing (WM_NCHITTEST HTTRANSPARENT vs HTCLIENT)
   - Per-Monitor DPI snapping and synchronous D3D11 offscreen RGBA8 snapshots

   Copyright (C) 2026  ETAF contributors

   This file is free software: you can redistribute it and/or modify it
   under the terms of the GNU General Public License as published by the
   Free Software Foundation, either version 3 of the License, or (at your
   option) any later version.  */

#define COBJMACROS
#include "egfx_internal.h"
#include "egfx_host_fsm.h"
#include "egfx_gamepad.h"
#include "egfx_keymap.h"

#include <d3d11.h>
#include <dxgi1_2.h>
#include <math.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define EGFX_WIN32_CLASS L"EgfxNativeSurface"
#ifndef LOAD_LIBRARY_SEARCH_SYSTEM32
#  define LOAD_LIBRARY_SEARCH_SYSTEM32 0x00000800
#endif
#ifndef DXGI_MWA_NO_WINDOW_CHANGES
#  define DXGI_MWA_NO_WINDOW_CHANGES (1u << 0)
#endif
#ifndef WS_EX_NOREDIRECTIONBITMAP
#  define WS_EX_NOREDIRECTIONBITMAP 0x00200000L
#endif

/* Explicit COM IIDs (avoids link-time -ldxguid / -luuid dependencies). */
static const GUID EGFX_IID_IDXGIDevice = {
	0x54ec77fa, 0x1377, 0x44e6, { 0x8c, 0x32, 0x88, 0xfd, 0x5f, 0x44, 0xc8, 0x4c }
};
static const GUID EGFX_IID_IDXGIAdapter = {
	0x2411e7e1, 0x12ac, 0x4ccf, { 0xbd, 0x14, 0x97, 0x98, 0xe8, 0x53, 0x4d, 0xc0 }
};
static const GUID EGFX_IID_IDXGIFactory2 = {
	0x50c83a1c, 0xe072, 0x4c48, { 0x87, 0xb0, 0x36, 0x30, 0xfa, 0x36, 0xa6, 0xd0 }
};
static const GUID EGFX_IID_ID3D10Multithread = {
	0x9b7e4e00, 0x342c, 0x4106, { 0xa1, 0x9f, 0x4f, 0x27, 0x04, 0xf6, 0x89, 0xf0 }
};
static const GUID EGFX_IID_IDCompositionDevice = {
	0xc37ea93a, 0xe7aa, 0x450d, { 0xb1, 0x6f, 0x97, 0x46, 0xcb, 0x04, 0x07, 0xf3 }
};

/* Minimal pure-C COM vtable wrappers for ID3D10Multithread and DirectComposition
   (dcomp.h omits C COBJMACROS in MinGW and Windows SDK). */
typedef struct egfx_d3d10_mt_vtbl {
	HRESULT (STDMETHODCALLTYPE *QueryInterface)(void *, REFIID, void **);
	ULONG   (STDMETHODCALLTYPE *AddRef)(void *);
	ULONG   (STDMETHODCALLTYPE *Release)(void *);
	void    (STDMETHODCALLTYPE *Enter)(void *);
	void    (STDMETHODCALLTYPE *Leave)(void *);
	BOOL    (STDMETHODCALLTYPE *SetMultithreadProtected)(void *, BOOL);
	BOOL    (STDMETHODCALLTYPE *GetMultithreadProtected)(void *);
} egfx_d3d10_mt_vtbl_t;

typedef struct {
	const egfx_d3d10_mt_vtbl_t *lpVtbl;
} egfx_d3d10_mt_t;

typedef struct egfx_dcomp_visual egfx_dcomp_visual_t;
typedef struct egfx_dcomp_target egfx_dcomp_target_t;
typedef struct egfx_dcomp_device egfx_dcomp_device_t;

typedef struct {
	HRESULT (STDMETHODCALLTYPE *QueryInterface)(egfx_dcomp_visual_t *, REFIID, void **);
	ULONG   (STDMETHODCALLTYPE *AddRef)(egfx_dcomp_visual_t *);
	ULONG   (STDMETHODCALLTYPE *Release)(egfx_dcomp_visual_t *);
	void *slot03_SetOffsetX_a;
	void *slot04_SetOffsetX_b;
	void *slot05_SetOffsetY_a;
	void *slot06_SetOffsetY_b;
	void *slot07_SetTransform_a;
	void *slot08_SetTransform_b;
	void *slot09_SetTransformParent;
	void *slot10_SetEffect;
	void *slot11_SetBitmapInterpolationMode;
	void *slot12_SetBorderMode;
	void *slot13_SetClip_a;
	void *slot14_SetClip_b;
	HRESULT (STDMETHODCALLTYPE *SetContent)(egfx_dcomp_visual_t *, IUnknown *);
} egfx_dcomp_visual_vtbl_t;

struct egfx_dcomp_visual {
	const egfx_dcomp_visual_vtbl_t *lpVtbl;
};

typedef struct {
	HRESULT (STDMETHODCALLTYPE *QueryInterface)(egfx_dcomp_target_t *, REFIID, void **);
	ULONG   (STDMETHODCALLTYPE *AddRef)(egfx_dcomp_target_t *);
	ULONG   (STDMETHODCALLTYPE *Release)(egfx_dcomp_target_t *);
	HRESULT (STDMETHODCALLTYPE *SetRoot)(egfx_dcomp_target_t *, egfx_dcomp_visual_t *);
} egfx_dcomp_target_vtbl_t;

struct egfx_dcomp_target {
	const egfx_dcomp_target_vtbl_t *lpVtbl;
};

typedef struct {
	HRESULT (STDMETHODCALLTYPE *QueryInterface)(egfx_dcomp_device_t *, REFIID, void **);
	ULONG   (STDMETHODCALLTYPE *AddRef)(egfx_dcomp_device_t *);
	ULONG   (STDMETHODCALLTYPE *Release)(egfx_dcomp_device_t *);
	HRESULT (STDMETHODCALLTYPE *Commit)(egfx_dcomp_device_t *);
	HRESULT (STDMETHODCALLTYPE *WaitForCommitCompletion)(egfx_dcomp_device_t *);
	void *slot05_GetFrameStatistics;
	HRESULT (STDMETHODCALLTYPE *CreateTargetForHwnd)(egfx_dcomp_device_t *, HWND, BOOL, egfx_dcomp_target_t **);
	HRESULT (STDMETHODCALLTYPE *CreateVisual)(egfx_dcomp_device_t *, egfx_dcomp_visual_t **);
} egfx_dcomp_device_vtbl_t;

struct egfx_dcomp_device {
	const egfx_dcomp_device_vtbl_t *lpVtbl;
};

typedef HRESULT (WINAPI *pfn_DCompositionCreateDevice)(IDXGIDevice *, REFIID, void **);
typedef UINT    (WINAPI *pfn_GetDpiForWindow)(HWND);

/* Process-wide shared D3D11 + DXGI + DirectComposition singletons. */
static INIT_ONCE g_d3d_once = INIT_ONCE_STATIC_INIT;
static INIT_ONCE g_class_once = INIT_ONCE_STATIC_INIT;
static ID3D11Device *g_d3d_dev;
static ID3D11DeviceContext *g_d3d_ctx;
static IDXGIFactory2 *g_dxgi_factory;
static HMODULE g_dcomp_dll;
static egfx_dcomp_device_t *g_dcomp_dev;
static CRITICAL_SECTION g_dcomp_mu;
static bool g_dcomp_mu_init;
static pfn_GetDpiForWindow g_get_dpi_for_window;

static BOOL CALLBACK
egfx_win32_d3d_init_cb (PINIT_ONCE once, PVOID p, PVOID *ctx)
{
	(void) once; (void) p; (void) ctx;
	InitializeCriticalSection(&g_dcomp_mu);
	g_dcomp_mu_init = true;

	/* Require FL 11_0 because L1 shaders target HLSL SM 5.0 (vs_5_0/ps_5_0);
	   if hardware only supports 10_x, fall back cleanly to WARP FL 11_0. */
	static const D3D_FEATURE_LEVEL levels[] = {
		D3D_FEATURE_LEVEL_11_0
	};
	UINT flags = D3D11_CREATE_DEVICE_BGRA_SUPPORT;
	HRESULT hr = D3D11CreateDevice(
		NULL, D3D_DRIVER_TYPE_HARDWARE, NULL, flags,
		levels, 1u, D3D11_SDK_VERSION, &g_d3d_dev, NULL, &g_d3d_ctx);
	if (FAILED(hr) || !g_d3d_dev || !g_d3d_ctx) {
		hr = D3D11CreateDevice(
			NULL, D3D_DRIVER_TYPE_WARP, NULL, flags,
			levels, 1u, D3D11_SDK_VERSION, &g_d3d_dev, NULL, &g_d3d_ctx);
	}
	if (FAILED(hr) || !g_d3d_dev || !g_d3d_ctx) {
		if (g_d3d_ctx) { ID3D11DeviceContext_Release(g_d3d_ctx); g_d3d_ctx = NULL; }
		if (g_d3d_dev) { ID3D11Device_Release(g_d3d_dev); g_d3d_dev = NULL; }
		return TRUE;
	}

	/* Enable D3D11 driver-level multithread protection for shared device use. */
	egfx_d3d10_mt_t *mt = NULL;
	if (SUCCEEDED(ID3D11Device_QueryInterface(g_d3d_dev, &EGFX_IID_ID3D10Multithread,
	                                          (void **) &mt)) && mt) {
		mt->lpVtbl->SetMultithreadProtected(mt, TRUE);
		mt->lpVtbl->Release(mt);
	}

	IDXGIDevice *dxgi_dev = NULL;
	if (SUCCEEDED(ID3D11Device_QueryInterface(g_d3d_dev, &EGFX_IID_IDXGIDevice,
	                                          (void **) &dxgi_dev)) && dxgi_dev) {
		IDXGIAdapter *adapter = NULL;
		if (SUCCEEDED(IDXGIDevice_GetParent(dxgi_dev, &EGFX_IID_IDXGIAdapter,
		                                    (void **) &adapter)) && adapter) {
			IDXGIAdapter_GetParent(adapter, &EGFX_IID_IDXGIFactory2,
			                       (void **) &g_dxgi_factory);
			IDXGIAdapter_Release(adapter);
		}
		g_dcomp_dll = LoadLibraryExA("dcomp.dll", NULL, LOAD_LIBRARY_SEARCH_SYSTEM32);
		if (!g_dcomp_dll)
			g_dcomp_dll = LoadLibraryA("dcomp.dll");
		if (g_dcomp_dll) {
			pfn_DCompositionCreateDevice create_dcomp =
				(pfn_DCompositionCreateDevice) (void *)
				GetProcAddress(g_dcomp_dll, "DCompositionCreateDevice");
			if (create_dcomp) {
				create_dcomp(dxgi_dev, &EGFX_IID_IDCompositionDevice,
				             (void **) &g_dcomp_dev);
			}
		}
		IDXGIDevice_Release(dxgi_dev);
	}
	return TRUE;
}

static bool
egfx_win32_ensure_d3d11 (void)
{
	InitOnceExecuteOnce(&g_d3d_once, egfx_win32_d3d_init_cb, NULL, NULL);
	return g_d3d_dev != NULL && g_d3d_ctx != NULL && g_dxgi_factory != NULL;
}

typedef struct {
	bool (*fn)(void *);
	void *ctx;
	HANDLE done_ev;
	bool started;
	bool done;
	bool ok;
	bool cancelled;
	int refcount;
} w32_gpu_op_t;

typedef struct {
	int w, h;
	uint8_t *buf;
	HANDLE done_ev;
	bool done;
	bool ok;
	bool cancelled;
	int refcount;
} w32_grab_op_t;

struct egfx_host {
	egfx_surface_t *surf;
	bool native_container;
	bool is_popup;
	HWND hwnd;
	HWND parent_hwnd;
	HWND popup_owner_hwnd;
	IDXGISwapChain1 *swapchain;
	egfx_dcomp_target_t *dcomp_target;
	egfx_dcomp_visual_t *dcomp_visual;
	bool using_dcomp;
	bool mouse_tracking;
	bool pointer_locked;
	bool warping_cursor;
	POINT lock_center_client;
	double last_mx, last_my;
	bool has_last_mouse;

	HANDLE thread;
	DWORD thread_id;
	HANDLE init_done;
	HANDLE wake_ev;
	HANDLE frame_done_ev;
	CRITICAL_SECTION mu;
	CRITICAL_SECTION op_mu;

	bool init_ok;
	atomic_int destroyed;
	atomic_int visible;
	atomic_int dirty;
	atomic_int cursor_kind;
	atomic_int pointer_mode;
	atomic_int keyboard_mode;
	atomic_int pacing;

	int draw_w, draw_h;
	double scale;
	double max_fps;
	uint64_t want_frame_gen;
	uint64_t done_frame_gen;

	bool has_container_bg;
	COLORREF container_bg_color;

	/* Main-thread configure cache to skip redundant SetWindowPos/SetWindowRgn */
	bool has_last_cfg;
	bool last_vis;
	bool last_transparent;
	HWND last_parent;
	int last_px, last_py, last_pw, last_ph;
	int last_sx, last_sy;
	int last_z_index;
	int last_rx1, last_ry1, last_rx2, last_ry2, last_rad;
	double last_scale;
	egfx_pointer_mode_t last_pointer_mode;
	egfx_keyboard_mode_t last_keyboard_mode;
	egfx_pacing_t last_pacing;
	double last_fps;
	int last_hole_count;
	egfx_rect_t last_holes[EGFX_MAX_HOLES];
	double last_right_hit_inset;
	egfx_click_tracker_t click_tracker;

	w32_gpu_op_t *pending_gpu_op;
	w32_grab_op_t *pending_grab_op;
	egfx_host_fsm_t fsm;
};

/* Forward declaration for cross-thread Emacs HWND focus & IME subclass helper. */
static void w32_focus_emacs_parent (egfx_host_t *h, bool activate_window);

/* Wait for HANDLE on UI thread while still servicing inter-thread SendMessage
   calls (prevents DXGI/Win32 deadlocks without dequeuing posted Emacs input). */
static DWORD
w32_wait_with_sendmsg (HANDLE ev, DWORD timeout_ms)
{
	ULONGLONG start = GetTickCount64();
	for (;;) {
		DWORD rem = timeout_ms;
		if (timeout_ms != INFINITE) {
			ULONGLONG elapsed = GetTickCount64() - start;
			if (elapsed >= (ULONGLONG) timeout_ms)
				return WAIT_TIMEOUT;
			rem = (DWORD) ((ULONGLONG) timeout_ms - elapsed);
		}
		DWORD r = MsgWaitForMultipleObjects(1, &ev, FALSE, rem, QS_SENDMESSAGE);
		if (r == WAIT_OBJECT_0 + 1) {
			MSG msg;
			PeekMessageW(&msg, NULL, 0, 0, PM_NOREMOVE);
			continue;
		}
		return r;
	}
}

static uint32_t
win32_mods (void)
{
	uint32_t m = 0;
	if (GetKeyState(VK_SHIFT) < 0)   m |= EGFX_MOD_SHIFT;
	if (GetKeyState(VK_CONTROL) < 0) m |= EGFX_MOD_CTRL;
	if (GetKeyState(VK_MENU) < 0)    m |= EGFX_MOD_ALT;
	if (GetKeyState(VK_LWIN) < 0 || GetKeyState(VK_RWIN) < 0)
		m |= EGFX_MOD_SUPER;
	return m;
}

static atomic_int g_w32_pointer_captured = 0;

static void
w32_set_pointer_lock (egfx_host_t *h, HWND hwnd, bool lock)
{
	if (!h)
		return;
	if (lock) {
		if (h->pointer_locked || !hwnd)
			return;
		RECT cr;
		if (!GetClientRect(hwnd, &cr))
			return;
		POINT tl = { cr.left, cr.top };
		POINT br = { cr.right, cr.bottom };
		ClientToScreen(hwnd, &tl);
		ClientToScreen(hwnd, &br);
		RECT sr = { tl.x, tl.y, br.x, br.y };
		ClipCursor(&sr);
		ShowCursor(FALSE);
		atomic_store_explicit(&g_w32_pointer_captured, 1, memory_order_release);
		SetCapture(hwnd);
		h->lock_center_client.x = (cr.left + cr.right) / 2;
		h->lock_center_client.y = (cr.top + cr.bottom) / 2;
		POINT cs = h->lock_center_client;
		ClientToScreen(hwnd, &cs);
		h->warping_cursor = true;
		SetCursorPos(cs.x, cs.y);
		h->warping_cursor = false;
		h->pointer_locked = true;
	} else {
		if (!h->pointer_locked)
			return;
		h->pointer_locked = false;
		ClipCursor(NULL);
		ShowCursor(TRUE);
		if (hwnd && GetCapture() == hwnd) {
			atomic_store_explicit(&g_w32_pointer_captured, 0, memory_order_release);
			ReleaseCapture();
		}
	}
}

static LRESULT CALLBACK
egfx_win32_wndproc (HWND hwnd, UINT msg, WPARAM wp, LPARAM lp)
{
	egfx_host_t *h = (egfx_host_t *) GetWindowLongPtrW(hwnd, GWLP_USERDATA);
	switch (msg) {
	case WM_NCDESTROY:
		if (GetCapture() == hwnd)
			atomic_store_explicit(&g_w32_pointer_captured, 0, memory_order_release);
		SetWindowLongPtrW(hwnd, GWLP_USERDATA, 0);
		return DefWindowProcW(hwnd, msg, wp, lp);
	case WM_NCHITTEST:
		if (h && h->native_container)
			return HTCLIENT;
		if (!h)
			return HTTRANSPARENT;
		{
			int pmode = atomic_load_explicit(&h->pointer_mode, memory_order_acquire);
			if (pmode == EGFX_POINTER_PASS_THROUGH || pmode == EGFX_POINTER_HOVER)
				return HTTRANSPARENT;
			if (h->last_right_hit_inset > 0.0) {
				POINT pt = { (short) LOWORD(lp), (short) HIWORD(lp) };
				RECT rc;
				if (ScreenToClient(hwnd, &pt) && GetClientRect(hwnd, &rc)) {
					double sc = h->scale > 0.0 ? h->scale : 1.0;
					int inset_px = (int) llround(h->last_right_hit_inset * sc);
					if (inset_px > 0 && pt.x >= rc.right - inset_px)
						return HTTRANSPARENT;
				}
			}
		}
		return HTCLIENT;
	case WM_MOUSEACTIVATE:
		if (h && h->native_container) {
			egfx_request_tooltip_dismiss();
			return MA_ACTIVATE;
		}
		if (!h || atomic_load_explicit(&h->pointer_mode, memory_order_acquire) == EGFX_POINTER_PASS_THROUGH)
			return MA_NOACTIVATE;
		if (h->is_popup
		    && atomic_load_explicit(&h->keyboard_mode, memory_order_acquire) == EGFX_KEYBOARD_EMACS
		    && atomic_load_explicit(&h->pointer_mode, memory_order_acquire) != EGFX_POINTER_LOCK)
			return MA_NOACTIVATE;
		egfx_request_tooltip_dismiss();
		return MA_ACTIVATE;
	case WM_PARENTNOTIFY:
		if (LOWORD(wp) == WM_LBUTTONDOWN
		    || LOWORD(wp) == WM_MBUTTONDOWN
		    || LOWORD(wp) == WM_RBUTTONDOWN)
			egfx_request_tooltip_dismiss();
		break;
	case WM_SETCURSOR:
		if (h && h->native_container)
			break;
		if (h && LOWORD(lp) == HTCLIENT) {
			LPCSTR idc = IDC_ARROW;
			switch (atomic_load_explicit(&h->cursor_kind, memory_order_acquire)) {
			case 1: idc = IDC_HAND;    break;
			case 2: idc = IDC_IBEAM;   break;
			case 3: idc = IDC_SIZEWE;  break;
			case 4: idc = IDC_SIZENS;  break;
			case 5: idc = IDC_SIZEALL; break;
			default: idc = IDC_ARROW;  break;
			}
			SetCursor(LoadCursorA(NULL, idc));
			return TRUE;
		}
		break;
	case WM_ERASEBKGND:
		if (h && h->native_container && h->has_container_bg) {
			HDC hdc = (HDC) wp;
			RECT rc;
			if (hdc && GetClientRect(hwnd, &rc)) {
				COLORREF prev = SetBkColor(hdc, h->container_bg_color);
				ExtTextOutW(hdc, 0, 0, ETO_OPAQUE, &rc, NULL, 0, NULL);
				SetBkColor(hdc, prev);
			}
		}
		return 1;
	case WM_PAINT: {
		PAINTSTRUCT ps;
		HDC hdc = BeginPaint(hwnd, &ps);
		if (h && h->native_container && h->has_container_bg && hdc) {
			COLORREF prev = SetBkColor(hdc, h->container_bg_color);
			ExtTextOutW(hdc, 0, 0, ETO_OPAQUE, &ps.rcPaint, NULL, 0, NULL);
			SetBkColor(hdc, prev);
		}
		EndPaint(hwnd, &ps);
		if (h && !h->native_container
		    && !atomic_load_explicit(&h->destroyed, memory_order_acquire))
			egfx_host_request_redraw(h);
		return 0;
	}
	case WM_SHOWWINDOW:
		if (wp && h && !h->native_container
		    && !atomic_load_explicit(&h->destroyed, memory_order_acquire))
			egfx_host_request_redraw(h);
		break;
	case WM_MOUSELEAVE:
		if (h) {
			h->mouse_tracking = false;
			if (h->surf && GetCapture() != hwnd) {
				egfx_mutex_lock(&h->surf->mu);
				h->surf->mouse_down = false;
				egfx_mutex_unlock(&h->surf->mu);
				if (!h->native_container
				    && atomic_load_explicit(&h->pointer_mode, memory_order_acquire) != EGFX_POINTER_PASS_THROUGH) {
					egfx_input_event_t lev;
					memset(&lev, 0, sizeof lev);
					lev.type = EGFX_EV_POINTER_LEAVE;
					lev.x = h->last_mx;
					lev.y = h->last_my;
					lev.modifiers = win32_mods();
					egfx_surface_push_event(h->surf, &lev);
				}
			}
		}
		return 0;
	case WM_CAPTURECHANGED:
		if ((HWND) lp != hwnd)
			atomic_store_explicit(&g_w32_pointer_captured, 0, memory_order_release);
		if (h && (HWND) lp != hwnd) {
			if (h->pointer_locked)
				w32_set_pointer_lock(h, hwnd, false);
			if (h->surf) {
				bool was_down = false;
				egfx_mutex_lock(&h->surf->mu);
				was_down = h->surf->mouse_down;
				h->surf->mouse_down = false;
				egfx_mutex_unlock(&h->surf->mu);
				if (was_down && !h->native_container) {
					egfx_input_event_t fev;
					memset(&fev, 0, sizeof fev);
					fev.type = EGFX_EV_FOCUS_OUT;
					egfx_surface_push_event(h->surf, &fev);
				}
			}
		}
		return 0;
	case WM_MOUSEMOVE:
	case WM_LBUTTONDOWN:
	case WM_LBUTTONUP:
	case WM_MBUTTONDOWN:
	case WM_MBUTTONUP:
	case WM_RBUTTONDOWN:
	case WM_RBUTTONUP: {
		int pmode = h ? atomic_load_explicit(&h->pointer_mode, memory_order_acquire)
		              : EGFX_POINTER_PASS_THROUGH;
		if (h && !h->native_container && h->surf && pmode != EGFX_POINTER_PASS_THROUGH) {
			if (msg == WM_MOUSEMOVE && !h->mouse_tracking) {
				TRACKMOUSEEVENT tme;
				memset(&tme, 0, sizeof tme);
				tme.cbSize = sizeof tme;
				tme.dwFlags = TME_LEAVE;
				tme.hwndTrack = hwnd;
				if (TrackMouseEvent(&tme))
					h->mouse_tracking = true;
			}
			egfx_input_event_t ev;
			memset(&ev, 0, sizeof ev);
			double sc = h->scale > 0.0 ? h->scale : 1.0;
			ev.x = (double) ((short) LOWORD(lp)) / sc;
			ev.y = (double) ((short) HIWORD(lp)) / sc;
			ev.modifiers = win32_mods();
			if (msg == WM_MOUSEMOVE) {
				if (h->warping_cursor)
					return 0;
				ev.type = EGFX_EV_POINTER_MOVE;
				ev.code = (wp & MK_LBUTTON) ? 1u
				        : (wp & MK_MBUTTON) ? 2u
				        : (wp & MK_RBUTTON) ? 3u : 0u;
				if (h->pointer_locked) {
					int cx = (short) LOWORD(lp);
					int cy = (short) HIWORD(lp);
					int rdx = cx - h->lock_center_client.x;
					int rdy = cy - h->lock_center_client.y;
					if (rdx == 0 && rdy == 0)
						return 0;
					ev.dx = (double) rdx / sc;
					ev.dy = (double) rdy / sc;
					POINT cs = h->lock_center_client;
					ClientToScreen(hwnd, &cs);
					h->warping_cursor = true;
					SetCursorPos(cs.x, cs.y);
					h->warping_cursor = false;
				} else if (h->has_last_mouse) {
					ev.dx = ev.x - h->last_mx;
					ev.dy = ev.y - h->last_my;
				}
				h->last_mx = ev.x;
				h->last_my = ev.y;
				h->has_last_mouse = true;
				egfx_mutex_lock(&h->surf->mu);
				h->surf->mouse_x = ev.x;
				h->surf->mouse_y = ev.y;
				egfx_mutex_unlock(&h->surf->mu);
			} else if (msg == WM_LBUTTONDOWN || msg == WM_MBUTTONDOWN || msg == WM_RBUTTONDOWN) {
				egfx_gamepad_mark_focused(h->surf);
				ev.type = EGFX_EV_POINTER_DOWN;
				ev.code = (msg == WM_LBUTTONDOWN) ? 1u : (msg == WM_MBUTTONDOWN) ? 2u : 3u;
				{
					double max_d = (double) (GetSystemMetrics(SM_CXDOUBLECLK) / 2 + 2) / sc;
					if (max_d < 4.0) max_d = 4.0;
					ev.clicks = egfx_click_tracker_feed(
						&h->click_tracker, ev.code, true, ev.x, ev.y,
						(uint64_t) GetTickCount64(),
						(uint64_t) GetDoubleClickTime(), max_d);
				}
				int kmode = atomic_load_explicit(&h->keyboard_mode, memory_order_acquire);
				/* Never post cross-thread `w32_focus_emacs_parent' (`SendNotifyMessageW'
				   -> `SetFocus' on Emacs's GUI thread) during `EGFX_POINTER_CAPTURE'
				   button-down: an async `SetFocus' on another thread cancels Win32
				   `SetCapture(hwnd)' (`WM_CAPTURECHANGED') mid-drag.  Defer parent
				   Emacs focus transfer to `WM_*BUTTONUP' after `ReleaseCapture()'. */
				if (kmode == EGFX_KEYBOARD_RAW
				    || kmode == EGFX_KEYBOARD_IME
				    || pmode == EGFX_POINTER_LOCK)
					SetFocus(hwnd);
				else if (pmode != EGFX_POINTER_CAPTURE)
					w32_focus_emacs_parent(h, true);
				if (pmode == EGFX_POINTER_LOCK && msg == WM_LBUTTONDOWN)
					w32_set_pointer_lock(h, hwnd, true);
				else if (pmode == EGFX_POINTER_CAPTURE) {
					atomic_store_explicit(&g_w32_pointer_captured, 1, memory_order_release);
					SetCapture(hwnd);
				}
				egfx_mutex_lock(&h->surf->mu);
				h->surf->mouse_x = ev.x;
				h->surf->mouse_y = ev.y;
				h->surf->mouse_down = true;
				egfx_mutex_unlock(&h->surf->mu);
			} else {
				bool all_up = (wp & (MK_LBUTTON | MK_MBUTTON | MK_RBUTTON)) == 0;
				ev.type = EGFX_EV_POINTER_UP;
				ev.code = (msg == WM_LBUTTONUP) ? 1u : (msg == WM_MBUTTONUP) ? 2u : 3u;
				ev.clicks = egfx_click_tracker_feed(
					&h->click_tracker, ev.code, false, ev.x, ev.y,
					(uint64_t) GetTickCount64(), 0ULL, 0.0);
				egfx_mutex_lock(&h->surf->mu);
				h->surf->mouse_x = ev.x;
				h->surf->mouse_y = ev.y;
				if (all_up)
					h->surf->mouse_down = false;
				egfx_mutex_unlock(&h->surf->mu);
				if (!h->pointer_locked && all_up && GetCapture() == hwnd) {
					atomic_store_explicit(&g_w32_pointer_captured, 0, memory_order_release);
					ReleaseCapture();
				}
				if (all_up && pmode == EGFX_POINTER_CAPTURE) {
					int kmode = atomic_load_explicit(&h->keyboard_mode, memory_order_acquire);
					if (kmode != EGFX_KEYBOARD_RAW && kmode != EGFX_KEYBOARD_IME)
						w32_focus_emacs_parent(h, true);
				}
			}
			egfx_surface_push_event(h->surf, &ev);
			return 0;
		}
		break;
	}
	case WM_MOUSEWHEEL:
	case 0x020E: /* WM_MOUSEHWHEEL */
		if (h && !h->native_container && h->surf
		    && atomic_load_explicit(&h->pointer_mode, memory_order_acquire) != EGFX_POINTER_PASS_THROUGH) {
			POINT screen_pt = { (short) LOWORD(lp), (short) HIWORD(lp) };
			POINT pt = screen_pt;
			ScreenToClient(hwnd, &pt);
			if (!h->pointer_locked) {
				RECT cr = { 0, 0, 0, 0 };
				GetClientRect(hwnd, &cr);
				if (pt.x < 0 || pt.y < 0 || pt.x >= cr.right || pt.y >= cr.bottom) {
					HWND target = WindowFromPoint(screen_pt);
					if (target && target != hwnd && !IsChild(hwnd, target)) {
						DWORD target_pid = 0;
						GetWindowThreadProcessId(target, &target_pid);
						if (target_pid == GetCurrentProcessId())
							return SendMessageW(target, msg, wp, lp);
					}
					return 0;
				}
			}
			egfx_input_event_t ev;
			memset(&ev, 0, sizeof ev);
			ev.type = EGFX_EV_WHEEL;
			double sc = h->scale > 0.0 ? h->scale : 1.0;
			ev.x = (double) pt.x / sc;
			ev.y = (double) pt.y / sc;
			int raw_delta = (int) GET_WHEEL_DELTA_WPARAM(wp);
			bool precise = (raw_delta != 0 && (abs(raw_delta) % WHEEL_DELTA) != 0);
			if (precise) {
				ev.code = 1u;
				if (msg == WM_MOUSEWHEEL)
					ev.dy = (double) raw_delta * (36.0 / (double) WHEEL_DELTA);
				else
					ev.dx = -(double) raw_delta * (36.0 / (double) WHEEL_DELTA);
			} else {
				if (msg == WM_MOUSEWHEEL)
					ev.dy = (double) raw_delta / (double) WHEEL_DELTA;
				else
					ev.dx = -(double) raw_delta / (double) WHEEL_DELTA;
			}
			ev.modifiers = win32_mods();
			egfx_surface_push_event(h->surf, &ev);
			return 0;
		}
		break;
	case WM_SETFOCUS:
	case WM_KILLFOCUS:
		if (msg == WM_KILLFOCUS && h && h->pointer_locked)
			w32_set_pointer_lock(h, hwnd, false);
		if (msg == WM_SETFOCUS && h && h->surf)
			egfx_gamepad_mark_focused(h->surf);
		if (h && !h->native_container && h->surf
		    && (atomic_load_explicit(&h->keyboard_mode, memory_order_acquire) == EGFX_KEYBOARD_RAW
		        || atomic_load_explicit(&h->keyboard_mode, memory_order_acquire) == EGFX_KEYBOARD_IME
		        || atomic_load_explicit(&h->pointer_mode, memory_order_acquire) == EGFX_POINTER_LOCK)) {
			egfx_input_event_t ev;
			memset(&ev, 0, sizeof ev);
			ev.type = (msg == WM_SETFOCUS) ? EGFX_EV_FOCUS_IN : EGFX_EV_FOCUS_OUT;
			egfx_surface_push_event(h->surf, &ev);
			return 0;
		}
		break;
	case WM_KEYDOWN:
	case WM_KEYUP:
	case WM_SYSKEYDOWN:
	case WM_SYSKEYUP:
		if (h && !h->native_container && h->surf
		    && (atomic_load_explicit(&h->keyboard_mode, memory_order_acquire) == EGFX_KEYBOARD_RAW
		        || atomic_load_explicit(&h->keyboard_mode, memory_order_acquire) == EGFX_KEYBOARD_IME
		        || atomic_load_explicit(&h->pointer_mode, memory_order_acquire) == EGFX_POINTER_LOCK)) {
			egfx_input_event_t ev;
			memset(&ev, 0, sizeof ev);
			bool is_down = (msg == WM_KEYDOWN || msg == WM_SYSKEYDOWN);
			ev.type = is_down ? EGFX_EV_KEY_DOWN : EGFX_EV_KEY_UP;
			ev.code = egfx_key_from_win32(
				(uint32_t) ((lp >> 16) & 0xFFu), ((lp >> 24) & 1) != 0);
			ev.modifiers = win32_mods();
			ev.clicks = (is_down && ((lp >> 30) & 1)) ? 1u : 0u;
			bool raw_escape = is_down && (
				(ev.code == EGFX_KEY_ESCAPE && ev.modifiers == 0)
				|| (ev.modifiers == EGFX_MOD_CTRL
				    && (ev.code == EGFX_KEY_G || ev.code == EGFX_KEY_X || ev.code == EGFX_KEY_H))
				|| (ev.modifiers == EGFX_MOD_ALT && ev.code == EGFX_KEY_X));
			if (raw_escape && !(ev.code == EGFX_KEY_ESCAPE && ev.modifiers == 0)) {
				if (h->pointer_locked)
					w32_set_pointer_lock(h, hwnd, false);
				if (h->parent_hwnd) {
					SetFocus(h->parent_hwnd);
					PostMessageW(h->parent_hwnd, msg, wp, lp);
				}
				return 0;
			}
			egfx_surface_push_event(h->surf, &ev);
			if (raw_escape) {
				if (h->pointer_locked)
					w32_set_pointer_lock(h, hwnd, false);
				if (h->parent_hwnd && IsWindow(h->parent_hwnd))
					SetFocus(h->parent_hwnd);
			}
			return 0;
		}
		break;
	default:
		break;
	}
	return DefWindowProcW(hwnd, msg, wp, lp);
}

static BOOL CALLBACK
egfx_win32_reg_cb (PINIT_ONCE once, PVOID p, PVOID *ctx)
{
	(void) once; (void) p; (void) ctx;
	HINSTANCE hinst = GetModuleHandleW(NULL);
	WNDCLASSEXW wc;
	memset(&wc, 0, sizeof wc);
	wc.cbSize = sizeof wc;
	wc.style = CS_HREDRAW | CS_VREDRAW;
	wc.lpfnWndProc = egfx_win32_wndproc;
	wc.hInstance = hinst;
	wc.hbrBackground = NULL;
	wc.lpszClassName = EGFX_WIN32_CLASS;
	RegisterClassExW(&wc);

	HMODULE u32 = GetModuleHandleA("user32.dll");
	if (u32)
		g_get_dpi_for_window = (pfn_GetDpiForWindow) (void *)
			GetProcAddress(u32, "GetDpiForWindow");
	return TRUE;
}

typedef struct {
	DWORD pid;
	const WCHAR *title;
	double cw, ch;
	bool any;
	HWND best;
	double best_score;
} w32_enum_t;

static BOOL CALLBACK
w32_enum_cb (HWND hwnd, LPARAM lp)
{
	w32_enum_t *ec = (w32_enum_t *) lp;
	DWORD pid = 0;
	GetWindowThreadProcessId(hwnd, &pid);
	if (pid != ec->pid || (!IsWindowVisible(hwnd) && !IsIconic(hwnd)))
		return TRUE;
	WCHAR cls[64];
	if (GetClassNameW(hwnd, cls, 64) > 0 && wcscmp(cls, EGFX_WIN32_CLASS) == 0)
		return TRUE;
	int w = 0, h = 0;
	if (IsIconic(hwnd)) {
		WINDOWPLACEMENT wp;
		memset(&wp, 0, sizeof wp);
		wp.length = sizeof wp;
		if (!GetWindowPlacement(hwnd, &wp)) return TRUE;
		w = wp.rcNormalPosition.right - wp.rcNormalPosition.left;
		h = wp.rcNormalPosition.bottom - wp.rcNormalPosition.top;
	} else {
		RECT cr;
		if (!GetClientRect(hwnd, &cr)) return TRUE;
		w = cr.right - cr.left;
		h = cr.bottom - cr.top;
	}
	if (w < 16 || h < 16) return TRUE;
	ec->any = true;
	double score = (ec->cw > 0 && ec->ch > 0)
		? (fabs((double) w - ec->cw) + fabs((double) h - ec->ch)) : 0.0;
	if (ec->title && ec->title[0]) {
		WCHAR buf[512];
		if (GetWindowTextW(hwnd, buf, 512) > 0 && wcscmp(buf, ec->title) == 0)
			score -= 1000.0;
	}
	if (score < ec->best_score) { ec->best_score = score; ec->best = hwnd; }
	return TRUE;
}

static HWND
w32_find_win (uint64_t wid, const char *title, double cw, double ch)
{
	if (wid != 0) {
		HWND h = (HWND) (uintptr_t) wid;
		if (IsWindow(h)) return h;
	}
	WCHAR wt[512] = { 0 };
	if (title && title[0])
		MultiByteToWideChar(CP_UTF8, 0, title, -1, wt, 511);
	w32_enum_t ec;
	memset(&ec, 0, sizeof ec);
	ec.pid = GetCurrentProcessId();
	ec.title = wt[0] ? wt : NULL;
	ec.cw = cw; ec.ch = ch; ec.best_score = 1e18;
	EnumWindows(w32_enum_cb, (LPARAM) &ec);
	return ec.best;
}

static bool
w32_create_swapchain (egfx_host_t *h)
{
	if (!egfx_win32_ensure_d3d11())
		return false;

	/* Primary path: DirectComposition + DXGI Flip-Model premultiplied swapchain. */
	if (g_dcomp_dev) {
		static const DXGI_SWAP_EFFECT effects[] = {
			DXGI_SWAP_EFFECT_FLIP_DISCARD,
			DXGI_SWAP_EFFECT_FLIP_SEQUENTIAL
		};
		for (int i = 0; i < 2 && !h->swapchain; i++) {
			DXGI_SWAP_CHAIN_DESC1 scd;
			memset(&scd, 0, sizeof scd);
			scd.Width = 2;
			scd.Height = 2;
			scd.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
			scd.SampleDesc.Count = 1;
			scd.BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT;
			scd.BufferCount = 2;
			scd.Scaling = DXGI_SCALING_STRETCH;
			scd.SwapEffect = effects[i];
			scd.AlphaMode = DXGI_ALPHA_MODE_PREMULTIPLIED;
			if (FAILED(IDXGIFactory2_CreateSwapChainForComposition(
				    g_dxgi_factory, (IUnknown *) g_d3d_dev,
				    &scd, NULL, &h->swapchain))) {
				h->swapchain = NULL;
			}
		}
		if (h->swapchain) {
			EnterCriticalSection(&g_dcomp_mu);
			bool dc_ok =
				SUCCEEDED(g_dcomp_dev->lpVtbl->CreateTargetForHwnd(
					g_dcomp_dev, h->hwnd, TRUE, &h->dcomp_target))
				&& h->dcomp_target
				&& SUCCEEDED(g_dcomp_dev->lpVtbl->CreateVisual(
					g_dcomp_dev, &h->dcomp_visual))
				&& h->dcomp_visual
				&& SUCCEEDED(h->dcomp_visual->lpVtbl->SetContent(
					h->dcomp_visual, (IUnknown *) h->swapchain))
				&& SUCCEEDED(h->dcomp_target->lpVtbl->SetRoot(
					h->dcomp_target, h->dcomp_visual))
				&& SUCCEEDED(g_dcomp_dev->lpVtbl->Commit(g_dcomp_dev));
			LeaveCriticalSection(&g_dcomp_mu);
			if (dc_ok) {
				h->using_dcomp = true;
				return true;
			}
			EnterCriticalSection(&g_dcomp_mu);
			if (h->dcomp_visual) {
				h->dcomp_visual->lpVtbl->Release(h->dcomp_visual);
				h->dcomp_visual = NULL;
			}
			if (h->dcomp_target) {
				h->dcomp_target->lpVtbl->Release(h->dcomp_target);
				h->dcomp_target = NULL;
			}
			LeaveCriticalSection(&g_dcomp_mu);
			IDXGISwapChain1_Release(h->swapchain);
			h->swapchain = NULL;
		}
	}

	/* Fallback path: standard HWND Flip-Model (or Discard) swapchain. */
	static const DXGI_SWAP_EFFECT hwnd_effects[] = {
		DXGI_SWAP_EFFECT_FLIP_DISCARD,
		DXGI_SWAP_EFFECT_FLIP_SEQUENTIAL,
		DXGI_SWAP_EFFECT_DISCARD
	};
	for (int i = 0; i < 3 && !h->swapchain; i++) {
		DXGI_SWAP_CHAIN_DESC1 scd;
		memset(&scd, 0, sizeof scd);
		scd.Width = 2;
		scd.Height = 2;
		scd.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
		scd.SampleDesc.Count = 1;
		scd.BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT;
		scd.BufferCount = (i < 2) ? 2 : 1;
		scd.Scaling = DXGI_SCALING_STRETCH;
		scd.SwapEffect = hwnd_effects[i];
		scd.AlphaMode = DXGI_ALPHA_MODE_UNSPECIFIED;
		if (FAILED(IDXGIFactory2_CreateSwapChainForHwnd(
			    g_dxgi_factory, (IUnknown *) g_d3d_dev, h->hwnd,
			    &scd, NULL, NULL, &h->swapchain))) {
			h->swapchain = NULL;
		}
	}
	if (h->swapchain)
		IDXGIFactory2_MakeWindowAssociation(g_dxgi_factory, h->hwnd, DXGI_MWA_NO_WINDOW_CHANGES);
	h->using_dcomp = false;
	return h->swapchain != NULL;
}

static void
w32_release_swapchain (egfx_host_t *h)
{
	if (h->dcomp_target || h->dcomp_visual) {
		if (g_dcomp_mu_init) EnterCriticalSection(&g_dcomp_mu);
		if (h->dcomp_target) {
			h->dcomp_target->lpVtbl->SetRoot(h->dcomp_target, NULL);
			if (g_dcomp_dev)
				g_dcomp_dev->lpVtbl->Commit(g_dcomp_dev);
			h->dcomp_target->lpVtbl->Release(h->dcomp_target);
			h->dcomp_target = NULL;
		}
		if (h->dcomp_visual) {
			h->dcomp_visual->lpVtbl->SetContent(h->dcomp_visual, NULL);
			h->dcomp_visual->lpVtbl->Release(h->dcomp_visual);
			h->dcomp_visual = NULL;
		}
		if (g_dcomp_mu_init) LeaveCriticalSection(&g_dcomp_mu);
	}
	if (h->swapchain) {
		IDXGISwapChain1_Release(h->swapchain);
		h->swapchain = NULL;
	}
}

static DWORD WINAPI
w32_render_thread (LPVOID arg)
{
	egfx_host_t *h = (egfx_host_t *) arg;
	h->thread_id = GetCurrentThreadId();
	if (!w32_create_swapchain(h)) {
		h->init_ok = false;
		SetEvent(h->init_done);
		return 1;
	}

	egfx_gpu_desc_t desc;
	memset(&desc, 0, sizeof desc);
	desc.api = EGFX_GPU_D3D11;
	desc.d3d11_device = g_d3d_dev;
	desc.d3d11_context = g_d3d_ctx;
	desc.dxgi_swapchain = h->swapchain;
	desc.d3d11_composition = h->using_dcomp;
	h->surf->gpu_desc = desc;

	if (h->surf->vtable && h->surf->vtable->create) {
		h->surf->provider_user = h->surf->vtable->create(
			h->surf, egfx_get_host_api(), &desc, h->surf->init_args);
	}
	h->surf->gpu_ready = (!h->surf->vtable || !h->surf->vtable->create
	                      || h->surf->provider_user != NULL);
	h->init_ok = h->surf->gpu_ready;
	SetEvent(h->init_done);
	if (!h->init_ok)
		goto cleanup;

	LARGE_INTEGER qpc_freq;
	QueryPerformanceFrequency(&qpc_freq);
	double freq_d = qpc_freq.QuadPart > 0 ? (double) qpc_freq.QuadPart : 1000.0;
	LARGE_INTEGER last_frame_qpc;
	last_frame_qpc.QuadPart = 0;
	bool last_render_failed = false;

	int prev_dw = 0, prev_dh = 0;
	double prev_sc = 0.0;
	for (;;) {
		EnterCriticalSection(&h->mu);
		bool has_work = atomic_load_explicit(&h->destroyed, memory_order_acquire) != 0
			|| atomic_load_explicit(&h->dirty, memory_order_acquire) != 0
			|| h->pending_gpu_op != NULL
			|| h->pending_grab_op != NULL;
		double max_fps = h->max_fps;
		int dw_check = h->draw_w, dh_check = h->draw_h;
		LeaveCriticalSection(&h->mu);

		bool vis = atomic_load_explicit(&h->visible, memory_order_acquire) != 0;
		bool vsync = vis && atomic_load_explicit(&h->pacing, memory_order_acquire) == EGFX_PACING_VSYNC;

		if (!has_work) {
			DWORD wait_ms = INFINITE;
			if (vsync && dw_check > 0 && dh_check > 0 && egfx_core_needs_redraw(h->surf)) {
				if (last_render_failed) {
					wait_ms = 16;
				} else {
					double target_fps = (max_fps > 0.0) ? max_fps : 60.0;
					double period_ms = 1000.0 / target_fps;
					if (last_frame_qpc.QuadPart == 0) {
						wait_ms = 0;
					} else {
						LARGE_INTEGER now_qpc;
						QueryPerformanceCounter(&now_qpc);
						double elapsed_ms = (double) (now_qpc.QuadPart - last_frame_qpc.QuadPart)
							* 1000.0 / freq_d;
						if (elapsed_ms >= period_ms)
							wait_ms = 0;
						else
							wait_ms = (DWORD) ceil(period_ms - elapsed_ms);
					}
				}
			} else if (vis && last_render_failed && dw_check > 0 && dh_check > 0) {
				/* Bounded retry for ON_DEMAND frames that hit DXGI_STATUS_OCCLUDED
				   while the host Emacs window was covered or switched away. */
				wait_ms = 100;
			}
			if (wait_ms > 0)
				WaitForSingleObject(h->wake_ev, wait_ms);
		}
		if (atomic_load_explicit(&h->destroyed, memory_order_acquire)) {
			EnterCriticalSection(&h->mu);
			if (h->pending_gpu_op) {
				w32_gpu_op_t *op = h->pending_gpu_op;
				h->pending_gpu_op = NULL;
				op->done = true; op->ok = false;
				SetEvent(op->done_ev);
				if (--op->refcount == 0) { CloseHandle(op->done_ev); free(op); }
			}
			if (h->pending_grab_op) {
				w32_grab_op_t *gop = h->pending_grab_op;
				h->pending_grab_op = NULL;
				gop->done = true; gop->ok = false;
				SetEvent(gop->done_ev);
				if (--gop->refcount == 0) { CloseHandle(gop->done_ev); free(gop->buf); free(gop); }
			}
			LeaveCriticalSection(&h->mu);
			break;
		}

		EnterCriticalSection(&h->mu);
		w32_gpu_op_t *gpu_op = h->pending_gpu_op;
		if (gpu_op) {
			h->pending_gpu_op = NULL;
			if (!gpu_op->cancelled)
				gpu_op->started = true;
		}
		w32_grab_op_t *grab_op = h->pending_grab_op;
		if (grab_op)
			h->pending_grab_op = NULL;
		int dw = h->draw_w, dh = h->draw_h;
		double sc = h->scale > 0.0 ? h->scale : 1.0;
		uint64_t frame_gen = h->want_frame_gen;
		LeaveCriticalSection(&h->mu);

		if (gpu_op) {
			bool ok = (!gpu_op->cancelled && gpu_op->fn) ? gpu_op->fn(gpu_op->ctx) : false;
			EnterCriticalSection(&h->mu);
			gpu_op->ok = ok;
			gpu_op->done = true;
			SetEvent(gpu_op->done_ev);
			bool should_free = (--gpu_op->refcount == 0);
			LeaveCriticalSection(&h->mu);
			if (should_free) {
				CloseHandle(gpu_op->done_ev);
				free(gpu_op);
			}
		}
		if (grab_op) {
			bool ok = (!grab_op->cancelled && grab_op->buf)
				? egfx_core_grab_rgba(h->surf, grab_op->w, grab_op->h, grab_op->buf)
				: false;
			EnterCriticalSection(&h->mu);
			grab_op->ok = ok;
			grab_op->done = true;
			SetEvent(grab_op->done_ev);
			bool should_free = (--grab_op->refcount == 0);
			LeaveCriticalSection(&h->mu);
			if (should_free) {
				CloseHandle(grab_op->done_ev);
				free(grab_op->buf);
				free(grab_op);
			}
		}
		if ((dw != prev_dw || dh != prev_dh || sc != prev_sc) && dw > 0 && dh > 0) {
			prev_dw = dw; prev_dh = dh; prev_sc = sc;
			egfx_mutex_lock(&h->surf->mu);
			h->surf->phys_w = dw; h->surf->phys_h = dh; h->surf->scale = sc;
			egfx_mutex_unlock(&h->surf->mu);
			egfx_core_resize_surface(h->surf, dw, dh, sc);
		}
		bool was_dirty = atomic_exchange_explicit(&h->dirty, 0, memory_order_acq_rel) != 0;
		vis = atomic_load_explicit(&h->visible, memory_order_acquire) != 0;
		vsync = vis && atomic_load_explicit(&h->pacing, memory_order_acquire) == EGFX_PACING_VSYNC;
		if (vis && dw > 0 && dh > 0
		    && (was_dirty || last_render_failed || (vsync && egfx_core_needs_redraw(h->surf)))) {
			egfx_mutex_lock(&h->surf->mu);
			h->surf->phys_w = dw; h->surf->phys_h = dh; h->surf->scale = sc;
			egfx_mutex_unlock(&h->surf->mu);
			egfx_render_status_t st = egfx_core_render_surface(h->surf, dw, dh);
			if (st == EGFX_RENDER_PRESENTED) {
				last_render_failed = false;
				QueryPerformanceCounter(&last_frame_qpc);
				atomic_fetch_add_explicit(&h->surf->frames, 1, memory_order_relaxed);
			} else {
				last_render_failed = (st == EGFX_RENDER_BUSY);
			}
			EnterCriticalSection(&h->mu);
			if (frame_gen > h->done_frame_gen)
				h->done_frame_gen = frame_gen;
			if (h->frame_done_ev)
				SetEvent(h->frame_done_ev);
			LeaveCriticalSection(&h->mu);
		} else {
			if (!vis) {
				last_render_failed = false;
				if (was_dirty && h->surf)
					egfx_core_drain_hidden(h->surf);
			}
			EnterCriticalSection(&h->mu);
			if (frame_gen > h->done_frame_gen) {
				h->done_frame_gen = frame_gen;
				if (h->frame_done_ev)
					SetEvent(h->frame_done_ev);
			}
			LeaveCriticalSection(&h->mu);
		}
	}

cleanup:
	if (h->surf) {
		if (h->surf->vtable && h->surf->vtable->destroy && h->surf->provider_user) {
			h->surf->vtable->destroy(h->surf->provider_user);
			h->surf->provider_user = NULL;
		}
		egfx_core_destroy_blitter(h->surf);
	}
	w32_release_swapchain(h);
	egfx_core_notify_thread_exit();
	return 0;
}

void
egfx_host_get_caps (egfx_platform_caps_t *out)
{
	if (!out) return;
	egfx_win32_ensure_d3d11();
	out->platform = EGFX_PLATFORM_WIN32;
	out->platform_name = "windows-nt";
	out->display_name = "w32";
	out->gpu_api_name = "d3d11";
	out->supports_transparent = (g_dcomp_dev != NULL);
	out->supports_region_mask = true;
	out->supports_gestures = false;
	out->supports_capture_keys = true;
	out->supports_pointer_lock = true;
	out->supports_gamepad = egfx_gamepad_os_supported();
}

bool
egfx_host_platform_available (void)
{
	if (!egfx_win32_ensure_d3d11())
		return false;
	w32_enum_t ec;
	memset(&ec, 0, sizeof ec);
	ec.pid = GetCurrentProcessId();
	ec.best_score = 1e18;
	EnumWindows(w32_enum_cb, (LPARAM) &ec);
	return ec.any;
}

bool
egfx_host_native_container_available (void)
{
	w32_enum_t ec;
	memset(&ec, 0, sizeof ec);
	ec.pid = GetCurrentProcessId();
	ec.best_score = 1e18;
	EnumWindows(w32_enum_cb, (LPARAM) &ec);
	return ec.any;
}

static void
w32_restore_emacs_focus (egfx_host_t *h)
{
	if (!h || !h->hwnd || !IsWindow(h->hwnd)
	    || !h->parent_hwnd || !IsWindow(h->parent_hwnd))
		return;
	HWND foc = GetFocus();
	DWORD foc_tid = 0;
	if (!foc) {
		GUITHREADINFO gti;
		memset(&gti, 0, sizeof gti);
		gti.cbSize = sizeof gti;
		if (GetGUIThreadInfo(0, &gti) && gti.hwndFocus) {
			foc = gti.hwndFocus;
			foc_tid = GetWindowThreadProcessId(foc, NULL);
		}
	}
	if (!foc || (foc != h->hwnd && !IsChild(h->hwnd, foc)))
		return;
	DWORD cur_tid = GetCurrentThreadId();
	bool attached = (foc_tid != 0 && foc_tid != cur_tid
	                 && AttachThreadInput(cur_tid, foc_tid, TRUE) != 0);
	SetFocus(h->parent_hwnd);
	if (attached)
		AttachThreadInput(cur_tid, foc_tid, FALSE);
}

static void
w32_update_container_bg (egfx_host_t *h, const float bg_rgba[4])
{
	if (!h || !h->native_container || !bg_rgba)
		return;
	bool has_bg = (bg_rgba[3] > 0.01f);
	BYTE r = (BYTE) (fmin(1.0, fmax(0.0, (double) bg_rgba[0])) * 255.0 + 0.5);
	BYTE g = (BYTE) (fmin(1.0, fmax(0.0, (double) bg_rgba[1])) * 255.0 + 0.5);
	BYTE b = (BYTE) (fmin(1.0, fmax(0.0, (double) bg_rgba[2])) * 255.0 + 0.5);
	COLORREF col = RGB(r, g, b);
	bool changed = (h->has_container_bg != has_bg)
		|| (has_bg && h->container_bg_color != col);
	h->has_container_bg = has_bg;
	h->container_bg_color = col;
	if (changed && h->hwnd && IsWindow(h->hwnd)
	    && (GetWindowLongPtrW(h->hwnd, GWL_STYLE) & WS_VISIBLE) != 0)
		InvalidateRect(h->hwnd, NULL, FALSE);
}

static HWND
w32_popup_owner (HWND parent)
{
	if (!parent || !IsWindow(parent))
		return NULL;
	HWND root = GetAncestor(parent, GA_ROOT);
	return (root && IsWindow(root)) ? root : parent;
}

egfx_host_t *
egfx_host_create (egfx_surface_t *surf)
{
	if (!surf)
		return NULL;
	if (!surf->native_container && !egfx_win32_ensure_d3d11())
		return NULL;
	HWND owner = w32_find_win(0, NULL, 0, 0);
	if (!owner) return NULL;
	InitOnceExecuteOnce(&g_class_once, egfx_win32_reg_cb, NULL, NULL);

	egfx_host_t *h = calloc(1, sizeof *h);
	if (!h) return NULL;
	h->surf = surf;
	h->native_container = surf->native_container;
	h->parent_hwnd = owner;
	h->scale = 1.0;
	egfx_host_fsm_init(&h->fsm);
	surf->host = h;
	w32_update_container_bg(h, surf->cfg.bg_rgba);
	InitializeCriticalSection(&h->mu);
	InitializeCriticalSection(&h->op_mu);
	atomic_init(&h->destroyed, 0);
	atomic_init(&h->visible, 0);
	atomic_init(&h->dirty, 0);
	atomic_init(&h->cursor_kind, 0);
	atomic_init(&h->pointer_mode, EGFX_POINTER_PASS_THROUGH);
	atomic_init(&h->keyboard_mode, EGFX_KEYBOARD_EMACS);
	atomic_init(&h->pacing, EGFX_PACING_ON_DEMAND);

	/* Transparent DirectComposition overlays use an owned WS_POPUP with
	   WS_EX_NOREDIRECTIONBITMAP so DWM alpha-blends cleanly over BOTH Emacs
	   GDI and sibling WS_CHILD native containers (such as Edge WebView2),
	   avoiding Win32 WS_CLIPSIBLINGS black-void clipping.  Win32 requires a
	   top-level WS_POPUP owner (`GA_ROOT'), never a `WS_CHILD' child-frame. */
	h->is_popup = (!h->native_container && surf->cfg.transparent && g_dcomp_dev != NULL);
	HWND create_parent = h->is_popup ? w32_popup_owner(owner) : owner;
	h->popup_owner_hwnd = h->is_popup ? create_parent : NULL;
	DWORD ex_style = h->native_container ? 0u
		: (h->is_popup
		   ? (WS_EX_NOREDIRECTIONBITMAP | WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW)
		   : WS_EX_NOPARENTNOTIFY);
	DWORD style = h->native_container
		? (WS_CHILD | WS_CLIPSIBLINGS | WS_CLIPCHILDREN)
		: (h->is_popup ? WS_POPUP : (WS_CHILD | WS_CLIPSIBLINGS));
	h->hwnd = CreateWindowExW(
		ex_style, EGFX_WIN32_CLASS, L"", style,
		0, 0, 2, 2, create_parent, NULL, GetModuleHandleW(NULL), NULL);
	if (!h->hwnd) goto fail;
	SetWindowLongPtrW(h->hwnd, GWLP_USERDATA, (LONG_PTR) h);

	if (h->native_container) {
		memset(&surf->gpu_desc, 0, sizeof surf->gpu_desc);
		surf->gpu_desc.api = EGFX_GPU_NONE;
		surf->gpu_ready = true;
		if (surf->vtable && surf->vtable->create) {
			surf->provider_user = surf->vtable->create(
				surf, egfx_get_host_api(), &surf->gpu_desc, surf->init_args);
			if (!surf->provider_user)
				goto fail;
		}
		h->init_ok = true;
		return h;
	}

	h->init_done = CreateEventW(NULL, TRUE, FALSE, NULL);
	h->wake_ev = CreateEventW(NULL, FALSE, FALSE, NULL);
	h->frame_done_ev = CreateEventW(NULL, FALSE, FALSE, NULL);
	h->thread = CreateThread(NULL, 0, w32_render_thread, h, 0, &h->thread_id);
	if (!h->thread) goto fail;
	w32_wait_with_sendmsg(h->init_done, 5000);
	if (!h->init_ok) goto fail;
	return h;

fail:
	surf->host = NULL;
	egfx_host_destroy(h);
	return NULL;
}

/* Main-thread DirectComposition + SetWindowPos transaction batching
   (Windows equivalent of macOS CATransaction in `egfx--sync-pass'). */
#define W32_MAX_SYNC_BATCH 32

typedef struct {
	egfx_host_t *host;
	HWND parent;
	bool do_hide;
	HWND hide_cf;
	uint64_t target_gen;
	bool wait_render;
	bool do_swp;
	int x, y, w, h;
	UINT swp_flags;
	bool do_rgn;
	int rx1, ry1, rx2, ry2, rad;
	double sx, sy;
	int hole_count;
	egfx_rect_t holes[EGFX_MAX_HOLES];
	bool resize_container;
} w32_batch_item_t;

static int g_w32_sync_batch_depth = 0;
static int g_w32_batch_count = 0;
static bool g_w32_batch_dcomp_dirty = false;
static w32_batch_item_t g_w32_batch[W32_MAX_SYNC_BATCH];

static bool
w32_is_emacs_child_frame (HWND hwnd)
{
	if (!hwnd || !IsWindow(hwnd))
		return false;
	if ((GetWindowLongPtrW(hwnd, GWL_STYLE) & WS_CHILD) == 0)
		return false;
	WCHAR cls[32] = { 0 };
	int n = GetClassNameW(hwnd, cls, 31);
	return n == 5 && wcscmp(cls, L"Emacs") == 0;
}

/* Compute Z-order insertion target for `SetWindowPos':
   - For `WS_POPUP' DirectComposition overlays (`h->is_popup'), walk upward from
     the top-level Emacs root owner (`GA_ROOT') so overlays stay ordered by
     `(is_child_frame, z_index)' above their owner Emacs frame while NEVER
     jumping in front of external desktop windows (e.g. Telegram Desktop) or
     native Win32 dialogs above Emacs, and NEVER passing a `WS_EX_TOPMOST' HWND.
   - For `WS_CHILD' surfaces inside PARENT, keep `native_container' surfaces
     (Edge WebView2) below visible Emacs `WS_CHILD' child-frames and higher-Z
     sibling surfaces. */
static HWND
w32_insert_after_for_host (egfx_host_t *h, HWND parent)
{
	if (!h || !parent || !IsWindow(parent))
		return HWND_TOP;
	if (h->is_popup) {
		HWND root_owner = w32_popup_owner(parent);
		if (!root_owner || !IsWindow(root_owner))
			return HWND_TOP;
		int my_tier = w32_is_emacs_child_frame(parent) ? 1 : 0;
		int my_z = h->last_z_index;
		for (HWND c = GetWindow(root_owner, GW_HWNDPREV);
		     c != NULL;
		     c = GetWindow(c, GW_HWNDPREV)) {
			if (c == h->hwnd)
				continue;
			if ((GetWindowLongPtrW(c, GWL_STYLE) & WS_VISIBLE) == 0)
				continue;
			if ((GetWindowLongPtrW(c, GWL_EXSTYLE) & WS_EX_TOPMOST) != 0)
				return HWND_TOP;
			WCHAR cls[32] = { 0 };
			if (GetClassNameW(c, cls, 31) > 0 && wcscmp(cls, EGFX_WIN32_CLASS) == 0) {
				egfx_host_t *other = (egfx_host_t *) GetWindowLongPtrW(c, GWLP_USERDATA);
				if (other && other != h && other->is_popup
				    && w32_popup_owner(other->parent_hwnd) == root_owner) {
					int other_tier = w32_is_emacs_child_frame(other->parent_hwnd) ? 1 : 0;
					if (other_tier > my_tier
					    || (other_tier == my_tier && other->last_z_index > my_z))
						return c;
					continue;
				}
			}
			/* First visible non-topmost external window (or native dialog) above
			   `root_owner': insert immediately below it so background sync passes
			   never float Emacs GPU overlays over other applications. */
			return c;
		}
		return HWND_TOP;
	}
	if (w32_is_emacs_child_frame(parent))
		return HWND_TOP;
	HWND above_me = NULL;
	for (HWND c = GetWindow(parent, GW_CHILD); c != NULL; c = GetWindow(c, GW_HWNDNEXT)) {
		if (c == h->hwnd)
			continue;
		if ((GetWindowLongPtrW(c, GWL_STYLE) & WS_VISIBLE) == 0)
			continue;
		if (w32_is_emacs_child_frame(c)) {
			above_me = c;
			continue;
		}
		WCHAR cls[32] = { 0 };
		if (GetClassNameW(c, cls, 31) > 0 && wcscmp(cls, EGFX_WIN32_CLASS) == 0) {
			egfx_host_t *other = (egfx_host_t *) GetWindowLongPtrW(c, GWLP_USERDATA);
			if (other && other != h) {
				if ((h->native_container && !other->native_container)
				    || (h->native_container == other->native_container
				        && other->last_z_index > h->last_z_index)) {
					above_me = c;
				}
			}
		}
	}
	return above_me ? above_me : HWND_TOP;
}

static bool
w32_child_frame_needs_raise (HWND parent)
{
	if (!w32_is_emacs_child_frame(parent))
		return false;
	for (HWND prev = GetWindow(parent, GW_HWNDPREV);
	     prev != NULL;
	     prev = GetWindow(prev, GW_HWNDPREV)) {
		if ((GetWindowLongPtrW(prev, GWL_STYLE) & WS_VISIBLE) == 0)
			continue;
		if (!w32_is_emacs_child_frame(prev))
			return true;
	}
	return false;
}

static void
w32_raise_parent_child_frame (HWND parent)
{
	if (!w32_is_emacs_child_frame(parent))
		return;
	HWND root = GetAncestor(parent, GA_ROOT);
	if (root && IsIconic(root))
		return;
	UINT pf = SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE;
	if ((GetWindowLongPtrW(parent, GWL_STYLE) & WS_VISIBLE) == 0)
		pf |= SWP_SHOWWINDOW;
	SetWindowPos(parent, HWND_TOP, 0, 0, 0, 0, pf);
}

static void
w32_batch_remove_host (egfx_host_t *h)
{
	for (int i = 0; i < g_w32_batch_count; i++) {
		if (g_w32_batch[i].host == h) {
			g_w32_batch[i].host = NULL;
			g_w32_batch[i].do_hide = false;
			g_w32_batch[i].hide_cf = NULL;
		}
	}
}

static w32_batch_item_t *
w32_batch_slot (egfx_host_t *h)
{
	for (int i = 0; i < g_w32_batch_count; i++) {
		if (g_w32_batch[i].host == h)
			return &g_w32_batch[i];
	}
	if (g_w32_batch_count < W32_MAX_SYNC_BATCH)
		return &g_w32_batch[g_w32_batch_count++];
	return NULL;
}

static void
w32_apply_window_rgn (HWND hwnd, int rx1, int ry1, int rx2, int ry2, int rad,
                      double sx, double sy, int hole_count, const egfx_rect_t *holes)
{
	HRGN rgn = (rad > 1)
		? CreateRoundRectRgn(rx1, ry1, rx2 + 1, ry2 + 1, rad, rad)
		: CreateRectRgn(rx1, ry1, rx2, ry2);
	if (rgn) {
		for (int i = 0; i < hole_count; i++) {
			HRGN hr = CreateRectRgn(
				rx1 + (int) llround(holes[i].x * sx),
				ry1 + (int) llround(holes[i].y * sy),
				rx1 + (int) llround((holes[i].x + holes[i].w) * sx),
				ry1 + (int) llround((holes[i].y + holes[i].h) * sy));
			if (hr) { CombineRgn(rgn, rgn, hr, RGN_DIFF); DeleteObject(hr); }
		}
		if (SetWindowRgn(hwnd, rgn, TRUE) == 0)
			DeleteObject(rgn);
	}
}

static void
w32_wait_for_frame_gen (egfx_host_t *h, uint64_t target_gen, ULONGLONG deadline)
{
	if (!h || !h->frame_done_ev || target_gen == 0)
		return;
	for (;;) {
		if (atomic_load_explicit(&h->destroyed, memory_order_acquire))
			break;
		EnterCriticalSection(&h->mu);
		bool ready = (h->done_frame_gen >= target_gen);
		LeaveCriticalSection(&h->mu);
		if (ready)
			break;
		ULONGLONG now = GetTickCount64();
		if (now >= deadline)
			break;
		w32_wait_with_sendmsg(h->frame_done_ev, (DWORD) (deadline - now));
	}
}

static void
w32_commit_dcomp_now (void)
{
	if (g_dcomp_dev && g_dcomp_mu_init) {
		EnterCriticalSection(&g_dcomp_mu);
		g_dcomp_dev->lpVtbl->Commit(g_dcomp_dev);
		LeaveCriticalSection(&g_dcomp_mu);
	}
}

void
egfx_host_notify_frame_focus (egfx_host_t *h, bool focused)
{
	/* On Windows, invalidate live visible DirectComposition / DXGI swapchains
	   upon regaining OS frame focus so surfaces never stay blank after occlusion
	   or minimize/restore. */
	if (!h || !focused || h->native_container
	    || atomic_load_explicit(&h->destroyed, memory_order_acquire))
		return;
	if (atomic_load_explicit(&h->visible, memory_order_acquire))
		egfx_host_request_redraw(h);
}

bool
egfx_host_configure (egfx_host_t *h,
                     const egfx_host_target_t *target,
                     const egfx_surface_config_t *cfg)
{
	if (!h || !target || !cfg || atomic_load_explicit(&h->destroyed, memory_order_acquire))
		return false;

	egfx_host_resolved_target_t rt;
	egfx_host_resolve_target(target, false, false, &rt);

	atomic_store_explicit(&h->pointer_mode, (int) cfg->pointer_mode, memory_order_release);
	atomic_store_explicit(&h->keyboard_mode, (int) cfg->keyboard_mode, memory_order_release);
	atomic_store_explicit(&h->pacing, (int) cfg->pacing, memory_order_release);
	if (cfg->pointer_mode != EGFX_POINTER_LOCK && h->pointer_locked)
		w32_set_pointer_lock(h, h->hwnd, false);

	bool vis = egfx_host_fsm_want_mapped(cfg, rt.offset_x, rt.offset_y);
	egfx_host_plan_t plan;

	if (!vis) {
		egfx_host_set_ime_spot(h, false, 0.0, 0.0, 0.0, 0.0);
		w32_batch_remove_host(h);
		HWND hide_cf = NULL;
		if (rt.lookup_is_child && rt.lookup_window_id != 0) {
			HWND cf = (HWND) (uintptr_t) rt.lookup_window_id;
			if (w32_is_emacs_child_frame(cf)
			    && ((GetWindowLongPtrW(cf, GWL_STYLE) & WS_VISIBLE) != 0)) {
				hide_cf = cf;
			}
		}
		bool alive = h->hwnd && IsWindow(h->hwnd);
		bool hwnd_vis = alive && ((GetWindowLongPtrW(h->hwnd, GWL_STYLE) & WS_VISIBLE) != 0);
		if (!alive) {
			h->hwnd = NULL;
			h->parent_hwnd = NULL;
			h->has_last_cfg = false;
			egfx_host_fsm_invalidate_parent(&h->fsm);
		}
		egfx_host_fsm_evaluate(
			&h->fsm, cfg, rt.offset_x, rt.offset_y,
			h->fsm.parent_token, h->fsm.scale_x, h->fsm.scale_y, &plan);
		if (alive && plan.dirty == EGFX_HDIRTY_NONE && !hwnd_vis && !hide_cf)
			return true;
		EnterCriticalSection(&h->mu);
		h->max_fps = cfg->max_fps;
		LeaveCriticalSection(&h->mu);
		h->has_last_cfg = alive;
		h->last_vis = false;
		h->last_pointer_mode = cfg->pointer_mode;
		h->last_keyboard_mode = cfg->keyboard_mode;
		h->last_pacing = cfg->pacing;
		h->last_fps = cfg->max_fps;
		atomic_store_explicit(&h->visible, 0, memory_order_release);
		if (h->pointer_locked)
			w32_set_pointer_lock(h, h->hwnd, false);
		if (alive && (h->native_container
		              || cfg->keyboard_mode == EGFX_KEYBOARD_RAW
		              || cfg->keyboard_mode == EGFX_KEYBOARD_IME))
			w32_restore_emacs_focus(h);
		if (hwnd_vis || hide_cf) {
			w32_batch_item_t *it = (g_w32_sync_batch_depth > 0) ? w32_batch_slot(h) : NULL;
			if (it) {
				memset(it, 0, sizeof *it);
				it->host = h;
				it->do_hide = true;
				it->hide_cf = hide_cf;
				if (h->using_dcomp && hwnd_vis)
					g_w32_batch_dcomp_dirty = true;
			} else {
				if (hide_cf)
					ShowWindow(hide_cf, SW_HIDE);
				if (hwnd_vis) {
					ShowWindow(h->hwnd, SW_HIDE);
					if (h->using_dcomp)
						w32_commit_dcomp_now();
				}
			}
		}
		egfx_host_fsm_commit(&h->fsm, &plan);
		if (h->wake_ev) SetEvent(h->wake_ev);
		return true;
	}

	w32_update_container_bg(h, cfg->bg_rgba);

	HWND parent = w32_find_win(
		rt.lookup_window_id, rt.lookup_title,
		rt.lookup_content_w, rt.lookup_content_h);
	if (!parent) return false;
	HWND root_owner = w32_popup_owner(parent);

	/* Promote Emacs `child-frame' surfaces (`egaf-popup' modals & floating
	   monitors) to owned `WS_POPUP' DirectComposition windows whenever an
	   ancestor frame carries `WS_EX_LAYERED' (`alpha' frame transparency), so
	   popups and floats stay 100% crisp and opaque regardless of parent active
	   or inactive opacity. */
	bool parent_is_cf = w32_is_emacs_child_frame(parent);
	bool host_layered =
		(root_owner && (GetWindowLongPtrW(root_owner, GWL_EXSTYLE) & WS_EX_LAYERED) != 0)
		|| (parent_is_cf && (GetWindowLongPtrW(parent, GWL_EXSTYLE) & WS_EX_LAYERED) != 0);
	bool want_popup = !h->native_container && g_dcomp_dev != NULL
		&& (cfg->transparent || (parent_is_cf && host_layered));
	if (h->hwnd && IsWindow(h->hwnd) && want_popup != h->is_popup) {
		if (h->pointer_locked)
			w32_set_pointer_lock(h, h->hwnd, false);
		if (h->using_dcomp && g_dcomp_dev && g_dcomp_mu_init) {
			EnterCriticalSection(&g_dcomp_mu);
			if (h->dcomp_target) {
				h->dcomp_target->lpVtbl->SetRoot(h->dcomp_target, NULL);
				g_dcomp_dev->lpVtbl->Commit(g_dcomp_dev);
				h->dcomp_target->lpVtbl->Release(h->dcomp_target);
				h->dcomp_target = NULL;
			}
			LeaveCriticalSection(&g_dcomp_mu);
		}
		SetWindowLongPtrW(h->hwnd, GWLP_USERDATA, 0);
		DestroyWindow(h->hwnd);
		h->hwnd = NULL;
		h->parent_hwnd = NULL;
		h->popup_owner_hwnd = NULL;
		h->has_last_cfg = false;
	}

	/* Recover cleanly if a previous parent Emacs frame was deleted and Windows
	   destroyed our child HWND underneath us (`DestroyWindow' is recursive). */
	if (!h->hwnd || !IsWindow(h->hwnd)) {
		h->is_popup = want_popup;
		egfx_host_fsm_invalidate_parent(&h->fsm);
		if (h->native_container) {
			h->hwnd = NULL;
			h->parent_hwnd = NULL;
			h->popup_owner_hwnd = NULL;
			h->has_last_cfg = false;
			return false;
		}
		DWORD ex_style = h->is_popup
			? (WS_EX_NOREDIRECTIONBITMAP | WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW)
			: WS_EX_NOPARENTNOTIFY;
		DWORD style = h->is_popup ? WS_POPUP : (WS_CHILD | WS_CLIPSIBLINGS);
		HWND create_parent = h->is_popup ? root_owner : parent;
		HWND nh = CreateWindowExW(
			ex_style, EGFX_WIN32_CLASS, L"", style,
			0, 0, 2, 2, create_parent, NULL, GetModuleHandleW(NULL), NULL);
		if (!nh)
			return false;
		SetWindowLongPtrW(nh, GWLP_USERDATA, (LONG_PTR) h);
		h->hwnd = nh;
		h->parent_hwnd = parent;
		h->popup_owner_hwnd = h->is_popup ? create_parent : NULL;
		h->has_last_cfg = false;
		if (h->using_dcomp && g_dcomp_dev && h->dcomp_visual && g_dcomp_mu_init) {
			EnterCriticalSection(&g_dcomp_mu);
			if (h->dcomp_target) {
				h->dcomp_target->lpVtbl->SetRoot(h->dcomp_target, NULL);
				h->dcomp_target->lpVtbl->Release(h->dcomp_target);
				h->dcomp_target = NULL;
			}
			if (SUCCEEDED(g_dcomp_dev->lpVtbl->CreateTargetForHwnd(
			                  g_dcomp_dev, nh, TRUE, &h->dcomp_target))
			    && h->dcomp_target) {
				h->dcomp_target->lpVtbl->SetRoot(h->dcomp_target, h->dcomp_visual);
				g_dcomp_dev->lpVtbl->Commit(g_dcomp_dev);
			}
			LeaveCriticalSection(&g_dcomp_mu);
		}
	}

	/* Never map or re-show a top-level `WS_POPUP' overlay while the root Emacs
	   window is minimized to the taskbar (`IsIconic'). */
	if (h->is_popup && root_owner && IsIconic(root_owner)) {
		if ((GetWindowLongPtrW(h->hwnd, GWL_STYLE) & WS_VISIBLE) != 0) {
			ShowWindow(h->hwnd, SW_HIDE);
			if (h->using_dcomp)
				w32_commit_dcomp_now();
		}
		h->has_last_cfg = false;
		egfx_host_fsm_invalidate_parent(&h->fsm);
		return true;
	}

	/* GNU Emacs `w32' reports `window-inside-pixel-edges' directly in 1:1 Win32
	   client pixels (unlike macOS Cocoa 1x NSView points vs 2x backing pixels).
	   Never divide `GetClientRect' by `frame-pixel-width'/`height' (`lookup_content_w'/`h'),
	   which include menu/tool/scroll bars and outer frame chrome and would distort
	   both surface dimensions and `d2_vs' aspect ratios (`sx != sy'). */
	double sx = 1.0, sy = 1.0;

	egfx_host_fsm_evaluate(
		&h->fsm, cfg, rt.offset_x, rt.offset_y,
		(uintptr_t) parent, sx, sy, &plan);

	int px = plan.phys_x, py = plan.phys_y;
	int pw = plan.phys_w, ph = plan.phys_h;
	int sx_pos = px, sy_pos = py;
	if (h->is_popup) {
		POINT pt = { px, py };
		ClientToScreen(parent, &pt);
		sx_pos = pt.x;
		sy_pos = pt.y;
	}
	int rx1 = (int) llround((plan.vx1 - plan.x) * sx);
	int ry1 = (int) llround((plan.vy1 - plan.y) * sy);
	int rx2 = (int) llround((plan.vx2 - plan.x) * sx);
	int ry2 = (int) llround((plan.vy2 - plan.y) * sy);
	int rad = (int) llround(cfg->corner_radius * sx * 2.0);
	bool hwnd_vis = (GetWindowLongPtrW(h->hwnd, GWL_STYLE) & WS_VISIBLE) != 0;

	bool parent_child_frame = w32_is_emacs_child_frame(parent);
	bool parent_vis_ok = !parent_child_frame
		|| (((GetWindowLongPtrW(parent, GWL_STYLE) & WS_VISIBLE) != 0)
		    && !w32_child_frame_needs_raise(parent));
	bool popup_owner_changed = h->is_popup && root_owner && root_owner != h->popup_owner_hwnd;
	bool popup_pos_changed = h->is_popup
		&& (!h->has_last_cfg || popup_owner_changed
		    || h->last_sx != sx_pos || h->last_sy != sy_pos);
	bool rgn_box_changed = !h->has_last_cfg
		|| h->last_rx1 != rx1 || h->last_ry1 != ry1
		|| h->last_rx2 != rx2 || h->last_ry2 != ry2
		|| h->last_rad != rad;

	if (plan.dirty == EGFX_HDIRTY_NONE && hwnd_vis && parent_vis_ok
	    && !popup_pos_changed && !rgn_box_changed)
		return true;

	/* Avoid forcing WS_CLIPCHILDREN on Emacs parent when compositing a
	   transparent DirectComposition overlay so Emacs paints behind alpha. */
	if (!h->is_popup && (h->native_container || !cfg->transparent || !h->using_dcomp)) {
		LONG_PTR ps = GetWindowLongPtrW(parent, GWL_STYLE);
		if (!(ps & WS_CLIPCHILDREN))
			SetWindowLongPtrW(parent, GWL_STYLE, ps | WS_CLIPCHILDREN);
	}
	if (h->is_popup) {
		if (root_owner && root_owner != h->popup_owner_hwnd) {
			SetWindowLongPtrW(h->hwnd, GWLP_HWNDPARENT, (LONG_PTR) root_owner);
			h->popup_owner_hwnd = root_owner;
		}
		h->parent_hwnd = parent;
	} else if (parent != h->parent_hwnd) {
		SetParent(h->hwnd, parent);
		h->parent_hwnd = parent;
	}

	bool was_vis = (plan.prev_state == EGFX_HOST_STATE_MAPPED) && hwnd_vis;
	bool pos_same = ((plan.dirty & (EGFX_HDIRTY_PARENT | EGFX_HDIRTY_POS)) == 0)
		&& !popup_pos_changed;
	bool z_changed = ((plan.dirty & (EGFX_HDIRTY_PARENT | EGFX_HDIRTY_Z)) != 0);
	bool size_changed = ((plan.dirty & EGFX_HDIRTY_SIZE) != 0);
	bool geom_dirty = ((plan.dirty & (EGFX_HDIRTY_PARENT | EGFX_HDIRTY_POS
	                                  | EGFX_HDIRTY_SIZE | EGFX_HDIRTY_Z
	                                  | EGFX_HDIRTY_STYLE)) != 0)
		|| popup_pos_changed;
	bool rgn_dirty = ((plan.dirty & (EGFX_HDIRTY_CLIP | EGFX_HDIRTY_HOLES
	                                 | EGFX_HDIRTY_STYLE)) != 0)
		|| rgn_box_changed;
	bool need_container_resize = h->native_container
		&& (!was_vis || size_changed) && pw > 0 && ph > 0;
	bool need_swp = (geom_dirty || !was_vis || !parent_vis_ok);
	bool need_rgn = (rgn_dirty || !was_vis);
	bool need_pre_present = (!h->native_container && (!was_vis || size_changed) && pw > 0 && ph > 0);
	uint64_t target_gen = 0;

	EnterCriticalSection(&h->mu);
	h->draw_w = pw; h->draw_h = ph; h->scale = sx; h->max_fps = cfg->max_fps;
	if (need_pre_present)
		target_gen = ++h->want_frame_gen;
	LeaveCriticalSection(&h->mu);

	h->has_last_cfg = true;
	h->last_vis = true;
	h->last_transparent = cfg->transparent;
	h->last_parent = parent;
	h->last_px = px; h->last_py = py; h->last_pw = pw; h->last_ph = ph;
	h->last_sx = sx_pos; h->last_sy = sy_pos;
	h->last_z_index = cfg->z_index;
	h->last_rx1 = rx1; h->last_ry1 = ry1; h->last_rx2 = rx2; h->last_ry2 = ry2;
	h->last_rad = rad;
	h->last_scale = sx;
	h->last_pointer_mode = cfg->pointer_mode;
	h->last_keyboard_mode = cfg->keyboard_mode;
	h->last_pacing = cfg->pacing;
	h->last_fps = cfg->max_fps;
	h->last_right_hit_inset = cfg->right_hit_inset;
	h->last_hole_count = cfg->hole_count;
	if (cfg->hole_count > 0)
		memcpy(h->last_holes, cfg->holes, (size_t) cfg->hole_count * sizeof(egfx_rect_t));

	egfx_host_fsm_commit(&h->fsm, &plan);
	atomic_store_explicit(&h->visible, 1, memory_order_release);
	if (!h->native_container) {
		atomic_store_explicit(&h->dirty, 1, memory_order_release);
		if (h->wake_ev) SetEvent(h->wake_ev);
	}

	UINT swp = SWP_NOACTIVATE;
	if (!was_vis)
		swp |= SWP_SHOWWINDOW;
	if (size_changed)
		swp |= SWP_NOCOPYBITS;
	if (was_vis && pos_same)
		swp |= SWP_NOMOVE;
	if (was_vis && !size_changed)
		swp |= SWP_NOSIZE;
	if (!h->is_popup && was_vis && !z_changed && parent_vis_ok)
		swp |= SWP_NOZORDER;
	int target_x = h->is_popup ? sx_pos : px;
	int target_y = h->is_popup ? sy_pos : py;

	if (g_w32_sync_batch_depth > 0
	    && (need_swp || need_rgn || need_pre_present)) {
		w32_batch_item_t *it = w32_batch_slot(h);
		if (it) {
			memset(it, 0, sizeof *it);
			it->host = h;
			it->parent = parent;
			it->wait_render = need_pre_present;
			it->target_gen = target_gen;
			it->do_swp = need_swp;
			it->x = target_x;
			it->y = target_y;
			it->w = pw;
			it->h = ph;
			it->swp_flags = swp;
			it->do_rgn = need_rgn;
			it->rx1 = rx1; it->ry1 = ry1; it->rx2 = rx2; it->ry2 = ry2; it->rad = rad;
			it->sx = sx; it->sy = sy;
			it->hole_count = cfg->hole_count;
			if (cfg->hole_count > 0)
				memcpy(it->holes, cfg->holes,
				       (size_t) cfg->hole_count * sizeof(egfx_rect_t));
			it->resize_container = need_container_resize;
			if (h->using_dcomp && (need_swp || !was_vis))
				g_w32_batch_dcomp_dirty = true;
			return true;
		}
	}

	if (need_pre_present)
		w32_wait_for_frame_gen(h, target_gen, GetTickCount64() + 40ULL);
	if (need_rgn && !was_vis)
		w32_apply_window_rgn(h->hwnd, rx1, ry1, rx2, ry2, rad,
		                     sx, sy, cfg->hole_count, cfg->holes);
	if (need_swp) {
		w32_raise_parent_child_frame(parent);
		HWND after = (swp & SWP_NOZORDER) ? HWND_TOP : w32_insert_after_for_host(h, parent);
		SetWindowPos(h->hwnd, after, target_x, target_y, pw, ph, swp);
		if (h->native_container && !was_vis && h->has_container_bg
		    && GetWindow(h->hwnd, GW_CHILD) == NULL)
			RedrawWindow(h->hwnd, NULL, NULL,
			             RDW_INVALIDATE | RDW_UPDATENOW | RDW_NOCHILDREN);
		if (h->using_dcomp)
			w32_commit_dcomp_now();
	}
	if (need_rgn && was_vis)
		w32_apply_window_rgn(h->hwnd, rx1, ry1, rx2, ry2, rad,
		                     sx, sy, cfg->hole_count, cfg->holes);

	if (need_container_resize && h->surf) {
		egfx_mutex_lock(&h->surf->mu);
		h->surf->phys_w = pw;
		h->surf->phys_h = ph;
		h->surf->scale = sx;
		egfx_mutex_unlock(&h->surf->mu);
		egfx_core_resize_surface(h->surf, pw, ph, sx);
	}
	return true;
}

void
egfx_host_present_sync (egfx_host_t *h)
{
	if (!h || h->native_container
	    || atomic_load_explicit(&h->destroyed, memory_order_acquire)
	    || !atomic_load_explicit(&h->visible, memory_order_acquire))
		return;
	uint64_t target_gen = 0;
	EnterCriticalSection(&h->mu);
	target_gen = ++h->want_frame_gen;
	LeaveCriticalSection(&h->mu);
	atomic_store_explicit(&h->dirty, 1, memory_order_release);
	if (h->wake_ev)
		SetEvent(h->wake_ev);
	if (g_w32_sync_batch_depth > 0) {
		w32_batch_item_t *it = w32_batch_slot(h);
		if (it) {
			if (it->host != h) {
				memset(it, 0, sizeof *it);
				it->host = h;
			}
			it->wait_render = true;
			if (target_gen > it->target_gen)
				it->target_gen = target_gen;
			if (h->using_dcomp)
				g_w32_batch_dcomp_dirty = true;
			return;
		}
	}
	w32_wait_for_frame_gen(h, target_gen, GetTickCount64() + 40ULL);
	if (h->using_dcomp)
		w32_commit_dcomp_now();
}

void
egfx_host_request_redraw (egfx_host_t *h)
{
	if (!h || h->native_container
	    || atomic_load_explicit(&h->destroyed, memory_order_acquire))
		return;
	atomic_store_explicit(&h->dirty, 1, memory_order_release);
	if (h->wake_ev) SetEvent(h->wake_ev);
}

bool
egfx_host_run_on_gpu (egfx_host_t *h, bool (*fn)(void *ctx), void *ctx)
{
	if (!h || !fn || atomic_load_explicit(&h->destroyed, memory_order_acquire))
		return false;
	if (h->native_container)
		return fn(ctx);
	if (!h->thread)
		return false;
	if (GetCurrentThreadId() == h->thread_id)
		return fn(ctx);

	EnterCriticalSection(&h->op_mu);
	w32_gpu_op_t *op = calloc(1, sizeof *op);
	if (!op) {
		LeaveCriticalSection(&h->op_mu);
		return false;
	}
	op->done_ev = CreateEventW(NULL, TRUE, FALSE, NULL);
	if (!op->done_ev) {
		free(op);
		LeaveCriticalSection(&h->op_mu);
		return false;
	}
	op->fn = fn;
	op->ctx = ctx;
	op->refcount = 2;

	EnterCriticalSection(&h->mu);
	if (atomic_load_explicit(&h->destroyed, memory_order_acquire)) {
		LeaveCriticalSection(&h->mu);
		CloseHandle(op->done_ev);
		free(op);
		LeaveCriticalSection(&h->op_mu);
		return false;
	}
	h->pending_gpu_op = op;
	LeaveCriticalSection(&h->mu);
	SetEvent(h->wake_ev);

	for (;;) {
		DWORD wr = w32_wait_with_sendmsg(op->done_ev, 3000);
		EnterCriticalSection(&h->mu);
		if (op->done || atomic_load_explicit(&h->destroyed, memory_order_acquire)) {
			LeaveCriticalSection(&h->mu);
			break;
		}
		if (wr == WAIT_TIMEOUT) {
			if (!op->started) {
				op->cancelled = true;
				if (h->pending_gpu_op == op) {
					h->pending_gpu_op = NULL;
					op->refcount--;
				}
				LeaveCriticalSection(&h->mu);
				break;
			}
		}
		LeaveCriticalSection(&h->mu);
	}

	EnterCriticalSection(&h->mu);
	bool ok = op->done && op->ok;
	bool should_free = (--op->refcount == 0);
	LeaveCriticalSection(&h->mu);
	if (should_free) {
		CloseHandle(op->done_ev);
		free(op);
	}
	LeaveCriticalSection(&h->op_mu);
	return ok;
}

bool
egfx_host_grab_rgba (egfx_host_t *h, int w, int h_px, uint8_t *dst_rgba)
{
	if (!h || !h->thread || !dst_rgba || w <= 0 || h_px <= 0
	    || atomic_load_explicit(&h->destroyed, memory_order_acquire))
		return false;
	if (GetCurrentThreadId() == h->thread_id)
		return egfx_core_grab_rgba(h->surf, w, h_px, dst_rgba);

	size_t bytes = (size_t) w * (size_t) h_px * 4u;
	EnterCriticalSection(&h->op_mu);
	w32_grab_op_t *op = calloc(1, sizeof *op);
	if (!op) {
		LeaveCriticalSection(&h->op_mu);
		return false;
	}
	op->buf = malloc(bytes);
	op->done_ev = CreateEventW(NULL, TRUE, FALSE, NULL);
	if (!op->buf || !op->done_ev) {
		if (op->done_ev) CloseHandle(op->done_ev);
		free(op->buf);
		free(op);
		LeaveCriticalSection(&h->op_mu);
		return false;
	}
	op->w = w;
	op->h = h_px;
	op->refcount = 2;

	EnterCriticalSection(&h->mu);
	if (atomic_load_explicit(&h->destroyed, memory_order_acquire)) {
		LeaveCriticalSection(&h->mu);
		CloseHandle(op->done_ev);
		free(op->buf);
		free(op);
		LeaveCriticalSection(&h->op_mu);
		return false;
	}
	h->pending_grab_op = op;
	LeaveCriticalSection(&h->mu);
	SetEvent(h->wake_ev);

	w32_wait_with_sendmsg(op->done_ev, 3000);

	EnterCriticalSection(&h->mu);
	if (!op->done) {
		op->cancelled = true;
		if (h->pending_grab_op == op) {
			h->pending_grab_op = NULL;
			op->refcount--;
		}
	}
	bool ok = op->done && op->ok;
	if (ok)
		memcpy(dst_rgba, op->buf, bytes);
	bool should_free = (--op->refcount == 0);
	LeaveCriticalSection(&h->mu);
	if (should_free) {
		CloseHandle(op->done_ev);
		free(op->buf);
		free(op);
	}
	LeaveCriticalSection(&h->op_mu);
	return ok;
}

bool
egfx_host_get_raw_handle (egfx_host_t *h, egfx_raw_window_handle_t *out)
{
	if (!h || !out || atomic_load_explicit(&h->destroyed, memory_order_acquire))
		return false;
	/* When an external direct-GPU provider (e.g. wgpu/Vulkan/DX12) claims the
	   raw HWND from its render thread, release L0's default D3D11 swapchain so
	   DXGI allows the external swapchain exclusive ownership of the HWND. */
	if (!h->native_container && h->swapchain && GetCurrentThreadId() == h->thread_id) {
		w32_release_swapchain(h);
		if (h->surf)
			h->surf->gpu_desc.dxgi_swapchain = NULL;
	}
	memset(out, 0, sizeof *out);
	out->platform = EGFX_PLATFORM_WIN32;
	out->handle.win32.hwnd = h->hwnd;
	out->handle.win32.hinstance = GetModuleHandleW(NULL);
	return true;
}

void
egfx_host_destroy (egfx_host_t *h)
{
	if (!h) return;
	if (atomic_exchange_explicit(&h->destroyed, 1, memory_order_acq_rel) != 0)
		return;
	egfx_host_set_ime_spot(h, false, 0.0, 0.0, 0.0, 0.0);
	w32_batch_remove_host(h);
	atomic_store_explicit(&h->visible, 0, memory_order_release);
	if (h->pointer_locked)
		w32_set_pointer_lock(h, h->hwnd, false);
	if (h->native_container
	    || atomic_load_explicit(&h->keyboard_mode, memory_order_acquire) == EGFX_KEYBOARD_RAW
	    || atomic_load_explicit(&h->keyboard_mode, memory_order_acquire) == EGFX_KEYBOARD_IME)
		w32_restore_emacs_focus(h);
	if (h->hwnd && IsWindow(h->hwnd)
	    && (GetWindowLongPtrW(h->hwnd, GWL_STYLE) & WS_VISIBLE) != 0) {
		ShowWindow(h->hwnd, SW_HIDE);
		if (h->using_dcomp)
			w32_commit_dcomp_now();
	}
	if (h->native_container) {
		if (h->surf && h->surf->vtable && h->surf->vtable->destroy
		    && h->surf->provider_user) {
			h->surf->vtable->destroy(h->surf->provider_user);
			h->surf->provider_user = NULL;
		}
	}
	if (h->wake_ev) SetEvent(h->wake_ev);
	if (h->frame_done_ev) SetEvent(h->frame_done_ev);
	bool thread_exited = true;
	if (h->thread) {
		if (w32_wait_with_sendmsg(h->thread, 5000) != WAIT_OBJECT_0)
			thread_exited = false;
		CloseHandle(h->thread);
		h->thread = NULL;
	}
	if (h->hwnd) {
		if (IsWindow(h->hwnd)) {
			SetWindowLongPtrW(h->hwnd, GWLP_USERDATA, 0);
			DestroyWindow(h->hwnd);
		}
		h->hwnd = NULL;
	}
	if (!thread_exited)
		return; /* Avoid UAF if render thread wedged in driver. */
	if (h->init_done)     CloseHandle(h->init_done);
	if (h->wake_ev)       CloseHandle(h->wake_ev);
	if (h->frame_done_ev) CloseHandle(h->frame_done_ev);
	DeleteCriticalSection(&h->op_mu);
	DeleteCriticalSection(&h->mu);
	free(h);
}

void
egfx_host_set_cursor (egfx_host_t *h, int cursor_kind)
{
	if (!h || atomic_load_explicit(&h->destroyed, memory_order_acquire))
		return;
	int prev = atomic_exchange_explicit(&h->cursor_kind, cursor_kind, memory_order_acq_rel);
	if (prev != cursor_kind && h->hwnd && IsWindow(h->hwnd) && IsWindowVisible(h->hwnd)) {
		POINT pt;
		if (GetCursorPos(&pt) && WindowFromPoint(pt) == h->hwnd)
			PostMessageW(h->hwnd, WM_SETCURSOR, (WPARAM) h->hwnd,
			             MAKELPARAM(HTCLIENT, WM_MOUSEMOVE));
	}
}

bool
egfx_host_set_focus (egfx_host_t *h, bool focused)
{
	if (!h || !h->hwnd || !IsWindow(h->hwnd)
	    || atomic_load_explicit(&h->destroyed, memory_order_acquire))
		return false;
	if (focused) {
		if (!IsWindowVisible(h->hwnd) || !h->parent_hwnd || !IsWindow(h->parent_hwnd))
			return false;
		HWND root = GetAncestor(h->parent_hwnd, GA_ROOT);
		if (GetForegroundWindow() != (root ? root : h->parent_hwnd))
			return false;
		SetFocus(h->hwnd);
		HWND foc = GetFocus();
		return foc == h->hwnd || (foc && IsChild(h->hwnd, foc));
	}
	if (h->pointer_locked)
		w32_set_pointer_lock(h, h->hwnd, false);
	w32_restore_emacs_focus(h);
	return true;
}

typedef HANDLE EGFX_HIMC;
typedef struct {
	DWORD dwStyle;
	POINT ptCurrentPos;
	RECT  rcArea;
} egfx_w32_compform_t;
typedef struct {
	DWORD dwIndex;
	DWORD dwStyle;
	POINT ptCurrentPos;
	RECT  rcArea;
} egfx_w32_candform_t;
typedef struct {
	DWORD dwSize;
	DWORD dwCharPos;
	POINT pt;
	UINT  cLineHeight;
	RECT  rcDocument;
} egfx_w32_imecharpos_t;

#define EGFX_W32_WM_IME_STARTCOMPOSITION 0x010Du
#define EGFX_W32_WM_IME_ENDCOMPOSITION   0x010Eu
#define EGFX_W32_WM_IME_COMPOSITION      0x010Fu
#define EGFX_W32_WM_IME_SETCONTEXT       0x0281u
#define EGFX_W32_WM_IME_NOTIFY           0x0282u
#define EGFX_W32_WM_IME_REQUEST          0x0288u
#define EGFX_W32_IMN_CHANGECANDIDATE     0x0003u
#define EGFX_W32_IMN_OPENCANDIDATE       0x0005u
#define EGFX_W32_IMR_QUERYCHARPOSITION   0x0006u
#define EGFX_W32_GCS_COMPSTR             0x0008u
#define EGFX_W32_GCS_CURSORPOS           0x0080u
#define EGFX_W32_GCS_RESULTSTR           0x0800u
#define EGFX_W32_ISC_SHOWUICOMPWIN       0x80000000ULL
#define EGFX_W32_MAX_IME_SLOTS           16

typedef struct {
	HWND hwnd;
	HWND root_hwnd;
	WNDPROC orig_wndproc;
	egfx_host_t *owner;
	egfx_surface_t *surf;
	bool active;
	bool composing;
	LONG px, py, pw, ph;
} w32_ime_slot_t;

static INIT_ONCE g_w32_ime_once = INIT_ONCE_STATIC_INIT;
static CRITICAL_SECTION g_w32_ime_mu;
static UINT g_w32_ime_sync_msg;
static w32_ime_slot_t g_w32_ime_slots[EGFX_W32_MAX_IME_SLOTS];
static EGFX_HIMC (WINAPI *g_pImmGetContext)(HWND);
static BOOL (WINAPI *g_pImmReleaseContext)(HWND, EGFX_HIMC);
static BOOL (WINAPI *g_pImmSetCompositionWindow)(EGFX_HIMC, const egfx_w32_compform_t *);
static BOOL (WINAPI *g_pImmSetCandidateWindow)(EGFX_HIMC, const egfx_w32_candform_t *);
static LONG (WINAPI *g_pImmGetCompositionStringW)(EGFX_HIMC, DWORD, LPVOID, DWORD);

static BOOL CALLBACK
w32_ime_init_cb (PINIT_ONCE once, PVOID p, PVOID *ctx)
{
	(void) once; (void) p; (void) ctx;
	InitializeCriticalSection(&g_w32_ime_mu);
	g_w32_ime_sync_msg = RegisterWindowMessageW(L"EgfxWin32ImeSync");
	HMODULE imm = LoadLibraryExW(L"imm32.dll", NULL, LOAD_LIBRARY_SEARCH_SYSTEM32);
	if (!imm)
		imm = LoadLibraryW(L"imm32.dll");
	if (imm) {
		g_pImmGetContext = (EGFX_HIMC (WINAPI *)(HWND))
			(void *) GetProcAddress(imm, "ImmGetContext");
		g_pImmReleaseContext = (BOOL (WINAPI *)(HWND, EGFX_HIMC))
			(void *) GetProcAddress(imm, "ImmReleaseContext");
		g_pImmSetCompositionWindow = (BOOL (WINAPI *)(EGFX_HIMC, const egfx_w32_compform_t *))
			(void *) GetProcAddress(imm, "ImmSetCompositionWindow");
		g_pImmSetCandidateWindow = (BOOL (WINAPI *)(EGFX_HIMC, const egfx_w32_candform_t *))
			(void *) GetProcAddress(imm, "ImmSetCandidateWindow");
		g_pImmGetCompositionStringW = (LONG (WINAPI *)(EGFX_HIMC, DWORD, LPVOID, DWORD))
			(void *) GetProcAddress(imm, "ImmGetCompositionStringW");
	}
	return TRUE;
}

static void
w32_ime_ensure_init (void)
{
	InitOnceExecuteOnce(&g_w32_ime_once, w32_ime_init_cb, NULL, NULL);
}

static void
w32_emit_utf8_chunks (egfx_surface_t *surf, egfx_event_type_t type,
                      const char *utf8, uint32_t code_first,
                      uint32_t code_cont, uint32_t clicks_val)
{
	if (!surf || !utf8 || !utf8[0])
		return;
	size_t total = strlen(utf8);
	size_t pos = 0;
	bool first = true;
	while (pos < total) {
		size_t chunk = 0;
		while (pos + chunk < total) {
			uint8_t b = (uint8_t) utf8[pos + chunk];
			size_t clen = 1;
			if ((b & 0x80u) == 0) clen = 1;
			else if ((b & 0xE0u) == 0xC0u) clen = 2;
			else if ((b & 0xF0u) == 0xE0u) clen = 3;
			else if ((b & 0xF8u) == 0xF0u) clen = 4;
			if (pos + chunk + clen > total)
				clen = total - (pos + chunk);
			if (chunk > 0 && chunk + clen > 15)
				break;
			if (chunk == 0 && clen > 15)
				clen = 15;
			chunk += clen;
		}
		egfx_input_event_t ie;
		memset(&ie, 0, sizeof ie);
		ie.type = type;
		ie.code = first ? code_first : code_cont;
		ie.clicks = clicks_val;
		memcpy(ie.key_utf8, utf8 + pos, chunk);
		ie.key_utf8[chunk] = '\0';
		egfx_surface_push_event(surf, &ie);
		pos += chunk;
		first = false;
	}
}

static void
w32_ime_emit_clear (egfx_surface_t *surf)
{
	if (!surf)
		return;
	egfx_input_event_t ie;
	memset(&ie, 0, sizeof ie);
	ie.type = EGFX_EV_IME_PREEDIT;
	ie.code = 0;
	egfx_surface_push_event(surf, &ie);
}

static void
w32_ime_apply_spot_on_gui_thread (HWND hwnd, HWND root_hwnd,
                                  LONG px_root, LONG py_root, LONG pw, LONG ph)
{
	/* Guard against synchronous WM_IME_NOTIFY(IMN_SETCOMPOSITIONWINDOW /
	   IMN_SETCANDIDATEPOS) re-entry dispatched inside ImmSet* calls. */
	static atomic_uint_least32_t s_applying_tid = 0;
	uint32_t tid = (uint32_t) GetCurrentThreadId();
	if (atomic_load_explicit(&s_applying_tid, memory_order_relaxed) == tid)
		return;
	atomic_store_explicit(&s_applying_tid, tid, memory_order_relaxed);

	LONG px = px_root;
	LONG py = py_root;
	if (root_hwnd && root_hwnd != hwnd && IsWindow(root_hwnd)) {
		POINT pt = { px, py };
		MapWindowPoints(root_hwnd, hwnd, &pt, 1);
		px = pt.x;
		py = pt.y;
	}
	if (g_pImmGetContext && g_pImmReleaseContext) {
		EGFX_HIMC himc = g_pImmGetContext(hwnd);
		if (himc) {
			if (g_pImmSetCompositionWindow) {
				egfx_w32_compform_t cf;
				memset(&cf, 0, sizeof cf);
				cf.dwStyle = 0x0002; /* CFS_POINT */
				cf.ptCurrentPos.x = px;
				cf.ptCurrentPos.y = py;
				g_pImmSetCompositionWindow(himc, &cf);
			}
			if (g_pImmSetCandidateWindow) {
				for (DWORD idx = 0; idx < 4u; idx++) {
					egfx_w32_candform_t cdf;
					memset(&cdf, 0, sizeof cdf);
					cdf.dwIndex = idx;
					cdf.dwStyle = 0x0080; /* CFS_EXCLUDE */
					cdf.ptCurrentPos.x = px;
					cdf.ptCurrentPos.y = py + ph;
					cdf.rcArea.left   = px;
					cdf.rcArea.top    = py;
					cdf.rcArea.right  = px + pw;
					cdf.rcArea.bottom = py + ph;
					if (!g_pImmSetCandidateWindow(himc, &cdf) && idx > 0u)
						break;
				}
			}
			g_pImmReleaseContext(hwnd, himc);
		}
	}
	if (GetFocus() == hwnd)
		SetCaretPos((int) px, (int) py);
	atomic_store_explicit(&s_applying_tid, 0u, memory_order_relaxed);
}

static void
w32_ime_push_compstr_on_gui_thread (HWND hwnd, egfx_surface_t *surf)
{
	if (!surf || !g_pImmGetContext || !g_pImmReleaseContext
	    || !g_pImmGetCompositionStringW)
		return;
	EGFX_HIMC himc = g_pImmGetContext(hwnd);
	if (!himc)
		return;
	LONG byte_len = g_pImmGetCompositionStringW(himc, EGFX_W32_GCS_COMPSTR, NULL, 0);
	if (byte_len <= 0) {
		g_pImmReleaseContext(hwnd, himc);
		w32_ime_emit_clear(surf);
		return;
	}
	size_t wcap = ((size_t) byte_len / sizeof(WCHAR)) + 1u;
	WCHAR wstack[256];
	WCHAR *wbuf = (wcap <= 256u) ? wstack : (WCHAR *) malloc(wcap * sizeof(WCHAR));
	if (!wbuf) {
		g_pImmReleaseContext(hwnd, himc);
		return;
	}
	LONG got = g_pImmGetCompositionStringW(
		himc, EGFX_W32_GCS_COMPSTR, wbuf, (DWORD) ((wcap - 1u) * sizeof(WCHAR)));
	LONG cur_w = g_pImmGetCompositionStringW(himc, EGFX_W32_GCS_CURSORPOS, NULL, 0);
	g_pImmReleaseContext(hwnd, himc);

	if (got <= 0) {
		if (wbuf != wstack)
			free(wbuf);
		w32_ime_emit_clear(surf);
		return;
	}
	size_t nw = (size_t) got / sizeof(WCHAR);
	wbuf[nw] = L'\0';
	if (cur_w < 0 || (size_t) cur_w > nw)
		cur_w = (LONG) nw;
	uint32_t cur_chars = 0;
	for (size_t i = 0; i < (size_t) cur_w; i++) {
		WCHAR c = wbuf[i];
		if (c >= 0xD800 && c <= 0xDBFF && i + 1u < (size_t) cur_w
		    && wbuf[i + 1u] >= 0xDC00 && wbuf[i + 1u] <= 0xDFFF)
			i++;
		cur_chars++;
	}
	char u8stack[768];
	int u8need = WideCharToMultiByte(CP_UTF8, 0, wbuf, (int) nw, NULL, 0, NULL, NULL);
	if (u8need <= 0) {
		if (wbuf != wstack)
			free(wbuf);
		w32_ime_emit_clear(surf);
		return;
	}
	char *u8 = ((size_t) u8need + 1u <= sizeof u8stack)
		? u8stack : (char *) malloc((size_t) u8need + 1u);
	if (u8) {
		int written = WideCharToMultiByte(CP_UTF8, 0, wbuf, (int) nw, u8, u8need, NULL, NULL);
		if (written > 0) {
			u8[written] = '\0';
			w32_emit_utf8_chunks(surf, EGFX_EV_IME_PREEDIT, u8, 1u, 2u, cur_chars);
		} else {
			w32_ime_emit_clear(surf);
		}
		if (u8 != u8stack)
			free(u8);
	}
	if (wbuf != wstack)
		free(wbuf);
}

static LRESULT CALLBACK
w32_emacs_ime_wndproc (HWND hwnd, UINT msg, WPARAM wp, LPARAM lp)
{
	WNDPROC orig = NULL;
	HWND root_hwnd = hwnd;
	egfx_surface_t *surf = NULL;
	bool active = false;
	bool was_composing = false;
	LONG px = 0, py = 0, pw = 2, ph = 18;

	EnterCriticalSection(&g_w32_ime_mu);
	for (int i = 0; i < EGFX_W32_MAX_IME_SLOTS; i++) {
		w32_ime_slot_t *s = &g_w32_ime_slots[i];
		if (s->hwnd == hwnd) {
			orig = s->orig_wndproc;
			root_hwnd = s->root_hwnd ? s->root_hwnd : hwnd;
			active = s->active;
			was_composing = s->composing;
			px = s->px; py = s->py; pw = s->pw; ph = s->ph;
			if (msg == EGFX_W32_WM_IME_STARTCOMPOSITION && active)
				s->composing = true;
			else if (msg == EGFX_W32_WM_IME_ENDCOMPOSITION)
				s->composing = false;
			if ((active || was_composing) && s->surf
			    && !atomic_load_explicit(&s->surf->destroyed, memory_order_acquire)) {
				surf = s->surf;
				egfx_surface_retain(surf);
			}
			if (msg == WM_NCDESTROY) {
				s->hwnd = NULL;
				s->root_hwnd = NULL;
				s->orig_wndproc = NULL;
				s->owner = NULL;
				s->surf = NULL;
				s->active = false;
				s->composing = false;
			}
			break;
		}
	}
	LeaveCriticalSection(&g_w32_ime_mu);

	if (g_w32_ime_sync_msg != 0 && msg == g_w32_ime_sync_msg) {
		if (wp == 1u
		    && atomic_load_explicit(&g_w32_pointer_captured, memory_order_acquire) == 0) {
			HWND root = GetAncestor(hwnd, GA_ROOT);
			HWND top = (root && IsWindow(root)) ? root : hwnd;
			if (GetForegroundWindow() != top)
				SetForegroundWindow(top);
			if (GetFocus() != hwnd)
				SetFocus(hwnd);
		}
		if (active)
			w32_ime_apply_spot_on_gui_thread(hwnd, root_hwnd, px, py, pw, ph);
		if (surf)
			egfx_surface_release(surf);
		return 0;
	}

	if (!orig) {
		if (surf)
			egfx_surface_release(surf);
		return DefWindowProcW(hwnd, msg, wp, lp);
	}

	switch (msg) {
	case EGFX_W32_WM_IME_SETCONTEXT:
		if (active) {
			lp &= ~(LPARAM) EGFX_W32_ISC_SHOWUICOMPWIN;
			LRESULT r = CallWindowProcW(orig, hwnd, msg, wp, lp);
			w32_ime_apply_spot_on_gui_thread(hwnd, root_hwnd, px, py, pw, ph);
			if (surf)
				egfx_surface_release(surf);
			return r;
		}
		break;

	case EGFX_W32_WM_IME_REQUEST:
		if (active && wp == EGFX_W32_IMR_QUERYCHARPOSITION && lp != 0) {
			egfx_w32_imecharpos_t *cp = (egfx_w32_imecharpos_t *) lp;
			if (cp->dwSize >= sizeof(*cp)) {
				HWND base = (root_hwnd && IsWindow(root_hwnd)) ? root_hwnd : hwnd;
				POINT spt = { px, py };
				ClientToScreen(base, &spt);
				RECT cr = { 0, 0, 0, 0 };
				GetClientRect(base, &cr);
				POINT tl = { cr.left, cr.top };
				POINT br = { cr.right, cr.bottom };
				ClientToScreen(base, &tl);
				ClientToScreen(base, &br);
				cp->pt = spt;
				cp->cLineHeight = (UINT) ph;
				cp->rcDocument.left   = tl.x;
				cp->rcDocument.top    = tl.y;
				cp->rcDocument.right  = br.x;
				cp->rcDocument.bottom = br.y;
				if (surf)
					egfx_surface_release(surf);
				return TRUE;
			}
		}
		break;

	case EGFX_W32_WM_IME_STARTCOMPOSITION:
		if (active) {
			w32_ime_apply_spot_on_gui_thread(hwnd, root_hwnd, px, py, pw, ph);
			if (surf)
				egfx_surface_release(surf);
			/* Suppress Emacs's (8,0) cursor reset and DefWindowProcW's legacy
			   white GDI preedit rectangle; preedit renders inline in GPU. */
			return 0;
		}
		break;

	case EGFX_W32_WM_IME_COMPOSITION:
		if (active) {
			w32_ime_apply_spot_on_gui_thread(hwnd, root_hwnd, px, py, pw, ph);
			if ((lp & EGFX_W32_GCS_RESULTSTR) != 0) {
				if ((lp & EGFX_W32_GCS_COMPSTR) == 0 && surf)
					w32_ime_emit_clear(surf);
				CallWindowProcW(orig, hwnd, msg, wp,
				                (LPARAM) (lp & EGFX_W32_GCS_RESULTSTR));
			}
			if ((lp & EGFX_W32_GCS_COMPSTR) != 0 && surf)
				w32_ime_push_compstr_on_gui_thread(hwnd, surf);
			if (surf)
				egfx_surface_release(surf);
			return 0;
		}
		break;

	case EGFX_W32_WM_IME_ENDCOMPOSITION:
		if (active || was_composing) {
			if (surf)
				w32_ime_emit_clear(surf);
		}
		break;

	case EGFX_W32_WM_IME_NOTIFY:
		if (active && (wp == EGFX_W32_IMN_OPENCANDIDATE
		               || wp == EGFX_W32_IMN_CHANGECANDIDATE))
			w32_ime_apply_spot_on_gui_thread(hwnd, root_hwnd, px, py, pw, ph);
		break;

	default:
		break;
	}

	if (surf)
		egfx_surface_release(surf);
	return CallWindowProcW(orig, hwnd, msg, wp, lp);
}

static w32_ime_slot_t *
w32_ime_ensure_subclass_locked (HWND hwnd)
{
	if (!hwnd || !IsWindow(hwnd))
		return NULL;
	DWORD pid = 0;
	GetWindowThreadProcessId(hwnd, &pid);
	if (pid != GetCurrentProcessId())
		return NULL;
	int free_idx = -1;
	for (int i = 0; i < EGFX_W32_MAX_IME_SLOTS; i++) {
		if (g_w32_ime_slots[i].hwnd == hwnd)
			return &g_w32_ime_slots[i];
		if (free_idx < 0 && g_w32_ime_slots[i].hwnd == NULL)
			free_idx = i;
	}
	if (free_idx < 0)
		return NULL;
	WNDPROC cur = (WNDPROC) GetWindowLongPtrW(hwnd, GWLP_WNDPROC);
	if (!cur || cur == w32_emacs_ime_wndproc)
		return NULL;
	w32_ime_slot_t *s = &g_w32_ime_slots[free_idx];
	memset(s, 0, sizeof *s);
	s->hwnd = hwnd;
	s->orig_wndproc = cur;
	SetLastError(0);
	LONG_PTR prev = SetWindowLongPtrW(hwnd, GWLP_WNDPROC, (LONG_PTR) w32_emacs_ime_wndproc);
	if (prev == 0 && GetLastError() != 0) {
		memset(s, 0, sizeof *s);
		return NULL;
	}
	if (prev != 0 && (WNDPROC) prev != cur && (WNDPROC) prev != w32_emacs_ime_wndproc)
		s->orig_wndproc = (WNDPROC) prev;
	return s;
}

static void
w32_focus_emacs_parent (egfx_host_t *h, bool activate_window)
{
	if (!h || !h->parent_hwnd || !IsWindow(h->parent_hwnd))
		return;
	if (atomic_load_explicit(&g_w32_pointer_captured, memory_order_acquire) != 0)
		return;
	HWND target = h->parent_hwnd;
	HWND root = GetAncestor(target, GA_ROOT);
	HWND top = (root && IsWindow(root)) ? root : target;
	if (target != top
	    && (GetWindowLongPtrW(target, GWL_EXSTYLE) & WS_EX_NOACTIVATE) != 0)
		target = top;
	DWORD target_tid = GetWindowThreadProcessId(target, NULL);
	GUITHREADINFO gti;
	memset(&gti, 0, sizeof gti);
	gti.cbSize = sizeof gti;
	HWND cur_foc = (target_tid && GetGUIThreadInfo(target_tid, &gti))
		? gti.hwndFocus : GetFocus();
	if ((!activate_window || GetForegroundWindow() == top) && cur_foc == target)
		return;

	w32_ime_ensure_init();
	bool subclassed = false;
	EnterCriticalSection(&g_w32_ime_mu);
	if (w32_ime_ensure_subclass_locked(target))
		subclassed = true;
	LeaveCriticalSection(&g_w32_ime_mu);

	if (subclassed && g_w32_ime_sync_msg != 0 && target_tid != GetCurrentThreadId()) {
		if (activate_window && GetForegroundWindow() != top)
			SetForegroundWindow(top);
		SendNotifyMessageW(target, g_w32_ime_sync_msg, 1u, 0);
		return;
	}

	if (activate_window && GetForegroundWindow() != top)
		SetForegroundWindow(top);
	DWORD cur_tid = GetCurrentThreadId();
	bool attached = (target_tid != 0 && target_tid != cur_tid
	                 && AttachThreadInput(cur_tid, target_tid, TRUE) != 0);
	SetFocus(target);
	if (attached)
		AttachThreadInput(cur_tid, target_tid, FALSE);
}

void
egfx_host_set_ime_spot (egfx_host_t *h, bool active,
                        double x, double y, double w, double h_px)
{
	if (!h)
		return;
	w32_ime_ensure_init();

	if (!active || atomic_load_explicit(&h->destroyed, memory_order_acquire)
	    || !h->parent_hwnd || !IsWindow(h->parent_hwnd)) {
		egfx_surface_t *clear_surf = NULL;
		EnterCriticalSection(&g_w32_ime_mu);
		for (int i = 0; i < EGFX_W32_MAX_IME_SLOTS; i++) {
			w32_ime_slot_t *s = &g_w32_ime_slots[i];
			if (s->hwnd && s->owner == h) {
				if (s->composing && !clear_surf && s->surf
				    && !atomic_load_explicit(&s->surf->destroyed, memory_order_acquire)) {
					clear_surf = s->surf;
					egfx_surface_retain(clear_surf);
				}
				s->active = false;
				s->composing = false;
				s->owner = NULL;
				s->surf = NULL;
			}
		}
		LeaveCriticalSection(&g_w32_ime_mu);
		if (clear_surf) {
			w32_ime_emit_clear(clear_surf);
			egfx_surface_release(clear_surf);
		}
		return;
	}

	HWND parent = h->parent_hwnd;
	HWND root = GetAncestor(parent, GA_ROOT);
	HWND top = (root && IsWindow(root)) ? root : parent;
	double sx = h->fsm.scale_x > 0.0 ? h->fsm.scale_x : 1.0;
	double sy = h->fsm.scale_y > 0.0 ? h->fsm.scale_y : 1.0;
	LONG px = (LONG) llround(x * sx);
	LONG py = (LONG) llround(y * sy);
	LONG pw = (LONG) llround((w > 1.0 ? w : 2.0) * sx);
	LONG ph = (LONG) llround((h_px > 1.0 ? h_px : 18.0) * sy);
	if (pw < 2) pw = 2;
	if (ph < 12) ph = 12;

	HWND targets[2] = { top, (parent != top) ? parent : NULL };
	EnterCriticalSection(&g_w32_ime_mu);
	for (int i = 0; i < EGFX_W32_MAX_IME_SLOTS; i++) {
		w32_ime_slot_t *s = &g_w32_ime_slots[i];
		if (s->hwnd && s->owner == h && s->hwnd != targets[0] && s->hwnd != targets[1]) {
			s->active = false;
			s->composing = false;
			s->owner = NULL;
			s->surf = NULL;
		}
	}
	for (int t = 0; t < 2; t++) {
		if (!targets[t])
			continue;
		w32_ime_slot_t *s = w32_ime_ensure_subclass_locked(targets[t]);
		if (s) {
			s->root_hwnd = top;
			s->owner = h;
			s->surf = h->surf;
			s->active = true;
			s->px = px;
			s->py = py;
			s->pw = pw;
			s->ph = ph;
		}
	}
	LeaveCriticalSection(&g_w32_ime_mu);

	for (int t = 0; t < 2; t++) {
		HWND th = targets[t];
		if (!th)
			continue;
		DWORD tid = GetWindowThreadProcessId(th, NULL);
		if (tid == GetCurrentThreadId())
			w32_ime_apply_spot_on_gui_thread(th, top, px, py, pw, ph);
		else if (g_w32_ime_sync_msg != 0)
			SendNotifyMessageW(th, g_w32_ime_sync_msg, 0, 0);
	}
}

void
egfx_host_sync_batch_begin (void)
{
	if (g_w32_sync_batch_depth == 0) {
		g_w32_batch_count = 0;
		g_w32_batch_dcomp_dirty = false;
	}
	g_w32_sync_batch_depth++;
}

void
egfx_host_sync_batch_end (void)
{
	if (g_w32_sync_batch_depth <= 0)
		return;
	if (--g_w32_sync_batch_depth > 0)
		return;

	int cnt = g_w32_batch_count;
	bool dcomp_dirty = g_w32_batch_dcomp_dirty;
	g_w32_batch_count = 0;
	g_w32_batch_dcomp_dirty = false;

	if (cnt > 0) {
		/* 1. Wait in parallel (shared 40 ms budget) for every resized/shown
		      D3D11 swapchain to finish presenting its crisp new frame. */
		ULONGLONG deadline = GetTickCount64() + 40ULL;
		for (int i = 0; i < cnt; i++) {
			w32_batch_item_t *it = &g_w32_batch[i];
			if (it->host && !it->do_hide && it->wait_render)
				w32_wait_for_frame_gen(it->host, it->target_gen, deadline);
		}
		/* 2. Apply HRGN masks and SetWindowPos calls for visible/incoming
		      surfaces first, synchronously painting newly-shown native
		      containers so they cover outgoing surfaces before any hide. */
		for (int i = 0; i < cnt; i++) {
			w32_batch_item_t *it = &g_w32_batch[i];
			if (it->do_hide)
				continue;
			egfx_host_t *h = it->host;
			if (!h || !h->hwnd || !IsWindow(h->hwnd)
			    || atomic_load_explicit(&h->destroyed, memory_order_acquire))
				continue;
			bool already_vis = (GetWindowLongPtrW(h->hwnd, GWL_STYLE) & WS_VISIBLE) != 0;
			if (it->do_rgn && !already_vis)
				w32_apply_window_rgn(h->hwnd, it->rx1, it->ry1, it->rx2, it->ry2,
				                     it->rad, it->sx, it->sy, it->hole_count, it->holes);
			if (it->do_swp) {
				w32_raise_parent_child_frame(it->parent);
				HWND after = (it->swp_flags & SWP_NOZORDER)
					? HWND_TOP
					: w32_insert_after_for_host(h, it->parent);
				SetWindowPos(h->hwnd, after, it->x, it->y, it->w, it->h, it->swp_flags);
				if (h->native_container && !already_vis && h->has_container_bg
				    && GetWindow(h->hwnd, GW_CHILD) == NULL)
					RedrawWindow(h->hwnd, NULL, NULL,
					             RDW_INVALIDATE | RDW_UPDATENOW | RDW_NOCHILDREN);
				if (h->using_dcomp)
					dcomp_dirty = true;
			}
			if (it->do_rgn && already_vis)
				w32_apply_window_rgn(h->hwnd, it->rx1, it->ry1, it->rx2, it->ry2,
				                     it->rad, it->sx, it->sy, it->hole_count, it->holes);
			if (it->resize_container && h->surf && it->w > 0 && it->h > 0) {
				egfx_mutex_lock(&h->surf->mu);
				h->surf->phys_w = it->w;
				h->surf->phys_h = it->h;
				h->surf->scale = it->sx;
				egfx_mutex_unlock(&h->surf->mu);
				egfx_core_resize_surface(h->surf, it->w, it->h, it->sx);
			}
		}
		/* 3. Hide outgoing surfaces AFTER incoming surfaces are shown & painted
		      so tab creation/switching never exposes stale Emacs pixels behind. */
		for (int i = 0; i < cnt; i++) {
			w32_batch_item_t *it = &g_w32_batch[i];
			if (!it->do_hide)
				continue;
			egfx_host_t *h = it->host;
			if (it->hide_cf && IsWindow(it->hide_cf)
			    && (GetWindowLongPtrW(it->hide_cf, GWL_STYLE) & WS_VISIBLE) != 0)
				ShowWindow(it->hide_cf, SW_HIDE);
			if (h && h->hwnd && IsWindow(h->hwnd)
			    && !atomic_load_explicit(&h->destroyed, memory_order_acquire)
			    && (GetWindowLongPtrW(h->hwnd, GWL_STYLE) & WS_VISIBLE) != 0) {
				ShowWindow(h->hwnd, SW_HIDE);
				if (h->using_dcomp)
					dcomp_dirty = true;
			}
		}
	}

	/* 4. Single atomic DirectComposition Commit across all visual targets. */
	if (dcomp_dirty)
		w32_commit_dcomp_now();
}
