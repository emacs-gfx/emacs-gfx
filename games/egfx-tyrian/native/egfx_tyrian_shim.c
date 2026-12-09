/* egfx_tyrian_shim.c --- Zero-SDL2 compatibility layer for OpenTyrian over egfx  -*- c-file-style: "linux" -*-

   Implements the minimal SDL2 surface, streaming texture, OPL2/SFX audio
   feeder (via `egfx_audio_stream_t'), scancode table, event queue, and
   pause-compensated timer required by OpenTyrian v2.1.20260913.

   Copyright (C) 2026  Emacs GFX contributors
   SPDX-License-Identifier: GPL-2.0-or-later */

#ifndef _WIN32
#  ifndef _POSIX_C_SOURCE
#    define _POSIX_C_SOURCE 200809L
#  endif
#endif

#include "egfx_tyrian_bridge.h"
#include "egfx_audio.h"

#include <ctype.h>
#include <math.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef _WIN32
#  ifndef WIN32_LEAN_AND_MEAN
#    define WIN32_LEAN_AND_MEAN
#  endif
#  include <windows.h>
typedef CRITICAL_SECTION shim_mutex_t;
typedef HANDLE shim_thread_t;
static inline void shim_mu_init (shim_mutex_t *m)    { InitializeCriticalSection(m); }
static inline void shim_mu_lock (shim_mutex_t *m)    { EnterCriticalSection(m); }
static inline void shim_mu_unlock (shim_mutex_t *m)  { LeaveCriticalSection(m); }
#else
#  include <pthread.h>
typedef pthread_mutex_t shim_mutex_t;
typedef pthread_t shim_thread_t;
static inline void shim_mu_init (shim_mutex_t *m)    { pthread_mutex_init(m, NULL); }
static inline void shim_mu_lock (shim_mutex_t *m)    { pthread_mutex_lock(m); }
static inline void shim_mu_unlock (shim_mutex_t *m)  { pthread_mutex_unlock(m); }
#endif

/* -------------------------------------------------------------------------
   Concrete Opaque SDL Structs
   ------------------------------------------------------------------------- */

struct SDL_Window {
	int w;
	int h;
	bool fullscreen;
};

struct SDL_Texture {
	Uint32 format;
	int w;
	int h;
	int pitch;
	Uint32 *pixels;
};

struct SDL_Renderer {
	SDL_Window *win;
	SDL_Texture *last_tex;
	Uint8 r, g, b, a;
};

struct SDL_Joystick {
	int dummy;
};

/* -------------------------------------------------------------------------
   Scancode <-> Name / Keycode Table
   ------------------------------------------------------------------------- */

typedef struct {
	SDL_Scancode sc;
	const char *name;
	SDL_Keycode sym;
} sc_entry_t;

static const sc_entry_t g_sc_table[] = {
	{ SDL_SCANCODE_A, "A", 'a' }, { SDL_SCANCODE_B, "B", 'b' },
	{ SDL_SCANCODE_C, "C", 'c' }, { SDL_SCANCODE_D, "D", 'd' },
	{ SDL_SCANCODE_E, "E", 'e' }, { SDL_SCANCODE_F, "F", 'f' },
	{ SDL_SCANCODE_G, "G", 'g' }, { SDL_SCANCODE_H, "H", 'h' },
	{ SDL_SCANCODE_I, "I", 'i' }, { SDL_SCANCODE_J, "J", 'j' },
	{ SDL_SCANCODE_K, "K", 'k' }, { SDL_SCANCODE_L, "L", 'l' },
	{ SDL_SCANCODE_M, "M", 'm' }, { SDL_SCANCODE_N, "N", 'n' },
	{ SDL_SCANCODE_O, "O", 'o' }, { SDL_SCANCODE_P, "P", 'p' },
	{ SDL_SCANCODE_Q, "Q", 'q' }, { SDL_SCANCODE_R, "R", 'r' },
	{ SDL_SCANCODE_S, "S", 's' }, { SDL_SCANCODE_T, "T", 't' },
	{ SDL_SCANCODE_U, "U", 'u' }, { SDL_SCANCODE_V, "V", 'v' },
	{ SDL_SCANCODE_W, "W", 'w' }, { SDL_SCANCODE_X, "X", 'x' },
	{ SDL_SCANCODE_Y, "Y", 'y' }, { SDL_SCANCODE_Z, "Z", 'z' },

	{ SDL_SCANCODE_1, "1", '1' }, { SDL_SCANCODE_2, "2", '2' },
	{ SDL_SCANCODE_3, "3", '3' }, { SDL_SCANCODE_4, "4", '4' },
	{ SDL_SCANCODE_5, "5", '5' }, { SDL_SCANCODE_6, "6", '6' },
	{ SDL_SCANCODE_7, "7", '7' }, { SDL_SCANCODE_8, "8", '8' },
	{ SDL_SCANCODE_9, "9", '9' }, { SDL_SCANCODE_0, "0", '0' },

	{ SDL_SCANCODE_RETURN,       "Return",       '\r' },
	{ SDL_SCANCODE_ESCAPE,       "Escape",       27 },
	{ SDL_SCANCODE_BACKSPACE,    "Backspace",    '\b' },
	{ SDL_SCANCODE_TAB,          "Tab",          '\t' },
	{ SDL_SCANCODE_SPACE,        "Space",        ' ' },
	{ SDL_SCANCODE_MINUS,        "-",            '-' },
	{ SDL_SCANCODE_EQUALS,       "=",            '=' },
	{ SDL_SCANCODE_LEFTBRACKET,  "[",            '[' },
	{ SDL_SCANCODE_RIGHTBRACKET, "]",            ']' },
	{ SDL_SCANCODE_BACKSLASH,    "\\",           '\\' },
	{ SDL_SCANCODE_SEMICOLON,    ";",            ';' },
	{ SDL_SCANCODE_APOSTROPHE,   "'",            '\'' },
	{ SDL_SCANCODE_GRAVE,        "`",            '`' },
	{ SDL_SCANCODE_COMMA,        ",",            ',' },
	{ SDL_SCANCODE_PERIOD,       ".",            '.' },
	{ SDL_SCANCODE_SLASH,        "/",            '/' },
	{ SDL_SCANCODE_CAPSLOCK,     "CapsLock",     0 },

	{ SDL_SCANCODE_F1,  "F1",  0 }, { SDL_SCANCODE_F2,  "F2",  0 },
	{ SDL_SCANCODE_F3,  "F3",  0 }, { SDL_SCANCODE_F4,  "F4",  0 },
	{ SDL_SCANCODE_F5,  "F5",  0 }, { SDL_SCANCODE_F6,  "F6",  0 },
	{ SDL_SCANCODE_F7,  "F7",  0 }, { SDL_SCANCODE_F8,  "F8",  0 },
	{ SDL_SCANCODE_F9,  "F9",  0 }, { SDL_SCANCODE_F10, "F10", 0 },
	{ SDL_SCANCODE_F11, "F11", 0 }, { SDL_SCANCODE_F12, "F12", 0 },

	{ SDL_SCANCODE_SCROLLLOCK,   "ScrollLock",   0 },
	{ SDL_SCANCODE_PAUSE,        "Pause",        0 },
	{ SDL_SCANCODE_INSERT,       "Insert",       0 },
	{ SDL_SCANCODE_HOME,         "Home",         0 },
	{ SDL_SCANCODE_PAGEUP,       "PageUp",       0 },
	{ SDL_SCANCODE_DELETE,       "Delete",       127 },
	{ SDL_SCANCODE_END,          "End",          0 },
	{ SDL_SCANCODE_PAGEDOWN,     "PageDown",     0 },
	{ SDL_SCANCODE_RIGHT,        "Right",        0 },
	{ SDL_SCANCODE_LEFT,         "Left",         0 },
	{ SDL_SCANCODE_DOWN,         "Down",         0 },
	{ SDL_SCANCODE_UP,           "Up",           0 },
	{ SDL_SCANCODE_NUMLOCKCLEAR, "Numlock",      0 },

	{ SDL_SCANCODE_KP_ENTER, "Keypad Enter", '\r' },
	{ SDL_SCANCODE_KP_1, "Keypad 1", '1' }, { SDL_SCANCODE_KP_2, "Keypad 2", '2' },
	{ SDL_SCANCODE_KP_3, "Keypad 3", '3' }, { SDL_SCANCODE_KP_4, "Keypad 4", '4' },
	{ SDL_SCANCODE_KP_5, "Keypad 5", '5' }, { SDL_SCANCODE_KP_6, "Keypad 6", '6' },
	{ SDL_SCANCODE_KP_7, "Keypad 7", '7' }, { SDL_SCANCODE_KP_8, "Keypad 8", '8' },
	{ SDL_SCANCODE_KP_9, "Keypad 9", '9' }, { SDL_SCANCODE_KP_0, "Keypad 0", '0' },

	{ SDL_SCANCODE_LCTRL,  "Left Ctrl",   0 },
	{ SDL_SCANCODE_LSHIFT, "Left Shift",  0 },
	{ SDL_SCANCODE_LALT,   "Left Alt",    0 },
	{ SDL_SCANCODE_LGUI,   "Left GUI",    0 },
	{ SDL_SCANCODE_RCTRL,  "Right Ctrl",  0 },
	{ SDL_SCANCODE_RSHIFT, "Right Shift", 0 },
	{ SDL_SCANCODE_RALT,   "Right Alt",   0 },
	{ SDL_SCANCODE_RGUI,   "Right GUI",   0 },
};

static bool
str_ieq (const char *a, const char *b)
{
	if (!a || !b) return false;
	while (*a && *b) {
		if (tolower((unsigned char) *a) != tolower((unsigned char) *b))
			return false;
		a++;
		b++;
	}
	return *a == '\0' && *b == '\0';
}

SDL_Scancode
SDL_GetScancodeFromName (const char *name)
{
	if (!name || !name[0])
		return SDL_SCANCODE_UNKNOWN;
	for (size_t i = 0; i < sizeof(g_sc_table) / sizeof(g_sc_table[0]); i++) {
		if (str_ieq(g_sc_table[i].name, name))
			return g_sc_table[i].sc;
	}
	return SDL_SCANCODE_UNKNOWN;
}

const char *
SDL_GetScancodeName (SDL_Scancode scancode)
{
	for (size_t i = 0; i < sizeof(g_sc_table) / sizeof(g_sc_table[0]); i++) {
		if (g_sc_table[i].sc == scancode)
			return g_sc_table[i].name;
	}
	return "";
}

SDL_Keycode
egfx_tyrian_scancode_to_keycode (SDL_Scancode sc)
{
	for (size_t i = 0; i < sizeof(g_sc_table) / sizeof(g_sc_table[0]); i++) {
		if (g_sc_table[i].sc == sc)
			return g_sc_table[i].sym;
	}
	return 0;
}

/* -------------------------------------------------------------------------
   Pause-Compensated Virtual Clock
   ------------------------------------------------------------------------- */

static bool         g_clock_inited = false;
static double       g_clock_origin = 0.0;
static double       g_clock_paused_accum = 0.0;
static char         g_last_error[256] = "";

static void
clock_ensure_init (void)
{
	if (!g_clock_inited) {
		g_clock_origin = egfx_tyrian_now_sec();
		g_clock_paused_accum = 0.0;
		g_clock_inited = true;
	}
}

Uint32
SDL_GetTicks (void)
{
	clock_ensure_init();
	double elapsed = egfx_tyrian_now_sec() - g_clock_origin - g_clock_paused_accum;
	if (elapsed < 0.0) elapsed = 0.0;
	return (Uint32) (elapsed * 1000.0);
}

void
SDL_Delay (Uint32 ms)
{
	if (egfx_tyrian_should_stop())
		egfx_tyrian_exit(0);

	if (egfx_tyrian_is_paused()) {
		double t0 = egfx_tyrian_now_sec();
		egfx_tyrian_wait_while_paused();
		double t1 = egfx_tyrian_now_sec();
		if (t1 > t0)
			g_clock_paused_accum += (t1 - t0);
		if (egfx_tyrian_should_stop())
			egfx_tyrian_exit(0);
	}

	uint32_t rem = ms;
	while (rem > 0u) {
		uint32_t chunk = (rem > 10u) ? 10u : rem;
		egfx_tyrian_sleep_ms(chunk);
		rem -= chunk;
		if (egfx_tyrian_should_stop())
			egfx_tyrian_exit(0);
		if (egfx_tyrian_is_paused()) {
			double t0 = egfx_tyrian_now_sec();
			egfx_tyrian_wait_while_paused();
			double t1 = egfx_tyrian_now_sec();
			if (t1 > t0)
				g_clock_paused_accum += (t1 - t0);
			if (egfx_tyrian_should_stop())
				egfx_tyrian_exit(0);
			break;
		}
	}
}

/* -------------------------------------------------------------------------
   Core Lifecycle, Paths, Strings, Logging
   ------------------------------------------------------------------------- */

int
SDL_Init (Uint32 flags)
{
	(void) flags;
	g_clock_origin = egfx_tyrian_now_sec();
	g_clock_paused_accum = 0.0;
	g_clock_inited = true;
	g_last_error[0] = '\0';
	return 0;
}

int
SDL_InitSubSystem (Uint32 flags)
{
	(void) flags;
	return 0;
}

void
SDL_QuitSubSystem (Uint32 flags)
{
	(void) flags;
}

void
SDL_Quit (void)
{
	egfx_tyrian_audio_suspend();
}

const char *
SDL_GetError (void)
{
	return g_last_error;
}

char *
SDL_GetBasePath (void)
{
	char dir[1024];
	egfx_tyrian_get_save_dir(dir, sizeof dir);
	if (!dir[0])
		return NULL;
	size_t n = strlen(dir);
	bool need_slash = (dir[n - 1u] != '/' && dir[n - 1u] != '\\');
	char *out = (char *) malloc(n + (need_slash ? 2u : 1u));
	if (!out)
		return NULL;
	memcpy(out, dir, n);
	if (need_slash)
		out[n++] = '/';
	out[n] = '\0';
	return out;
}

void
SDL_free (void *mem)
{
	free(mem);
}

size_t
SDL_strlcpy (char *dst, const char *src, size_t maxlen)
{
	if (!src) src = "";
	size_t srclen = strlen(src);
	if (maxlen > 0u) {
		size_t copy = (srclen >= maxlen) ? (maxlen - 1u) : srclen;
		if (copy > 0u)
			memcpy(dst, src, copy);
		dst[copy] = '\0';
	}
	return srclen;
}

int
SDL_vsnprintf (char *text, size_t maxlen, const char *fmt, va_list ap)
{
	va_list ap2;
	va_copy(ap2, ap);
	int r = vsnprintf(text, maxlen, fmt, ap2);
	va_end(ap2);
	return r;
}

void SDL_LogSetPriority (int category, SDL_LogPriority priority)
{
	(void) category; (void) priority;
}

void SDL_Log (const char *fmt, ...)
{
	(void) fmt;
}

void SDL_LogDebug (int category, const char *fmt, ...)
{
	(void) category; (void) fmt;
}

void SDL_LogWarn (int category, const char *fmt, ...)
{
	(void) category; (void) fmt;
}

void SDL_LogError (int category, const char *fmt, ...)
{
	(void) category;
	va_list ap;
	va_start(ap, fmt);
	vsnprintf(g_last_error, sizeof g_last_error, fmt, ap);
	va_end(ap);
}

void
SDL_LogMessageV (int category, SDL_LogPriority priority, const char *fmt, va_list ap)
{
	(void) category;
	if (priority >= SDL_LOG_PRIORITY_ERROR) {
		/* Copy va_list so callers like logging.c that reuse `ap' do not crash. */
		va_list ap2;
		va_copy(ap2, ap);
		vsnprintf(g_last_error, sizeof g_last_error, fmt, ap2);
		va_end(ap2);
	}
}

int
SDL_ShowSimpleMessageBox (Uint32 flags, const char *title, const char *message, SDL_Window *window)
{
	(void) flags; (void) title; (void) window;
	if (message && message[0])
		egfx_tyrian_record_fatal(message);
	return 0;
}

/* -------------------------------------------------------------------------
   Surfaces, PixelFormat, Window, Renderer, Texture
   ------------------------------------------------------------------------- */

SDL_PixelFormat *
SDL_AllocFormat (Uint32 pixel_format)
{
	SDL_PixelFormat *pf = (SDL_PixelFormat *) calloc(1u, sizeof *pf);
	if (!pf) return NULL;
	pf->format = pixel_format;
	if (pixel_format == SDL_PIXELFORMAT_RGB565) {
		pf->BitsPerPixel = 16;
		pf->BytesPerPixel = 2;
		pf->Rmask = 0xF800u;
		pf->Gmask = 0x07E0u;
		pf->Bmask = 0x001Fu;
		pf->Amask = 0u;
	} else {
		/* RGB0 little-endian (R in byte 0, G in byte 1, B in byte 2, 0 in byte 3).
		   Compatible with both `video_scale_hqNx.c' bitmasks and RGBA8 upload. */
		pf->BitsPerPixel = 32;
		pf->BytesPerPixel = 4;
		pf->Rmask = 0x000000FFu;
		pf->Gmask = 0x0000FF00u;
		pf->Bmask = 0x00FF0000u;
		pf->Amask = 0x00000000u;
	}
	return pf;
}

void
SDL_FreeFormat (SDL_PixelFormat *format)
{
	free(format);
}

const char *
SDL_GetPixelFormatName (Uint32 format)
{
	return (format == SDL_PIXELFORMAT_RGB565) ? "SDL_PIXELFORMAT_RGB565" : "SDL_PIXELFORMAT_RGB888";
}

Uint32
SDL_MapRGB (const SDL_PixelFormat *format, Uint8 r, Uint8 g, Uint8 b)
{
	if (format && format->BitsPerPixel == 16)
		return (Uint32) (((r >> 3) << 11) | ((g >> 2) << 5) | (b >> 3));
	return ((Uint32) r) | ((Uint32) g << 8) | ((Uint32) b << 16);
}

SDL_Surface *
SDL_CreateRGBSurface (Uint32 flags, int width, int height, int depth,
                      Uint32 Rmask, Uint32 Gmask, Uint32 Bmask, Uint32 Amask)
{
	(void) flags; (void) Rmask; (void) Gmask; (void) Bmask; (void) Amask;
	if (width <= 0 || height <= 0)
		return NULL;
	SDL_Surface *s = (SDL_Surface *) calloc(1u, sizeof *s);
	SDL_PixelFormat *pf = (SDL_PixelFormat *) calloc(1u, sizeof *pf);
	if (!s || !pf) {
		free(s);
		free(pf);
		return NULL;
	}
	int bpp = (depth <= 8) ? 1 : (depth <= 16 ? 2 : 4);
	pf->BitsPerPixel = (Uint8) depth;
	pf->BytesPerPixel = (Uint8) bpp;
	s->format = pf;
	s->w = width;
	s->h = height;
	s->pitch = width * bpp;
	s->pixels = calloc((size_t) height, (size_t) s->pitch);
	if (!s->pixels) {
		free(pf);
		free(s);
		return NULL;
	}
	return s;
}

void
SDL_FreeSurface (SDL_Surface *surface)
{
	if (!surface) return;
	free(surface->pixels);
	free(surface->format);
	free(surface);
}

int
SDL_FillRect (SDL_Surface *dst, const SDL_Rect *rect, Uint32 color)
{
	if (!dst || !dst->pixels)
		return -1;
	int x0 = rect ? rect->x : 0;
	int y0 = rect ? rect->y : 0;
	int w  = rect ? rect->w : dst->w;
	int h  = rect ? rect->h : dst->h;
	if (x0 < 0) { w += x0; x0 = 0; }
	if (y0 < 0) { h += y0; y0 = 0; }
	if (x0 + w > dst->w) w = dst->w - x0;
	if (y0 + h > dst->h) h = dst->h - y0;
	if (w <= 0 || h <= 0)
		return 0;

	Uint8 *base = (Uint8 *) dst->pixels;
	if (dst->format->BytesPerPixel == 1) {
		for (int y = y0; y < y0 + h; y++)
			memset(base + (size_t) y * (size_t) dst->pitch + (size_t) x0,
			       (int) (color & 0xFFu), (size_t) w);
	} else if (dst->format->BytesPerPixel == 4) {
		for (int y = y0; y < y0 + h; y++) {
			Uint32 *row = (Uint32 *) (base + (size_t) y * (size_t) dst->pitch) + x0;
			for (int x = 0; x < w; x++)
				row[x] = color;
		}
	}
	return 0;
}

int
SDL_BlitSurface (SDL_Surface *src, const SDL_Rect *srcrect,
                 SDL_Surface *dst, SDL_Rect *dstrect)
{
	if (!src || !dst || !src->pixels || !dst->pixels)
		return -1;
	int sx = srcrect ? srcrect->x : 0;
	int sy = srcrect ? srcrect->y : 0;
	int sw = srcrect ? srcrect->w : src->w;
	int sh = srcrect ? srcrect->h : src->h;
	int dx = dstrect ? dstrect->x : 0;
	int dy = dstrect ? dstrect->y : 0;
	if (sx < 0) { dx -= sx; sw += sx; sx = 0; }
	if (sy < 0) { dy -= sy; sh += sy; sy = 0; }
	if (dx < 0) { sx -= dx; sw += dx; dx = 0; }
	if (dy < 0) { sy -= dy; sh += dy; dy = 0; }
	if (sx + sw > src->w) sw = src->w - sx;
	if (sy + sh > src->h) sh = src->h - sy;
	if (dx + sw > dst->w) sw = dst->w - dx;
	if (dy + sh > dst->h) sh = dst->h - dy;
	if (sw <= 0 || sh <= 0)
		return 0;

	int bpp = src->format->BytesPerPixel;
	const Uint8 *sp = (const Uint8 *) src->pixels;
	Uint8 *dp = (Uint8 *) dst->pixels;
	for (int y = 0; y < sh; y++) {
		memcpy(dp + (size_t) (dy + y) * (size_t) dst->pitch + (size_t) dx * (size_t) bpp,
		       sp + (size_t) (sy + y) * (size_t) src->pitch + (size_t) sx * (size_t) bpp,
		       (size_t) sw * (size_t) bpp);
	}
	return 0;
}

SDL_Window *
SDL_CreateWindow (const char *title, int x, int y, int w, int h, Uint32 flags)
{
	(void) title; (void) x; (void) y; (void) flags;
	SDL_Window *win = (SDL_Window *) calloc(1u, sizeof *win);
	if (!win) return NULL;
	win->w = (w > 0) ? w : 320;
	win->h = (h > 0) ? h : 200;
	return win;
}

void SDL_DestroyWindow (SDL_Window *window) { free(window); }
void SDL_ShowWindow (SDL_Window *window)    { (void) window; }

void
SDL_GetWindowSize (SDL_Window *window, int *w, int *h)
{
	int ww = window ? window->w : 320;
	int hh = window ? window->h : 200;
	if (w) *w = ww;
	if (h) *h = hh;
}

void
SDL_SetWindowSize (SDL_Window *window, int w, int h)
{
	if (!window) return;
	if (w > 0) window->w = w;
	if (h > 0) window->h = h;
}

void SDL_SetWindowPosition (SDL_Window *window, int x, int y) { (void) window; (void) x; (void) y; }

int
SDL_SetWindowFullscreen (SDL_Window *window, Uint32 flags)
{
	if (window)
		window->fullscreen = (flags != 0u);
	return 0;
}

int SDL_GetWindowDisplayIndex (SDL_Window *window) { (void) window; return 0; }
int SDL_GetNumVideoDisplays (void)                 { return 1; }

int
SDL_GetDisplayBounds (int displayIndex, SDL_Rect *rect)
{
	(void) displayIndex;
	if (rect) {
		rect->x = 0;
		rect->y = 0;
		rect->w = 1920;
		rect->h = 1080;
	}
	return 0;
}

SDL_Renderer *
SDL_CreateRenderer (SDL_Window *window, int index, Uint32 flags)
{
	(void) index; (void) flags;
	SDL_Renderer *r = (SDL_Renderer *) calloc(1u, sizeof *r);
	if (!r) return NULL;
	r->win = window;
	return r;
}

void SDL_DestroyRenderer (SDL_Renderer *renderer) { free(renderer); }

int
SDL_SetRenderDrawColor (SDL_Renderer *renderer, Uint8 r, Uint8 g, Uint8 b, Uint8 a)
{
	if (renderer) {
		renderer->r = r;
		renderer->g = g;
		renderer->b = b;
		renderer->a = a;
	}
	return 0;
}

int
SDL_RenderClear (SDL_Renderer *renderer)
{
	(void) renderer;
	return 0;
}

int
SDL_RenderCopy (SDL_Renderer *renderer, SDL_Texture *texture,
                const SDL_Rect *srcrect, const SDL_Rect *dstrect)
{
	(void) srcrect; (void) dstrect;
	if (renderer)
		renderer->last_tex = texture;
	return 0;
}

void
SDL_RenderPresent (SDL_Renderer *renderer)
{
	if (renderer && renderer->last_tex && renderer->last_tex->pixels) {
		egfx_tyrian_present_rgb0(renderer->last_tex->pixels,
		                         renderer->last_tex->w,
		                         renderer->last_tex->h);
	}
}

SDL_Texture *
SDL_CreateTexture (SDL_Renderer *renderer, Uint32 format, int access, int w, int h)
{
	(void) renderer; (void) access;
	if (w <= 0 || h <= 0) return NULL;
	SDL_Texture *t = (SDL_Texture *) calloc(1u, sizeof *t);
	if (!t) return NULL;
	t->format = format;
	t->w = w;
	t->h = h;
	t->pitch = w * 4;
	t->pixels = (Uint32 *) calloc((size_t) w * (size_t) h, sizeof(Uint32));
	if (!t->pixels) {
		free(t);
		return NULL;
	}
	return t;
}

void
SDL_DestroyTexture (SDL_Texture *texture)
{
	if (!texture) return;
	free(texture->pixels);
	free(texture);
}

int
SDL_QueryTexture (SDL_Texture *texture, Uint32 *format, int *access, int *w, int *h)
{
	if (!texture) return -1;
	if (format) *format = texture->format;
	if (access) *access = SDL_TEXTUREACCESS_STREAMING;
	if (w)      *w = texture->w;
	if (h)      *h = texture->h;
	return 0;
}

int
SDL_LockTexture (SDL_Texture *texture, const SDL_Rect *rect, void **pixels, int *pitch)
{
	(void) rect;
	if (!texture || !texture->pixels) return -1;
	if (pixels) *pixels = texture->pixels;
	if (pitch)  *pitch = texture->pitch;
	return 0;
}

void SDL_UnlockTexture (SDL_Texture *texture) { (void) texture; }

/* -------------------------------------------------------------------------
   Events, Cursor, Text Input
   ------------------------------------------------------------------------- */

int
SDL_PollEvent (SDL_Event *event)
{
	if (egfx_tyrian_should_stop())
		egfx_tyrian_exit(0);
	if (!event)
		return 0;
	return egfx_tyrian_dequeue_event(event) ? 1 : 0;
}

int
SDL_PushEvent (SDL_Event *event)
{
	if (!event) return -1;
	egfx_tyrian_enqueue_event(event);
	return 1;
}

void SDL_StartTextInput (void)                 { egfx_tyrian_set_text_input(true); }
void SDL_StopTextInput (void)                  { egfx_tyrian_set_text_input(false); }
int  SDL_ShowCursor (int toggle)               { return toggle; }
int  SDL_SetRelativeMouseMode (SDL_bool en)    { (void) en; return 0; }
SDL_bool SDL_SetHint (const char *n, const char *v) { (void) n; (void) v; return SDL_TRUE; }

/* -------------------------------------------------------------------------
   Joystick Stubs (egfx Gamepad events are mapped directly to SDL key events)
   ------------------------------------------------------------------------- */

int           SDL_NumJoysticks (void)                       { return 0; }
SDL_Joystick *SDL_JoystickOpen (int device_index)           { (void) device_index; return NULL; }
void          SDL_JoystickClose (SDL_Joystick *j)           { (void) j; }
const char   *SDL_JoystickName (SDL_Joystick *j)            { (void) j; return ""; }
int           SDL_JoystickNumAxes (SDL_Joystick *j)         { (void) j; return 0; }
int           SDL_JoystickNumButtons (SDL_Joystick *j)      { (void) j; return 0; }
int           SDL_JoystickNumHats (SDL_Joystick *j)         { (void) j; return 0; }
Sint16        SDL_JoystickGetAxis (SDL_Joystick *j, int a)  { (void) j; (void) a; return 0; }
Uint8         SDL_JoystickGetButton (SDL_Joystick *j, int b){ (void) j; (void) b; return 0; }
Uint8         SDL_JoystickGetHat (SDL_Joystick *j, int h)   { (void) j; (void) h; return SDL_HAT_CENTERED; }
void          SDL_JoystickUpdate (void)                     {}
int           SDL_JoystickEventState (int state)            { return state; }

/* -------------------------------------------------------------------------
   Audio Engine (OPL2 FM Music + Digital SFX -> shared egfx_audio_stream_t)
   ------------------------------------------------------------------------- */

typedef struct {
	bool inited;
	shim_mutex_t mu;
	bool dev_open;
	SDL_AudioCallback callback;
	void *userdata;
	int freq;
	int channels;
	int samples;
	egfx_audio_stream_t *stream;

	shim_thread_t thread;
	bool thread_running;
	atomic_int stop_thread;
	atomic_int sdl_paused;
	atomic_int host_paused;

	bool muted_pref;
	float volume_pref;
} tyrian_audio_t;

static tyrian_audio_t g_aud;

static void
aud_ensure_init (void)
{
	if (!g_aud.inited) {
		memset(&g_aud, 0, sizeof g_aud);
		shim_mu_init(&g_aud.mu);
		atomic_init(&g_aud.stop_thread, 0);
		atomic_init(&g_aud.sdl_paused, 1);
		atomic_init(&g_aud.host_paused, 0);
		g_aud.volume_pref = 0.8f;
		g_aud.inited = true;
	}
}

#ifdef _WIN32
static DWORD WINAPI
#else
static void *
#endif
tyrian_audio_thread_fn (void *arg)
{
	(void) arg;
	enum { CHUNK = 512 };
	int16_t mono[CHUNK];
	int16_t stereo[CHUNK * 2];

	double last_sec = egfx_tyrian_now_sec();
	double sample_acc = 0.0;

	while (!atomic_load_explicit(&g_aud.stop_thread, memory_order_acquire)) {
		egfx_tyrian_sleep_ms(8u);
		double now = egfx_tyrian_now_sec();
		double dt = now - last_sec;
		last_sec = now;
		if (dt < 0.0) dt = 0.0;
		if (dt > 0.06) dt = 0.06;

		if (atomic_load_explicit(&g_aud.sdl_paused, memory_order_acquire)
		    || atomic_load_explicit(&g_aud.host_paused, memory_order_acquire)) {
			sample_acc = 0.0;
			continue;
		}

		shim_mu_lock(&g_aud.mu);
		if (!g_aud.dev_open || !g_aud.callback || !g_aud.stream) {
			shim_mu_unlock(&g_aud.mu);
			sample_acc = 0.0;
			continue;
		}
		sample_acc += dt * (double) g_aud.freq;
		while (sample_acc >= (double) CHUNK) {
			memset(mono, 0, sizeof mono);
			g_aud.callback(g_aud.userdata, (Uint8 *) mono, CHUNK * (int) sizeof(int16_t));
			for (int i = 0; i < CHUNK; i++) {
				stereo[i * 2]     = mono[i];
				stereo[i * 2 + 1] = mono[i];
			}
			egfx_audio_stream_push(g_aud.stream, stereo, CHUNK);
			sample_acc -= (double) CHUNK;
		}
		shim_mu_unlock(&g_aud.mu);
	}

#ifdef _WIN32
	return 0;
#else
	return NULL;
#endif
}

static void
aud_start_thread_locked (void)
{
	if (g_aud.thread_running)
		return;
	atomic_store_explicit(&g_aud.stop_thread, 0, memory_order_release);
#ifdef _WIN32
	g_aud.thread = CreateThread(NULL, 0, tyrian_audio_thread_fn, NULL, 0, NULL);
	g_aud.thread_running = (g_aud.thread != NULL);
#else
	g_aud.thread_running = (pthread_create(&g_aud.thread, NULL, tyrian_audio_thread_fn, NULL) == 0);
#endif
}

static void
aud_stop_thread (void)
{
	aud_ensure_init();
	bool join_it = false;
	shim_thread_t th;
	memset(&th, 0, sizeof th);

	atomic_store_explicit(&g_aud.stop_thread, 1, memory_order_release);
	shim_mu_lock(&g_aud.mu);
	if (g_aud.thread_running) {
		th = g_aud.thread;
		g_aud.thread_running = false;
		join_it = true;
	}
	shim_mu_unlock(&g_aud.mu);

	if (join_it) {
#ifdef _WIN32
		WaitForSingleObject(th, INFINITE);
		CloseHandle(th);
#else
		pthread_join(th, NULL);
#endif
	}
}

SDL_AudioDeviceID
SDL_OpenAudioDevice (const char *device, int iscapture,
                     const SDL_AudioSpec *desired,
                     SDL_AudioSpec *obtained,
                     int allowed_changes)
{
	(void) device; (void) iscapture; (void) allowed_changes;
	aud_ensure_init();
	if (!desired || !desired->callback)
		return 0;

	int freq = (desired->freq > 0) ? desired->freq : 44100;
	egfx_audio_stream_t *st = egfx_audio_stream_create((uint32_t) freq);
	if (!st) {
		snprintf(g_last_error, sizeof g_last_error, "Failed to open egfx audio stream");
		return 0;
	}
	egfx_audio_stream_set_mute(st, g_aud.muted_pref);
	egfx_audio_stream_set_volume(st, g_aud.volume_pref);

	shim_mu_lock(&g_aud.mu);
	if (g_aud.stream)
		egfx_audio_stream_destroy(g_aud.stream);
	g_aud.stream = st;
	g_aud.callback = desired->callback;
	g_aud.userdata = desired->userdata;
	g_aud.freq = freq;
	g_aud.channels = 1;
	g_aud.samples = (desired->samples > 0) ? desired->samples : 1024;
	g_aud.dev_open = true;
	atomic_store_explicit(&g_aud.sdl_paused, 1, memory_order_release);
	aud_start_thread_locked();
	shim_mu_unlock(&g_aud.mu);

	if (obtained) {
		*obtained = *desired;
		obtained->freq = freq;
		obtained->format = AUDIO_S16SYS;
		obtained->channels = 1;
		obtained->samples = (Uint16) g_aud.samples;
		obtained->size = (Uint32) (g_aud.samples * 2);
		obtained->silence = 0;
	}
	return 1u;
}

void
SDL_CloseAudioDevice (SDL_AudioDeviceID dev)
{
	(void) dev;
	aud_ensure_init();
	aud_stop_thread();
	shim_mu_lock(&g_aud.mu);
	g_aud.dev_open = false;
	g_aud.callback = NULL;
	g_aud.userdata = NULL;
	if (g_aud.stream) {
		egfx_audio_stream_destroy(g_aud.stream);
		g_aud.stream = NULL;
	}
	shim_mu_unlock(&g_aud.mu);
}

void
SDL_PauseAudioDevice (SDL_AudioDeviceID dev, int pause_on)
{
	(void) dev;
	aud_ensure_init();
	atomic_store_explicit(&g_aud.sdl_paused, pause_on ? 1 : 0, memory_order_release);
	if (pause_on) {
		shim_mu_lock(&g_aud.mu);
		if (g_aud.stream)
			egfx_audio_stream_clear(g_aud.stream);
		shim_mu_unlock(&g_aud.mu);
	}
}

void
SDL_LockAudioDevice (SDL_AudioDeviceID dev)
{
	(void) dev;
	aud_ensure_init();
	shim_mu_lock(&g_aud.mu);
}

void
SDL_UnlockAudioDevice (SDL_AudioDeviceID dev)
{
	(void) dev;
	aud_ensure_init();
	shim_mu_unlock(&g_aud.mu);
}

void
egfx_tyrian_audio_set_mute (bool muted)
{
	aud_ensure_init();
	shim_mu_lock(&g_aud.mu);
	g_aud.muted_pref = muted;
	if (g_aud.stream)
		egfx_audio_stream_set_mute(g_aud.stream, muted);
	shim_mu_unlock(&g_aud.mu);
}

void
egfx_tyrian_audio_set_volume (float vol)
{
	aud_ensure_init();
	if (vol < 0.0f) vol = 0.0f;
	if (vol > 1.0f) vol = 1.0f;
	shim_mu_lock(&g_aud.mu);
	g_aud.volume_pref = vol;
	if (g_aud.stream)
		egfx_audio_stream_set_volume(g_aud.stream, vol);
	shim_mu_unlock(&g_aud.mu);
}

void
egfx_tyrian_audio_set_host_paused (bool paused)
{
	aud_ensure_init();
	atomic_store_explicit(&g_aud.host_paused, paused ? 1 : 0, memory_order_release);
	if (paused) {
		shim_mu_lock(&g_aud.mu);
		if (g_aud.stream)
			egfx_audio_stream_clear(g_aud.stream);
		shim_mu_unlock(&g_aud.mu);
	}
}

void
egfx_tyrian_audio_clear (void)
{
	aud_ensure_init();
	shim_mu_lock(&g_aud.mu);
	if (g_aud.stream)
		egfx_audio_stream_clear(g_aud.stream);
	shim_mu_unlock(&g_aud.mu);
}

bool
egfx_tyrian_audio_ready (void)
{
	aud_ensure_init();
	shim_mu_lock(&g_aud.mu);
	bool ok = g_aud.stream && egfx_audio_stream_ready(g_aud.stream);
	shim_mu_unlock(&g_aud.mu);
	return ok;
}

void
egfx_tyrian_audio_suspend (void)
{
	aud_ensure_init();
	atomic_store_explicit(&g_aud.host_paused, 1, memory_order_release);
	aud_stop_thread();
	shim_mu_lock(&g_aud.mu);
	if (g_aud.stream)
		egfx_audio_stream_clear(g_aud.stream);
	shim_mu_unlock(&g_aud.mu);
}

void
egfx_tyrian_audio_resume_if_open (void)
{
	aud_ensure_init();
	shim_mu_lock(&g_aud.mu);
	atomic_store_explicit(&g_aud.host_paused, 0, memory_order_release);
	if (g_aud.dev_open && g_aud.stream && !g_aud.thread_running)
		aud_start_thread_locked();
	shim_mu_unlock(&g_aud.mu);
}

/* -------------------------------------------------------------------------
   AudioCVT: Signed 8-bit Mono 11025 Hz -> Signed 16-bit Mono 44100 Hz
   ------------------------------------------------------------------------- */

int
SDL_BuildAudioCVT (SDL_AudioCVT *cvt,
                   SDL_AudioFormat src_format, Uint8 src_channels, int src_rate,
                   SDL_AudioFormat dst_format, Uint8 dst_channels, int dst_rate)
{
	(void) src_channels; (void) dst_channels;
	if (!cvt || src_rate <= 0 || dst_rate <= 0)
		return -1;
	memset(cvt, 0, sizeof *cvt);
	cvt->needed = 1;
	cvt->src_format = src_format;
	cvt->dst_format = dst_format;
	cvt->src_rate = src_rate;
	cvt->dst_rate = dst_rate;
	cvt->rate_incr = (double) dst_rate / (double) src_rate;
	int src_bps = (src_format == AUDIO_S8) ? 1 : 2;
	int dst_bps = (dst_format == AUDIO_S8) ? 1 : 2;
	cvt->len_ratio = cvt->rate_incr * ((double) dst_bps / (double) src_bps);
	cvt->len_mult = (int) ceil(cvt->len_ratio) + 2;
	if (cvt->len_mult < 2) cvt->len_mult = 2;
	return 1;
}

int
SDL_ConvertAudio (SDL_AudioCVT *cvt)
{
	if (!cvt || !cvt->buf || cvt->len <= 0) {
		if (cvt) cvt->len_cvt = 0;
		return 0;
	}
	if (cvt->src_format == AUDIO_S8 && cvt->dst_format == AUDIO_S16SYS) {
		size_t src_n = (size_t) cvt->len;
		Sint8 *src = (Sint8 *) malloc(src_n);
		if (!src)
			return -1;
		memcpy(src, cvt->buf, src_n);

		size_t dst_n = (size_t) floor((double) src_n * cvt->rate_incr);
		if (dst_n == 0u) dst_n = 1u;
		Sint16 *dst = (Sint16 *) cvt->buf;
		double step = (double) cvt->src_rate / (double) cvt->dst_rate;

		for (size_t i = 0; i < dst_n; i++) {
			double pos = (double) i * step;
			size_t idx = (size_t) pos;
			double frac = pos - (double) idx;
			int s0 = (idx < src_n) ? ((int) src[idx] * 256) : 0;
			int s1 = (idx + 1u < src_n) ? ((int) src[idx + 1u] * 256) : s0;
			int val = (int) llround((double) s0 + (double) (s1 - s0) * frac);
			if (val < -32768) val = -32768;
			if (val > 32767)  val = 32767;
			dst[i] = (Sint16) val;
		}
		free(src);
		cvt->len_cvt = (int) (dst_n * sizeof(Sint16));
		return 0;
	}
	cvt->len_cvt = cvt->len;
	return 0;
}
